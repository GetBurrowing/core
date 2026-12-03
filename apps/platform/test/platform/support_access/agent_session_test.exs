defmodule Platform.SupportAccess.AgentSessionTest do
  @moduledoc """
  Task 01a232d8 stage 3 (ADR 0064): the `agent` support session kind and the
  one consent rule (every vendor session needs the owner's invitation).

  Mutations each block here must catch, named so a reviewer can re-run them:

    * `Grant.check_invitation/1` dropped -> "an agent grant without an
      invitation is refused invitation_required";
    * `Settings.enabled?/0` always true -> "the switch off refuses an
      invited agent grant";
    * `runtime_allowed?/2` always true -> "one second past not_after the
      runtime is refused by every auth path";
    * `revoke_support_runtime/1` a no-op -> "the sweeper revokes ..." and
      "end_session/2 revokes ...";
    * `AgentTools` allowing runtime creation -> "each withheld tool family
      is refused";
    * `record_tool_call/4` skipped -> "a tool call is audited before it
      returns".
  """
  # Not async: the support access config is global application env.
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Platform.SupportAccessFixtures

  alias Platform.Access.Tools
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Audit.Event
  alias Platform.Federation
  alias Platform.Federation.ToolCall
  alias Platform.Repo
  alias Platform.SupportAccess
  alias Platform.SupportAccess.AgentTools
  alias Platform.SupportAccess.Grant
  alias Platform.SupportAccess.Session
  alias Platform.TenancyFixtures

  setup ctx do
    ctx = setup_support_access(ctx)
    set_enabled!(true)
    ctx
  end

  defp events(type) do
    Repo.all(from(e in Event, where: e.event_type == ^type, order_by: [asc: e.id]))
  end

  defp request(ctx, overrides) do
    {raw, headers} = sign(grant_body(overrides), ctx)
    SupportAccess.request_grant(raw, headers)
  end

  defp agent!(ctx, overrides \\ %{}) do
    {:ok, resp} = request(ctx, Map.merge(%{"kind" => "agent", "duration_s" => 3600}, overrides))
    session = Repo.get!(Session, resp.session_id)
    runtime = Repo.get!(AgentRuntime, session.runtime_id)
    %{resp: resp, session: session, runtime: runtime}
  end

  defp put_config(key, value) do
    env = Application.get_env(:platform, :support_access, [])
    Application.put_env(:platform, :support_access, Keyword.put(env, key, value))
  end

  defp past_not_after!(session, seconds \\ 1) do
    past = DateTime.add(DateTime.utc_now(), -seconds, :second)

    from(s in Session, where: s.id == ^session.id)
    |> Repo.update_all(set: [not_after: past])

    past
  end

  # ── The one consent rule ─────────────────────────────────────────────

  describe "invitation" do
    test "an agent grant without an invitation is refused invitation_required", ctx do
      runtimes_before = Repo.aggregate(AgentRuntime, :count)

      body = grant_body(%{"kind" => "agent", "invitation" => nil})
      refute Map.has_key?(body, "invitation")
      {raw, headers} = sign(body, ctx)

      assert {:error, :invitation_required} = SupportAccess.request_grant(raw, headers)
      assert Grant.status_for(:invitation_required) == 403
      assert Repo.aggregate(Session, :count) == 0
      assert Repo.aggregate(AgentRuntime, :count) == runtimes_before

      assert [refused] = events("support.grant_refused")
      assert refused.metadata["reason"] == "invitation_required"
      assert refused.metadata["kind"] == "agent"
    end

    test "the agent kind needs an invitation even when the Question A switch is off", ctx do
      put_config(:operator_sessions_need_invitation, false)

      assert {:error, :invitation_required} =
               request(ctx, %{"kind" => "agent", "invitation" => nil})

      # Admin and repair follow the switch: off lets them in without one.
      assert {:ok, _} = request(ctx, %{"kind" => "repair", "invitation" => nil})
      assert {:ok, _} = request(ctx, %{"kind" => "admin", "invitation" => nil})
    end

    test "admin and repair need an invitation by default (Question A, planner's pick)", ctx do
      assert SupportAccess.Config.operator_sessions_need_invitation?()

      for kind <- ~w(admin repair) do
        assert {:error, :invitation_required} =
                 request(ctx, %{"kind" => kind, "invitation" => nil})
      end
    end

    test "a malformed invitation is a malformed grant", ctx do
      for bad <- [
            %{
              "id" => "x",
              "owner_email" => "not-an-email",
              "invited_at" => "2026-12-03T00:00:00Z"
            },
            %{"id" => "x", "owner_email" => "o@x.test", "invited_at" => "yesterday"},
            %{"id" => "", "owner_email" => "o@x.test", "invited_at" => "2026-12-03T00:00:00Z"},
            "a string"
          ] do
        assert {:error, :malformed_grant} =
                 request(ctx, %{"kind" => "agent", "invitation" => bad})
      end
    end

    test "the switch off refuses an invited agent grant with support_access_off", ctx do
      set_enabled!(false)
      assert {:error, :support_access_off} = request(ctx, %{"kind" => "agent"})
      assert Repo.aggregate(Session, :count) == 0
    end

    test "refusal order is unchanged for admin and repair, invitation last", ctx do
      now = System.os_time(:second)

      for kind <- ~w(admin repair) do
        set_enabled!(false)
        # Wrong install beats everything after it.
        assert {:error, :wrong_install} =
                 request(ctx, %{"kind" => kind, "install_id" => "other", "invitation" => nil})

        # An expired request beats the switch.
        assert {:error, :grant_expired} =
                 request(ctx, %{
                   "kind" => kind,
                   "issued_at" => now - 400,
                   "expires_at" => now - 1,
                   "invitation" => nil
                 })

        assert {:error, :duration_too_long} =
                 request(ctx, %{"kind" => kind, "duration_s" => 99_999, "invitation" => nil})

        # Off is checked before the invitation.
        assert {:error, :support_access_off} =
                 request(ctx, %{"kind" => kind, "invitation" => nil})

        set_enabled!(true)

        assert {:error, :invitation_required} =
                 request(ctx, %{"kind" => kind, "invitation" => nil})

        assert {:ok, _} = request(ctx, %{"kind" => kind})
      end
    end

    test "the invitation is written into support.grant_issued and the session", ctx do
      inv = invitation(%{"owner_email" => "Owner@Install.Test"})
      %{session: session} = agent!(ctx, %{"invitation" => inv})

      assert session.invitation_id == inv["id"]
      assert session.invited_by_email == "owner@install.test"
      assert %DateTime{} = session.invited_at

      assert [issued] = events("support.grant_issued")
      assert issued.metadata["invited_by_email"] == "owner@install.test"
      assert issued.metadata["invitation_id"] == inv["id"]
      assert issued.metadata["kind"] == "agent"
    end
  end

  # ── The agent session ────────────────────────────────────────────────

  describe "agent grant" do
    test "one transaction: session, runtime, agent; the token answers once", ctx do
      %{resp: resp, session: session, runtime: runtime} = agent!(ctx)

      assert resp.principal == "support-agent-" <> install_id()
      assert resp.runtime_id == runtime.runtime_id
      assert is_binary(resp.runtime_token) and byte_size(resp.runtime_token) > 20
      assert {:ok, _, _} = DateTime.from_iso8601(resp.not_after)

      assert session.kind == "agent"
      assert runtime.status == "active"
      refute runtime.auth_token_hash == resp.runtime_token
      assert Federation.get_runtime_by_token(resp.runtime_token).id == runtime.id
      assert %Agent{status: "active"} = Repo.get!(Agent, runtime.agent_id)

      # The owner is the session's support user, an install admin for now.
      owner = Platform.Accounts.get_user(runtime.owner_user_id)
      assert owner.support_vendor
      assert Platform.Tenancy.root_admin?(owner)

      # The state file publishes the agent principal and session.
      assert %{
               "agent_principal" => principal,
               "agent_sessions" => [%{"id" => id}],
               "repair_sessions" => []
             } = state(ctx)

      assert principal == resp.principal
      assert id == session.id
      refute File.read!(ctx.state_path) =~ resp.runtime_token

      # No audit row carries the token.
      refute Enum.any?(SupportAccess.activity(), &(inspect(&1.metadata) =~ resp.runtime_token))
    end

    test "one second past not_after the runtime is refused by every auth path", ctx do
      %{resp: resp, session: session, runtime: runtime} = agent!(ctx)

      assert SupportAccess.runtime_allowed?(runtime)
      assert {:ok, _} = socket_connect(runtime, resp.runtime_token)
      assert bearer_status(resp.runtime_token) == :pass

      past = past_not_after!(session, 1)

      # The sweeper has not run: the session is still open in the table.
      assert %Session{ended_at: nil} = Repo.get!(Session, session.id)
      refute SupportAccess.runtime_allowed?(runtime)
      refute SupportAccess.runtime_allowed?(runtime, DateTime.add(past, 0, :second))
      assert SupportAccess.runtime_allowed?(runtime, DateTime.add(past, -1, :second))

      assert Federation.get_runtime_by_token(resp.runtime_token) == nil
      assert :error = socket_connect(runtime, resp.runtime_token)
      assert bearer_status(resp.runtime_token) == 401
      assert Tools.tool_names(Repo.get!(AgentRuntime, runtime.id)) == []
    end

    test "an ordinary runtime is unaffected (positive control for the auth check)", _ctx do
      owner = TenancyFixtures.root_admin!()
      {_agent, runtime, token} = ordinary_runtime!(owner)

      assert SupportAccess.runtime_allowed?(runtime)
      assert Federation.get_runtime_by_token(token).id == runtime.id
      assert bearer_status(token) == :pass
    end

    test "the sweeper revokes the runtime, archives its agent and closes the socket", ctx do
      %{resp: resp, session: session, runtime: runtime} = agent!(ctx)
      PlatformWeb.Endpoint.subscribe("runtime:" <> runtime.runtime_id)

      SupportAccess.sweep(DateTime.add(DateTime.utc_now(), 3601, :second))

      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}, 1_000
      assert %Session{end_reason: "expired"} = Repo.get!(Session, session.id)

      assert %AgentRuntime{status: "revoked", auth_token_hash: nil} =
               Repo.get!(AgentRuntime, runtime.id)

      assert %Agent{status: "archived"} = Repo.get!(Agent, runtime.agent_id)
      assert %{"agent_sessions" => []} = state(ctx)
      assert Federation.get_runtime_by_token(resp.runtime_token) == nil

      owner = Platform.Accounts.get_user(runtime.owner_user_id)
      refute Platform.Tenancy.root_admin?(owner)
      assert owner.archived_at
    end

    test "end_session/2 revokes the runtime and closes the socket", ctx do
      %{session: session, runtime: runtime} = agent!(ctx)
      PlatformWeb.Endpoint.subscribe("runtime:" <> runtime.runtime_id)
      owner = TenancyFixtures.root_admin!()

      assert {:ok, %Session{end_reason: "ended_by_owner"}} =
               SupportAccess.end_session(owner, session.id)

      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}, 1_000
      assert %AgentRuntime{status: "revoked"} = Repo.get!(AgentRuntime, runtime.id)
      assert %{"agent_sessions" => []} = state(ctx)
    end

    test "turning the switch off revokes the runtime too", ctx do
      %{runtime: runtime} = agent!(ctx)
      owner = TenancyFixtures.root_admin!()

      assert {:ok, _} = SupportAccess.Settings.update(owner, %{enabled: false})
      assert %AgentRuntime{status: "revoked"} = Repo.get!(AgentRuntime, runtime.id)
    end
  end

  # ── Tools ────────────────────────────────────────────────────────────

  describe "tools" do
    test "each withheld tool family is refused by name" do
      for name <-
            ~w(runtime_create runtime_register agent_create agent_provision api_key_create
               token_mint token_rotate role_assign grant_create access_apply access_propose
               access_undo admin_rpc) do
        assert AgentTools.excluded?(name), name
      end

      # Positive controls: ordinary app work stays available.
      for name <-
            ~w(space_list space_get_messages send_media task_update memory_view access_explain) do
        refute AgentTools.excluded?(name), name
      end
    end

    test "the support runtime cannot call a withheld tool its owner's twin can", ctx do
      %{runtime: runtime} = agent!(ctx)
      owner = Platform.Accounts.get_user(runtime.owner_user_id)

      {_agent, twin, _token} =
        ordinary_runtime!(owner, Platform.Access.RuntimeProfiles.valid_modules())

      twin_tools = Tools.tool_names(twin)
      support_tools = Tools.tool_names(runtime)

      # Positive control: the same owner and profile do hold these.
      assert "access_apply" in twin_tools
      assert "space_list" in support_tools

      for name <- twin_tools, AgentTools.excluded?(name) do
        refute name in support_tools, name
        assert {:error, :forbidden} = Tools.authorize(name, runtime)
      end
    end

    test "a tool call is audited before it returns and the chain verifies", ctx do
      %{runtime: runtime} = agent!(ctx)

      assert {:ok, _} = ToolCall.invoke("space_list", %{"query" => "secret-value-1"}, runtime)

      assert {:error, :forbidden} =
               ToolCall.invoke("access_apply", %{"x" => "secret-value-2"}, runtime)

      assert [ok, denied] = events("support.tool_call")
      assert ok.metadata["tool"] == "space_list"
      assert ok.metadata["outcome"] == "ok"
      assert ok.metadata["args_sha256"] =~ ~r/^[0-9a-f]{64}$/
      assert denied.metadata["tool"] == "access_apply"
      assert denied.metadata["outcome"] == "denied"
      refute inspect(ok.metadata) =~ "secret-value-1"
      refute inspect(denied.metadata) =~ "secret-value-2"
      assert ok.resource_id == runtime_session_id(runtime)
      assert SupportAccess.verify_audit_chain() == :ok
    end

    test "an ordinary runtime's tool call writes no support row", _ctx do
      owner = TenancyFixtures.root_admin!()
      {_agent, runtime, _token} = ordinary_runtime!(owner)
      ToolCall.invoke("space_list", %{}, runtime)
      assert events("support.tool_call") == []
    end
  end

  # ── Signed end and record ────────────────────────────────────────────

  describe "vendor end and record" do
    test "end answers the revoke confirmation and is idempotent", ctx do
      %{session: session, runtime: runtime} = agent!(ctx)
      set_enabled!(false)

      {raw, headers} =
        sign_action(:end, action_body(session.id, %{"reason" => "time_limit"}), ctx)

      assert {:ok, first} = SupportAccess.vendor_end(raw, headers)

      assert first.revoke_confirmed
      assert first.runtime_revoked
      assert first.principal_removed
      assert first.end_reason == "ended_by_vendor"
      assert %AgentRuntime{status: "revoked"} = Repo.get!(AgentRuntime, runtime.id)

      assert [ended] = events("support.session_ended")
      assert ended.metadata["vendor_reason"] == "time_limit"

      {raw, headers} = sign_action(:end, action_body(session.id, %{"reason" => "again"}), ctx)
      assert {:ok, again} = SupportAccess.vendor_end(raw, headers)
      assert again == first
      assert length(events("support.session_ended")) == 1
    end

    test "record returns the session's rows, the invitation and the drift result", ctx do
      %{session: session, runtime: runtime} = agent!(ctx)
      ToolCall.invoke("space_list", %{}, runtime)

      File.write!(ctx.events_path, [
        Jason.encode!(%{event: "shell_opened", session_id: session.id}),
        "\n",
        Jason.encode!(%{
          event: "drift",
          session_id: session.id,
          changed: ["/root/.ssh/authorized_keys"],
          reverted: true
        }),
        "\n"
      ])

      SupportAccess.ShellEvents.ingest()

      {raw, headers} = sign_action(:record, action_body(session.id), ctx)
      assert {:ok, record} = SupportAccess.vendor_record(raw, headers)

      types = Enum.map(record.events, & &1.event_type)
      assert "support.grant_issued" in types
      assert "support.tool_call" in types
      assert "support.shell_opened" in types
      assert record.invitation.owner_email == session.invited_by_email
      assert record.chain_verified
      assert record.drift["changed"] == ["/root/.ssh/authorized_keys"]
      assert record.drift["reverted"] == true
      assert record.drift["kind"] == "agent"
      refute Enum.any?(record.events, &Map.has_key?(&1.metadata, "chain"))
    end

    test "the agent shell's baseline and backup lines become support.* rows", ctx do
      %{session: session} = agent!(ctx)
      digest = String.duplicate("ab", 32)

      File.write!(ctx.events_path, [
        Jason.encode!(%{event: "drift_baseline", session_id: session.id, digest: digest}),
        "\n",
        Jason.encode!(%{event: "backup_failed", session_id: session.id, reason: "exit_3"}),
        "\n",
        Jason.encode!(%{
          event: "backup_completed",
          session_id: session.id,
          stamp: "20261203T010203Z"
        }),
        "\n",
        Jason.encode!(%{event: "backup_completed", session_id: Ecto.UUID.generate()}),
        "\n"
      ])

      assert SupportAccess.ShellEvents.ingest() == 4

      assert [%{metadata: %{"digest" => ^digest, "kind" => "agent"}}] =
               events("support.drift_baseline")

      assert [%{metadata: %{"reason" => "exit_3"}}] = events("support.backup_failed")

      assert [%{resource_id: resource_id, metadata: %{"stamp" => "20261203T010203Z"}}] =
               events("support.backup_completed")

      assert resource_id == session.id
      # A line for a session core does not know is not copied (positive
      # control: the three above were).
      assert [_] = events("support.shell_unmatched")

      {raw, headers} = sign_action(:record, action_body(session.id), ctx)
      assert {:ok, record} = SupportAccess.vendor_record(raw, headers)
      types = Enum.map(record.events, & &1.event_type)

      assert Enum.filter(types, &(&1 =~ ~r/backup|baseline/)) == [
               "support.drift_baseline",
               "support.backup_failed",
               "support.backup_completed"
             ]

      assert record.chain_verified
    end

    test "refusals: cross-prefix, unknown session, wrong install, replay", ctx do
      %{session: session} = agent!(ctx)

      # A record signature cannot end a session, nor a grant signature.
      body = action_body(session.id, %{"reason" => "x"})
      {raw, headers} = sign_action(:record, body, ctx)
      assert {:error, :bad_signature} = SupportAccess.vendor_end(raw, headers)
      {raw, headers} = sign(body, ctx)
      assert {:error, :bad_signature} = SupportAccess.vendor_end(raw, headers)

      {raw, headers} = sign_action(:record, action_body(Ecto.UUID.generate()), ctx)
      assert {:error, :unknown_session} = SupportAccess.vendor_record(raw, headers)

      {raw, headers} =
        sign_action(:record, action_body(session.id, %{"install_id" => "other"}), ctx)

      assert {:error, :wrong_install} = SupportAccess.vendor_record(raw, headers)

      {raw, headers} = sign_action(:record, action_body(session.id), ctx)
      assert {:ok, _} = SupportAccess.vendor_record(raw, headers)
      assert {:error, :replayed_nonce} = SupportAccess.vendor_record(raw, headers)

      assert %Session{ended_at: nil} = Repo.get!(Session, session.id)
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp runtime_session_id(runtime), do: SupportAccess.runtime_session(runtime).id

  defp ordinary_runtime!(owner, profile \\ nil) do
    n = System.unique_integer([:positive])

    runtime_attrs =
      %{runtime_id: "ordinary-#{n}", display_name: "Ordinary #{n}", transport: "websocket"}
      |> then(&if(profile, do: Map.put(&1, :tool_profile, profile), else: &1))

    {:ok, agent, runtime, token} =
      Federation.provision_agent_runtime(
        owner.id,
        %{slug: "ordinary-#{n}", name: "Ordinary #{n}", status: "active"},
        runtime_attrs
      )

    {agent, runtime, token}
  end

  defp socket_connect(runtime, token) do
    PlatformWeb.RuntimeSocket.connect(
      %{"runtime_id" => runtime.runtime_id, "token" => token},
      %Phoenix.Socket{},
      %{}
    )
  end

  defp bearer_status(token) do
    conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> PlatformWeb.Plugs.RuntimeBearerAuth.call([])

    if conn.halted, do: conn.status, else: :pass
  end
end

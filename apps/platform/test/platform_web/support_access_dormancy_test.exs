defmodule PlatformWeb.SupportAccessDormancyTest do
  @moduledoc """
  Vendor support access with NO vendor key configured (tasks 01a1b362 and
  01a232d8, ADRs 0059 and 0064): every route, LiveView event, tool path and
  boot process the two branches add either refuses or does nothing.

  "No key" is `SUPPORT_VENDOR_KEYS` unset, i.e. `:vendor_keys` empty: the
  only credential that lets anything outside the install open a session.
  Core makes no outbound call for support access (there is no HTTP client in
  any of its modules; the last test pins that), so "no droplet API call" is
  structural here, not a stub count.

  Each test starts from the worst case for a leak: a fresh vendor keypair, a
  correct install id, the owner's switch ON, then the keys removed. Requests
  are signed with the real private key, so a refusal can only come from the
  missing key.

  Mutations each test must catch, named so a reviewer can re-run them:

    * `SupportGrantGate`'s `Config.configured?/0` branch dropped -> the grant
      route test (the junk counter moves; the 404 alone is held by the second
      layer, `Grant.check_configured/0`);
    * `Grant.check_configured/0` always `:ok` -> "request_grant, vendor_end
      and vendor_record refuse :not_found behind the plug";
    * `Config.configured?()` dropped from `SettingsLive.Support.support_admin?/1`
      -> the Settings events test;
    * `ShellLive.assign_support_banner/2`'s `configured?` check dropped -> the
      banner test;
    * `Sweeper.tick/1`'s `Config.configured?/0` check dropped -> the three
      Sweeper tests (state file written, bookkeeping moved, shell event
      audited).
  """
  # Not async: the support access config is global application env.
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.SupportAccessFixtures

  alias Platform.Accounts.User
  alias Platform.Agents.AgentRuntime
  alias Platform.Audit.Event
  alias Platform.Federation
  alias Platform.Federation.ToolCall
  alias Platform.Repo
  alias Platform.SupportAccess
  alias Platform.SupportAccess.GrantNonce
  alias Platform.SupportAccess.JunkLimit
  alias Platform.SupportAccess.Session
  alias Platform.SupportAccess.Settings
  alias Platform.SupportAccess.SignInCode
  alias Platform.Tenancy
  alias Platform.TenancyFixtures

  @grants "/api/support-access/v1/grants"
  @end_path "/api/support-access/v1/sessions/end"
  @record "/api/support-access/v1/sessions/record"

  setup ctx do
    ctx = setup_support_access(ctx)
    set_enabled!(true)

    env = Application.get_env(:platform, :support_access)
    Application.put_env(:platform, :support_access, Keyword.put(env, :vendor_keys, %{}))
    refute SupportAccess.Config.configured?()

    ctx
  end

  # -- helpers ----------------------------------------------------------------

  defp support_rows do
    Repo.all(from(e in Event, where: like(e.event_type, "support.%"), select: e.event_type))
  end

  defp count(schema), do: Repo.aggregate(schema, :count)

  defp support_users,
    do: Repo.aggregate(from(u in User, where: u.support_vendor == true), :count)

  defp post_signed(conn, path, {raw, headers}) do
    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> post(path, raw)
  end

  # A live session as if it predated the key's removal: the target an end,
  # a record or a forged owner event would act on.
  defp live_session!(kind) do
    now = DateTime.utc_now()

    {:ok, session} =
      Session.create_changeset(%{
        kind: kind,
        operator_name: "Pat",
        operator_email: "pat@support.test",
        not_before: now,
        not_after: DateTime.add(now, 3600, :second)
      })
      |> Repo.insert()

    session
  end

  defp active?(session),
    do: Session.active?(Repo.get!(Session, session.id), DateTime.utc_now())

  defp admin! do
    n = System.unique_integer([:positive])

    admin =
      Repo.insert!(%User{
        email: "owner-#{n}@example.test",
        name: "Owner #{n}",
        oidc_sub: "owner-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    {:ok, _} = Tenancy.promote_to_admin(admin)
    admin
  end

  defp authed(user), do: build_conn() |> init_test_session(current_user_id: user.id)

  # -- HTTP routes ------------------------------------------------------------

  test "POST /api/support-access/v1/grants: 404 for every kind, nothing written, " <>
         "nothing counted",
       %{conn: conn} = ctx do
    runtimes = count(AgentRuntime)

    for kind <- ~w(admin repair agent) do
      body = grant_body(%{"kind" => kind})
      assert conn |> post_signed(@grants, sign(body, ctx)) |> json_response(404)
    end

    assert count(Session) == 0
    assert count(GrantNonce) == 0
    assert count(SignInCode) == 0
    assert support_users() == 0
    assert count(AgentRuntime) == runtimes
    assert support_rows() == []
    # The gate answers before the body is read, so nothing is counted as junk.
    assert JunkLimit.allowed?({127, 0, 0, 1}, 1)
  end

  test "POST /api/support-access/v1/sessions/end: 404, the session stays live",
       %{conn: conn} = ctx do
    session = live_session!("repair")
    signed = sign_action(:end, action_body(session.id, %{"reason" => "x"}), ctx)

    assert conn |> post_signed(@end_path, signed) |> json_response(404)
    assert active?(session)
    assert support_rows() == []
    assert count(GrantNonce) == 0
  end

  test "POST /api/support-access/v1/sessions/record: 404, the session is not disclosed",
       %{conn: conn} = ctx do
    session = live_session!("repair")
    signed = sign_action(:record, action_body(session.id), ctx)

    resp = post_signed(conn, @record, signed)
    assert json_response(resp, 404)
    refute resp.resp_body =~ session.id
    assert count(GrantNonce) == 0
  end

  test "request_grant, vendor_end and vendor_record refuse :not_found behind the plug",
       ctx do
    session = live_session!("repair")

    {raw, headers} = sign(grant_body(%{"kind" => "agent"}), ctx)
    assert {:error, :not_found} = SupportAccess.request_grant(raw, headers)

    {raw, headers} = sign_action(:end, action_body(session.id), ctx)
    assert {:error, :not_found} = SupportAccess.vendor_end(raw, headers)

    {raw, headers} = sign_action(:record, action_body(session.id), ctx)
    assert {:error, :not_found} = SupportAccess.vendor_record(raw, headers)

    assert active?(session)
    assert count(Session) == 1
    assert count(GrantNonce) == 0
    assert support_rows() == []
  end

  test "GET /auth/support: 401, no signed-in session, no row", %{conn: conn} do
    code = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    resp = get(conn, "/auth/support", %{"code" => code})

    assert resp.status == 401
    refute get_session(resp, :current_user_id)
    refute get_session(resp, :support_session_id)
    assert count(SignInCode) == 0
    assert support_users() == 0
  end

  # -- LiveView events --------------------------------------------------------

  test "Settings set_support_access, end_support_session, open_support_activity: " <>
         "no card, and forged events from an install admin change nothing" do
    admin = admin!()
    session = live_session!("admin")
    {:ok, view, _} = live(authed(admin), "/settings")

    refute has_element?(view, "#support")

    render_click(view, "set_support_access", %{"enabled" => "false"})
    assert Settings.enabled?()

    render_click(view, "end_support_session", %{})
    assert active?(session)

    render_click(view, "open_support_activity", %{})
    refute has_element?(view, "[data-role=support-activity-list]")

    assert support_rows() == []
  end

  test "ShellLive end_support_sessions: no banner, and a forged event ends nothing" do
    admin = admin!()
    session = live_session!("admin")
    {:ok, view, _} = live(authed(admin), "/chat")

    refute has_element?(view, "[data-role=support-banner]")

    render_click(view, "end_support_sessions", %{})
    assert active?(session)
    assert support_rows() == []
  end

  # -- Tool paths, plugs and chat stamping ------------------------------------

  test "MCP tools/list filter and support.tool_call audit: an ordinary runtime is " <>
         "unaffected and writes no row" do
    owner = TenancyFixtures.root_admin!()
    n = System.unique_integer([:positive])

    {:ok, _agent, runtime, token} =
      Federation.provision_agent_runtime(
        owner.id,
        %{slug: "dormant-#{n}", name: "Dormant #{n}", status: "active"},
        %{runtime_id: "dormant-#{n}", display_name: "Dormant #{n}", transport: "websocket"}
      )

    assert SupportAccess.runtime_session(runtime) == nil
    assert SupportAccess.runtime_allowed?(runtime)
    assert Federation.get_runtime_by_token(token).id == runtime.id

    ToolCall.invoke("space_list", %{}, runtime)
    assert support_rows() == []
  end

  test "SupportActionAudit plug and Chat stamp_message_source: no-ops for ordinary " <>
         "users and participants" do
    admin = admin!()

    conn =
      build_conn(:post, "/api/anything", %{"a" => "b"})
      |> init_test_session(%{})
      |> assign(:current_user, admin)
      |> PlatformWeb.Plugs.SupportActionAudit.call([])

    refute conn.halted

    attrs = %{participant_id: Ecto.UUID.generate(), metadata: %{"source" => "user"}}
    assert SupportAccess.stamp_message_source(attrs) == attrs

    assert support_rows() == []
  end

  # -- Boot processes ---------------------------------------------------------

  describe "Sweeper tick (started at boot, every 60 s)" do
    test "does nothing: no state file, no settings bookkeeping, no audit row" do
      path = SupportAccess.Config.state_path()
      refute File.exists?(path)
      before = Settings.get()

      assert SupportAccess.Sweeper.tick() == :not_configured

      refute File.exists?(path)
      assert Settings.get() == before
      assert count(Session) == 0
      assert support_rows() == []
    end

    test "records no state_file_error when the state path cannot be written", ctx do
      env = Application.get_env(:platform, :support_access)
      unwritable = Path.join([Path.dirname(ctx.state_path), "missing", "state.json"])
      Application.put_env(:platform, :support_access, Keyword.put(env, :state_path, unwritable))
      before = Settings.get()

      assert SupportAccess.Sweeper.tick() == :not_configured

      assert Settings.get().state_file_error == nil
      assert Settings.get() == before
    end

    test "ingests no host shell event (no support.shell_unmatched row, offset unmoved)",
         ctx do
      File.write!(ctx.events_path, ~s({"event":"shell_command","session_id":"x"}\n))
      offset = Settings.get().shell_events_offset

      assert SupportAccess.Sweeper.tick() == :not_configured

      assert support_rows() == []
      assert Settings.get().shell_events_offset == offset
    end
  end

  test "JunkLimit: started at boot as a bare ETS owner, nothing counted" do
    assert is_pid(Process.whereis(JunkLimit))
    assert JunkLimit.allowed?({127, 0, 0, 1}, 1)
  end

  test "no support access module references an outbound HTTP client" do
    lib = Path.expand("../../lib", __DIR__)

    files =
      [
        "platform/support_access.ex",
        "platform/support_access/*.ex",
        "platform_web/controllers/support_grant_controller.ex",
        "platform_web/plugs/support_*.ex",
        "platform_web/live/settings/support.ex"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(lib, &1)))

    assert length(files) >= 15

    for file <- files do
      refute File.read!(file) =~ ~r/\b(Req|Finch|HTTPoison|Tesla|Mint\.HTTP)\b|:httpc\b/,
             "#{Path.relative_to(file, lib)} references an HTTP client"
    end
  end
end

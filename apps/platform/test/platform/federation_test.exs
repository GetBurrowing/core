defmodule Platform.FederationTest do
  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Access.RuntimeProfiles
  alias Platform.Chat
  alias Platform.Federation
  alias Platform.Repo

  defp create_user do
    Repo.insert!(%User{
      email: "fed_test_#{System.unique_integer([:positive])}@example.com",
      name: "Fed Test User",
      oidc_sub: "oidc-fed-test-#{System.unique_integer([:positive])}"
    })
  end

  defp create_agent(attrs \\ %{}) do
    defaults = %{
      slug: "agent-#{System.unique_integer([:positive])}",
      name: "Test Agent",
      status: "active"
    }

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(Map.merge(defaults, attrs))
      |> Repo.insert()

    agent
  end

  # ── Auto-invite fixtures (task 019fb90f stage 2) ────────────────────────────
  #
  # The three `dispatch_*_attention/2` functions now broadcast through
  # `Platform.Federation.AttentionDispatch`, which invites the target agent into
  # the space the payload names BEFORE the signal goes out. These helpers let
  # the existing describe blocks assert that half.

  @invite_event [:platform, :chat, :dispatch_auto_invite]

  defp attach_invite_telemetry do
    handler_id = {__MODULE__, :invite, System.unique_integer([:positive])}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      @invite_event,
      fn _event, measurements, metadata, _ ->
        send(test_pid, {:auto_invite, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp create_space! do
    n = System.unique_integer([:positive, :monotonic])

    {:ok, space} =
      Chat.create_space(%{name: "Fed Meeting #{n}", slug: "fed-meeting-#{n}", kind: "meeting"})

    space
  end

  defp agent_participant_count(space_id, agent_id) do
    Repo.aggregate(
      from(p in Platform.Chat.Participant,
        where:
          p.space_id == ^space_id and p.participant_type == "agent" and
            p.participant_id == ^agent_id
      ),
      :count
    )
  end

  defp link_runtime!(agent, prefix) do
    user = create_user()
    runtime_id = "#{prefix}-#{System.unique_integer([:positive])}"
    {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: runtime_id})
    {:ok, _linked} = Federation.link_agent(runtime, agent)
    PlatformWeb.Endpoint.subscribe("runtime:#{runtime_id}")
    runtime_id
  end

  describe "register_runtime/2" do
    test "creates a runtime with pending status" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      assert runtime.status == "pending"
      assert runtime.owner_user_id == user.id
      assert runtime.transport == "websocket"
      assert runtime.trust_level == "participant"
    end
  end

  describe "activate_runtime/1" do
    test "changes status to active and returns token" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, activated, raw_token} = Federation.activate_runtime(runtime)

      assert activated.status == "active"
      assert is_binary(raw_token)
      assert activated.auth_token_hash != nil
      # Verify token validates
      assert AgentRuntime.verify_token(raw_token, activated.auth_token_hash)
    end
  end

  describe "touch_last_connected/2" do
    setup do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      %{runtime: runtime}
    end

    test "a runtime that never connected is written", %{runtime: runtime} do
      assert runtime.last_connected_at == nil
      now = DateTime.utc_now()

      assert {:ok, 1} = Federation.touch_last_connected(runtime, now)

      row = Repo.get(AgentRuntime, runtime.id)
      assert DateTime.compare(row.last_connected_at, now) == :eq
      assert DateTime.compare(row.updated_at, now) == :eq
    end

    test "a recently connected struct issues no query at all", %{runtime: runtime} do
      recent = %{runtime | last_connected_at: DateTime.add(DateTime.utc_now(), -10, :second)}

      {result, sources} = count_queries(fn -> Federation.touch_last_connected(recent) end)

      assert result == :skipped
      assert sources == []
    end

    test "a stale struct whose row a concurrent join already refreshed updates no rows",
         %{runtime: runtime} do
      stale = DateTime.add(DateTime.utc_now(), -3_600, :second)
      fresh = DateTime.add(DateTime.utc_now(), -5, :second)

      Repo.update_all(from(r in AgentRuntime, where: r.id == ^runtime.id),
        set: [last_connected_at: fresh]
      )

      assert {:ok, 0} =
               Federation.touch_last_connected(%{runtime | last_connected_at: stale})

      row = Repo.get(AgentRuntime, runtime.id)
      assert DateTime.compare(row.last_connected_at, fresh) == :eq
    end

    test "a stale row is written again", %{runtime: runtime} do
      stale = DateTime.add(DateTime.utc_now(), -3_600, :second)

      Repo.update_all(from(r in AgentRuntime, where: r.id == ^runtime.id),
        set: [last_connected_at: stale]
      )

      assert {:ok, 1} =
               Federation.touch_last_connected(%{runtime | last_connected_at: stale})

      row = Repo.get(AgentRuntime, runtime.id)
      assert DateTime.compare(row.last_connected_at, stale) == :gt
    end
  end

  # Sources of every query the calling process issues while `fun` runs.
  defp count_queries(fun) do
    test_pid = self()
    ref = make_ref()
    handler_id = {__MODULE__, ref}

    :ok =
      :telemetry.attach(
        handler_id,
        [:platform, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() == test_pid, do: send(test_pid, {ref, meta[:source]})
        end,
        nil
      )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

    {result, drain_sources(ref, [])}
  end

  defp drain_sources(ref, acc) do
    receive do
      {^ref, source} -> drain_sources(ref, [source | acc])
    after
      0 -> acc
    end
  end

  describe "RuntimeProfiles.set_tool_profile/2" do
    test "replaces the ordered module profile when all values are valid" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, updated} = RuntimeProfiles.set_tool_profile(runtime, ~w(federation space task plan))

      assert updated.tool_profile == ~w(federation space task plan)
    end

    test "rejects bundle values outside the valid set" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      assert {:error, :invalid_module} =
               RuntimeProfiles.set_tool_profile(runtime, ~w(federation not_a_bundle))
    end

    test "accepts an empty list (denies all bundles)" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, updated} = RuntimeProfiles.set_tool_profile(runtime, [])
      assert updated.tool_profile == []
    end
  end

  describe "link_agent/2" do
    test "associates an agent with the runtime" do
      user = create_user()
      agent = create_agent()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, linked_agent} = Federation.link_agent(runtime, agent)
      assert linked_agent.runtime_type == "external"
      assert linked_agent.runtime_id == runtime.id
    end

    test "auto-adds the federated agent to every non-archived channel space in its workspace" do
      alias Platform.Chat.Space

      workspace_id = Ecto.UUID.generate()

      {:ok, general} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_id,
          name: "General",
          slug: "general-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      {:ok, random} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_id,
          name: "Random",
          slug: "random-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      # Archived space should NOT get the agent rostered.
      {:ok, archived} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_id,
          name: "Archived",
          slug: "archived-#{System.unique_integer([:positive])}",
          kind: "channel",
          archived_at: DateTime.utc_now()
        })
        |> Repo.insert()

      agent = create_agent(%{workspace_id: workspace_id})
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, _} = Federation.link_agent(runtime, agent)

      general_entry = Chat.get_space_agent(general.id, agent.id)
      assert general_entry.role == "member"

      random_entry = Chat.get_space_agent(random.id, agent.id)
      assert random_entry.role == "member"

      refute Chat.get_space_agent(archived.id, agent.id)
    end

    test "auto-roster adds nil-workspace agents to nil-workspace channel spaces (single-tenant)" do
      alias Platform.Chat.Space

      # Single-tenant / default-org setup: both agents and spaces have
      # workspace_id: nil. Auto-roster must still match them together.
      {:ok, general} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: nil,
          name: "General",
          slug: "general-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      agent = create_agent()
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, linked} = Federation.link_agent(runtime, agent)
      assert is_nil(linked.workspace_id)

      assert %{role: "member"} = Chat.get_space_agent(general.id, agent.id)
    end

    test "auto-roster does NOT leak across workspaces" do
      alias Platform.Chat.Space

      # Agent in workspace A should NOT be rostered into workspace B's spaces.
      workspace_a = Ecto.UUID.generate()
      workspace_b = Ecto.UUID.generate()

      {:ok, space_a} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_a,
          name: "A",
          slug: "a-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      {:ok, space_b} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_b,
          name: "B",
          slug: "b-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      agent_a = create_agent(%{workspace_id: workspace_a})
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, _} = Federation.link_agent(runtime, agent_a)

      assert Chat.get_space_agent(space_a.id, agent_a.id)
      refute Chat.get_space_agent(space_b.id, agent_a.id)
    end

    test "auto-roster is idempotent when called again on an already-rostered agent" do
      alias Platform.Chat.Space

      workspace_id = Ecto.UUID.generate()

      {:ok, general} =
        %Space{}
        |> Space.changeset(%{
          workspace_id: workspace_id,
          name: "General",
          slug: "general-#{System.unique_integer([:positive])}",
          kind: "channel"
        })
        |> Repo.insert()

      agent = create_agent(%{workspace_id: workspace_id})

      :ok = Federation.auto_roster_federated_agent(agent)
      :ok = Federation.auto_roster_federated_agent(agent)

      # Idempotent: a second auto_roster call does not create a second row.
      entries =
        Chat.list_space_agents(general.id) |> Enum.filter(&(&1.agent_id == agent.id))

      assert length(entries) == 1
    end
  end

  describe "generate_runtime_token/1" do
    test "returns a valid token" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, updated, raw_token} = Federation.generate_runtime_token(runtime)

      assert is_binary(raw_token)
      assert AgentRuntime.verify_token(raw_token, updated.auth_token_hash)
    end
  end

  describe "get_runtime_by_token/1" do
    test "finds an active runtime by its token" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}",
          agent_id: create_agent().id
        })

      {:ok, _activated, raw_token} = Federation.activate_runtime(runtime)

      found = Federation.get_runtime_by_token(raw_token)
      assert found != nil
      assert found.id == runtime.id
    end

    # Task 01a1b34b: a runtime that lost its agent must not authenticate.
    test "refuses an active runtime whose agent_id is nil" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, activated, raw_token} = Federation.activate_runtime(runtime)
      assert activated.status == "active"
      assert activated.agent_id == nil

      assert Federation.get_runtime_by_token(raw_token) == nil
    end

    test "returns nil for invalid token" do
      assert Federation.get_runtime_by_token("bogus-token") == nil
    end
  end

  describe "suspend_runtime/1 and revoke_runtime/1" do
    test "suspend changes status" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, activated, _token} = Federation.activate_runtime(runtime)
      {:ok, suspended} = Federation.suspend_runtime(activated)
      assert suspended.status == "suspended"
    end

    test "revoke clears the token hash" do
      user = create_user()

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{
          runtime_id: "test-runtime-#{System.unique_integer([:positive])}"
        })

      {:ok, activated, _token} = Federation.activate_runtime(runtime)
      {:ok, revoked} = Federation.revoke_runtime(activated)
      assert revoked.status == "revoked"
      assert revoked.auth_token_hash == nil
    end
  end

  describe "unsuspend_runtime/1 and unsuspend_runtime/2" do
    setup do
      owner = create_user()

      {:ok, runtime} =
        Federation.register_runtime(owner.id, %{
          runtime_id: "unsuspend-#{System.unique_integer([:positive])}",
          agent_id: create_agent().id
        })

      %{runtime: runtime, scope: Platform.Access.Scope.for_user(owner)}
    end

    test "owner restores authentication with the original token and hash", %{
      runtime: runtime,
      scope: scope
    } do
      {:ok, active, token} = Federation.activate_runtime(runtime)
      assert Federation.get_runtime_by_token(token).id == runtime.id
      {:ok, suspended} = Federation.suspend_runtime(scope, active)
      assert Federation.get_runtime_by_token(token) == nil

      assert {:ok, restored} = Federation.unsuspend_runtime(scope, suspended)
      assert restored.status == "active"
      assert restored.auth_token_hash == active.auth_token_hash
      assert Repo.reload!(restored).auth_token_hash == active.auth_token_hash
      assert Federation.get_runtime_by_token(token).id == runtime.id
    end

    test "non-manager cannot restore a suspended runtime", %{runtime: runtime} do
      {:ok, active, token} = Federation.activate_runtime(runtime)
      {:ok, suspended} = Federation.suspend_runtime(active)
      stranger_scope = Platform.Access.Scope.for_user(create_user())

      assert {:error, :unauthorized} = Federation.unsuspend_runtime(stranger_scope, suspended)
      assert Repo.reload!(suspended).status == "suspended"
      assert Repo.reload!(suspended).auth_token_hash == active.auth_token_hash
      assert Federation.get_runtime_by_token(token) == nil
    end

    test "pending, active and revoked runtimes are refused", %{runtime: pending, scope: scope} do
      assert {:error, :not_suspended} = Federation.unsuspend_runtime(pending)
      assert Repo.reload!(pending).status == "pending"
      {:ok, active, token} = Federation.activate_runtime(pending)
      assert {:error, :not_suspended} = Federation.unsuspend_runtime(scope, active)
      assert Repo.reload!(active).auth_token_hash == active.auth_token_hash
      {:ok, revoked} = Federation.revoke_runtime(active)
      assert {:error, :not_suspended} = Federation.unsuspend_runtime(revoked)
      assert {:error, :not_suspended} = Federation.unsuspend_runtime(scope, revoked)
      assert Repo.reload!(revoked).status == "revoked"
      assert Repo.reload!(revoked).auth_token_hash == nil
      assert Federation.get_runtime_by_token(token) == nil
    end

    test "a stale suspended struct cannot undo revocation", %{runtime: runtime, scope: scope} do
      {:ok, active, token} = Federation.activate_runtime(runtime)
      {:ok, suspended} = Federation.suspend_runtime(active)
      {:ok, _revoked} = Federation.revoke_runtime(suspended)

      assert {:error, :not_suspended} = Federation.unsuspend_runtime(suspended)
      assert {:error, :not_suspended} = Federation.unsuspend_runtime(scope, suspended)
      assert Repo.reload!(suspended).status == "revoked"
      assert Repo.reload!(suspended).auth_token_hash == nil
      assert Federation.get_runtime_by_token(token) == nil
    end
  end

  describe "dispatch_scribe_attention/2" do
    @scribe_event [:platform, :meetings, :scribe_dispatch, :assignee_unresolvable]

    setup do
      # Detach any historian telemetry handler so tests observing the fallback
      # event do not race with the audit-trail writer.
      handler_id = "test-scribe-dispatch-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        @scribe_event,
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      attach_invite_telemetry()
      :ok
    end

    test "invites the scribe into the named space BEFORE the signal goes out" do
      # The behavioural half of task 019fb90f stage 2.
      # `Meetings.maybe_dispatch_scribe_attention/1` already puts
      # `transcript.space_id` in this payload, so wiring the funnel makes the
      # scribe writable in the meeting's chat space with no payload change.
      agent = create_agent()
      space = create_space!()
      _runtime_id = link_runtime!(agent, "scribe-invite-rt")

      # Negative control. Without it, "there is a row afterwards" is equally
      # consistent with "there was always a row".
      assert agent_participant_count(space.id, agent.id) == 0

      assert :ok =
               Federation.dispatch_scribe_attention(agent.id, %{
                 reason: "meeting_scribe_completion",
                 prompt: "Render the meeting completion.",
                 space_id: space.id,
                 room_id: "space-scribe-invite",
                 transcript_id: Ecto.UUID.generate()
               })

      # Positional read: the invite must land before the broadcast, not merely
      # alongside it. A runtime can act on the signal within milliseconds.
      assert_receive first, 500
      assert {:auto_invite, %{count: 1}, %{outcome: :invited, source: :meeting_scribe}} = first

      assert_receive second, 500
      assert %Phoenix.Socket.Broadcast{event: "attention"} = second

      assert %Platform.Chat.Participant{attention_mode: "mention", role: "member"} =
               Chat.get_agent_participant(space.id, agent.id)
    end

    test "a nil space_id still delivers, invites nobody, and says :no_space_named" do
      # `transcript.space_id` is nullable (`@optional_fields` on the Transcript
      # schema), so this is a live production path, not a defensive one. The
      # outcome atom is what keeps it distinguishable from a deleted space.
      agent = create_agent()
      runtime_id = link_runtime!(agent, "scribe-nilspace-rt")

      assert :ok =
               Federation.dispatch_scribe_attention(agent.id, %{
                 reason: "meeting_scribe_completion",
                 prompt: "Render the meeting completion.",
                 space_id: nil,
                 room_id: "space-scribe-nil",
                 transcript_id: Ecto.UUID.generate()
               })

      assert_receive %Phoenix.Socket.Broadcast{topic: topic, event: "attention"}, 500
      assert topic == "runtime:#{runtime_id}"
      assert_receive {:auto_invite, _, %{outcome: :no_space_named, source: :meeting_scribe}}, 500

      assert Repo.aggregate(
               from(p in Platform.Chat.Participant,
                 where: p.participant_type == "agent" and p.participant_id == ^agent.id
               ),
               :count
             ) == 0
    end

    test "broadcasts an attention signal to the linked runtime and returns :ok" do
      user = create_user()
      agent = create_agent()

      runtime_id = "scribe-runtime-#{System.unique_integer([:positive])}"

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{runtime_id: runtime_id})

      {:ok, _linked_agent} = Federation.link_agent(runtime, agent)

      PlatformWeb.Endpoint.subscribe("runtime:#{runtime_id}")

      transcript_id = Ecto.UUID.generate()
      space_id = Ecto.UUID.generate()

      payload = %{
        reason: "meeting_scribe_completion",
        prompt: "Render the meeting completion.",
        space_id: space_id,
        room_id: "space-scribe",
        transcript_id: transcript_id
      }

      assert :ok = Federation.dispatch_scribe_attention(agent.id, payload)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "attention",
                       payload: %{
                         signal: %{
                           reason: "meeting_scribe_completion",
                           prompt: "Render the meeting completion.",
                           space_id: ^space_id,
                           room_id: "space-scribe",
                           transcript_id: ^transcript_id
                         }
                       }
                     },
                     500

      refute_received {:telemetry, @scribe_event, _, _}

      # This payload names a space that has no `chat_spaces` row. That was
      # incidental before the funnel existed; now it is the `:space_not_found`
      # path, and pinning it here keeps a deleted space distinguishable from a
      # dispatch that named none.
      assert_received {:auto_invite, _, %{outcome: :space_not_found}}
    end

    test "emits :agent_not_found telemetry and returns an error when the agent id is unknown" do
      missing_id = Ecto.UUID.generate()

      assert {:error, :agent_not_found} =
               Federation.dispatch_scribe_attention(missing_id, %{
                 reason: "meeting_scribe_completion",
                 prompt: "Render the meeting completion."
               })

      assert_receive {:telemetry, @scribe_event, %{count: 1},
                      %{
                        agent_id: ^missing_id,
                        reason: :agent_not_found,
                        actor_type: "system",
                        resource_type: "agent",
                        resource_id: ^missing_id
                      }},
                     500

      # Resolution failures short-circuit BEFORE the funnel, so no auto-invite
      # is attempted. Asserting this keeps `assignee_unresolvable` and
      # `dispatch_auto_invite` reporting on two genuinely different situations
      # rather than double-counting one.
      refute_received {:auto_invite, _, _}
    end

    test "emits :runtime_unresolvable telemetry when the agent has no linked runtime" do
      agent = create_agent()

      assert {:error, :runtime_unresolvable} =
               Federation.dispatch_scribe_attention(agent.id, %{
                 reason: "meeting_scribe_completion",
                 prompt: "Render the meeting completion."
               })

      assert_receive {:telemetry, @scribe_event, %{count: 1},
                      %{
                        agent_id: agent_id,
                        reason: :runtime_unresolvable,
                        actor_type: "system",
                        resource_type: "agent",
                        resource_id: resource_id
                      }},
                     500

      assert agent_id == agent.id
      assert resource_id == agent.id
      refute_received {:auto_invite, _, _}
    end
  end

  describe "dispatch_triage_attention/2" do
    @triage_event [:platform, :meetings, :triage_dispatch, :assignee_unresolvable]

    setup do
      # Detach any historian telemetry handler so tests observing the fallback
      # event do not race with the audit-trail writer.
      handler_id = "test-triage-dispatch-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler_id,
        @triage_event,
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      attach_invite_telemetry()
      :ok
    end

    test "invites the triage officer into the named space, attributed to :meeting_triage" do
      # Scribe and triage dispatch into the SAME meeting space, so `:source` is
      # the only thing that makes an auto-invite attributable. A funnel that
      # dropped `:source`, or passed the scribe's, would leave an operator
      # unable to tell which dispatcher resurrected a dismissed agent — the
      # ADR-0038 tradeoff stage 1 accepted only because it stays observable.
      agent = create_agent()
      space = create_space!()
      _runtime_id = link_runtime!(agent, "triage-invite-rt")

      assert agent_participant_count(space.id, agent.id) == 0

      assert :ok =
               Federation.dispatch_triage_attention(agent.id, %{
                 reason: "meeting_triage_dispatch",
                 prompt: "Render the meeting completion.",
                 space_id: space.id,
                 room_id: "space-triage-invite",
                 transcript_id: Ecto.UUID.generate(),
                 canvas_id: Ecto.UUID.generate()
               })

      assert_receive first, 500
      assert {:auto_invite, %{count: 1}, %{outcome: :invited, source: :meeting_triage}} = first

      assert_receive second, 500
      assert %Phoenix.Socket.Broadcast{event: "attention"} = second

      assert agent_participant_count(space.id, agent.id) == 1
    end

    test "broadcasts an attention signal to the linked runtime and returns :ok" do
      user = create_user()
      agent = create_agent()

      runtime_id = "triage-runtime-#{System.unique_integer([:positive])}"

      {:ok, runtime} =
        Federation.register_runtime(user.id, %{runtime_id: runtime_id})

      {:ok, _linked_agent} = Federation.link_agent(runtime, agent)

      PlatformWeb.Endpoint.subscribe("runtime:#{runtime_id}")

      transcript_id = Ecto.UUID.generate()
      canvas_id = Ecto.UUID.generate()
      space_id = Ecto.UUID.generate()

      payload = %{
        reason: "meeting_triage_dispatch",
        prompt: "Render the meeting completion.",
        space_id: space_id,
        room_id: "space-triage",
        transcript_id: transcript_id,
        canvas_id: canvas_id
      }

      assert :ok = Federation.dispatch_triage_attention(agent.id, payload)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "attention",
                       payload: %{
                         signal: %{
                           reason: "meeting_triage_dispatch",
                           prompt: "Render the meeting completion.",
                           space_id: ^space_id,
                           room_id: "space-triage",
                           transcript_id: ^transcript_id,
                           canvas_id: ^canvas_id
                         }
                       }
                     },
                     500

      refute_received {:telemetry, @triage_event, _, _}

      # This payload names a space that has no `chat_spaces` row. That was
      # incidental before the funnel existed; now it is the `:space_not_found`
      # path, and pinning it here keeps a deleted space distinguishable from a
      # dispatch that named none.
      assert_received {:auto_invite, _, %{outcome: :space_not_found}}
    end

    test "emits :agent_not_found telemetry and returns an error when the agent id is unknown" do
      missing_id = Ecto.UUID.generate()

      assert {:error, :agent_not_found} =
               Federation.dispatch_triage_attention(missing_id, %{
                 reason: "meeting_triage_dispatch",
                 prompt: "Render the meeting completion."
               })

      assert_receive {:telemetry, @triage_event, %{count: 1},
                      %{
                        agent_id: ^missing_id,
                        reason: :agent_not_found,
                        actor_type: "system",
                        resource_type: "agent",
                        resource_id: ^missing_id
                      }},
                     500

      refute_received {:auto_invite, _, _}
    end

    test "emits :runtime_unresolvable telemetry when the agent has no linked runtime" do
      agent = create_agent()

      assert {:error, :runtime_unresolvable} =
               Federation.dispatch_triage_attention(agent.id, %{
                 reason: "meeting_triage_dispatch",
                 prompt: "Render the meeting completion."
               })

      assert_receive {:telemetry, @triage_event, %{count: 1},
                      %{
                        agent_id: agent_id,
                        reason: :runtime_unresolvable,
                        actor_type: "system",
                        resource_type: "agent",
                        resource_id: resource_id
                      }},
                     500

      assert agent_id == agent.id
      assert resource_id == agent.id
      refute_received {:auto_invite, _, _}
    end
  end

  # ── Re-federating a revoked runtime_id (task 01a1b34b stage 3) ──────────────
  #
  # A runtime_id belongs to one agent_runtimes row forever. Re-federating an id
  # whose row is `revoked` reuses that row in place (same pk) for the new
  # owner; an id held by a pending, active or suspended runtime is still
  # refused with the unique-constraint error, and that runtime is untouched.

  describe "provision_agent_runtime/3 with a runtime_id held by a revoked runtime" do
    alias Platform.Federation.DeadLetters
    alias PlatformWeb.ControlCenter.AgentData

    defp reuse_provision!(owner, runtime_id, modules) do
      n = System.unique_integer([:positive])

      Federation.provision_agent_runtime(
        owner.id,
        %{slug: "reuse-agent-#{n}", name: "Reuse Agent #{n}", status: "active"},
        %{runtime_id: runtime_id, display_name: "Box #{n}", tool_profile: modules}
      )
    end

    defp socket_connect(runtime_id, token) do
      PlatformWeb.RuntimeSocket.connect(
        %{"runtime_id" => runtime_id, "token" => token},
        %Phoenix.Socket{},
        %{}
      )
    end

    defp pending_dead_letter!(runtime_id) do
      {:ok, row} =
        DeadLetters.record(%{
          runtime_id: runtime_id,
          source: "system_event",
          responsibility_key: "reuse.k.#{System.unique_integer([:positive])}",
          reason: "runtime_offline"
        })

      row
    end

    defp unchanged_fields(%AgentRuntime{} = r),
      do:
        Map.take(r, [
          :id,
          :owner_user_id,
          :agent_id,
          :status,
          :auth_token_hash,
          :display_name,
          :metadata,
          :updated_at
        ])

    test "reuses the row: same pk, new agent and owner, new token, history recorded" do
      owner1 = create_user()
      owner2 = create_user()
      rid = "reuse-rt-#{System.unique_integer([:positive])}"

      {:ok, agent1, runtime1, token1} = reuse_provision!(owner1, rid, ~w(federation space))
      dead_letter = pending_dead_letter!(rid)

      # Stage 1 path: deleting the agent revokes its runtime.
      :ok = AgentData.delete_agent(agent1)
      assert Repo.get!(AgentRuntime, runtime1.id).status == "revoked"

      assert {:ok, %Agent{} = agent2, %AgentRuntime{} = runtime2, token2} =
               reuse_provision!(owner2, rid, ~w(federation messaging))

      assert runtime2.id == runtime1.id
      assert token2 != token1

      row = Repo.get!(AgentRuntime, runtime1.id)
      assert row.agent_id == agent2.id
      assert row.status == "active"
      assert row.owner_user_id == owner2.id
      assert row.last_connected_at == nil
      assert Repo.get!(Agent, agent2.id).runtime_id == row.id
      assert Repo.aggregate(from(r in AgentRuntime, where: r.runtime_id == ^rid), :count) == 1

      # The new token connects; the old one is still refused.
      assert {:ok, %Phoenix.Socket{}} = socket_connect(rid, token2)
      assert socket_connect(rid, token1) == :error
      assert Federation.get_runtime_by_token(token1) == nil

      assert [prior] = row.metadata["prior_incarnations"]
      assert prior["previous_agent_id"] == agent1.id
      assert prior["previous_owner_user_id"] == owner1.id
      assert prior["previous_display_name"] == runtime1.display_name
      assert prior["previous_inserted_at"] == DateTime.to_iso8601(runtime1.inserted_at)
      assert is_binary(prior["revoked_at"])
      refute Map.has_key?(row.metadata, "revoked_agent_id")

      # The tool profile is the new request's, not the old one.
      assert RuntimeProfiles.tool_profile(row) == ~w(federation messaging)

      # The dead letter stage 1 abandoned is not replayed to agent2.
      assert DeadLetters.pending_for_runtime(rid) == []

      assert Repo.get!(Platform.Federation.DeadLetter, dead_letter.id).disposition ==
               "abandoned"

      # One audit event names the pk and both owners.
      assert [event] =
               Repo.all(
                 from(e in Platform.Audit.Event,
                   where:
                     e.event_type == "platform.federation.runtime_reused" and
                       e.resource_id == ^row.id
                 )
               )

      assert event.metadata["runtime_id"] == rid
      assert event.metadata["previous_owner_user_id"] == owner1.id
      assert event.metadata["new_owner_user_id"] == owner2.id
    end

    test "two reuse cycles leave two prior_incarnations entries, in order" do
      owner1 = create_user()
      owner2 = create_user()
      owner3 = create_user()
      rid = "reuse-twice-#{System.unique_integer([:positive])}"

      {:ok, agent1, runtime, _} = reuse_provision!(owner1, rid, ~w(federation))
      :ok = AgentData.delete_agent(agent1)
      {:ok, agent2, _, _} = reuse_provision!(owner2, rid, ~w(federation))
      second_start = Repo.get!(AgentRuntime, runtime.id).metadata["incarnated_at"]
      :ok = AgentData.delete_agent(agent2)
      {:ok, agent3, _, token3} = reuse_provision!(owner3, rid, ~w(federation space))

      row = Repo.get!(AgentRuntime, runtime.id)
      assert row.agent_id == agent3.id
      assert {:ok, _} = socket_connect(rid, token3)

      assert [first, second] = row.metadata["prior_incarnations"]
      assert first["previous_agent_id"] == agent1.id
      assert first["previous_owner_user_id"] == owner1.id
      assert second["previous_agent_id"] == agent2.id
      assert second["previous_owner_user_id"] == owner2.id
      assert second["previous_inserted_at"] == second_start
    end

    test "a runtime revoked without deleting its agent: the old agent loses its pointer and its queue" do
      owner1 = create_user()
      owner2 = create_user()
      rid = "reuse-manual-#{System.unique_integer([:positive])}"

      {:ok, agent1, runtime1, _} = reuse_provision!(owner1, rid, ~w(federation))
      {:ok, _} = Federation.revoke_runtime(runtime1)
      dead_letter = pending_dead_letter!(rid)

      {:ok, agent2, runtime2, _} = reuse_provision!(owner2, rid, ~w(federation))

      assert runtime2.id == runtime1.id
      assert Repo.get!(Agent, agent1.id).runtime_id == nil
      assert Repo.get!(Agent, agent2.id).runtime_id == runtime1.id
      assert [%{"previous_agent_id" => prev}] = runtime2.metadata["prior_incarnations"]
      assert prev == agent1.id
      assert DeadLetters.pending_for_runtime(rid) == []

      assert Repo.get!(Platform.Federation.DeadLetter, dead_letter.id).disposition ==
               "abandoned"
    end

    test "an id held by an ACTIVE runtime is refused and that runtime is untouched" do
      owner = create_user()
      intruder = create_user()
      rid = "reuse-active-#{System.unique_integer([:positive])}"

      {:ok, agent, runtime, token} = reuse_provision!(owner, rid, ~w(federation))
      before = unchanged_fields(Repo.get!(AgentRuntime, runtime.id))

      assert {:error, %Ecto.Changeset{} = changeset} =
               reuse_provision!(intruder, rid, ~w(federation messaging))

      assert {"has already been taken", _} = changeset.errors[:runtime_id]

      row = Repo.get!(AgentRuntime, runtime.id)
      assert unchanged_fields(row) == before
      assert row.auth_token_hash == AgentRuntime.hash_token(token)
      assert row.agent_id == agent.id
      assert RuntimeProfiles.tool_profile(row) == ~w(federation)
      assert {:ok, _} = socket_connect(rid, token)
    end

    test "an id held by a SUSPENDED runtime is refused and that runtime is untouched" do
      owner = create_user()
      intruder = create_user()
      rid = "reuse-suspended-#{System.unique_integer([:positive])}"

      {:ok, agent, runtime, token} = reuse_provision!(owner, rid, ~w(federation))
      {:ok, _} = Federation.suspend_runtime(runtime)
      before = unchanged_fields(Repo.get!(AgentRuntime, runtime.id))

      assert {:error, %Ecto.Changeset{} = changeset} =
               reuse_provision!(intruder, rid, ~w(federation))

      assert {"has already been taken", _} = changeset.errors[:runtime_id]

      row = Repo.get!(AgentRuntime, runtime.id)
      assert unchanged_fields(row) == before
      assert row.status == "suspended"
      assert row.auth_token_hash == AgentRuntime.hash_token(token)
      assert row.agent_id == agent.id
    end

    test "an id held by a PENDING runtime is refused and that runtime is untouched" do
      owner = create_user()
      rid = "reuse-pending-#{System.unique_integer([:positive])}"

      pending =
        %AgentRuntime{}
        |> AgentRuntime.changeset(%{runtime_id: rid, owner_user_id: owner.id})
        |> Repo.insert!()

      before = unchanged_fields(pending)

      assert {:error, %Ecto.Changeset{} = changeset} =
               reuse_provision!(create_user(), rid, ~w(federation))

      assert {"has already been taken", _} = changeset.errors[:runtime_id]
      assert unchanged_fields(Repo.get!(AgentRuntime, pending.id)) == before
    end
  end
end

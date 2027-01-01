defmodule Platform.GameStream.ExtensionParityTest do
  @moduledoc """
  Play's side of the `Platform.Extensions` contract (ADR 0055, task 01a0ee08).
  These cases lived in apps/platform/test/platform/extensions_test.exs until
  stage 3 moved Play into its own Mix project; they need Play present, so they
  run where it is: this project's config registers
  `Platform.GameStream.Extension` alone.

    * PARITY: with Play registered, every registry reads as main's did, flag
      off and on. The snapshots were MEASURED on main (eb30c8593) by a probe
      run in the test env on test-host, not copied from this branch.
    * Play's processes absent: a disconnect is `:ok` and a play frame is
      dropped, at boot (before `Platform.GameStream.Application` has started
      its tree) or at shutdown.
    * The configured list has no name clash, flag off and on.

  NOT async: cases write `:game_stream, :enabled` (global app env) and stop
  Play's supervisor, restoring both on exit.
  """

  use PlatformWeb.ChannelCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Access.RuntimeProfiles
  alias Platform.Accounts.User
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat.Canvas.Kinds
  alias Platform.Experiments.Metrics
  alias Platform.Experiments.Surfaces
  alias Platform.Extensions
  alias Platform.Federation
  alias Platform.Federation.ToolAuthorization
  alias Platform.Federation.ToolSurface
  alias Platform.Repo
  alias PlatformWeb.Components.IconRail

  @core_kinds ~w(stack row card text markdown heading badge image code mermaid embed form action_row checklist checklist_item table prototype vote)

  setup do
    previous_flag = Application.fetch_env(:game_stream, :enabled)
    Application.delete_env(:game_stream, :enabled)

    on_exit(fn ->
      case previous_flag do
        {:ok, value} -> Application.put_env(:game_stream, :enabled, value)
        :error -> Application.delete_env(:game_stream, :enabled)
      end
    end)

    :ok
  end

  defp unique, do: System.unique_integer([:positive])

  defp join_runtime do
    user =
      Repo.insert!(%User{
        email: "ext-#{unique()}@example.com",
        name: "Extensions User",
        oidc_sub: "ext-#{unique()}"
      })

    {:ok, runtime} =
      Federation.register_runtime(user.id, %{
        runtime_id: "ext-rt-#{unique()}",
        tool_profile: [],
        # Auth refuses an active runtime with no agent (task 01a1b34b).
        agent_id: Platform.PrototypeFixtures.agent!().id
      })

    {:ok, runtime, token} = Federation.activate_runtime(runtime)

    {:ok, socket} =
      connect(PlatformWeb.RuntimeSocket, %{"runtime_id" => runtime.runtime_id, "token" => token})

    {:ok, _reply, socket} = subscribe_and_join(socket, "runtime:#{runtime.runtime_id}", %{})
    {runtime, socket}
  end

  # Pushes frames, then a round trip, so every frame above has been handled.
  defp push_and_settle(socket, frames) do
    for {event, payload} <- frames, do: push(socket, event, payload)
    ref = push(socket, "pong", %{})
    assert is_reference(ref)
    :sys.get_state(socket.channel_pid)
  end

  describe "Play's processes absent" do
    test "Play: with its Registry stopped, disconnect is :ok and a play frame is dropped, at boot or at shutdown" do
      Application.put_env(:game_stream, :enabled, true)
      app_sup = Platform.GameStream.Application.Supervisor
      :ok = Supervisor.terminate_child(app_sup, Platform.GameStream.Supervisor)

      on_exit(fn ->
        {:ok, _} = Supervisor.restart_child(app_sup, Platform.GameStream.Supervisor)
      end)

      assert Process.whereis(Platform.GameStream.Supervisor.registry()) == nil
      assert Platform.GameStream.Extension.runtime_disconnected("host-1") == :ok
      assert Extensions.runtime_disconnected("host-1") == :ok

      assert Platform.GameStream.Extension.handle_runtime_event(
               "play_signal",
               "host-1",
               %{"session_id" => "x", "kind" => "offer", "data" => %{}}
             ) == {:error, :not_running}

      {_runtime, socket} = join_runtime()

      capture_log(fn ->
        push_and_settle(socket, [
          {"play_signal", %{"session_id" => "x", "kind" => "offer", "data" => %{}}},
          {"play_session_status", %{"session_id" => "x", "state" => "live"}},
          {"play_slot_activity", %{"session_id" => "x", "slots" => [0]}}
        ])
      end)

      assert Process.alive?(socket.channel_pid)
    end
  end

  describe "name clashes" do
    test "the configured list (Play), flag off and on, has no clash" do
      assert Extensions.list() == [Platform.GameStream.Extension]
      assert Extensions.validate() == :ok
      Application.put_env(:game_stream, :enabled, true)
      assert Extensions.validate() == :ok

      # Task 01a14a7f stage 3: with Play listed, no tool name carries a dot
      # and none repeats once separators are normalised.
      names = Enum.map(ToolSurface.tool_definitions(), & &1.name)
      assert Enum.any?(names, &String.starts_with?(&1, "play_"))
      assert Enum.filter(names, &String.contains?(&1, ".")) == []
      normalised = Enum.map(names, &Extensions.normalise_tool_name/1)
      assert length(Enum.uniq(normalised)) == length(names)
    end
  end

  describe "parity with main (eb30c8593): the configured list is Play alone" do
    # Measured on main at eb30c8593 in the test env, flag unset.
    @main_tool_names_off [
      {"canvas_create", "canvas"},
      {"canvas_patch", "canvas"},
      {"canvas_describe", "canvas"},
      {"canvas_list_kinds", "canvas"},
      {"canvas_template", "canvas"},
      {"canvas_versions", "canvas"},
      {"canvas_responses_list", "canvas"},
      {"canvas_restore", "canvas"},
      {"send_media", "messaging"},
      {"react", "messaging"},
      {"plugin_call", "messaging"},
      {"blocker_recheck", "task"},
      {"blocker_verify", "task"},
      {"project_list", "task"},
      {"org_list_descendants", "task"},
      {"project_update", "task"},
      {"project_create", "task"},
      {"epic_list", "task"},
      {"epic_update", "task"},
      {"epic_create", "task"},
      {"task_create", "task"},
      {"task_get", "task"},
      {"task_transition_list", "task"},
      {"runtime_event_list", "task"},
      {"execution_lease_list", "task"},
      {"task_list", "task"},
      {"task_complete", "task"},
      {"task_close_as_delivered", "task"},
      {"task_delivery_candidate_list", "task"},
      {"task_update", "task"},
      {"task_start", "task"},
      {"task_ack", "task"},
      {"alarm_silence", "task"},
      {"task_dependencies", "task"},
      {"task_attach_canvas", "task"},
      {"task_design_decline", "task"},
      {"task_detach_canvas", "task"},
      {"task_list_canvases", "task"},
      {"stack_create", "task"},
      {"stack_update", "task"},
      {"stack_get", "task"},
      {"stack_list", "task"},
      {"stack_add", "task"},
      {"stack_add_dependency", "task"},
      {"stack_remove_dependency", "task"},
      {"stack_eject", "task"},
      {"stack_abandon", "task"},
      {"stack_complete", "task"},
      {"stack_start", "task"},
      {"stack_retry_member_merge", "task"},
      {"stack_start_planning", "task"},
      {"stack_assign_agents", "task"},
      {"stack_attach_canvas", "task"},
      {"stack_detach_canvas", "task"},
      {"janitor_hand_back", "task"},
      {"plan_create", "plan"},
      {"plan_update", "plan"},
      {"plan_get", "plan"},
      {"plan_submit", "plan"},
      {"plan_approve", "plan"},
      {"plan_reject", "plan"},
      {"validation_payload_amend", "plan"},
      {"plan_architecture_verdict", "plan"},
      {"stage_architecture_audit", "plan"},
      {"stage_start", "plan"},
      {"stage_list", "plan"},
      {"validation_evaluate", "plan"},
      {"validation_pass", "plan"},
      {"stage_complete", "plan"},
      {"report_blocker", "plan"},
      {"validation_list", "plan"},
      {"prompt_template_list", "plan"},
      {"prompt_template_update", "plan"},
      {"review_request_create", "review"},
      {"review_request_get", "review"},
      {"review_item_list", "review"},
      {"design_critique_request", "review"},
      {"space_create", "space"},
      {"space_list", "space"},
      {"space_list_agents", "space"},
      {"space_leave", "space"},
      {"space_rename", "space"},
      {"dm_create", "space"},
      {"space_get_context", "context_read"},
      {"space_search_messages", "context_read"},
      {"space_get_messages", "context_read"},
      {"canvas_list", "context_read"},
      {"canvas_get", "context_read"},
      {"principal_search", "context_read"},
      {"federation_status", "federation"},
      {"vault_fetch", "federation"},
      {"vault_list", "federation"},
      # Task 01a1b678 stage 3: always listed, gated in the handler.
      {"sharing_list", "federation"},
      {"sharing_set", "federation"},
      {"memory_view", "memory"},
      {"memory_create", "memory"},
      {"memory_str_replace", "memory"},
      {"memory_insert", "memory"},
      {"memory_delete", "memory"},
      {"memory_rename", "memory"},
      {"memory_search", "memory"},
      {"org_memory_recently_edited", "memory"},
      {"org_memory_recently_deleted", "memory"},
      {"org_memory_feedback_at_path", "memory"},
      {"skill_list", "skill"},
      {"skill_get", "skill"},
      {"skill_upsert", "skill"},
      {"attachment_upload_inline", "attachment"},
      {"attachment_get_inline", "attachment"},
      {"attachment_upload_start", "attachment"},
      {"file_list", "files"},
      {"file_get_text", "files"},
      {"file_get_metadata", "files"},
      {"file_search", "files"},
      {"file_add", "files"},
      {"file_delete", "files"},
      {"meeting_scribe_complete", "meetings"},
      {"meeting_triage_file", "meetings"},
      {"meeting_create", "meetings"},
      {"meeting_say", "meetings"},
      {"meeting_activity_push", "meetings"},
      {"intent_ack", "meetings"},
      {"experiment_surface_list", "experiments"},
      {"experiment_list", "experiments"},
      {"experiment_get", "experiments"},
      {"experiment_create", "experiments"},
      {"experiment_variant_add", "experiments"},
      {"experiment_start", "experiments"},
      {"experiment_stop", "experiments"},
      {"experiment_conclude", "experiments"},
      {"experiment_results", "experiments"},
      {"experiment_signals_list", "experiments"},
      {"experiment_exclude", "experiments"},
      {"experiment_goal_set", "experiments"},
      {"experiment_goal_list", "experiments"},
      {"experiment_promote", "experiments"},
      {"dispatch_metrics_list", "experiments"},
      {"code_mode_report", "experiments"},
      {"burrow_run", "code_mode"},
      {"burrow_run_describe", "code_mode"},
      {"prototype_publish", "prototype"},
      {"prototype_versions", "prototype"},
      {"prototype_files", "prototype"},
      {"prototype_rollback", "prototype"},
      {"access_explain", "access"},
      {"access_propose", "access"},
      {"access_apply", "access"},
      {"access_undo", "access"}
    ]

    # sha256 of the canonical term of `tool_definitions/0` on main (see
    # `digest/1`), flag unset and set.
    #
    # Re-pinned by task 01a0fcfa: attachment_get_inline's `returns` and
    # `limitations` text now document the MCP image content block. That is
    # the only tool-definition change. The off digest equals the one
    # apps/platform/test/platform/extensions_test.exs already pins for the
    # same change; both values were measured by main CI at ccff9306b.
    #
    # Re-pinned by task 01a114a8 stage 1: `dispatch_metrics_list` joins the
    # `experiments` bundle. Both values measured on test-host at the stage's
    # branch; the off digest equals the one extensions_test.exs pins.
    #
    # Re-pinned by task 01a114a8 stage 2: `suite_run` in the new `code_mode`
    # bundle. Both values measured on test-host at the stage's branch; the off
    # digest equals the one extensions_test.exs pins.
    #
    # Re-pinned by task 01a114a8 stage 3: `suite_run_describe`, the
    # `returns_schema` key on 12 definitions, federation_status's filters and
    # the suite_run primer. Measured on test-host; off equals extensions_test.exs.
    #
    # Re-pinned by task 01a114a8 stage 4: `code_mode_report` in `experiments`
    # and experiment_create doc text. Measured on test-host; off equals
    # extensions_test.exs.
    #
    # Re-pinned by task 01a115b5 stage 2: suite_run_describe's `detail`
    # parameter and description text. Both values measured on test-host at the
    # stage's branch; off equals extensions_test.exs.
    #
    # Re-pinned by task 01a116de stage 2: two description strings stop naming
    # one install's root org ("Use the root org id", "root-org admin"). Both
    # values measured on test-host at the stage's branch; off equals
    # extensions_test.exs.
    #
    # Re-pinned by task 019fa1ac at the rebased tip (after the Legacy scrub
    # and Burrow rebrand landed on main): task_create/task_update expose the
    # kind taxonomy and task read/write docs name kind. Both values measured
    # by main CI at this branch head; off equals extensions_test.exs.
    #
    # Re-pinned at the stack/feedback-intake-boundary merge of origin/main
    # (PR #1226): the stack's kind, external-feedback provenance and
    # `janitor_hand_back` (task 019fa1ac-6685) on main's scrubbed copy. Both
    # values measured on test-host at the merge; off equals extensions_test.exs.
    #
    # Re-pinned by task 01a1316b-4e46 stage 1: the `prototype` bundle's three
    # tools, after core's others. Both values measured on test-host at the stage's
    # branch; off equals extensions_test.exs.
    #
    # Re-pinned by task 01a1316b-4e46 stage 2: the `prototype` canvas kind,
    # last in core's registry, which also enters canvas_create/patch's
    # document schema. All six values measured on test-host at the stage's branch;
    # off equals extensions_test.exs.
    #
    # Re-pinned by task 01a1316b-677a stage 1: the `embed` kind's `scripts`
    # and `prototype_ref` props and its srcdoc / list_kinds text, which also
    # enter canvas_create/patch's document schema. All six values measured on
    # test-host at the stage's branch; off equals extensions_test.exs. The metrics
    # catalog digest is unchanged.
    #
    # Re-pinned by task 01a1316b-aab0 stage 2: canvas_patch's operation
    # description names the new `set_binding` op. Both values measured on
    # test-host at the stage's branch; off equals extensions_test.exs. The kinds
    # and metrics digests are unchanged.
    #
    # Re-pinned by task 01a131c5 (deploy fix-forward): `vault_fetch` and
    # `vault_list` in the `federation` bundle, after `federation_status`. Off
    # equals extensions_test.exs (stage 1's test-host measurement); on measured by
    # main CI at this branch head.
    #
    # Re-pinned by the stack prototype-runtime rollup merge (#1235): both of the
    # above. All six values measured on test-host at the merge commit; off equals
    # extensions_test.exs.
    # RBAC v2 adds four Access tools, text principal_id/action disabled canvas
    # properties, the Agents rail destination and agents.tool_profile surface.
    # Re-measured whole definitions/kinds on Test-Host at 3d831a04, flag off/on;
    # literal names and whole-payload digests remain strict independent pins.
    # Re-pinned by task 01a14a7f stage 3: the 17 dotted tool names became
    # underscores, in names and in every description and schema text that
    # cites one (the image kind's `src` text moves the kinds tool-schemas
    # digests; the summaries digests do not move). Measured on test-host at the
    # stage's branch.
    # Re-pinned by task 01a14b9e-50a4 (Burrow rename A2, deploy fix-forward):
    # stage 1 renamed suite_run / suite_run_describe to burrow_run /
    # burrow_run_describe and stages 1-2 changed "Suite" to "Burrow" in tool
    # descriptions, canvas kind descriptions and the embed kind's schema text,
    # so all six digests move. The metrics catalog digest is unchanged. All six
    # measured on test-host (elixir:1.20.4-otp-28-slim, CI's image) at the merge of
    # main into the branch; the kinds-summaries off value equals what main CI
    # printed for the unpinned branch. These are NOT equal to
    # apps/platform/test/platform/extensions_test.exs's off pins, and were not
    # on main either (c48e9187 here vs 26c07041 there).
    #
    # Re-pinned by task 01a14b9e-c802 stage 3: tool descriptions name neutral
    # examples instead of one install's people and hosts (`alex-coder`,
    # `agent-1.host-a`, `infra` (test rig, ...), "a human picks option A or
    # B", "a human editor"), so the two tool-definition digests move. The
    # summaries, schemas and metrics digests are unchanged. Measured on the
    # test rig at the A3 branch after merging main (fb3332ff).
    #
    # Re-pinned by task 01a1559a stage 1: the `limitations` prose of
    # task_attach_canvas, task_detach_canvas and task_list_canvases names the
    # new gate (`tasks.write` / `tasks.read` in the task's org), so both
    # tool-definition digests move. Names, bundles, summaries, schemas and
    # metrics are unchanged. Measured on the test rig at the stage's branch
    # (81a96d91).
    #
    # Re-pinned by task 01a1559a stage 2: `stack_attach_canvas` and
    # `stack_detach_canvas` in the `task` bundle after `stack_assign_agents`
    # (the name list above carries them), so both tool-definition digests
    # move. Summaries, schemas and metrics are unchanged. Measured on the test rig at
    # the stage's branch (d8f4696c).
    #
    # Re-pinned by task 01a1655c stage 2: `send_media` gains the optional
    # `attachment_ids` property and the prose describing it, so both
    # tool-definition digests move. Names and bundles are unchanged. Measured
    # by CI on the task branch (c7c3379ce), PR #1320.
    # Re-pinned by task 01a1830b stage 4: meeting triage action_items prose
    # now requires accepted candidate_ids and stable provenance on replay.
    # Tool names, parameter shapes and kind digests are unchanged. The full
    # Play rig measured these at 9b254a93a; main 1f0f4486b retained old pins.
    # Task 01a18305: add blocker_recheck/blocker_verify before project_list,
    # and the typed dependency fields on report_blocker. Measured at 5a289a564;
    # removing just those additions recovers both previous digests exactly.
    # Task 01a18b35 adds only meeting_triage_file.action_items.schema.
    # Measured on the test rig at 539c5084d. Removing that schema must recover the
    # preceding literal pins, guarding against accepting unrelated drift.
    # Re-pinned by task 01a19355 stage 2: `space_create` gains the optional
    # `admin_user_ids` property and the prose documenting it ("Human users are
    # not added" is gone), so both tool-definition digests move. Names and
    # bundles are unchanged. Previous pins measured by CI at 0794dc52e, main
    # pins at 8bfd916bd,
    # PR #65.
    # Re-pinned by task 01a19aa4 stage 1: `project_create` joins the `task`
    # bundle after `project_update`, so all four tool-definition digests
    # move. Measured on the test rig at the stage's branch (844c0c697).
    # Re-pinned by task 01a1845b stage 3: the `meeting_triage_file` description
    # now interpolates Platform.Meetings.CandidateGuidance.sentence/0, so both
    # previous and main tool-digest pins move. Measured by CI on the PR #79 merge ref.
    # Re-pinned by task 01a19948 stage 2: `space_rename` joins the `space`
    # bundle after `space_leave`, so all four tool-definition digests move.
    # Measured by CI on PR #81 (runs 41492896250, 41493526292).
    # Re-pinned by task 01a1b6c3 stage 3: `space_get_messages` rows carry a
    # nullable `voice` object (its returns_schema and `returns` text), so all
    # four tool-definition digests move. Names, bundles, summaries and
    # parameter schemas are unchanged. Measured on the test rig at the
    # stage's branch.
    # Task 01a1b6e1 deploy integration: voice return metadata plus sharing
    # definitions measured by CI 42440127890 at 3dd284545; exact names remain pinned.
    # Re-pinned by task 01a1eaf6 stage 2: the core canvas kinds
    # `production_rail`, `needs_you` and `run_sheet` enter canvas_create/patch's
    # document schema, the kind summaries and the tool schemas, so every
    # tool-definition and kind digest moves (flag off and on). Names, bundles
    # and the metrics catalog are unchanged. Measured locally at the stage's
    # branch. Stage 1's core surface `showrunner.run_sheet` joins both surface
    # lists after habits.learned_defaults.
    # Re-pinned by task 01a1eb2f: `design_critique_request`'s description,
    # returns and limitations now describe the native Designer's dispatched
    # (`pending`) critique, so all six tool-definition digests move (flag
    # off and on). Names, bundles, kinds and metrics are unchanged; the new
    # `design_critique_complete` is set aside as additive. Measured locally.
    # Re-pinned by task 01a1f53c-1825: `intent_ack`'s `subagent_id` is no
    # longer `required` (optional for `rejected` only) and its description,
    # parameter text and limitations say so, so all six tool-definition
    # digests move (flag off and on). Names, bundles, kinds and metrics are
    # unchanged. Measured by CI 44620991816 on the PR #235 merge ref.
    # Re-pinned by task 01a223a2: `meeting_activity_push` gains the optional
    # `service` parameter and `state` is no longer `required` (a service-only
    # report omits it), so all six tool-definition digests move (flag off and
    # on). Names, bundles, kinds and metrics are unchanged. Measured by CI
    # 46255832960 on the PR #304 merge ref.
    # Re-pinned by task 01a22de1 stage 5: the core canvas kinds
    # `production_rail`, `needs_you` and `run_sheet` left core, so every
    # tool-definition and kind digest moves (flag off and on); the kind
    # digests return to their pre-01a1eaf6 values. The surface
    # `showrunner.run_sheet` leaves both surface lists. Names, bundles and
    # metrics are unchanged. Measured on the test host at the stage's branch.
    # Re-pinned by task 01a2350b: the `task_create` and `task_update`
    # descriptions (and their `auto_approve_plan` parameter text) now say an
    # agent-typed flat assignee fills every absent phase slot with or without
    # the flag, so all six tool-definition digests move (flag off and on).
    # Names, bundles, kinds and metrics are unchanged. Measured by CI
    # 46842790319 on the PR #326 merge ref.
    # Re-pinned by task 01a23daf: `meeting_create` drops its `slug` parameter
    # and its description now says the slug is always the meeting's id and a
    # passed `slug` is refused (slug_not_accepted), so all six tool-definition
    # digests move again (flag off and on). Names, bundles, kinds and metrics
    # are unchanged. Measured by CI 47242206265 on the PR #342 merge ref.
    # Re-pinned by task 01a23eab: `task_complete`'s returns now name `left`
    # and `leases_released`, and its limitations say unpassed validations are
    # stamped as left (never passed) and leases are released, so all six
    # tool-definition digests move (flag off and on). Names, bundles, kinds
    # and metrics are unchanged. Measured by CI 47306760637 on the PR #344
    # merge ref.
    # Re-pinned by task 01a246ee: the read-only `prototype_files` joins the
    # `prototype` bundle after `prototype_versions`, and the `returns` text of
    # `skill_list`, `skill_get` and `skill_upsert` now names `plugin` and
    # `seeded_update_available`, so all six tool-definition digests move
    # (flag off and on). Bundles, kinds and metrics are unchanged. Measured by
    # CI 47598088358 on the PR #354 merge ref.
    # Re-pinned by task 01a249a1 stage 2: the generic `plugin_call` joins the
    # `messaging` bundle after `react`, so all six tool-definition digests
    # move (flag off and on). Kinds and metrics are unchanged. Measured on
    # the test host at the stage's branch.
    # Re-pinned by task 01a2b8c9: the read-only `canvas_responses_list` joins
    # the `canvas` bundle after `canvas_versions` (the name lists carry it),
    # and the core `vote` kind enters canvas_create/patch's document schema,
    # the kind summaries and the tool schemas, so every tool-definition and
    # kind digest moves (flag off and on). Bundles and metrics are unchanged.
    # Measured locally at the task's branch, and again after the UX review
    # renamed the kind's `feedback_placeholder` prop to `feedback_help`.
    @previous_tool_digest_off "1e3aa021d76dda88c0952d74e7f0051cf7e823f384d9dfd8319b74966b91adbe"
    @previous_tool_digest_on "4e5507ec4d3d64a80f6b379a93421c8a2c6b12c6494b76a70f67bd3400d7a1fe"
    @main_tool_digest_off "3a38088c87bccd45cd975120afc91541e670798af0fe389160ce3eacc8e358a3"
    @main_tool_digest_on "509c2babea86c93406449c73bd77d11fe41ed90beff2f8e253a1ba920ff9a939"
    @main_kinds_summaries_digest_off "071cf67c98aa7b741c438b02b43fc57e9f23bcfce90cbf0114e083df8d58341c"
    @main_kinds_summaries_digest_on "59d8b6dedf8d7042081f6ae3321fb76999137eb2d77b481ebe128fa0caad47b4"
    @main_kinds_tool_schemas_digest_off "a436bca22be499c8cb1462d10f5b7948799ea2dae80bd8849c3d7d9164553c5a"
    @main_kinds_tool_schemas_digest_on "fe2ae24da3a06ef136d1980b4d092a02fb253bc7424b314831dbdad137679938"
    # Task 01a13867 adds the core metric insight_acceptance_rate to the catalog.
    # Task 01a16974 stage 3 adds meeting_synthesis_resolution_rate. Removing
    # only that catalog entry recovers the previous 3a5e4c9b... pin exactly.
    # Task 01a1af00 stage 1 adds ux_finding_keep_rate, re-pinned from the
    # previous 1a76c535... value; stage 4 rewords its description (decisions
    # only), re-pinned from bfd76bb5...
    # Task 01a1b6a1 stage 1 adds habits.prefill_accept_rate, re-pinned from
    # 45f69629....
    # Task 01a1f048 adds ux_friction_drop (the UX super agent's north star),
    # re-pinned from ef621bde....
    @main_metrics_catalog_digest "a1ca862e36cb1e4480f123ce10fe81a025d06b4b2dfdbc7b865fabda15b9034d"
    # Task 01a241aa adds the `plugins` bundle (gated by plugins.manage) after
    # voice_ask; its tools are set aside in the tool-definition pins above.
    @main_bundles ~w(canvas messaging task plan review space context_read federation memory skill attachment files meetings mail experiments code_mode prototype access admin voice_ask plugins play)
    @main_valid_bundles ~w(federation space context_read messaging review canvas task plan memory skill attachment files meetings mail experiments code_mode prototype access admin voice_ask plugins play)
    # Activity left the rail with its page (task 01a1557a-7a71 stage 4).
    # Canvases (the More sheet's row into the Files browser) and Experiments
    # left it with task 01a2522a, and they stay out. The plan, stage 1 A:
    # "Remove :canvases from `@more_sheet_order` and from
    # `core_destinations/0`" (canvases are found through Files). Stage 2 A:
    # "Remove :experiments from `@more_sheet_order` and from
    # `core_destinations/0`" (Experiments is a row of Settings > Admin). The
    # same list as `@main_rail` in core's test/platform/extensions_test.exs.
    @main_rail [
      :chat,
      # The Voice tab (task 01a1557a-eab7 stage 2).
      :voice,
      :tasks,
      :inbox,
      :agents,
      :skills,
      :files,
      :context,
      :prompts,
      # Native Calendar destination, task 01a16991 stage 2.
      :calendar,
      :meetings,
      # The More-sheet-only Changelog (task 01a1557a-807f stage 2, `:sheet`).
      :changelog,
      :admin
    ]
    @main_metrics ~w(cycle_time game_stream_input_to_photon game_stream_input_to_photon_worst_slot_p95 habits.prefill_accept_rate insight_acceptance_rate manual_gate_rejection_rate meeting_synthesis_resolution_rate overscoped_gate_count plan_revision_count stages_per_plan time_in_phase ux_finding_keep_rate ux_friction_drop validation_failure_rate)
    # main's ORDER: dispatch.prompt, mail.draft.generator, planner.stage_budget,
    # chat.context_summary, game_stream.encoder_preset, game_stream.roster,
    # meetings.open_question_classifier. The stage appends extension surfaces
    # after core's, so the two Play keys move behind the classifier: the SET
    # is main's, the order is not (recorded in the stage summary).
    # Task 01a0fe45 adds game_stream.touch, the third Play surface, appended
    # after the roster in extension.ex. It is new, so it is in neither of
    # main's pre-extraction lists; both pins gain it at the end.
    # Task 01a10a44 adds dispatch.product_docs_preamble, a core surface appended
    # after the classifier in core's list, so it precedes the Play keys. It is
    # new, so both pins gain it the same way game_stream.touch was added.
    # Task 01a114a8 stage 4 adds dispatch.code_mode, a core surface appended
    # after dispatch.product_docs_preamble, so it too precedes the Play keys.
    # Task 01a13867 adds memory.insight_synthesis, a core surface appended
    # after agents.tool_profile, so it precedes the Play keys as well; it also
    # adds the core metric insight_acceptance_rate.
    # Task 01a1aa47 stage 4 adds hr.profile, a core surface appended after
    # memory.insight_synthesis, so it precedes the Play keys as well; stage 5
    # re-pins it here (the tool-definition digests did not move).
    # Task 01a1af00 stage 1 adds ux.friction_detection, a core surface appended
    # after hr.profile, so it precedes the Play keys as well; it also adds the
    # core metric ux_finding_keep_rate.
    # Task 01a1b6a1 stage 1 adds habits.learned_defaults, a core surface
    # appended after hr.profile, so it precedes the Play keys as well; it
    # also adds the core metric habits.prefill_accept_rate.
    @main_surfaces ~w(dispatch.prompt mail.draft.generator planner.stage_budget chat.context_summary meetings.brief_synthesis game_stream.encoder_preset game_stream.roster meetings.open_question_classifier game_stream.touch dispatch.product_docs_preamble dispatch.code_mode agents.tool_profile memory.insight_synthesis hr.profile ux.friction_detection habits.learned_defaults)
    @branch_surfaces ~w(dispatch.prompt mail.draft.generator planner.stage_budget chat.context_summary meetings.brief_synthesis meetings.open_question_classifier dispatch.product_docs_preamble dispatch.code_mode agents.tool_profile memory.insight_synthesis hr.profile ux.friction_detection habits.learned_defaults game_stream.encoder_preset game_stream.roster game_stream.touch)

    defp without_triage_item_schema(definitions) do
      Enum.map(definitions, fn
        %{name: "meeting_triage_file"} = tool ->
          update_in(tool, [:parameters, :action_items], &Map.delete(&1, :schema))

        tool ->
          tool
      end)
    end

    defp canon(%_{} = s), do: canon(Map.from_struct(s))

    defp canon(m) when is_map(m),
      do: {:map, m |> Enum.map(fn {k, v} -> {canon(k), canon(v)} end) |> Enum.sort()}

    defp canon(l) when is_list(l), do: Enum.map(l, &canon/1)

    defp canon(t) when is_tuple(t),
      do: t |> Tuple.to_list() |> Enum.map(&canon/1) |> List.to_tuple()

    defp canon(f) when is_function(f), do: {:fun, inspect(f)}
    defp canon(x), do: x

    # Preserve the previous byte oracle after removing ONLY this task's
    # independently named enum values and generated disclosure suffixes.
    # Stage 4 adds precisely one common-transport switch. Its complete enum
    # is pinned literally in SharingToolsTest; preserve the older byte oracle
    # after removing only that independently approved additive field/copy.
    defp without_learned_shapes(definitions) do
      Enum.map(definitions, fn
        %{name: "sharing_set"} = tool ->
          update_in(tool, [:parameters, :key], fn key ->
            key
            |> update_in([:schema, :enum], &List.delete(&1, "learned_default_shapes"))
            |> Map.update!(
              :description,
              &String.replace_suffix(&1, ", learned_default_shapes", "")
            )
          end)

        tool ->
          tool
      end)
    end

    defp without_instruction_updates(definitions) do
      Enum.map(definitions, fn
        %{name: "sharing_set"} = tool ->
          update_in(tool, [:parameters, :key], fn key ->
            key
            |> update_in(
              [:schema, :enum],
              &Enum.reject(&1, fn value ->
                value in ~w(instruction_updates learned_default_shapes)
              end)
            )
            |> Map.update!(
              :description,
              &(&1
                |> String.replace_suffix(", learned_default_shapes", "")
                |> String.replace_suffix(", instruction_updates", ""))
            )
          end)

        tool ->
          tool
      end)
    end

    # Studio adds one optional game-stream prop. Remove only that addition
    # from the frozen extraction oracle; every legacy field remains pinned.
    # The new prop is asserted separately below, not accepted by re-pinning a hash.
    defp without_project_playtests(%_{} = value),
      do: value |> Map.from_struct() |> without_project_playtests()

    defp without_project_playtests(value) when is_map(value) do
      value =
        if Map.has_key?(value, "review_sha") and Map.has_key?(value, "latency_warn_ms"),
          do: Map.delete(value, "project_id"),
          else: value

      Map.new(value, fn {key, child} -> {key, without_project_playtests(child)} end)
    end

    defp without_project_playtests(value) when is_list(value),
      do: Enum.map(value, &without_project_playtests/1)

    defp without_project_playtests(value), do: value

    test "project playtests add an optional project source without replacing task review" do
      properties = Platform.Chat.Canvas.Kinds.GameStream.schema()["properties"]
      assert properties["project_id"]["type"] == "string"
      assert properties["task_id"]["type"] == "string"
    end

    # Task 01a23500 stage 3 rewrote burrow_run's description for small local
    # models (store and logs moved into its limitations, plus the reply-path
    # sentence) and gave burrow_run_describe a `query` and a `matched` /
    # `hint` result. The new contract is pinned in burrow_run_test.exs and
    # docs_test.exs (and mirrored in platform's extensions_test.exs); restore
    # main's values of ONLY those fields here so the byte oracle still covers
    # every other field of every tool.
    @main_burrow_run_description Enum.join(
                                   [
                                     "Run a short JavaScript program (QuickJS, ES2023) that calls your Burrow tools and returns one JSON result, instead of making many tool calls one by one.",
                                     "1. Bindings: every tool you can call is a function on `burrow` (also bound as `suite`, the same object): `burrow.task_get({task_id})`; `burrow.canvas_create({...})`; `burrow.call(name, args)` takes any name.",
                                     "2. Calls are synchronous: each returns the tool's data (the same JSON a direct call returns) or throws an Error with `kind`, `code` and `message`.",
                                     "3. Thrown kinds: forbidden | tool_error | result_too_large | invalid_args | call_limit | store_error.",
                                     "4. The last expression is the result (top-level `await` is allowed; a script that uses `return` runs as a function body). `inputs` is the JSON you pass.",
                                     "5. `console.log` is captured (8 KB). There is no fetch, require, import(), timer or filesystem.",
                                     "6. `store.get(key)`, `store.set(key, value, {ttl: seconds})`, `store.delete(key)`: JSON kept across runs of the same `session` (or runtime), 30 min by default, 6 h at most, ephemeral.",
                                     "7. Limits: 50 tool calls, 64 MB memory, a CPU budget, 10 s wall (timeout_ms up to 30 s), a 100 KB result, 1 MB per inner result, 2 concurrent runs per runtime.",
                                     "8. A failed run returns {ok: false, error: {kind, message}} with kind timeout | memory | fuel | call_limit | output_limit | script_error | forbidden.",
                                     "9. Call burrow_run_describe first: with no arguments it lists your tools; with {tools: [names]} it returns their TypeScript argument and return types."
                                   ],
                                   "\n"
                                 )
    @main_burrow_run_limitations "No network, filesystem, modules, timers or setTimeout: `fetch`, `require` and `import()` fail with script_error. 50 tool calls per run (past that the run ends call_limit), 64 MB of memory, a CPU (fuel) budget and a 10 s wall limit (timeout_ms up to 30 s), a result of at most 100 KB of JSON, 1 MB per inner result. At most 2 concurrent runs per runtime and 8 per node; a run over the cap is refused with code concurrency_limit, not queued. A script can only call the tools your runtime may call; burrow_run cannot call itself. The script, inputs and result are never stored; the ledger keeps the script's sha256 and length."
    @main_describe_description "TypeScript declarations of the tools a burrow_run script can call: exactly your runtime's tools, no others. With no arguments, an index (one line per tool, grouped by bundle). With `tools` and/or `bundle`, declarations for those tools: argument types and return types (where the tool declares a return schema). Types only by default, with one summary line per tool; `detail: \"full\"` adds limitations and usage prose."
    @main_describe_returns "{docs, tools, not_available, bundles}: `docs` is the declaration text; `tools` the names it covers; `not_available` the requested names you cannot call; `bundles` your bundles."
    @main_describe_when_to_use "Before writing a burrow_run script: read the index once, then fetch types for the few tools the script will call."

    defp with_main_code_mode(definitions) do
      Enum.map(definitions, fn
        %{name: "burrow_run"} = tool ->
          %{
            tool
            | description: @main_burrow_run_description,
              limitations: @main_burrow_run_limitations
          }

        %{name: "burrow_run_describe"} = tool ->
          assert %{type: "string", required: false} = tool.parameters.query

          schema =
            tool.returns_schema
            |> update_in(["properties"], &Map.drop(&1, ["matched", "hint"]))
            |> update_in(["required"], &List.delete(&1, "matched"))

          %{
            tool
            | description: @main_describe_description,
              parameters: Map.delete(tool.parameters, :query),
              returns: @main_describe_returns,
              when_to_use: @main_describe_when_to_use,
              returns_schema: schema
          }

        # Task 01a26674 adds the `plugin` deploy strategy to project_update's
        # deploy_config description. Pin the new text, then restore main's so
        # the frozen digests still cover every other byte.
        %{name: "project_update"} = tool ->
          description = tool.parameters.deploy_config.description
          assert description =~ "skill_driven, manual, project_files, plugin."

          put_in(
            tool.parameters.deploy_config.description,
            String.replace(description, "project_files, plugin.", "project_files.")
          )

        # Task 01a29389 states the sibling-repository task-branch rule and the
        # left stamp in task_close_as_delivered's description, delivery_reference
        # text, returns and limitations (the new text is pinned in platform's
        # extensions_test.exs). Pin a marker of each, then restore main's text
        # so the frozen digests still cover every other byte.
        %{name: "task_close_as_delivered"} = tool ->
          assert tool.description =~ "head branch is exactly `task/<this task's id>`"
          assert tool.parameters.delivery_reference.description =~ "task/<this task's id>"
          assert tool.returns =~ "attribution: \"task_branch\""
          assert tool.limitations =~ "foreign_repo_unattributed"

          %{
            tool
            | description:
                "Record a task as `done` when the work genuinely shipped without a plan cycle \u2014 a `backlog` / `planning` / `blocked` / `stack_pending` task whose fix merged by direct PR. AUTHORIZATION: callable ONLY when the AgentRuntime you are calling through is owned by a user who is a root-org admin; the authority is that admin's, delegated, and the closure records both the admin and this agent. `delivery_reference` is REQUIRED and is VERIFIED against the project's repository before anything is written \u2014 accepted forms are a 7\u201340 character commit sha, `#1018`, a github.com pull URL, or a github.com commit URL, and a URL naming a DIFFERENT repository than the project's is refused. A PR resolves only when it is MERGED. This does NOT widen the transition table: `backlog -> done` remains absent from @valid_task_transitions, and a task already in `in_progress` / `in_review` / `deploying` is refused, because those have a legitimate route to `done` and this must not become a way around the review gate.",
              returns:
                "%{task_id, status: \"done\", delivery_reference, resolution} \u2014 `resolution` is the repo-lookup payload persisted under `metadata.closed_as_delivered.resolution`.",
              limitations:
                "Refuses `not_authorized` (non-admin owner) before reading the task at all, so the refusal cannot be used to probe a task's status or existence. Refuses an unparseable reference, a reference that names another repository, a sha/PR that does not exist (`not_found`), an unmerged PR (`not_merged`), and \u2014 RECOVERABLY, never as not-found \u2014 a lookup that could not run because `gh` is unavailable."
          }
          |> put_in(
            [:parameters, :delivery_reference, :description],
            "What says the work shipped: a commit sha (7\u201340 hex chars), `#1018`, https://github.com/<owner>/<repo>/pull/<n>, or https://github.com/<owner>/<repo>/commit/<sha>. Free text is refused. The owner/repo in a URL must be the project's own."
          )

        tool ->
          tool
      end)
    end

    defp digest(term),
      do:
        :crypto.hash(:sha256, :erlang.term_to_binary(canon(without_project_playtests(term))))
        |> Base.encode16(case: :lower)

    setup do
      assert Extensions.list() == [Platform.GameStream.Extension]
      :ok
    end

    # Calendar task 01a16991 (and calendar_draft, task 01a1b8a5 stage 3) is
    # additive to both Play flag states. The frozen oracle below still checks
    # every earlier definition byte for byte.
    #
    # `meeting_summary_complete` (the delegated meeting-summary return path)
    # is additive the same way: set aside and pinned by name and bundle, so
    # every earlier definition stays byte-for-byte pinned without a re-pin.
    #
    # `design_critique_complete` (the native Designer's critique return
    # path, task 01a1eb2f) is additive the same way, and so are the three
    # space goal tools (task 01a2cdeb-95e6 stage 3).
    defp pre_calendar_tool_definitions do
      {space_goals, defs} =
        Enum.split_with(
          ToolSurface.tool_definitions(),
          &String.starts_with?(&1.name, "space_goal_")
        )

      assert Enum.map(space_goals, &{&1.name, &1.bundle}) == [
               {"space_goal_get", "space"},
               {"space_goal_set", "space"},
               {"space_goal_clear", "space"}
             ]

      {summary_return, defs} =
        Enum.split_with(
          defs,
          &(&1.name in ["meeting_summary_complete", "design_critique_complete"])
        )

      assert Enum.map(summary_return, &{&1.name, &1.bundle}) == [
               {"design_critique_complete", "review"},
               {"meeting_summary_complete", "meetings"}
             ]

      {calendar, prior} =
        Enum.split_with(
          defs,
          &(&1.name in ["calendar_list", "calendar_propose", "calendar_draft"])
        )

      assert Enum.map(calendar, &{&1.name, &1.bundle}) == [
               {"calendar_list", "context_read"},
               {"calendar_propose", "context_read"},
               {"calendar_draft", "context_read"}
             ]

      prior
    end

    test "flag off: tool_definitions/0 is main's, name for name and byte for byte" do
      # Task 01a17b10 stages 3 and 4: the `admin` and `voice_ask` bundles are
      # additive to main's list, set aside here (and asserted by name in the
      # core extensions_test). Task 01a241aa: the `plugins` bundle likewise.
      defs =
        pre_calendar_tool_definitions()
        |> Enum.reject(&(&1.bundle in ["admin", "voice_ask", "plugins"]))
        |> with_main_code_mode()

      assert Enum.map(defs, &{&1.name, &1.bundle}) == @main_tool_names_off

      assert [
               digest(without_learned_shapes(without_triage_item_schema(defs))),
               digest(without_learned_shapes(defs)),
               digest(without_instruction_updates(defs))
             ] == [
               @previous_tool_digest_off,
               @main_tool_digest_off,
               "80c6af8035e7e47cea3394861a9c7cf94d548d08ff4131e9027bc1b83e8f80aa"
             ]
    end

    test "flag on: tool_definitions/0 is main's, byte for byte" do
      Application.put_env(:game_stream, :enabled, true)

      defs =
        pre_calendar_tool_definitions()
        |> Enum.reject(&(&1.bundle in ["admin", "voice_ask", "plugins"]))
        |> with_main_code_mode()

      assert Enum.map(defs, &{&1.name, &1.bundle}) ==
               @main_tool_names_off ++
                 [
                   {"play_session_start", "play"},
                   {"play_session_stop", "play"},
                   {"play_session_status", "play"}
                 ]

      assert [
               digest(without_learned_shapes(without_triage_item_schema(defs))),
               digest(without_learned_shapes(defs)),
               digest(without_instruction_updates(defs))
             ] == [
               @previous_tool_digest_on,
               @main_tool_digest_on,
               "9ebd88c03e01cb7016882b2f42a5cd6c4fdd3907862b472691f3a6fd530b33fe"
             ]
    end

    # The one rail change since main (task 01a1557a-efdd stage 1): Games,
    # directly after Files, exists only while the game_stream kind is
    # registered, i.e. with the flag on. It stood after Canvases until task
    # 01a2522a stage 1 A removed that entry. (Whether a person SEES Games is
    # their own choice since that task's stage 3, "Games is off until a
    # person turns it on"; this list is the destinations, before anybody's
    # order.)
    defp rail_for(false), do: @main_rail

    defp rail_for(true) do
      {through_files, rest} = Enum.split_while(@main_rail, &(&1 != :context))
      through_files ++ [:games] ++ rest
    end

    test "bundles, kinds, metrics and rail are main's, flag off and on" do
      for flag <- [false, true] do
        Application.put_env(:game_stream, :enabled, flag)
        assert ToolSurface.all_bundles() == @main_bundles
        assert RuntimeProfiles.valid_modules() == @main_valid_bundles
        assert Metrics.known_metrics() == @main_metrics
        assert digest(Metrics.catalog()) == @main_metrics_catalog_digest
        assert Enum.map(IconRail.destinations(root_user: true), & &1.key) == rail_for(flag)
      end

      Application.delete_env(:game_stream, :enabled)
      assert Kinds.names() == @core_kinds

      assert {digest(Kinds.summaries()), digest(Kinds.tool_schemas())} ==
               {@main_kinds_summaries_digest_off, @main_kinds_tool_schemas_digest_off}

      Application.put_env(:game_stream, :enabled, true)
      assert Kinds.names() == @core_kinds ++ ["game_stream"]

      assert {digest(Kinds.summaries()), digest(Kinds.tool_schemas())} ==
               {@main_kinds_summaries_digest_on, @main_kinds_tool_schemas_digest_on}
    end

    test "surfaces: main's set plus game_stream.touch; the Play keys follow core's" do
      keys = Enum.map(Surfaces.list(), & &1.key())
      assert Enum.sort(keys) == Enum.sort(@main_surfaces)
      assert keys == @branch_surfaces
    end

    test "flag off: a play tool call still gets the game_stream_disabled refusal" do
      assert {:error, %{code: :game_stream_disabled}} =
               ToolSurface.execute("play_session_start", %{}, %{})

      assert ToolAuthorization.deny_message("play_session_start") ==
               Platform.Federation.PlayTools.disabled_error().error
    end
  end
end

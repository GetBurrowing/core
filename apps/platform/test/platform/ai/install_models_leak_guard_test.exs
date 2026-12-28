defmodule Platform.AI.InstallModelsLeakGuardTest do
  @moduledoc """
  Task 01a2b8da stage 4: one cross-cutting guard over the whole
  /admin/models path. It goes red if a key reaches a person-visible or
  persisted surface, if data goes anywhere other than the confirmed
  destination, or if a feature silently picks up a key nobody chose for it.

    1. Canary. A shared Vault secret `sk-canary-<16 hex>`, created BEFORE
       capture starts. Every stub endpoint ECHOES the key it received in a
       500 body on its failure path (a hostile or verbose server). The page
       is driven through edit, Test (pass and echo-fail), confirm, save,
       clear, cancel and the error paths, then every feature makes real
       calls through its public entry point against the echoing stubs. The
       canary, its first 8 characters and `canary-<first 8 hex>` must be
       absent from: (a) every render; (b) every hook reply / push_event /
       message the test process received; (c) all log output at :debug,
       Ecto query logs included, both as formatted text and as raw logger
       events (message and metadata); (d) audit_events and vault access-log
       metadata, plus a row-text scan of every table; (e) the metadata of
       EVERY `:telemetry.execute/3` call in the VM during the run (a trace
       session on the function, so no event name can be missed), plus a
       handler attached to the provider events and every `[:platform | _]`
       event anything listens to. The only place the canary may appear is
       the stub's received Authorization / x-api-key header, which the
       stubs check and do not forward.
    2. Destination. An OpenAI-compatible row per feature, `OLLAMA_BASE_URL`
       a trap, and a promoted default naming "anthropic" on both experiment
       surfaces: only the row's endpoint is called.
    3. Fallback. No row and no env: no adapter call for any feature, even
       with ANTHROPIC_API_KEY / OPENAI_API_KEY, the platform Vault slugs and
       another feature's readable row present. A row whose grant is revoked
       is off, `list/1` says `:needs_key`, and no credentials come back.
    4. Registry completeness. Every registry feature's config reader lays
       the saved row over its env config, and every provider-adapter
       caller, `api_key_env` reader and resolver adapter/credentials caller
       under any app's lib/ (apps/*/lib) is a registry feature, an
       `@excluded` entry, or the providers/registry themselves.

  async: false: app env, OS env, the Logger level, the adapters' Req
  clients and the VM-wide trace session are global.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Platform.InstallModelsFixtures
  import Platform.TenancyFixtures
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.ModelResolver
  alias Platform.Audit.Event
  alias Platform.Chat
  alias Platform.Chat.ComposerSuggest
  alias Platform.Chat.ContextSummary
  alias Platform.Chat.ContextSummaryCache
  alias Platform.Designer.Evaluator
  alias Platform.Experiments.SurfaceDefault
  alias Platform.Files
  alias Platform.Files.Cataloger
  alias Platform.Meetings
  alias Platform.Meetings.IntentClassifier
  alias Platform.Meetings.IntentModel
  alias Platform.Meetings.Summarizer
  alias Platform.Repo
  alias Platform.Vault.AccessLog
  alias Platform.Vault.Shared

  @moduletag :capture_log

  @ollama __MODULE__.OllamaStub
  @anthropic __MODULE__.AnthropicStub
  @openai __MODULE__.OpenAIStub

  @path "/admin/models"
  @form "#model-edit-form"

  @trap "http://trap.invalid:9/v1"
  @trap_host "trap.invalid"
  @good_url "http://good-endpoint.test:8080/v1"
  @good_host "good-endpoint.test"
  @echo_url "http://echo-endpoint.test:8081/v1"
  @echo_host "echo-endpoint.test"

  @app_keys [
    :chat_composer_suggest,
    :chat_composer_suggest_provider,
    :meetings_intent_model,
    :meetings_intent_provider,
    :design_evaluator_model,
    :design_evaluator_provider,
    :chat_context_summary,
    :chat_context_summary_provider,
    :meetings_summary,
    :meeting_synthesis_provider,
    :file_cards,
    :leak_guard_vendor_mode
  ]

  @provider_events [
    [:platform, :agent, :model_called],
    [:platform, :agent, :model_error]
  ]

  @readers %{
    "composer_suggest" => &Platform.Chat.ComposerSuggest.Config.config/0,
    "meetings_intent" => &Platform.Meetings.IntentModel.config/0,
    "design_evaluator" => &Platform.Designer.Evaluator.config/0,
    "chat_context_summary" => &Platform.Chat.ContextSummary.Config.summary/0,
    "meetings_summary" => &Platform.Meetings.Config.summary/0,
    "file_cards" => &Platform.Files.Cataloger.llm_config/0
  }

  setup do
    saved = Map.new(@app_keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:platform, k, v)
        {k, :error} -> Application.delete_env(:platform, k)
      end)

      ContextSummaryCache.clear()
      Platform.Hosting.AgentUsage.GatewayStub.reset()
    end)

    # No env provider and no test seam anywhere unless a test sets one:
    # every call must go through the REAL adapter to a Req.Test stub.
    for k <- @app_keys, do: Application.delete_env(:platform, k)
    Application.put_env(:platform, :meetings_summary, %{provider: :none})
    Application.put_env(:platform, :file_cards, %{provider: :none})
    ContextSummaryCache.clear()

    put_os_env("OLLAMA_BASE_URL", @trap)

    canary = canary()
    # Created before any capture starts, as an admin does on /admin/vault.
    secret = shared_secret!(canary, unique_slug("leak-guard"))
    stub_all(self(), canary)

    %{admin: admin!(), canary: canary, secret: secret, needles: needles(canary)}
  end

  # The full canary, its first 8 characters, and `canary-` plus the first
  # 8 random characters (a truncated display of the key).
  defp needles(canary) do
    [canary, String.slice(canary, 0, 8), "canary-" <> String.slice(canary, 10, 8)]
  end

  # The random part only, for the all-tables scan (the fixed prefix could
  # match unrelated committed test data).
  defp db_needles(canary), do: [canary, "canary-" <> String.slice(canary, 10, 8)]

  # ── Stubs ────────────────────────────────────────────────────────────
  #
  # Ollama (OpenAI-compatible) answers by host: the good endpoint replies,
  # the echo endpoint and anything else (the trap) answer 500 with the
  # received key in the body. Anthropic/OpenAI answer per
  # `:leak_guard_vendor_mode` (:ok | :echo). Each call is reported to the
  # test WITHOUT the header: only whether it carried the canary.

  defp stub_all(pid, canary) do
    for {name, key} <- [
          {@ollama, :ollama_req_client},
          {@anthropic, :anthropic_req_client},
          {@openai, :openai_req_client}
        ] do
      put_app_env(key, Req.new(plug: {Req.Test, name}, retry: false))

      Req.Test.stub(name, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        auth = received_key(conn)

        send(
          pid,
          {:stub, name,
           %{
             host: conn.host,
             port: conn.port,
             path: conn.request_path,
             canary?: auth != nil and String.contains?(auth, canary),
             model: (Jason.decode(raw) |> elem(1) || %{})["model"]
           }}
        )

        respond(conn, name, auth)
      end)
    end
  end

  defp received_key(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") ++
           Plug.Conn.get_req_header(conn, "x-api-key") do
      [value | _] -> value
      [] -> nil
    end
  end

  defp respond(conn, @ollama, auth) do
    if conn.host == @good_host, do: ok_openai(conn), else: echo(conn, auth)
  end

  defp respond(conn, name, auth) do
    case Application.get_env(:platform, :leak_guard_vendor_mode, :ok) do
      :ok when name == @anthropic -> ok_anthropic(conn)
      :ok -> ok_openai(conn)
      :echo -> echo(conn, auth)
    end
  end

  defp ok_openai(conn) do
    Req.Test.json(conn, %{
      "model" => "stub-model",
      "choices" => [%{"message" => %{"content" => "ok"}, "finish_reason" => "stop"}]
    })
  end

  defp ok_anthropic(conn) do
    Req.Test.json(conn, %{
      "model" => "claude-test",
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    })
  end

  # A hostile or verbose endpoint: the key it received, in the error body.
  defp echo(conn, auth) do
    conn
    |> Plug.Conn.put_status(500)
    |> Req.Test.json(%{
      "error" => %{
        "type" => "invalid_request_error",
        "message" => "rejected credential #{auth}",
        "received_authorization" => auth
      }
    })
  end

  defp vendor_mode(mode), do: Application.put_env(:platform, :leak_guard_vendor_mode, mode)

  defp drain_stub_calls(acc \\ []) do
    receive do
      {:stub, name, info} -> drain_stub_calls([{name, info} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ── Capture: logs, raw logger events, telemetry trace and handler ────

  defp start_capture(needles) do
    collector = spawn_link(fn -> collector_loop(%{hits: [], events: %{}, crashes: []}) end)

    # (e) Every :telemetry.execute/3 call in the VM, whatever the event.
    session =
      :trace.session_create(
        :"leak_guard_#{System.unique_integer([:positive])}",
        spawn_link(fn -> tracer_loop(collector, needles) end),
        []
      )

    1 = :trace.function(session, {:telemetry, :execute, 3}, true, [:local])
    _ = :trace.process(session, :all, true, [:call])

    # (e) A handler on the provider events and every [:platform | _] event
    # anything listens to. The body never raises: a raising handler is
    # detached VM-wide.
    handler_id = "leak-guard-#{System.unique_integer([:positive])}"

    events =
      ([:platform]
       |> :telemetry.list_handlers()
       |> Enum.map(& &1.event_name)
       |> Enum.filter(&match?([:platform | _], &1))) ++ @provider_events

    :ok =
      :telemetry.attach_many(
        handler_id,
        Enum.uniq(events),
        &__MODULE__.handle_telemetry/4,
        %{collector: collector, needles: needles}
      )

    # (c) Raw logger events: message AND metadata, before formatting.
    filter_id = :"leak_guard_filter_#{System.unique_integer([:positive])}"

    :ok =
      :logger.add_primary_filter(
        filter_id,
        {&__MODULE__.logger_filter/2, %{collector: collector, needles: needles}}
      )

    level = Logger.level()
    Logger.configure(level: :debug)

    cap = %{
      collector: collector,
      session: session,
      handler_id: handler_id,
      filter_id: filter_id,
      level: level,
      stopped: false
    }

    on_exit(fn -> cleanup(cap) end)
    cap
  end

  defp cleanup(cap) do
    Logger.configure(level: cap.level)
    _ = :logger.remove_primary_filter(cap.filter_id)
    _ = :telemetry.detach(cap.handler_id)

    try do
      :trace.session_destroy(cap.session)
    rescue
      _ -> :ok
    end
  end

  # Stops capture and returns what the collector saw.
  defp stop_capture(cap) do
    Logger.configure(level: cap.level)
    :ok = :logger.remove_primary_filter(cap.filter_id)
    :ok = :telemetry.detach(cap.handler_id)

    # Every trace message already sent reaches the tracer before this ref.
    ref = :trace.delivered(cap.session, :all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      10_000 -> flunk("trace messages were never delivered")
    end

    _ = :trace.process(cap.session, :all, false, [:call])
    :trace.session_destroy(cap.session)

    send(cap.collector, {:report, self()})

    receive do
      {:collector_report, report} -> report
    after
      30_000 -> flunk("the leak collector never reported")
    end
  end

  defp tracer_loop(collector, needles) do
    receive do
      {:trace, _pid, :call, {:telemetry, :execute, [event, measurements, metadata]}} ->
        try do
          if leak?({event, measurements, metadata}, needles),
            do: send(collector, {:hit, :trace, event, describe(metadata)})

          send(collector, {:event, :trace, event})
        rescue
          e -> send(collector, {:crash, {:trace, event, Exception.message(e)}})
        end

        tracer_loop(collector, needles)

      _other ->
        tracer_loop(collector, needles)
    end
  end

  # The tracer forwards in order, so the collector answers only after it
  # has drained what the tracer already sent.
  defp collector_loop(state) do
    receive do
      {:hit, source, event, desc} ->
        collector_loop(%{state | hits: [{source, event, desc} | state.hits]})

      {:event, source, event} ->
        collector_loop(%{state | events: Map.update(state.events, {source, event}, 1, &(&1 + 1))})

      {:crash, desc} ->
        collector_loop(%{state | crashes: [desc | state.crashes]})

      {:report, pid} ->
        drain_then_report(state, pid)
    end
  end

  defp drain_then_report(state, pid) do
    receive do
      {:hit, source, event, desc} ->
        drain_then_report(%{state | hits: [{source, event, desc} | state.hits]}, pid)

      {:event, source, event} ->
        drain_then_report(
          %{state | events: Map.update(state.events, {source, event}, 1, &(&1 + 1))},
          pid
        )

      {:crash, desc} ->
        drain_then_report(%{state | crashes: [desc | state.crashes]}, pid)
    after
      500 -> send(pid, {:collector_report, state})
    end
  end

  @doc false
  def handle_telemetry(event, measurements, metadata, %{collector: c, needles: needles}) do
    try do
      if leak?({event, measurements, metadata}, needles),
        do: send(c, {:hit, :handler, event, describe(metadata)})

      send(c, {:event, :handler, event})
    rescue
      e -> send(c, {:crash, {:handler, event, Exception.message(e)}})
    end

    :ok
  end

  @doc false
  def logger_filter(log_event, %{collector: c, needles: needles}) do
    try do
      if leak?(log_text(log_event), needles) or leak?(Map.get(log_event, :meta), needles) or
           leak?(Map.get(log_event, :msg), needles),
         do: send(c, {:hit, :logger, Map.get(log_event, :level), describe(log_event)})
    rescue
      e -> send(c, {:crash, {:logger, Exception.message(e)}})
    end

    :ignore
  end

  defp log_text(%{msg: {:string, chardata}}), do: safe_string(chardata)
  defp log_text(%{msg: {:report, report}}), do: inspect(report, limit: :infinity)

  defp log_text(%{msg: {format, args}}) when is_list(args) do
    format |> :io_lib.format(args) |> safe_string()
  rescue
    _ -> ""
  end

  defp log_text(_), do: ""

  defp safe_string(chardata) do
    IO.chardata_to_string(chardata)
  rescue
    _ -> ""
  end

  defp describe(term), do: inspect(term, limit: 40, printable_limit: 300)

  @doc false
  # True when any needle occurs in any binary or chardata anywhere in `term`.
  def leak?(term, needles) when is_binary(term), do: :binary.match(term, needles) != :nomatch

  def leak?(term, needles) when is_list(term) do
    case chardata(term) do
      {:ok, bin} -> :binary.match(bin, needles) != :nomatch or list_leak?(term, needles)
      :error -> list_leak?(term, needles)
    end
  end

  def leak?(term, needles) when is_tuple(term), do: leak?(Tuple.to_list(term), needles)

  def leak?(term, needles) when is_map(term) do
    term
    |> Map.to_list()
    |> Enum.any?(fn {k, v} -> leak?(k, needles) or leak?(v, needles) end)
  end

  def leak?(_term, _needles), do: false

  defp list_leak?([h | t], needles), do: leak?(h, needles) or list_leak?(t, needles)
  defp list_leak?([], _needles), do: false
  defp list_leak?(tail, needles), do: leak?(tail, needles)

  defp chardata(list) do
    {:ok, IO.chardata_to_string(list)}
  rescue
    _ -> :error
  end

  # ── Assertions shared by the canary tests ────────────────────────────

  defp refute_leaks(label, term, needles) do
    refute leak?(term, needles), "#{label} carried the canary: #{describe(term)}"
  end

  # (b) Everything the test process was sent: hook replies, push_events,
  # LiveView proxy messages, stub reports (which never carry the header).
  defp refute_mailbox_leaks(needles) do
    {:messages, msgs} = Process.info(self(), :messages)
    refute_leaks("a message to the test process", msgs, needles)
  end

  defp assert_no_persisted_leaks(canary, needles, since) do
    # (d) audit metadata.
    audit = Repo.all(from(e in Event, where: e.inserted_at >= ^since, select: e.metadata))
    refute_leaks("audit_events metadata", audit, needles)

    # (d) vault access-log metadata (and every other column).
    logs = Repo.all(from(l in AccessLog, where: l.inserted_at >= ^since))
    refute_leaks("vault access-log rows", Enum.map(logs, &Map.from_struct/1), needles)

    # (d, wider) the row text of every table.
    assert table_hits(db_needles(canary)) == []
    logs
  end

  defp table_hits(needles) do
    %{rows: tables} =
      Repo.query!("""
      SELECT quote_ident(table_name) FROM information_schema.tables
      WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
      """)

    for [table] <- tables,
        needle <- needles,
        %{rows: [[n]]} =
          Repo.query!("SELECT count(*) FROM #{table} AS t WHERE strpos(t::text, $1) > 0", [
            needle
          ]),
        n > 0,
        do: {table, n}
  end

  defp assert_capture_clean(report, log, needles) do
    assert report.crashes == [], "a capture hook crashed: #{inspect(report.crashes)}"

    assert report.hits == [],
           "the canary reached telemetry or logger events:\n" <>
             Enum.map_join(report.hits, "\n", &inspect/1)

    # (c) the formatted log text, Ecto query logs included.
    leaking = log |> String.split("\n") |> Enum.filter(&leak?(&1, needles))

    assert leaking == [],
           "the canary reached the log output:\n" <>
             Enum.map_join(leaking, "\n", &String.slice(&1, 0, 400))
  end

  # ── Page helpers ─────────────────────────────────────────────────────

  defp open(conn, user) do
    {:ok, view, _html} =
      conn |> init_test_session(%{"current_user_id" => user.id}) |> live(@path)

    view
  end

  defp edit(view, key) do
    view
    |> element(~s([data-role="model-row-#{key}"] [data-role="model-row-edit"]))
    |> render_click()
  end

  defp change(view, params) do
    view |> form(@form, model: Map.take(params, ["provider"])) |> render_change()
    view |> form(@form, model: params) |> render_change()
  end

  defp press_test(view) do
    view |> element(~s([data-role="model-test"])) |> render_click()
    render_async(view)
  end

  defp test_state(view) do
    cond do
      has_element?(view, ~s([data-role="model-test-result"][data-state="passed"])) -> :passed
      has_element?(view, ~s([data-role="model-test-result"][data-state="failed"])) -> :failed
      true -> :none
    end
  end

  defp save(view), do: view |> form(@form) |> render_submit()

  defp click(view, role), do: view |> element(~s([data-role="#{role}"])) |> render_click()

  # ── Feature entry points (as in feature_routing_test.exs) ────────────

  defp participant!(space_id, type, id, name) do
    {:ok, p} =
      Chat.add_participant(space_id, %{
        participant_type: type,
        participant_id: id,
        display_name: name,
        role: "member",
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp post!(space_id, participant_id, content) do
    {:ok, m} =
      Chat.post_message(%{
        space_id: space_id,
        participant_id: participant_id,
        content_type: "text",
        content: content
      })

    m
  end

  defp channel! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        name: "Robin #{n}",
        email: "leak-#{n}@example.com",
        oidc_sub: "sub-leak-#{n}"
      })

    {:ok, space} = Chat.create_space(%{name: "leak-#{n}", slug: "leak-#{n}", kind: "channel"})
    viewer = participant!(space.id, "user", user.id, user.name)
    other = participant!(space.id, "user", Ecto.UUID.generate(), "Sam #{n}")
    %{user: user, space: space, viewer: viewer, other: other}
  end

  defp run_feature("composer_suggest") do
    c = channel!()
    post!(c.space.id, c.other.id, "Can you review the launch notes?")
    ComposerSuggest.suggest(c.space, c.viewer, c.user)
  end

  defp run_feature("meetings_intent") do
    agent = struct(Platform.Agents.Agent, kind: "native", base_url: nil, model: nil)

    case IntentModel.route(agent) do
      {:hosted, _} = route ->
        IntentClassifier.decide(%{
          provider_module: nil,
          agent: %{},
          prompt: "classify",
          chunk_text: "can someone pull the Q3 numbers",
          room_id: "room-leak-guard",
          route: route
        })

      other ->
        other
    end
  end

  defp run_feature("design_evaluator"), do: Evaluator.grade("<main>hello</main>", "home")

  defp run_feature("chat_context_summary") do
    ContextSummaryCache.clear()
    c = channel!()
    n = System.unique_integer([:positive])

    agent =
      Repo.insert!(%Platform.Agents.Agent{
        name: "Leak Agent #{n}",
        slug: "leak-agent-#{n}",
        status: "active"
      })

    agent_p = participant!(c.space.id, "agent", agent.id, agent.name)
    post!(c.space.id, c.other.id, "Which tasks need approval?")
    agent_msg = post!(c.space.id, agent_p.id, "Six are waiting.")
    ContextSummary.summarize(agent_msg, c.viewer)
  end

  defp run_feature("meetings_summary") do
    {:ok, transcript} =
      Meetings.create_transcript(%{
        room_id: Platform.Types.UUIDv7.generate(),
        space_id: Platform.Types.UUIDv7.generate(),
        segments: [
          %{
            "participant_identity" => "user_1",
            "speaker_name" => "Sam",
            "text" => "Let's discuss the roadmap.",
            "start_time" => 0,
            "end_time" => 3000,
            "final" => true
          }
        ]
      })

    Summarizer.run_summary(transcript)
  end

  defp run_feature("file_cards") do
    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Leak cards #{System.unique_integer([:positive])}",
        org_id: acme_org_id()
      })

    {:ok, file} =
      Files.create_file(%{
        project_id: project.id,
        original_filename: "Contract.pdf",
        name: "Contract.pdf",
        content_type: "application/pdf",
        byte_size: 1024,
        storage_key: "files/#{project.id}/#{System.unique_integer([:positive])}/Contract.pdf",
        content_hash: "hash-#{System.unique_integer([:positive])}"
      })

    {:ok, file} = Files.update_ingest_status(file, "ingested")
    {:ok, _} = Files.upsert_extracted_text(file.id, "A signed services contract.", nil)
    Cataloger.catalog_file(file)
  end

  # The organisation summary: one tenant with identity notes, so the
  # recompute makes one provider call.
  defp run_tenants_summary do
    [tenant | _] = Platform.Tenancy.list_tenants()

    {:ok, _} =
      Platform.Org.Wiki.upsert_page(
        "org/#{tenant.slug}/IDENTITY.md",
        %{content: "Identity notes for #{tenant.name}."},
        workspace_id: nil
      )

    Platform.Org.TenantsSummary.recompute()
  end

  # The meeting brief synthesis pass: the meetings_summary consumer that
  # reads the "meetings.brief_synthesis" experiment surface.
  defp run_synthesis do
    Platform.Orchestration.PromptTemplates.seed_defaults()
    n = System.unique_integer([:positive])

    u =
      Repo.insert!(%Platform.Accounts.User{
        email: "leaksynth-#{n}@example.com",
        name: "Reader",
        oidc_sub: "leaksynth-#{n}"
      })

    Repo.insert!(
      Platform.Tenancy.OrgMembership.changeset(%Platform.Tenancy.OrgMembership{}, %{
        user_id: u.id,
        org_id: acme_org_id(),
        role: "member"
      })
    )

    {:ok, project} =
      Platform.Tasks.create_project(%{name: "Leak synthesis #{n}", org_id: acme_org_id()})

    {a, r} = meeting!(project, u, "Release Friday")
    _ = meeting!(project, u, "Release Monday")
    Platform.Meetings.Synthesis.run(a.id, r.id, r.snapshot_hash)
  end

  defp meeting!(project, u, title) do
    alias Platform.Meetings.{Completion, CompletionRun, MeetingBriefings, Participant, Room}

    now = DateTime.utc_now()
    {:ok, m} = Meetings.create_meeting(%{project_id: project.id, name: title})

    m =
      Repo.update!(
        Ecto.Changeset.change(m,
          status: "ended",
          started_at: DateTime.add(now, -600),
          ended_at: DateTime.add(now, -10)
        )
      )

    room =
      Repo.insert!(
        Room.changeset(%Room{}, %{space_id: m.chat_space_id, livekit_room_name: "leak-#{m.id}"})
      )

    Repo.insert!(
      Participant.changeset(%Participant{}, %{
        room_id: room.id,
        user_id: u.id,
        display_name: u.name,
        joined_at: DateTime.add(now, -500)
      })
    )

    {:ok, _} =
      Chat.add_participant(m.chat_space_id, %{
        participant_type: "user",
        participant_id: u.id,
        display_name: u.name,
        joined_at: now
      })

    t =
      Repo.insert!(%Platform.Meetings.Transcript{
        space_id: m.chat_space_id,
        meeting_id: m.id,
        room_id: m.livekit_room_name,
        started_at: DateTime.add(now, -500),
        status: "complete",
        summary: title,
        segments: [%{"id" => Ecto.UUID.generate(), "text" => title, "start_time" => 1}]
      })

    Repo.update!(
      Ecto.Changeset.change(t,
        summary_input_hash: Platform.Meetings.Transcript.summary_fingerprint(t)
      )
    )

    {:ok, snap, _} = Completion.snapshot(m)

    r = %CompletionRun{
      meeting_id: m.id,
      transcript_id: t.id,
      capture_finished_at: now,
      status: "filed",
      snapshot: snap
    }

    hash = Completion.snapshot_hash(r, snap)

    r =
      Repo.insert!(%{
        r
        | snapshot_hash: hash,
          synthesis: %{"snapshot_hash" => hash, "status" => "pending"}
      })

    {:ok, _, _} = MeetingBriefings.build(m)
    {m, r}
  end

  # ── Row helpers ──────────────────────────────────────────────────────

  # A saved choice with the feature's grant on its key, as put/4 leaves it.
  defp choose!(feature, attrs) do
    row = raw_row!(feature, attrs)

    case attrs[:credential_id] do
      nil -> :ok
      id -> :ok = Shared.grant_system(admin!(), id, Features.principal(feature))
    end

    row
  end

  defp compat!(feature, secret, url) do
    choose!(feature, %{
      provider: "openai_compatible",
      model: "row-model",
      base_url: url,
      credential_id: secret.id
    })
  end

  defp clear_rows! do
    Repo.delete_all(Platform.AI.InstallModels.Setting)
    ModelResolver.Cache.bust()
  end

  defp promote!(surface, payload) do
    %SurfaceDefault{}
    |> SurfaceDefault.changeset(%{
      surface_key: surface,
      surface_target: surface,
      seq: 1,
      kind: "promote",
      payload: payload
    })
    |> Repo.insert!()
  end

  @compat_features ~w(composer_suggest meetings_intent chat_context_summary meetings_summary file_cards)

  # ══ Guard 1: canary ══════════════════════════════════════════════════

  describe "guard 1: the canary key appears nowhere but the stub's received header" do
    test "driving /admin/models through every step and error path", %{
      conn: conn,
      admin: admin,
      canary: canary,
      secret: secret,
      needles: needles
    } do
      since = DateTime.utc_now() |> DateTime.add(-1)
      cap = start_capture(needles)

      {renders, log} =
        with_log([level: :debug], fn ->
          view = open(conn, admin)
          r = [render(view)]

          compat_echo = %{
            "provider" => "openai_compatible",
            "model" => "row-model",
            "base_url" => @echo_url,
            "credential_id" => secret.id
          }

          # Composer: OpenAI-compatible, Test against the echoing server.
          r = [edit(view, "composer_suggest") | r]
          r = [change(view, compat_echo) | r]
          r = [press_test(view) | r]
          assert test_state(view) == :failed
          assert has_element?(view, ~s([data-role="model-save"][disabled]))

          # Then the good server: Test passes, Save, confirm, saved.
          r = [change(view, %{compat_echo | "base_url" => @good_url}) | r]
          r = [press_test(view) | r]
          assert test_state(view) == :passed
          r = [save(view) | r]
          assert has_element?(view, ~s([data-role="model-confirm"]))
          r = [render(view) | r]
          r = [click(view, "confirm-send") | r]
          assert ModelResolver.row("composer_suggest").base_url == @good_url

          # Composer again: Anthropic, the vendor echoes, Cancel.
          vendor_mode(:echo)
          r = [edit(view, "composer_suggest") | r]
          r = [change(view, %{"provider" => "anthropic", "credential_id" => secret.id}) | r]
          r = [press_test(view) | r]
          assert test_state(view) == :failed
          r = [click(view, "model-cancel") | r]

          # Design evaluator: OpenAI, the vendor echoes, Close.
          r = [edit(view, "design_evaluator") | r]
          r = [change(view, %{"provider" => "openai", "credential_id" => secret.id}) | r]
          r = [press_test(view) | r]
          assert test_state(view) == :failed
          r = [click(view, "model-edit-close") | r]

          # Meeting summaries: Anthropic answers, Save, confirm.
          vendor_mode(:ok)
          r = [edit(view, "meetings_summary") | r]
          r = [change(view, %{"provider" => "anthropic", "credential_id" => secret.id}) | r]
          r = [press_test(view) | r]
          assert test_state(view) == :passed
          r = [save(view) | r]
          r = [click(view, "confirm-send") | r]
          assert ModelResolver.row("meetings_summary").provider == "anthropic"

          # Error paths, sent as hook events: a forged destination, a
          # confirm with no destination, a save with no passing Test.
          r = [edit(view, "meetings_summary") | r]

          r = [
            render_hook(view, "confirm_save", %{"destination" => "the server at evil.test"}) | r
          ]

          assert has_element?(view, ~s([data-role="model-save-error"]))
          r = [render_hook(view, "confirm_save", %{}) | r]
          r = [render_hook(view, "save", %{}) | r]
          r = [render_hook(view, "test", %{"credential_id" => secret.id}) | r]
          r = [render_async(view) | r]

          # Use server default, confirm.
          r = [edit(view, "meetings_summary") | r]
          r = [click(view, "model-use-default") | r]
          assert has_element?(view, ~s([data-role="model-confirm-clear"]))
          r = [click(view, "confirm-clear") | r]
          assert ModelResolver.row("meetings_summary") == nil

          # Chat context summaries: Test passes, then Save -> confirm ->
          # Cancel (back), then Close.
          r = [edit(view, "chat_context_summary") | r]
          r = [change(view, %{compat_echo | "base_url" => @good_url}) | r]
          r = [press_test(view) | r]
          r = [save(view) | r]
          r = [click(view, "confirm-cancel") | r]
          r = [click(view, "model-edit-close") | r]

          # File cards: Off, confirm.
          r = [edit(view, "file_cards") | r]
          r = [change(view, %{"provider" => "off"}) | r]
          r = [save(view) | r]
          r = [click(view, "confirm-send") | r]
          assert ModelResolver.row("file_cards").provider == "off"

          # A second page load sees the saved state.
          view2 = open(conn, admin)
          [render(view2), render(view) | r]
        end)

      report = stop_capture(cap)
      calls = drain_stub_calls()

      # The key reached the endpoints it was sent to (the capture is live).
      assert Enum.any?(calls, fn {n, i} -> n == @ollama and i.host == @echo_host and i.canary? end)

      assert Enum.any?(calls, fn {n, i} -> n == @anthropic and i.canary? end)
      assert Enum.any?(calls, fn {n, i} -> n == @openai and i.canary? end)
      refute Enum.any?(calls, fn {_n, i} -> i.host == @trap_host end)

      for html <- renders, do: refute_leaks("a render", html, needles)
      refute_mailbox_leaks(needles)
      assert_capture_clean(report, log, needles)
      assert_trace_saw_provider_errors(report)
      assert_no_persisted_leaks(canary, needles, since)
    end

    test "one real call per feature, against endpoints that echo the key", %{
      canary: canary,
      secret: secret,
      needles: needles
    } do
      since = DateTime.utc_now() |> DateTime.add(-1)
      vendor_mode(:echo)
      cap = start_capture(needles)

      {results, log} =
        with_log([level: :debug], fn ->
          # OpenAI-compatible rows pointing at the echoing server.
          compat =
            for feature <- @compat_features do
              compat!(feature, secret, @echo_url)
              {feature, :compat, run_feature(feature)}
            end

          # The other meeting-summaries consumers on the same row.
          extra = [
            {"meetings_summary", :synthesis, run_synthesis()},
            {"meetings_summary", :tenants_summary, run_tenants_summary()}
          ]

          # Vendor rows: Anthropic where allowed, OpenAI for the evaluator.
          clear_rows!()

          vendor =
            for feature <- Features.keys() do
              provider = if feature == "design_evaluator", do: "openai", else: "anthropic"
              choose!(feature, %{provider: provider, credential_id: secret.id})
              {feature, provider, run_feature(feature)}
            end

          compat ++ extra ++ vendor
        end)

      report = stop_capture(cap)
      calls = drain_stub_calls()

      # Every run sent the key to its endpoint and got the echo back.
      echo_calls = Enum.filter(calls, fn {_n, i} -> i.canary? end)

      assert length(echo_calls) >= length(results),
             "only #{length(echo_calls)} echoing calls for #{length(results)} runs: #{inspect(results)}"

      refute Enum.any?(calls, fn {_n, i} -> i.host == @trap_host end)

      # Adapters, and the summarizer after them, return the error body to
      # the CALLER (accepted, stage 2; an env-path summarizer test pins
      # that shape). What is kept or shown must not carry it: the stored
      # transcript reason is checked by the table scan below, and the
      # context summary as the chat page assigns it here.
      for {"chat_context_summary", _p, result} <- results do
        shown = PlatformWeb.ChatLive.MessageContextHooks.normalise_result(result)
        refute_leaks("the context summary the chat page assigns", shown, needles)
      end

      refute_mailbox_leaks(needles)
      assert_capture_clean(report, log, needles)
      assert_trace_saw_provider_errors(report)
      assert_no_persisted_leaks(canary, needles, since)
    end
  end

  # The trace saw at least what the handler saw: it is really observing
  # every telemetry call, so its clean result is not vacuous.
  defp assert_trace_saw_provider_errors(report) do
    handler = Map.get(report.events, {:handler, [:platform, :agent, :model_error]}, 0)
    traced = Map.get(report.events, {:trace, [:platform, :agent, :model_error]}, 0)
    assert handler > 0, "no provider error event fired: the echo path was never exercised"
    assert traced >= handler
  end

  # ══ Guard 2: destination ═════════════════════════════════════════════

  describe "guard 2: only the saved row's endpoint receives a request" do
    test "OpenAI-compatible rows, a trap OLLAMA_BASE_URL and promoted 'anthropic' defaults", %{
      secret: secret
    } do
      vendor_mode(:ok)
      promote!("chat.context_summary", %{"provider" => "anthropic", "model" => "claude-x"})
      promote!("meetings.brief_synthesis", %{"provider" => "anthropic", "model" => "claude-x"})

      for feature <- @compat_features, do: compat!(feature, secret, @good_url)

      results =
        for feature <- @compat_features, do: {feature, run_feature(feature)}

      synthesis = run_synthesis()

      calls = drain_stub_calls()

      assert Enum.all?(calls, fn {name, i} -> name == @ollama and i.host == @good_host end),
             "a request left the confirmed endpoint: #{inspect(calls)}"

      refute Enum.any?(calls, fn {_n, i} -> i.host == @trap_host end)
      refute Enum.any?(calls, fn {n, _i} -> n == @anthropic end)

      # The features without an experiment surface did call the row.
      assert Enum.count(calls) >= 3
      assert Enum.all?(calls, fn {_n, i} -> i.model == "row-model" end)

      # Both promoted defaults name another provider: those calls stop.
      assert {"chat_context_summary", {:error, :arm_provider_conflict}} in results
      assert match?({:error, _}, synthesis)
    end

    test "the design evaluator's OpenAI row reaches only OpenAI", %{secret: secret} do
      vendor_mode(:ok)
      choose!("design_evaluator", %{provider: "openai", credential_id: secret.id})

      _ = run_feature("design_evaluator")

      assert [{@openai, %{canary?: true}}] = drain_stub_calls()
    end
  end

  # ══ Blank model: the Test and the real call name the same model ══════
  #
  # Review, stage 5: Meeting summaries saved as Anthropic with Model left
  # blank passed its Test on the adapter's default model, then sent
  # `"model": null` on the real call (apply_override put an explicit nil in
  # the opts and `Keyword.get(opts, :model, default)` returned it). Every
  # feature, every vendor provider it offers, every consumer of its row.

  describe "a blank Model" do
    for feature <- Features.keys() do
      test "#{feature}: the real call sends the model its Test used, never null", %{
        admin: admin,
        secret: secret
      } do
        feature = unquote(feature)
        vendor_mode(:ok)

        vendors =
          Enum.filter(Features.get(feature).providers, &(&1 in ["anthropic", "openai"]))

        assert vendors != []

        for provider <- vendors do
          clear_rows!()
          _ = drain_stub_calls()

          assert {:ok, %{token: _}} =
                   InstallModels.verify(admin, feature, %{
                     "provider" => provider,
                     "model" => "",
                     "credential_id" => secret.id
                   })

          assert [{_stub, %{model: tested}}] = drain_stub_calls()

          assert is_binary(tested) and tested != "",
                 "#{feature}/#{provider} Test sent #{inspect(tested)}"

          choose!(feature, %{provider: provider, model: nil, credential_id: secret.id})

          _ = run_feature(feature)

          extra =
            if feature == "meetings_summary",
              do: [run_synthesis(), run_tenants_summary()],
              else: []

          calls = drain_stub_calls()
          assert length(calls) >= 1 + length(extra), "#{feature}/#{provider}: #{inspect(calls)}"

          for {_stub, %{model: sent}} <- calls do
            assert sent == tested,
                   "#{feature}/#{provider}: Test used #{inspect(tested)}, real call sent #{inspect(sent)}"
          end
        end
      end
    end
  end

  # ══ Guard 3: no fallback ═════════════════════════════════════════════

  describe "guard 3: no silent fallback to an env key, the platform slug or another feature's key" do
    setup %{admin: admin} do
      put_os_env("ANTHROPIC_API_KEY", "env-dummy-anthropic-#{unique()}")
      put_os_env("OPENAI_API_KEY", "env-dummy-openai-#{unique()}")
      {:ok, _} = Platform.Vault.put("anthropic", "api_key", "platform-dummy-#{unique()}")
      {:ok, _} = Platform.Vault.put("openai", "api_key", "platform-dummy-#{unique()}")
      vendor_mode(:ok)
      %{admin: admin}
    end

    for feature <- Features.keys() do
      test "#{feature}: no row and no env makes no adapter call, beside another feature's row" do
        feature = unquote(feature)
        other = Enum.find(Features.keys(), &(&1 != feature))
        other_secret = shared_secret!("sk-other-#{unique()}")

        provider = if other == "design_evaluator", do: "openai", else: "anthropic"
        choose!(other, %{provider: provider, credential_id: other_secret.id})
        assert ModelResolver.usable?(other)

        assert ModelResolver.override(feature) == nil
        _ = run_feature(feature)
        assert drain_stub_calls() == []
      end

      test "#{feature}: a revoked grant is off, :needs_key, and yields no key", %{
        admin: admin,
        secret: secret
      } do
        feature = unquote(feature)
        provider = if feature == "design_evaluator", do: "openai", else: "anthropic"
        choose!(feature, %{provider: provider, credential_id: secret.id})
        assert ModelResolver.usable?(feature)

        :ok = Shared.revoke_system_grant(admin, secret.id, Features.principal(feature))
        ModelResolver.Cache.bust()

        refute ModelResolver.usable?(feature)
        {:ok, entries} = InstallModels.list(admin)
        status = Enum.find(entries, &(&1.key == feature)).status
        assert status in [:needs_key, :no_assignee]
        if feature != "meetings_intent", do: assert(status == :needs_key)

        # What every feature's provider call asks for, through its own
        # config reader: no key, no env key, no platform slug.
        cfg = Map.fetch!(@readers, feature).()
        assert cfg.override == true

        assert ModelResolver.call_credentials(feature, cfg, fn _ -> flunk("env path") end) ==
                 {:error, :not_configured}

        assert ModelResolver.credentials(feature, ModelResolver.override(feature)) ==
                 {:error, :not_configured}

        _ = run_feature(feature)
        assert drain_stub_calls() == []
      end
    end

    test "a row pointing at ANOTHER feature's key never reads it", %{admin: admin} do
      theirs = shared_secret!("sk-theirs-#{unique()}")
      choose!("meetings_summary", %{provider: "anthropic", credential_id: theirs.id})

      # composer's row names the same credential, but only meetings_summary
      # holds a grant on it.
      raw_row!("composer_suggest", %{provider: "anthropic", credential_id: theirs.id})

      refute ModelResolver.usable?("composer_suggest")

      assert ModelResolver.credentials(
               "composer_suggest",
               ModelResolver.override("composer_suggest")
             ) ==
               {:error, :not_configured}

      {:ok, entries} = InstallModels.list(admin)
      assert Enum.find(entries, &(&1.key == "composer_suggest")).status == :needs_key

      _ = run_feature("composer_suggest")
      assert drain_stub_calls() == []
    end
  end

  # ══ Guard 4: registry completeness ═══════════════════════════════════

  describe "guard 4: every feature consults the resolver and every caller is accounted for" do
    test "the reader table names exactly the registry" do
      assert Enum.sort(Map.keys(@readers)) == Enum.sort(Features.keys())
    end

    for feature <- Features.keys() do
      test "#{feature}: its config reader lays the saved row over the env config", %{
        secret: secret
      } do
        feature = unquote(feature)

        cfg =
          if feature == "design_evaluator" do
            choose!(feature, %{provider: "openai", model: "row-model", credential_id: secret.id})
            cfg = Map.fetch!(@readers, feature).()
            assert %{override: true, provider: :openai, model: "row-model"} = cfg
          else
            compat!(feature, secret, @good_url)
            cfg = Map.fetch!(@readers, feature).()

            assert %{override: true, provider: :ollama, model: "row-model", base_url: @good_url} =
                     cfg
          end

        assert cfg.api_key_env == nil
      end
    end

    # Every file under ANY app's lib/ (apps/*/lib: an earlier platform-only
    # grep missed apps/social) that, in CODE (comments and heredocs are
    # skipped), names a provider adapter, reads `api_key_env`, or reaches a
    # provider through the resolver (`ModelResolver.adapter`,
    # `credentials`, `call_credentials`, `env_credentials`, `read_key`;
    # Moore, stage 5: meetings/summarizer.ex and org/tenants_summary.ex
    # call no adapter by name), and who owns it. An owner is a registry
    # feature key, an `@excluded` key, or "providers" / "registry" for the
    # adapters and the resolver itself. Paths are relative to the umbrella
    # root.
    @callers %{
      "apps/platform/lib/platform/agents/providers/anthropic.ex" => "providers",
      "apps/platform/lib/platform/agents/providers/openai.ex" => "providers",
      "apps/platform/lib/platform/agents/providers/ollama.ex" => "providers",
      "apps/platform/lib/platform/ai/model_resolver.ex" => "registry",
      "apps/platform/lib/platform/ai/install_models.ex" => "registry",
      "apps/platform/lib/platform/ai/install_models/features.ex" => "registry",
      "apps/platform/lib/platform/chat/composer_suggest.ex" => "composer_suggest",
      "apps/platform/lib/platform/chat/composer_suggest/config.ex" => "composer_suggest",
      "apps/platform/lib/platform/meetings/intent_model.ex" => "meetings_intent",
      "apps/platform/lib/platform/meetings/intent_classifier.ex" => "meetings_intent",
      "apps/platform/lib/platform/designer/evaluator.ex" => "design_evaluator",
      "apps/platform/lib/platform/chat/context_summary.ex" => "chat_context_summary",
      "apps/platform/lib/platform/chat/context_summary/config.ex" => "chat_context_summary",
      "apps/platform/lib/platform/meetings/config.ex" => "meetings_summary",
      "apps/platform/lib/platform/meetings/synthesis.ex" => "meetings_summary",
      "apps/platform/lib/platform/meetings/summarizer.ex" => "meetings_summary",
      "apps/platform/lib/platform/org/tenants_summary.ex" => "meetings_summary",
      "apps/platform/lib/platform/files/cataloger.ex" => "file_cards",
      "apps/platform/lib/platform/tasks/stacks/dep_inference/anthropic_adapter.ex" =>
        "stack_dependency_inference",
      "apps/platform/lib/platform/mail/triage/classifier.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/platform/mail/triage/drafter.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/platform/feedback/classifier.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/platform/experiments/labeler.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/platform/ux/friction_watch.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/platform/security/llm_enrichment.ex" => "agent_assignee_toolless_chat",
      "apps/social/lib/platform/social/composer.ex" => "agent_assignee_toolless_chat",
      "apps/social/lib/platform/social/weekly_note_sweep.ex" => "agent_assignee_toolless_chat",
      "apps/platform/lib/mix/tasks/platform.intent_eval.prelabel.ex" => "operator_eval_tools",
      "apps/platform/lib/platform/meetings/intent_eval/harness.ex" => "operator_eval_tools",
      "apps/platform/lib/platform/meetings/open_question_pilot/runner.ex" => "operator_eval_tools"
    }

    test "every provider-adapter, resolver and api_key_env caller under apps/*/lib has an owner" do
      owners =
        Features.keys() ++ Enum.map(Features.excluded(), & &1.key) ++ ~w(providers registry)

      for {file, owner} <- @callers do
        assert owner in owners,
               "#{file} is owned by #{owner}, which is neither registered nor excluded"
      end

      found = code_callers()

      unlisted = found -- Map.keys(@callers)

      assert unlisted == [],
             "new provider, resolver or api_key_env callers under apps/*/lib belong to no registry feature, " <>
               "Features.@excluded entry, or the providers: #{inspect(unlisted)}. " <>
               "Add the feature to the registry or an @excluded entry with its reason."

      stale = Map.keys(@callers) -- found
      assert stale == [], "listed callers no longer call a provider: #{inspect(stale)}"
    end
  end

  # A provider adapter by name, an `api_key_env` read, or a resolver call
  # that yields an adapter or a key. `import` / `alias ..., as:` of the
  # resolver count too, so a renamed call cannot slip past.
  @caller_pattern ~r/Providers\.(Anthropic|OpenAI|Ollama)\b|Providers\.\{|api_key_env|ModelResolver\.(adapter|credentials|call_credentials|env_credentials|read_key)\b|import\s+Platform\.AI\.ModelResolver\b|alias\s+Platform\.AI\.ModelResolver\s*,\s*as:/

  # mix test runs in apps/platform; the umbrella root is two levels up.
  defp code_callers do
    root = Path.expand("../..", File.cwd!())

    root
    |> Path.join("apps/*/lib/**/*.{ex,exs}")
    |> Path.wildcard()
    |> Enum.filter(&code_match?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  # A match on a line of code: not a comment, not inside a heredoc.
  defp code_match?(path) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.reduce_while(false, fn line, in_heredoc ->
      quotes = length(:binary.matches(line, ~s(""")))
      trimmed = String.trim_leading(line)

      cond do
        not in_heredoc and String.starts_with?(trimmed, "#") ->
          {:cont, false}

        quotes > 0 ->
          {:cont, if(rem(quotes, 2) == 1, do: not in_heredoc, else: in_heredoc)}

        in_heredoc ->
          {:cont, true}

        Regex.match?(@caller_pattern, line) ->
          {:halt, :match}

        true ->
          {:cont, false}
      end
    end)
    |> Kernel.==(:match)
  end
end

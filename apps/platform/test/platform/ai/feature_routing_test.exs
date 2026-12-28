defmodule Platform.AI.FeatureRoutingTest do
  @moduledoc """
  Task 01a2b8da stage 2: every install-level AI feature takes its provider,
  model, base_url and key from `Platform.AI.ModelResolver`, on the next
  call, with no restart.

  Every assertion about a call is made on what a `Req.Test` stub behind the
  REAL adapter received (host, path, model, Authorization), because the
  adapter boundary is where a key or a destination could go wrong.
  `OLLAMA_BASE_URL` is a trap host in every test: the Ollama adapter falls
  back to it when a caller drops `base_url`, and a request to it fails the
  test.

  async: false - app env, OS env and the adapters' Req clients are global.
  """
  use Platform.DataCase, async: false

  import Platform.InstallModelsFixtures
  import Platform.TenancyFixtures
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.ModelResolver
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
  alias Platform.Vault.Shared

  @ollama __MODULE__.OllamaStub
  @anthropic __MODULE__.AnthropicStub
  @openai __MODULE__.OpenAIStub

  @trap "http://trap.invalid:9/v1"
  @row_url "http://row-endpoint.test:8080/v1"
  @row_host "row-endpoint.test"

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
    :file_cards
  ]

  setup do
    saved = Map.new(@app_keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:platform, k, v)
        {k, :error} -> Application.delete_env(:platform, k)
      end)

      ContextSummaryCache.clear()
    end)

    # No env provider anywhere unless a test sets one.
    for k <- [
          :chat_composer_suggest,
          :chat_composer_suggest_provider,
          :meetings_intent_model,
          :meetings_intent_provider,
          :design_evaluator_model,
          :design_evaluator_provider,
          :chat_context_summary,
          :chat_context_summary_provider
        ],
        do: Application.delete_env(:platform, k)

    Application.put_env(:platform, :meetings_summary, %{provider: :none})
    Application.put_env(:platform, :file_cards, %{provider: :none})
    ContextSummaryCache.clear()

    put_os_env("OLLAMA_BASE_URL", @trap)
    stub_all(self())
    %{admin: admin!()}
  end

  # ── Stubs: every adapter records what it was sent ────────────────────

  defp stub_all(pid, reply \\ "ok") do
    for {name, key} <- [
          {@ollama, :ollama_req_client},
          {@anthropic, :anthropic_req_client},
          {@openai, :openai_req_client}
        ] do
      put_app_env(key, Req.new(plug: {Req.Test, name}, retry: false))

      Req.Test.stub(name, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        send(
          pid,
          {:called, name,
           %{
             host: conn.host,
             port: conn.port,
             path: conn.request_path,
             auth: Plug.Conn.get_req_header(conn, "authorization"),
             api_key: Plug.Conn.get_req_header(conn, "x-api-key"),
             body: Jason.decode!(raw)
           }}
        )

        reply_for(conn, name, reply)
      end)
    end
  end

  defp reply_for(conn, @anthropic, text) do
    Req.Test.json(conn, %{
      "model" => "claude-test",
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    })
  end

  defp reply_for(conn, _name, text) do
    Req.Test.json(conn, %{
      "model" => "stub-model",
      "choices" => [%{"message" => %{"content" => text}, "finish_reason" => "stop"}]
    })
  end

  defp refute_any_call do
    refute_received {:called, _, _}
  end

  # A saved, verified-looking choice with the feature's grant on its key,
  # as `InstallModels.put/4` leaves it (fingerprint included).
  defp choose!(feature, attrs) do
    row = raw_row!(feature, attrs)

    case attrs[:credential_id] do
      nil -> :ok
      id -> :ok = Shared.grant_system(admin!(), id, Features.principal(feature))
    end

    row
  end

  defp compat_row!(feature, key) do
    secret = shared_secret!(key)

    choose!(feature, %{
      provider: "openai_compatible",
      model: "row-model",
      base_url: @row_url,
      credential_id: secret.id
    })

    secret
  end

  defp fresh_key, do: "sk-row-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # ── Entry points, one per feature ────────────────────────────────────

  defp channel_with_messages! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        name: "Robin #{n}",
        email: "routing-#{n}@example.com",
        oidc_sub: "sub-routing-#{n}"
      })

    {:ok, space} = Chat.create_space(%{name: "route-#{n}", slug: "route-#{n}", kind: "channel"})
    viewer = participant!(space.id, "user", user.id, user.name)
    other = participant!(space.id, "user", Ecto.UUID.generate(), "Sam #{n}")
    %{user: user, space: space, viewer: viewer, other: other}
  end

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

  defp run_feature("composer_suggest") do
    c = channel_with_messages!()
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
          room_id: "room-routing",
          route: route
        })

      other ->
        other
    end
  end

  defp run_feature("design_evaluator"), do: Evaluator.grade("<main>hello</main>", "home")

  defp run_feature("chat_context_summary") do
    c = channel_with_messages!()
    n = System.unique_integer([:positive])

    agent =
      Repo.insert!(%Platform.Agents.Agent{
        name: "Route Agent #{n}",
        slug: "route-agent-#{n}",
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
        name: "Routing cards #{System.unique_integer([:positive])}",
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

  # An env provider that WOULD send somewhere, for the "off wins" test.
  defp env_on!("composer_suggest"),
    do: put_app_env(:chat_composer_suggest, %{provider: :ollama, base_url: @trap, model: "env-m"})

  defp env_on!("meetings_intent"),
    do: put_app_env(:meetings_intent_model, %{provider: :ollama, base_url: @trap, model: "env-m"})

  defp env_on!("design_evaluator") do
    put_os_env("ROUTING_ENV_EVAL_KEY", "env-dummy-eval")

    put_app_env(:design_evaluator_model, %{
      provider: :openai,
      model: "env-m",
      api_key_env: "ROUTING_ENV_EVAL_KEY"
    })
  end

  defp env_on!("chat_context_summary"),
    do: put_app_env(:chat_context_summary, %{provider: :ollama, base_url: @trap, model: "env-m"})

  defp env_on!("meetings_summary"),
    do: put_app_env(:meetings_summary, %{provider: :ollama, base_url: @trap, model: "env-m"})

  defp env_on!("file_cards") do
    put_app_env(:file_cards, %{
      provider: :ollama,
      base_url: @trap,
      model: "env-m",
      api_key_env: nil,
      max_tokens: 700,
      temperature: 0.2
    })
  end

  @compat_features ~w(composer_suggest meetings_intent chat_context_summary meetings_summary file_cards)

  # ── (1) the next call carries the row ────────────────────────────────

  describe "(1) a saved OpenAI-compatible row takes effect on the next call" do
    for feature <- @compat_features do
      test "#{feature}: row's base_url, model and key; the trap gets nothing" do
        feature = unquote(feature)
        key = fresh_key()
        if feature == "meetings_intent", do: assign_intent!()

        compat_row!(feature, key)
        _ = run_feature(feature)

        assert_received {:called, @ollama, req}
        assert req.host == @row_host, "went to #{req.host}, not the row's endpoint"
        assert req.port == 8080
        assert req.path == "/v1/chat/completions"
        assert req.body["model"] == "row-model"
        assert req.auth == ["Bearer " <> key]
        refute_any_call()
      end
    end

    test "design_evaluator (OpenAI only): row's model and key" do
      key = fresh_key()
      secret = shared_secret!(key)

      choose!("design_evaluator", %{
        provider: "openai",
        model: "row-grader",
        credential_id: secret.id
      })

      _ = run_feature("design_evaluator")

      assert_received {:called, @openai, req}
      assert req.body["model"] == "row-grader"
      assert req.auth == ["Bearer " <> key]
      refute_any_call()
    end

    test "no restart: the same VM switches from the env provider to the row" do
      put_os_env("ROUTING_COMPOSER_KEY", "env-dummy-composer")

      put_app_env(:chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: "ROUTING_COMPOSER_KEY"
      })

      _ = run_feature("composer_suggest")
      assert_received {:called, @anthropic, before}
      assert before.api_key == ["env-dummy-composer"]

      key = fresh_key()
      compat_row!("composer_suggest", key)
      ContextSummaryCache.clear()
      _ = run_feature("composer_suggest")

      assert_received {:called, @ollama, req}
      assert req.host == @row_host
      assert req.auth == ["Bearer " <> key]
      refute_any_call()
    end
  end

  # ── (2) nothing configured: off, no call ─────────────────────────────

  describe "(2) no row and no env: the feature is off and makes no adapter call" do
    for feature <- Features.keys() do
      test "#{feature}" do
        feature = unquote(feature)
        if feature == "meetings_intent", do: assign_intent!()

        result = run_feature(feature)

        assert match?({:error, _}, result) or result == :ok or match?({:ok, :skipped}, result),
               "unexpected #{inspect(result)}"

        refute_any_call()
      end
    end

    test "composer stays off even with a readable meetings_intent row and ANTHROPIC_API_KEY" do
      put_os_env("ANTHROPIC_API_KEY", "env-dummy-anthropic")
      put_os_env("OPENAI_API_KEY", "env-dummy-openai")
      intent = shared_secret!(fresh_key())

      choose!("meetings_intent", %{provider: "anthropic", credential_id: intent.id})
      assert ModelResolver.usable?("meetings_intent")

      refute ComposerSuggest.enabled?()
      assert {:error, :not_configured} = run_feature("composer_suggest")
      refute_any_call()
    end
  end

  # ── (3) off beats the environment ────────────────────────────────────

  describe "(3) 'off' overrides the env provider" do
    for feature <- Features.keys() do
      test "#{feature}" do
        feature = unquote(feature)
        if feature == "meetings_intent", do: assign_intent!()
        env_on!(feature)
        choose!(feature, %{provider: "off"})

        _ = run_feature(feature)
        refute_any_call()
      end
    end
  end

  # ── (4) the row's provider wins over an experiment payload ───────────

  describe "(4) a promoted default naming another provider" do
    test "chat_context_summary: :arm_provider_conflict and no call to anyone" do
      compat_row!("chat_context_summary", fresh_key())
      promote!("chat.context_summary", %{"provider" => "anthropic", "model" => "claude-x"})

      assert {:error, :arm_provider_conflict} = run_feature("chat_context_summary")
      refute_any_call()
    end

    test "chat_context_summary positive control: a same-provider default runs on the row" do
      key = fresh_key()
      compat_row!("chat_context_summary", key)
      promote!("chat.context_summary", %{"provider" => "ollama", "model" => "arm-model"})

      assert {:ok, _} = run_feature("chat_context_summary")
      assert_received {:called, @ollama, req}
      assert req.host == @row_host
      assert req.body["model"] == "row-model"
      assert req.auth == ["Bearer " <> key]
    end

    test "with no row, the arm's provider is used exactly as before" do
      put_os_env("ROUTING_CTX_KEY", "env-dummy-ctx")

      put_app_env(:chat_context_summary, %{
        provider: :openai,
        model: "env-m",
        api_key_env: "ROUTING_CTX_KEY"
      })

      # The seam records what the env path hands the adapter.
      Platform.Test.ChatContextSummaryStub.install!(
        fn _c, _m, _o -> {:ok, %{content: "ok"}} end,
        %{
          provider: :openai,
          model: "env-m",
          api_key_env: "ROUTING_CTX_KEY"
        }
      )

      promote!("chat.context_summary", %{"provider" => "anthropic", "model" => "claude-arm"})
      _ = run_feature("chat_context_summary")

      # Today's arm rule, unchanged: the arm's provider with that
      # provider's default credentials (the platform Vault slug).
      assert_received {:context_summary_stub_called, %{credential_slug: "anthropic"}, _m, opts}
      assert opts[:model] == "claude-arm"
    end
  end

  # ── (5) the composer gate never decrypts ─────────────────────────────

  test "(5) the composer enabled? gate writes no Vault access-log row" do
    compat_row!("composer_suggest", fresh_key())
    before = access_log_count()

    for _ <- 1..5, do: assert(ComposerSuggest.enabled?())

    assert access_log_count() == before
  end

  # ── Moore 1: key and address from the same saved choice ──────────────

  describe "key and address come from one saved choice" do
    test "a save between reading the override and reading the key gives :choice_changed" do
      first = shared_secret!(fresh_key())

      row =
        choose!("composer_suggest", %{
          provider: "openai_compatible",
          model: "row-model",
          base_url: @row_url,
          credential_id: first.id
        })

      seen = ModelResolver.override("composer_suggest")
      assert %{api_key: _} = ModelResolver.credentials("composer_suggest", seen)

      # An admin re-points the feature at a different server.
      attrs = %{
        provider: "openai_compatible",
        base_url: "http://other.test/v1",
        model: "row-model",
        credential_id: first.id
      }

      row
      |> Platform.AI.InstallModels.Setting.changeset(
        Map.put(attrs, :verified_fingerprint, fingerprint_of(attrs))
      )
      |> Repo.update!()

      assert ModelResolver.credentials("composer_suggest", seen) == {:error, :choice_changed}
    end

    test "a deleted row gives :choice_changed, never the old key" do
      row =
        choose!("composer_suggest", %{
          provider: "anthropic",
          credential_id: shared_secret!(fresh_key()).id
        })

      seen = ModelResolver.override("composer_suggest")
      Repo.delete!(row)
      assert ModelResolver.credentials("composer_suggest", seen) == {:error, :choice_changed}
    end
  end

  # ── Moore 2: a deleted key means off ─────────────────────────────────

  test "a deleted vault secret turns an OpenAI-compatible choice off, not keyless", %{
    admin: admin
  } do
    key = fresh_key()
    secret = shared_secret!(key)

    attrs = %{
      "provider" => "openai_compatible",
      "model" => "row-model",
      "base_url" => @row_url,
      "credential_id" => secret.id
    }

    attrs = verified!(admin, "composer_suggest", attrs)
    assert_received {:called, @ollama, _verify_call}

    {:ok, _} =
      InstallModels.put(
        admin,
        "composer_suggest",
        attrs,
        Destination.recipient("composer_suggest", attrs)
      )

    assert ModelResolver.usable?("composer_suggest")

    {:ok, _} = Shared.revoke(admin, secret.slug)

    # on_delete: nilify left credential_id nil: the row now LOOKS keyless.
    assert %{credential_id: nil} = ModelResolver.row("composer_suggest")
    refute ModelResolver.usable?("composer_suggest")

    {:ok, entries} = InstallModels.list(admin)
    assert Enum.find(entries, &(&1.key == "composer_suggest")).status == :needs_key

    assert {:error, _} = run_feature("composer_suggest")
    refute_any_call()
  end

  # ── Moore 3: the Test sends what the feature sends ───────────────────

  describe "the Test button and the feature send the same request settings" do
    test "composer on Anthropic: same max_tokens, thinking switch and sampling", %{admin: admin} do
      secret = shared_secret!(fresh_key())
      attrs = %{"provider" => "anthropic", "credential_id" => secret.id}

      {:ok, %{token: token}} = InstallModels.verify(admin, "composer_suggest", attrs)
      assert_received {:called, @anthropic, verify_req}

      attrs = Map.put(attrs, "verify_token", token)

      {:ok, _} =
        InstallModels.put(
          admin,
          "composer_suggest",
          attrs,
          Destination.recipient("composer_suggest", attrs)
        )

      _ = run_feature("composer_suggest")
      assert_received {:called, @anthropic, feature_req}

      settings = ~w(model max_tokens thinking output_config temperature top_p top_k)

      assert Map.take(verify_req.body, settings) == Map.take(feature_req.body, settings)
      assert feature_req.body["max_tokens"] == 256
      assert feature_req.body["thinking"] == %{"type" => "disabled"}
      refute Map.has_key?(feature_req.body, "temperature")
    end

    test "intent on an OpenAI-compatible endpoint: same max_tokens and temperature", %{
      admin: admin
    } do
      assign_intent!()
      secret = shared_secret!(fresh_key())

      attrs = %{
        "provider" => "openai_compatible",
        "model" => "row-model",
        "base_url" => @row_url,
        "credential_id" => secret.id
      }

      {:ok, %{token: token}} = InstallModels.verify(admin, "meetings_intent", attrs)
      assert_received {:called, @ollama, verify_req}
      attrs = Map.put(attrs, "verify_token", token)

      {:ok, _} =
        InstallModels.put(
          admin,
          "meetings_intent",
          attrs,
          Destination.recipient("meetings_intent", attrs)
        )

      _ = run_feature("meetings_intent")
      assert_received {:called, @ollama, feature_req}

      settings = ~w(model max_tokens temperature think chat_template_kwargs)
      assert Map.take(verify_req.body, settings) == Map.take(feature_req.body, settings)
      assert feature_req.body["max_tokens"] == 1024
    end

    test "a reply with no text fails the Test as :empty_reply", %{admin: admin} do
      stub_all(self(), "")

      attrs = %{
        "provider" => "openai_compatible",
        "model" => "row-model",
        "base_url" => @row_url,
        "credential_id" => nil
      }

      assert InstallModels.verify(admin, "composer_suggest", attrs) == {:error, :empty_reply}
      assert InstallModels.reason_text(:empty_reply) =~ "no text"
    end
  end

  # ── list/1's server default ignores the row ──────────────────────────

  test "with a saved row, list/1 still reports the server default from the env", %{
    admin: admin
  } do
    put_app_env(:meetings_summary, %{provider: :ollama, base_url: @trap, model: "env-m"})
    compat_row!("meetings_summary", fresh_key())

    {:ok, entries} = InstallModels.list(admin)
    entry = Enum.find(entries, &(&1.key == "meetings_summary"))

    assert entry.source == :settings
    assert entry.provider == "openai_compatible"
    assert entry.base_url == @row_url

    assert entry.server_default.provider == "openai_compatible"
    assert entry.server_default.base_url == @trap
    assert entry.server_default.model == "env-m"
    assert entry.server_default.source == :environment
  end

  # ── A control snapshot never pins a saved page choice (Moore, stage 3) ─

  describe "a control snapshotted while a page choice is saved" do
    @env_url "http://env-endpoint.test:7000/v1"

    defp env_ollama_ctx! do
      put_app_env(:chat_context_summary, %{
        provider: :ollama,
        base_url: @env_url,
        model: "env-model"
      })
    end

    defp anthropic_row!(feature) do
      secret = shared_secret!(fresh_key())
      choose!(feature, %{provider: "anthropic", model: "claude-row", credential_id: secret.id})
      secret
    end

    defp snapshot_and_promote!(surface) do
      {:ok, payload} = Platform.Experiments.Surfaces.get(surface).control_payload(surface, [])
      promote!(surface, payload)
      payload
    end

    test "save Anthropic, snapshot, Use server default: the call goes to the env default, none to Anthropic",
         %{admin: admin} do
      env_ollama_ctx!()
      anthropic_row!("chat_context_summary")

      payload = snapshot_and_promote!("chat.context_summary")
      refute Map.has_key?(payload, "provider")
      refute Map.has_key?(payload, "model")

      assert {:ok, _} = InstallModels.clear(admin, "chat_context_summary")

      assert {:ok, _} = run_feature("chat_context_summary")
      assert_received {:called, @ollama, req}
      assert req.host == "env-endpoint.test"
      assert req.body["model"] == "env-model"
      refute_received {:called, @anthropic, _}
    end

    test "save Anthropic, snapshot, then a new choice: the new choice runs, no conflict" do
      env_ollama_ctx!()
      anthropic_row!("chat_context_summary")
      snapshot_and_promote!("chat.context_summary")

      Repo.delete_all(Platform.AI.InstallModels.Setting)
      key = fresh_key()
      compat_row!("chat_context_summary", key)

      assert {:ok, _} = run_feature("chat_context_summary")
      assert_received {:called, @ollama, req}
      assert req.host == @row_host
      assert req.body["model"] == "row-model"
      refute_received {:called, @anthropic, _}
    end

    test "with no saved choice the control still snapshots the env provider and model" do
      env_ollama_ctx!()

      assert {:ok, %{"provider" => "ollama", "model" => "env-model"}} =
               Platform.Experiments.Surfaces.ChatContextSummary.control_payload(
                 "chat.context_summary",
                 []
               )
    end
  end

  # ── Backfill disclosure ──────────────────────────────────────────────

  describe "mix platform.backfill_file_cards names the recipient first" do
    setup do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      :ok
    end

    defp run_backfill(args) do
      Mix.Task.reenable("platform.backfill_file_cards")
      Mix.Tasks.Platform.BackfillFileCards.run(args)
    end

    test "dry run, saved OpenAI-compatible row: the page's own sentence comes first" do
      compat_row!("file_cards", fresh_key())
      run_backfill([])

      expected =
        Destination.disclosure("file_cards", %{
          "provider" => "openai_compatible",
          "base_url" => @row_url
        })

      assert expected =~ "the server at row-endpoint.test:8080"
      assert_received {:mix_shell, :info, [^expected]}
      refute_any_call()
    end

    test "dry run, no provider anywhere: exactly 'No file will be sent.'" do
      run_backfill(["--dry-run"])
      assert_received {:mix_shell, :info, ["No file will be sent."]}
      refute_any_call()
    end

    test "dry run, saved Off row: exactly 'No file will be sent.'" do
      raw_row!("file_cards", %{provider: "off"})
      run_backfill(["--dry-run"])
      assert_received {:mix_shell, :info, ["No file will be sent."]}
    end

    test "dry run, env default: the env destination" do
      put_os_env("ROUTING_CARDS_KEY", "env-dummy-cards")

      put_app_env(:file_cards, %{
        provider: :anthropic,
        model: nil,
        base_url: nil,
        api_key_env: "ROUTING_CARDS_KEY",
        max_tokens: 700,
        temperature: 0.2
      })

      run_backfill(["--dry-run"])
      expected = Destination.disclosure("file_cards", %{"provider" => "anthropic"})
      assert expected =~ "api.anthropic.com"
      assert_received {:mix_shell, :info, [^expected]}
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────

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

  # The install model serves intent only for an assigned agent with no
  # endpoint of its own (intent_model.ex route/1); `run_feature/1` builds
  # such an agent struct directly, so no role assignment is needed for the
  # route. Kept as a named step so each intent case says what it relies on.
  defp assign_intent!, do: :ok
end

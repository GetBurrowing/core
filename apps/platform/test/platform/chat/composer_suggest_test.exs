defmodule Platform.Chat.ComposerSuggestTest do
  @moduledoc """
  Task 01a2b499: `Platform.Chat.ComposerSuggest`, the composer's
  next-message suggestion. The provider is a Mox mock installed through
  `:chat_composer_suggest_provider`; scope assertions are made on what the
  MOCK received, because the provider is the boundary the viewer's grant
  must not be crossed at.

  `async: false`: the provider seam and the config are app env, and the mock
  runs in global mode.
  """

  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.ComposerSuggest
  alias Platform.Chat.ComposerSuggest.Config
  alias Platform.Chat.ComposerSuggest.Throttle
  alias Platform.Chat.ContextSummaryCache
  alias Platform.Tasks

  Mox.defmock(Platform.Chat.ComposerSuggestProviderMock,
    for: Platform.Agents.Providers.Provider
  )

  @mock Platform.Chat.ComposerSuggestProviderMock
  @key_env "COMPOSER_SUGGEST_TEST_KEY"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_provider = Application.get_env(:platform, :chat_composer_suggest_provider)
    prev_config = Application.get_env(:platform, :chat_composer_suggest)
    ContextSummaryCache.clear()
    System.put_env(@key_env, "test-key-not-real")

    on_exit(fn ->
      System.delete_env(@key_env)
      restore(:chat_composer_suggest_provider, prev_provider)
      restore(:chat_composer_suggest, prev_config)
      ContextSummaryCache.clear()
    end)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        name: "Robin #{n}",
        email: "suggest-#{n}@example.com",
        oidc_sub: "sub-suggest-#{n}"
      })

    {:ok, space} =
      Chat.create_space(%{
        name: "launch-#{n}",
        slug: "launch-#{n}",
        kind: "channel",
        topic: "Shipping the spring release"
      })

    viewer = participant!(space.id, user.id, user.name)
    other = participant!(space.id, Ecto.UUID.generate(), "Sam #{n}")

    %{user: user, space: space, viewer: viewer, other: other}
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  defp configure!(extra \\ %{}) do
    Application.put_env(:platform, :chat_composer_suggest_provider, @mock)

    Application.put_env(
      :platform,
      :chat_composer_suggest,
      Map.merge(%{provider: :anthropic, api_key_env: @key_env}, extra)
    )
  end

  defp participant!(space_id, user_id, name, extra \\ %{}) do
    {:ok, p} =
      Chat.add_participant(
        space_id,
        Map.merge(
          %{
            participant_type: "user",
            participant_id: user_id,
            display_name: name,
            joined_at: DateTime.utc_now()
          },
          extra
        )
      )

    p
  end

  defp post!(space_id, participant_id, content, opts \\ []) do
    {:ok, m} =
      Chat.post_message(%{
        space_id: space_id,
        thread_id: Keyword.get(opts, :thread_id),
        participant_id: participant_id,
        content_type: "text",
        content: content
      })

    m
  end

  defp user_prompt(messages) do
    [%{role: "user", content: content}] = messages
    content
  end

  describe "the off path" do
    test "with no provider configured: {:error, :not_configured} and no provider call", ctx do
      Application.put_env(:platform, :chat_composer_suggest_provider, @mock)
      Application.delete_env(:platform, :chat_composer_suggest)
      post!(ctx.space.id, ctx.other.id, "Can you take the release notes?")

      refute Config.enabled?()
      refute ComposerSuggest.enabled?()
      # verify_on_exit! fails the test if the mock is called with no expectation.
      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) ==
               {:error, :not_configured}
    end

    test "an unknown provider string reads as off", ctx do
      Application.put_env(:platform, :chat_composer_suggest_provider, @mock)
      Application.put_env(:platform, :chat_composer_suggest, %{"provider" => "mystery"})
      post!(ctx.space.id, ctx.other.id, "Anyone around?")

      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) ==
               {:error, :not_configured}
    end

    test "configured: enabled?/0 is true (positive control for the two above)" do
      configure!()
      assert ComposerSuggest.enabled?()
    end

    test "anthropic or openai without a key is off: no Vault fallback, no provider call", ctx do
      post!(ctx.space.id, ctx.other.id, "Can you take the release notes?")

      for provider <- [:anthropic, :openai] do
        # The env var is named but unset, then not named at all, then blank.
        configure!(%{provider: provider, api_key_env: "COMPOSER_SUGGEST_UNSET_#{provider}"})
        refute ComposerSuggest.enabled?()

        assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) ==
                 {:error, :not_configured}

        configure!(%{provider: provider, api_key_env: nil})
        refute ComposerSuggest.enabled?()

        System.put_env("COMPOSER_SUGGEST_BLANK_KEY", "  ")
        configure!(%{provider: provider, api_key_env: "COMPOSER_SUGGEST_BLANK_KEY"})
        refute ComposerSuggest.enabled?()
        System.delete_env("COMPOSER_SUGGEST_BLANK_KEY")
      end
    end

    test "ollama needs no key" do
      configure!(%{provider: :ollama, api_key_env: nil})
      assert ComposerSuggest.enabled?()
    end

    test "the key is sent as api_key, and nothing names a Vault credential", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "Ready?")

      expect(@mock, :chat, fn creds, _m, _o ->
        assert creds == %{api_key: "test-key-not-real"}
        {:ok, %{content: "Ready."}}
      end)

      assert {:ok, _} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
    end
  end

  describe "suggest/4" do
    test "calls the provider once with the small default model and returns the shaped line",
         ctx do
      configure!()
      post!(ctx.space.id, ctx.viewer.id, "I'll look at the build tonight.")

      last =
        post!(ctx.space.id, ctx.other.id, "@[#{ctx.user.name}] can you take the release notes?")

      expect(@mock, :chat, fn _creds, messages, opts ->
        assert opts[:model] == "claude-haiku-5-5"
        assert opts[:system] == ComposerSuggest.system_prompt()
        refute Keyword.has_key?(opts, :tools)
        assert user_prompt(messages) =~ "can you take the release notes?"
        {:ok, %{content: "\"Sure, I'll draft them by noon @[Sam]\"\nextra line"}}
      end)

      assert {:ok, %{text: text, key: key}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)

      assert text == "Sure, I'll draft them by noon @Sam"
      assert key == last.id
    end

    test "a configured model wins over the default", ctx do
      configure!(%{model: "my-small-model"})
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      expect(@mock, :chat, fn _c, _m, opts ->
        assert opts[:model] == "my-small-model"
        {:ok, %{content: "Yes, shipping now."}}
      end)

      assert {:ok, %{text: "Yes, shipping now."}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
    end

    test "caches per {user, space, last message}; a new message asks again", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "First question?")

      expect(@mock, :chat, 1, fn _c, _m, _o -> {:ok, %{content: "First answer."}} end)

      assert {:ok, %{text: "First answer."}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)

      # Same key: served from the cache, the mock (expect 1) is not called again.
      assert {:ok, %{text: "First answer."}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)

      verify!(@mock)

      post!(ctx.space.id, ctx.other.id, "Second question?")
      expect(@mock, :chat, 1, fn _c, _m, _o -> {:ok, %{content: "Second answer."}} end)

      assert {:ok, %{text: "Second answer."}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
    end

    test "the cache is per user: another member of the space gets their own call", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "Who's on call?")

      n = System.unique_integer([:positive])

      other_user =
        Repo.insert!(%User{
          name: "Kit #{n}",
          email: "suggest-kit-#{n}@example.com",
          oidc_sub: "sub-suggest-kit-#{n}"
        })

      other_viewer = participant!(ctx.space.id, other_user.id, other_user.name)

      expect(@mock, :chat, 2, fn _c, _m, _o -> {:ok, %{content: "Me."}} end)

      assert {:ok, _} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
      assert {:ok, _} = ComposerSuggest.suggest(ctx.space, other_viewer, other_user)
    end

    test "no suggestion right after the viewer's own message", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "Done?")
      post!(ctx.space.id, ctx.viewer.id, "Yes, merged.")

      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) == {:error, :own_turn}
    end

    test "an empty space has nothing to suggest from", ctx do
      configure!()
      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) == {:error, :no_history}
    end

    test "NONE from the model is no suggestion, and it is not cached", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "fyi the office is closed friday")

      expect(@mock, :chat, 2, fn _c, _m, _o -> {:ok, %{content: "NONE"}} end)

      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) == {:error, :no_suggestion}
      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) == {:error, :no_suggestion}
    end

    test "a provider error is returned, never raised", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "ping?")

      expect(@mock, :chat, fn _c, _m, _o -> {:error, :timeout} end)
      assert ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) == {:error, :timeout}
    end

    test "a participant row from another space is refused before any read", ctx do
      configure!()

      {:ok, elsewhere} =
        Chat.create_space(%{name: "x", slug: "x-#{ctx.space.id}", kind: "channel"})

      foreign = participant!(elsewhere.id, ctx.user.id, ctx.user.name)

      assert ComposerSuggest.suggest(ctx.space, foreign, ctx.user) == {:error, :not_a_participant}
      assert ComposerSuggest.suggest(ctx.space, nil, ctx.user) == {:error, :not_a_participant}
    end
  end

  describe "direct conversations" do
    test "a DM with another human: no read, no provider call", ctx do
      configure!()

      {:ok, dm} =
        Chat.create_space(%{slug: "dm-#{ctx.space.id}", kind: "dm", is_direct: true})

      me = participant!(dm.id, ctx.user.id, ctx.user.name)
      them = participant!(dm.id, Ecto.UUID.generate(), "Another Person")
      post!(dm.id, them.id, "Private: can you call me?")

      refute ComposerSuggest.allowed_space?(dm, ctx.user.id)
      # verify_on_exit!: the mock has no expectation, so a call would fail.
      assert ComposerSuggest.suggest(dm, me, ctx.user) == {:error, :direct_conversation}
    end

    test "a group DM with another human: no provider call", ctx do
      configure!()
      {:ok, group} = Chat.create_space(%{slug: "grp-#{ctx.space.id}", kind: "group"})
      me = participant!(group.id, ctx.user.id, ctx.user.name)
      them = participant!(group.id, Ecto.UUID.generate(), "Another Person")
      post!(group.id, them.id, "Group question?")

      assert ComposerSuggest.suggest(group, me, ctx.user) == {:error, :direct_conversation}
    end

    test "a DM between the person and an agent only stays allowed", ctx do
      configure!()

      {:ok, dm} =
        Chat.create_space(%{slug: "dma-#{ctx.space.id}", kind: "dm", is_direct: true})

      me = participant!(dm.id, ctx.user.id, ctx.user.name)

      agent =
        Repo.insert!(%Platform.Agents.Agent{
          name: "Helper",
          slug: "helper-#{System.unique_integer([:positive])}",
          status: "active"
        })

      {:ok, bot} =
        Chat.add_participant(dm.id, %{
          participant_type: "agent",
          participant_id: agent.id,
          display_name: "Helper",
          joined_at: DateTime.utc_now()
        })

      post!(dm.id, bot.id, "Want me to draft the summary?")

      assert ComposerSuggest.allowed_space?(dm, ctx.user.id)
      expect(@mock, :chat, fn _c, _m, _o -> {:ok, %{content: "Yes please."}} end)
      assert {:ok, %{text: "Yes please."}} = ComposerSuggest.suggest(dm, me, ctx.user)
    end

    test "a channel is allowed whoever is in it (positive control)", ctx do
      assert ComposerSuggest.allowed_space?(ctx.space, ctx.user.id)
    end
  end

  describe "provider error logging" do
    test "logs the error kind and status only, never the prompt or the response body", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "PROMPT-SENTINEL can you look?")

      expect(@mock, :chat, fn _c, _m, _o ->
        {:error, {:auth_error, 401, %{"error" => "BODY-SENTINEL invalid key"}}}
      end)

      log =
        capture_log([metadata: [:composer_suggest_error, :http_status]], fn ->
          assert {:error, _} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
        end)

      assert log =~ "[ComposerSuggest] provider call failed kind=auth_error status=401"
      assert log =~ "composer_suggest_error=auth_error"
      assert log =~ "http_status=401"
      refute log =~ "BODY-SENTINEL"
      refute log =~ "PROMPT-SENTINEL"
      refute log =~ "test-key-not-real"
    end

    test "error_kind/1 keeps tags and statuses only" do
      assert ComposerSuggest.error_kind(:timeout) == {"timeout", nil}
      assert ComposerSuggest.error_kind({:rate_limited, "5", "body"}) == {"rate_limited", 429}
      assert ComposerSuggest.error_kind({:api_error, 500, "body"}) == {"api_error", 500}

      assert ComposerSuggest.error_kind({:request_failed, %Req.TransportError{reason: :timeout}}) ==
               {"request_failed:timeout", nil}

      assert ComposerSuggest.error_kind("free text") == {"unknown", nil}
    end
  end

  describe "Claude 5 models (Haiku 5.5 400 fix)" do
    test "anthropic calls pass think: false and max_tokens 256; temperature left to the adapter",
         ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      expect(@mock, :chat, fn _c, _m, opts ->
        assert opts[:think] == false
        assert opts[:max_tokens] == 256
        {:ok, %{content: "Yes."}}
      end)

      assert {:ok, %{text: "Yes."}} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
    end

    test "openai calls carry no think option", ctx do
      configure!(%{provider: :openai})
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      expect(@mock, :chat, fn _c, _m, opts ->
        refute Keyword.has_key?(opts, :think)
        assert opts[:temperature] == 0.3
        {:ok, %{content: "Yes."}}
      end)

      assert {:ok, _} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
    end

    test "max_tokens spent before any text is a clean :no_suggestion, not cached", ctx do
      configure!()
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      expect(@mock, :chat, 2, fn _c, _m, _o ->
        {:ok, %{content: "", stop_reason: "max_tokens"}}
      end)

      capture_log(fn ->
        assert {:error, :no_suggestion} =
                 ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)

        assert {:error, :no_suggestion} =
                 ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
      end)
    end
  end

  # Task 01a2bd72: a reply cut at max_tokens WITH text keeps only its
  # complete sentences; with none it is no suggestion at all.
  describe "max_tokens with text" do
    defp suggest_with(ctx, reply) do
      configure!()
      ContextSummaryCache.clear()
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")
      expect(@mock, :chat, fn _c, _m, _o -> {:ok, reply} end)

      {result, _log} =
        with_log(fn -> ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user) end)

      result
    end

    test "binary content keeps the complete sentences", ctx do
      assert {:ok, %{text: "Sure, done."}} =
               suggest_with(ctx, %{
                 content: "Sure, done. I'll check the rel",
                 stop_reason: "max_tokens"
               })
    end

    test "binary content with no complete sentence is :no_suggestion", ctx do
      assert {:error, :no_suggestion} =
               suggest_with(ctx, %{content: "I'll check the rel", stop_reason: "max_tokens"})
    end

    test "content-list shape keeps the complete sentences", ctx do
      assert {:ok, %{text: "Sure, done."}} =
               suggest_with(ctx, %{
                 content: [%{"type" => "text", "text" => "Sure, done. I'll check the rel"}],
                 stop_reason: "max_tokens"
               })
    end

    test "content-list shape with no complete sentence is :no_suggestion", ctx do
      assert {:error, :no_suggestion} =
               suggest_with(ctx, %{
                 content: [%{"type" => "text", "text" => "I'll check the rel"}],
                 stop_reason: "max_tokens"
               })
    end

    test "a quoted reply cut at max_tokens does not keep its lone opening quote", ctx do
      assert {:ok, %{text: "Sure, done."}} =
               suggest_with(ctx, %{
                 content: "\"Sure, done. I'll check the rel",
                 stop_reason: "max_tokens"
               })
    end
  end

  describe "the system prompt" do
    test "states the 280-character ceiling and keeps the 25-word target" do
      prompt = ComposerSuggest.system_prompt()
      assert prompt =~ "at most 280 characters"
      assert prompt =~ "under 25 words"
    end
  end

  # Through the REAL Anthropic adapter (no provider mock), with the HTTP
  # layer stubbed by Req.Test: what goes on the wire and what is logged.
  describe "through the real Anthropic adapter" do
    @canary "sk-ant-api03-CANARYKEY0123456789abcdefCANARY"

    setup do
      configure!()
      Application.delete_env(:platform, :chat_composer_suggest_provider)
      System.put_env(@key_env, @canary)
      prev_client = Application.get_env(:platform, :anthropic_req_client)

      on_exit(fn -> restore(:anthropic_req_client, prev_client) end)
      :ok
    end

    defp stub_anthropic!(name, fun) do
      Req.Test.stub(name, fun)
      Application.put_env(:platform, :anthropic_req_client, Req.new(plug: {Req.Test, name}))
    end

    test "claude-haiku-5-5 body: no sampling params, thinking disabled, max_tokens 256; text read by type",
         ctx do
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      stub_anthropic!(:composer_body_test, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(self(), {:body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "stop_reason" => "end_turn",
          "content" => [
            %{"type" => "thinking", "thinking" => "hmm", "signature" => "s"},
            %{"type" => "text", "text" => "Shipping now."}
          ]
        })
      end)

      assert {:ok, %{text: "Shipping now."}} =
               ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)

      assert_receive {:body, body}
      assert body["model"] == "claude-haiku-5-5"
      refute Map.has_key?(body, "temperature")
      refute Map.has_key?(body, "top_p")
      refute Map.has_key?(body, "top_k")
      assert body["thinking"] == %{"type" => "disabled"}
      assert body["max_tokens"] == 256
    end

    test "claude-haiku-4-5 body: temperature still sent, no thinking key", ctx do
      configure!(%{model: "claude-haiku-4-5"})
      Application.delete_env(:platform, :chat_composer_suggest_provider)
      post!(ctx.space.id, ctx.other.id, "Ready to ship?")

      stub_anthropic!(:composer_body_test_45, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(self(), {:body, Jason.decode!(raw)})
        Req.Test.json(conn, %{"content" => [%{"type" => "text", "text" => "Yes."}]})
      end)

      assert {:ok, _} = ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
      assert_receive {:body, body}
      assert body["temperature"] == 0.3
      refute Map.has_key?(body, "thinking")
    end

    test "a 400 logs status and error type only: no key, no prompt, no message text", ctx do
      post!(ctx.space.id, ctx.other.id, "PROMPT-SENTINEL ready to ship?")

      stub_anthropic!(:composer_error_test, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        # Positive control: the canary and the prompt really were in the
        # request, so their absence from the log below means something.
        send(self(), {:request, raw, Plug.Conn.get_req_header(conn, "x-api-key")})

        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{
          "type" => "error",
          "error" => %{
            "type" => "invalid_request_error",
            "message" => "MESSAGE-SENTINEL temperature rejected; key #{@canary}"
          }
        })
      end)

      log =
        capture_log(
          [metadata: [:composer_suggest_error, :http_status, :provider_error_type]],
          fn ->
            assert {:error, {:api_error, 400, _}} =
                     ComposerSuggest.suggest(ctx.space, ctx.viewer, ctx.user)
          end
        )

      assert_receive {:request, raw, [@canary]}
      assert raw =~ "PROMPT-SENTINEL"

      assert log =~
               "[ComposerSuggest] provider call failed kind=api_error status=400 type=invalid_request_error"

      assert log =~ "provider_error_type=invalid_request_error"
      refute log =~ @canary
      refute log =~ "CANARYKEY"
      refute log =~ "PROMPT-SENTINEL"
      refute log =~ "MESSAGE-SENTINEL"
    end
  end

  describe "the per-user throttle" do
    setup do
      Throttle.clear()
      on_exit(&Throttle.clear/0)
      :ok
    end

    test "one claim per user per window, per user, and the window reopens", ctx do
      window = Throttle.window_ms()
      assert window == 30_000

      assert Throttle.claim(ctx.user.id, 1_000) == :ok
      assert {:error, {:throttled, retry}} = Throttle.claim(ctx.user.id, 1_000 + 10_000)
      assert retry == 20_000

      # Another user is not held by this one's claim.
      assert Throttle.claim(Ecto.UUID.generate(), 1_000 + 10_000) == :ok

      assert Throttle.claim(ctx.user.id, 1_000 + window) == :ok
      assert {:error, {:throttled, _}} = Throttle.claim(ctx.user.id, 1_000 + window + 1)
    end

    test "concurrent claims in one window: exactly one wins", ctx do
      results =
        1..20
        |> Task.async_stream(fn _ -> Throttle.claim(ctx.user.id, 5_000) end, timeout: :infinity)
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.count(results, &(&1 == :ok)) == 1
    end
  end

  describe "history/5 and context/4 (the context builder)" do
    test "reads this space's top level only, oldest first, marks the viewer, finds the open question",
         ctx do
      {:ok, elsewhere} =
        Chat.create_space(%{name: "other", slug: "other-#{ctx.space.id}", kind: "channel"})

      other_there = participant!(elsewhere.id, Ecto.UUID.generate(), "Elsewhere")
      foreign = post!(elsewhere.id, other_there.id, "FOREIGN-SENTINEL")

      root = post!(ctx.space.id, ctx.other.id, "Kickoff at 10.")
      {:ok, thread} = Chat.create_thread_for_message(ctx.space.id, root.id)
      post!(ctx.space.id, ctx.other.id, "THREAD-SENTINEL", thread_id: thread.id)
      post!(ctx.space.id, ctx.viewer.id, "Sounds good, I'll bring the deck.")
      post!(ctx.space.id, ctx.other.id, "Can you also cover the budget slide?")
      post!(ctx.space.id, ctx.other.id, "No rush.")

      cfg = Config.config()
      history = ComposerSuggest.history(ctx.space, ctx.viewer, ctx.user.id, nil, cfg)

      contents = Enum.map(history, & &1.content)

      assert contents == [
               "Kickoff at 10.",
               "Sounds good, I'll bring the deck.",
               "Can you also cover the budget slide?",
               "No rush."
             ]

      # Positive controls: both excluded messages exist.
      assert Enum.any?(Chat.list_messages(elsewhere.id), &(&1.id == foreign.id))
      assert Enum.any?(Chat.list_messages(ctx.space.id), &(&1.content == "THREAD-SENTINEL"))

      built = ComposerSuggest.context(ctx.space, ctx.viewer, ctx.user, history)
      assert built.name == ctx.user.name
      assert built.space_topic == "Shipping the spring release"
      assert built.own_samples == ["Sounds good, I'll bring the deck."]
      assert built.to_answer =~ "Can you also cover the budget slide?"
      assert Enum.at(built.history, 1) =~ "#{ctx.user.name} (you): Sounds good"

      prompt = built |> ComposerSuggest.build_messages() |> user_prompt()
      assert prompt =~ "##{ctx.space.name} (topic: Shipping the spring release)"
      assert prompt =~ "Still unanswered and aimed at #{ctx.user.name}"
      refute prompt =~ "FOREIGN-SENTINEL"
      refute prompt =~ "THREAD-SENTINEL"
    end

    test "a question the viewer already answered is not called out", ctx do
      post!(ctx.space.id, ctx.other.id, "Is staging up?")
      post!(ctx.space.id, ctx.viewer.id, "Yes.")
      post!(ctx.space.id, ctx.other.id, "Thanks!")

      history = ComposerSuggest.history(ctx.space, ctx.viewer, ctx.user.id, nil, Config.config())
      built = ComposerSuggest.context(ctx.space, ctx.viewer, ctx.user, history)
      assert built.to_answer == nil
    end

    test "a bounded history grant bounds the read", ctx do
      early = post!(ctx.space.id, ctx.other.id, "EARLY-SENTINEL")

      # A cut after the early message: only what follows is readable.
      cut = DateTime.add(early.inserted_at, 1, :microsecond)
      post!(ctx.space.id, ctx.other.id, "late message")

      bounded =
        ctx.viewer
        |> Ecto.Changeset.change(history_visible_from: cut)
        |> Repo.update!()

      unbounded =
        ComposerSuggest.history(ctx.space, ctx.viewer, ctx.user.id, nil, Config.config())

      assert Enum.any?(unbounded, &(&1.content == "EARLY-SENTINEL"))

      history = ComposerSuggest.history(ctx.space, bounded, ctx.user.id, nil, Config.config())
      assert Enum.map(history, & &1.content) == ["late message"]
    end

    test "the viewer's own open tasks are included; closed ones and other people's are not",
         ctx do
      {:ok, project} = Tasks.create_project(%{name: "Suggest #{ctx.space.id}"})

      {:ok, _} =
        Tasks.create_task(%{
          project_id: project.id,
          title: "Write release notes",
          assignee_type: "user",
          assignee_id: ctx.user.id
        })

      {:ok, done} =
        Tasks.create_task(%{
          project_id: project.id,
          title: "DONE-SENTINEL",
          assignee_type: "user",
          assignee_id: ctx.user.id
        })

      done |> Ecto.Changeset.change(status: "done") |> Repo.update!()

      {:ok, _} =
        Tasks.create_task(%{
          project_id: project.id,
          title: "SOMEONE-ELSES-SENTINEL",
          assignee_type: "user",
          assignee_id: Ecto.UUID.generate()
        })

      built = ComposerSuggest.context(ctx.space, ctx.viewer, ctx.user, [])
      titles = Enum.map(built.open_tasks, & &1.title)

      assert "Write release notes" in titles
      refute "DONE-SENTINEL" in titles
      refute "SOMEONE-ELSES-SENTINEL" in titles

      prompt = built |> ComposerSuggest.build_messages() |> user_prompt()
      assert prompt =~ "Their open tasks:\n- Write release notes (backlog)"
    end
  end

  describe "shape_output/2" do
    test "one line, unquoted, unlabelled, mention tokens flattened, capped" do
      assert ComposerSuggest.shape_output("  \n\"On it!\"\nsecond") == "On it!"
      assert ComposerSuggest.shape_output("Robin: sounds good", "Robin") == "sounds good"
      assert ComposerSuggest.shape_output("thanks @[Sam Lee]!") == "thanks @Sam Lee!"
      assert ComposerSuggest.shape_output("NONE") == ""
      assert ComposerSuggest.shape_output("none.") == ""
      assert ComposerSuggest.shape_output("   ") == ""

      # Task 01a2bd72: over the 280 limit, the line is cut back to its last
      # whole sentence, never mid-text and never with an added "…".
      long = String.duplicate("a", 300)
      assert ComposerSuggest.shape_output(long) == ""
    end

    # 52 characters each; eight of them joined by spaces is 423 characters.
    @sentence "We can ship the release after the last check passes."

    test "a 400-character line keeps the last whole sentence that fits in 280, no added ellipsis" do
      long = Enum.join(List.duplicate(@sentence, 8), " ")
      assert String.length(long) > 400

      shaped = ComposerSuggest.shape_output(long)

      # Five sentences plus four spaces = 264; a sixth would make 317.
      assert shaped == Enum.join(List.duplicate(@sentence, 5), " ")
      assert String.length(shaped) == 264
      refute String.contains?(shaped, "…")
    end

    test "a sentence may end in ! or ?, optionally followed by a closing quote or bracket" do
      head = String.duplicate("x", 250)
      tail = String.duplicate(" more words follow", 10)

      assert ComposerSuggest.shape_output(head <> " done?" <> tail) == head <> " done?"
      assert ComposerSuggest.shape_output(head <> " (ok!)" <> tail) == head <> " (ok!)"
      assert ComposerSuggest.shape_output(head <> " \"ok.\"" <> tail) == head <> " \"ok.\""
      # A dot inside a token (a version number) is not a sentence end.
      assert ComposerSuggest.shape_output(head <> " v1.2" <> tail) == ""
    end

    test "a 400-character line with no sentence end is empty" do
      long = String.trim(String.duplicate("word ", 80))
      assert String.length(long) >= 399
      assert ComposerSuggest.shape_output(long) == ""
    end

    test "a line of exactly 280 characters is kept whole" do
      exact = String.duplicate("b", 280)
      assert ComposerSuggest.shape_output(exact) == exact
    end

    test "a 200-character line with no terminator is kept whole" do
      line = String.duplicate("c", 200)
      assert ComposerSuggest.shape_output(line) == line
    end

    test "a lone opening quote is stripped, straight or curly" do
      assert ComposerSuggest.shape_output("\"Sure, done.") == "Sure, done."
      assert ComposerSuggest.shape_output("“Sure, done.") == "Sure, done."
      assert ComposerSuggest.shape_output("'Sure, done.") == "Sure, done."
      assert ComposerSuggest.shape_output("‘Sure, done.") == "Sure, done."
      # A matched pair is still stripped, and an apostrophe is not a closer.
      assert ComposerSuggest.shape_output("\"Sure, done.\"") == "Sure, done."
      assert ComposerSuggest.shape_output("'I'll check it.") == "I'll check it."
    end
  end

  describe "the per-user switch" do
    test "default on; only a stored false is off", ctx do
      assert Accounts.composer_suggestions?(ctx.user)
      assert Accounts.composer_suggestions?(ctx.user.id)
      assert Accounts.composer_suggestions?(nil)

      assert {:ok, user} = Accounts.put_composer_suggestions(ctx.user.id, false)
      refute Accounts.composer_suggestions?(user)
      refute Accounts.composer_suggestions?(ctx.user.id)
      assert user.preferences[Accounts.composer_suggestions_key()] == false

      assert {:ok, user} = Accounts.put_composer_suggestions(ctx.user.id, true)
      assert Accounts.composer_suggestions?(user)

      assert Accounts.put_composer_suggestions(Ecto.UUID.generate(), false) ==
               {:error, :not_found}
    end
  end
end

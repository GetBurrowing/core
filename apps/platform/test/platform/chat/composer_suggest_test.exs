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

  import Mox

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.ComposerSuggest
  alias Platform.Chat.ComposerSuggest.Config
  alias Platform.Chat.ContextSummaryCache
  alias Platform.Tasks

  Mox.defmock(Platform.Chat.ComposerSuggestProviderMock,
    for: Platform.Agents.Providers.Provider
  )

  @mock Platform.Chat.ComposerSuggestProviderMock

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    prev_provider = Application.get_env(:platform, :chat_composer_suggest_provider)
    prev_config = Application.get_env(:platform, :chat_composer_suggest)
    ContextSummaryCache.clear()

    on_exit(fn ->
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
      Map.merge(%{provider: :anthropic}, extra)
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

      long = String.duplicate("a", 300)
      shaped = ComposerSuggest.shape_output(long)
      assert String.length(shaped) == 140
      assert String.ends_with?(shaped, "…")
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

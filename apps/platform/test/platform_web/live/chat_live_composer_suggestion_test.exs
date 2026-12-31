defmodule PlatformWeb.ChatLiveComposerSuggestionTest do
  @moduledoc """
  The composer's next-message suggestion in `ChatLive` (task 01a2b499):
  `ComposerSuggestionHooks` asks `Platform.Chat.ComposerSuggest` on entering
  a space and after a message from someone else, and the composer renders
  the answer into `#compose-suggestion`'s `data-text` / `data-key`, which
  the `ComposeSuggestion` JS hook paints.

  The JS hook's `composer_suggest_state` report is sent with `render_hook/3`.
  The provider is a Mox mock behind `:chat_composer_suggest_provider`, in
  global mode because the call runs in a `start_async` task. The debounce is
  set to 0 so a test only has to drain the LiveView's mailbox.
  """

  use PlatformWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.ComposerSuggest.Throttle
  alias Platform.Chat.ContextSummaryCache
  alias Platform.Repo

  Mox.defmock(PlatformWeb.ComposerSuggestionProviderMock,
    for: Platform.Agents.Providers.Provider
  )

  @mock PlatformWeb.ComposerSuggestionProviderMock
  @key_env "COMPOSER_SUGGEST_LV_TEST_KEY"

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    keys = [
      :chat_composer_suggest_provider,
      :chat_composer_suggest,
      :composer_suggest_debounce_ms,
      :composer_suggest_throttle_ms
    ]

    prev = Map.new(keys, &{&1, Application.get_env(:platform, &1)})

    Application.put_env(:platform, :chat_composer_suggest_provider, @mock)
    Application.put_env(:platform, :composer_suggest_debounce_ms, 0)
    # The throttle has its own tests below and in composer_suggest_test.exs.
    Application.put_env(:platform, :composer_suggest_throttle_ms, 0)
    System.put_env(@key_env, "test-key-not-real")
    Throttle.clear()
    ContextSummaryCache.clear()

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:platform, k)
        {k, v} -> Application.put_env(:platform, k, v)
      end)

      ContextSummaryCache.clear()
      Throttle.clear()
      System.delete_env(@key_env)
    end)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "suggest_lv_#{n}@example.com",
        name: "Suggest Tester #{n}",
        oidc_sub: "oidc-suggest-lv-#{n}"
      })

    {:ok, space} =
      Chat.create_space(%{name: "suggest-#{n}", slug: "suggest-#{n}", kind: "channel"})

    {:ok, viewer} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    {:ok, other} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Teammate #{n}",
        joined_at: DateTime.utc_now()
      })

    {:ok,
     conn: init_test_session(conn, current_user_id: user.id),
     user: user,
     space: space,
     viewer: viewer,
     other: other}
  end

  defp configure!,
    do:
      Application.put_env(:platform, :chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: @key_env
      })

  # What the ComposeSuggestion hook reports on mount and on every change.
  defp report(view, visible, empty),
    do: render_hook(view, "composer_suggest_state", %{visible: visible, empty: empty})

  defp open(conn, space) do
    {:ok, view, _html} = live(conn, "/chat/#{space.slug}")
    report(view, true, true)
    view
  end

  defp post!(space, participant, content) do
    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content
      })

    msg
  end

  # The broadcast, then the 0ms refresh timer, then the async answer.
  defp settle(view) do
    render(view)
    render(view)
    render_async(view)
  end

  defp suggestion_attrs(view) do
    node = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#compose-suggestion")
    assert LazyHTML.to_tree(node) != [], "#compose-suggestion is always rendered"

    {LazyHTML.attribute(node, "data-text") |> List.first(),
     LazyHTML.attribute(node, "data-key") |> List.first()}
  end

  test "entering a space with a message from someone else renders a suggestion", ctx do
    configure!()
    last = post!(ctx.space, ctx.other, "Can you review my PR?")

    expect(@mock, :chat, fn _c, messages, _o ->
      [%{content: prompt}] = messages
      assert prompt =~ "Can you review my PR?"
      {:ok, %{content: "Sure, looking now."}}
    end)

    view = open(ctx.conn, ctx.space)
    settle(view)

    assert suggestion_attrs(view) == {"Sure, looking now.", last.id}
    assert has_element?(view, "#compose-suggestion[phx-hook=ComposeSuggestion]")
  end

  test "a new message from someone else replaces the suggestion", ctx do
    configure!()
    post!(ctx.space, ctx.other, "Morning!")

    expect(@mock, :chat, fn _c, _m, _o -> {:ok, %{content: "Morning!"}} end)
    view = open(ctx.conn, ctx.space)
    settle(view)
    assert {"Morning!", _} = suggestion_attrs(view)

    expect(@mock, :chat, fn _c, messages, _o ->
      [%{content: prompt}] = messages
      assert prompt =~ "Lunch at noon?"
      {:ok, %{content: "Noon works for me."}}
    end)

    next = post!(ctx.space, ctx.other, "Lunch at noon?")
    settle(view)

    assert suggestion_attrs(view) == {"Noon works for me.", next.id}
  end

  test "sending clears the suggestion and the viewer's own message asks for nothing", ctx do
    configure!()
    post!(ctx.space, ctx.other, "Ship it?")

    expect(@mock, :chat, fn _c, _m, _o -> {:ok, %{content: "Shipping now."}} end)
    view = open(ctx.conn, ctx.space)
    settle(view)
    assert {"Shipping now.", _} = suggestion_attrs(view)

    view
    |> form("#compose-form", compose: %{text: "Shipping now."})
    |> render_submit()

    settle(view)

    # verify_on_exit!: no second provider call was made.
    assert suggestion_attrs(view) == {nil, nil}
  end

  test "no provider configured: nothing is asked and nothing renders", ctx do
    Application.delete_env(:platform, :chat_composer_suggest)
    post!(ctx.space, ctx.other, "Anyone free?")

    view = open(ctx.conn, ctx.space)
    settle(view)
    post!(ctx.space, ctx.other, "Hello?")
    settle(view)

    # The mock has no expectation, so any call would fail verify_on_exit!.
    assert suggestion_attrs(view) == {nil, nil}
  end

  test "the per-user switch off: nothing is asked and nothing renders", ctx do
    configure!()
    {:ok, _} = Accounts.put_composer_suggestions(ctx.user.id, false)
    post!(ctx.space, ctx.other, "Anyone free?")

    view = open(ctx.conn, ctx.space)
    settle(view)

    assert suggestion_attrs(view) == {nil, nil}
  end

  test "a provider failure renders nothing and no error", ctx do
    configure!()
    post!(ctx.space, ctx.other, "Status?")

    expect(@mock, :chat, fn _c, _m, _o -> {:error, :overloaded} end)
    view = open(ctx.conn, ctx.space)
    settle(view)

    assert suggestion_attrs(view) == {nil, nil}
    refute has_element?(view, "#flash-group [role=alert]", "suggest")
  end

  test "a stale answer leaves a newer message's timer alone", ctx do
    # Task 01a2b8bf. A message that arrives while a request is in flight
    # schedules a new token and timer. The old answer returning before that
    # timer fires must not clear the new token, or the timer's refresh reads
    # as stale and no suggestion follows the new message.
    configure!()
    # Long enough that the stale answer is handled before the new timer fires.
    Application.put_env(:platform, :composer_suggest_debounce_ms, 600)
    post!(ctx.space, ctx.other, "First question?")

    test_pid = self()

    expect(@mock, :chat, fn _c, _m, _o ->
      send(test_pid, {:first_in_flight, self()})

      receive do
        :release -> {:ok, %{content: "Answer to the first."}}
      end
    end)

    expect(@mock, :chat, fn _c, messages, _o ->
      [%{content: prompt}] = messages
      assert prompt =~ "Second question?"
      send(test_pid, :second_request)
      {:ok, %{content: "Answer to the second."}}
    end)

    view = open(ctx.conn, ctx.space)
    assert_receive {:first_in_flight, first}, 2_000

    # The new message: a new token, and a 600ms timer.
    next = post!(ctx.space, ctx.other, "Second question?")
    render(view)

    # The stale answer returns before that timer fires.
    send(first, :release)
    render_async(view)

    # The newer timer still fires and makes the second request.
    assert_receive :second_request, 3_000
    render_async(view)

    assert suggestion_attrs(view) == {"Answer to the second.", next.id}
  end

  describe "the visibility and empty-box gates" do
    test "nothing is read until the page reports visible with an empty box", ctx do
      configure!()
      post!(ctx.space, ctx.other, "Anyone around?")

      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
      # No report yet: the gates default closed.
      settle(view)
      assert suggestion_attrs(view) == {nil, nil}

      # Hidden tab, then visible with text in the box: still nothing.
      report(view, false, true)
      settle(view)
      report(view, true, false)
      settle(view)
      # A message while the gate is closed only keeps the want.
      post!(ctx.space, ctx.other, "Hello?")
      settle(view)
      assert suggestion_attrs(view) == {nil, nil}

      # The box empties on a visible page: one request, for the latest message.
      expect(@mock, :chat, 1, fn _c, messages, _o ->
        [%{content: prompt}] = messages
        assert prompt =~ "Hello?"
        {:ok, %{content: "I'm here."}}
      end)

      report(view, true, true)
      settle(view)
      assert {"I'm here.", _} = suggestion_attrs(view)
    end

    test "a hidden page does not re-read history when a message arrives", ctx do
      configure!()
      {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
      report(view, false, true)

      post!(ctx.space, ctx.other, "Ping 1?")
      post!(ctx.space, ctx.other, "Ping 2?")
      settle(view)

      # verify_on_exit!: no expectation, so any provider call would fail.
      assert suggestion_attrs(view) == {nil, nil}
    end
  end

  # Task 01a2bd72: a long reply is rendered (and so inserted on accept) as
  # whole sentences, never cut mid-text with an added "…".
  test "a 400-character reply renders whole sentences with no trailing ellipsis", ctx do
    configure!()
    last = post!(ctx.space, ctx.other, "What's the plan?")
    sentence = "We can ship the release after the last check passes."
    reply = Enum.join(List.duplicate(sentence, 8), " ")
    assert String.length(reply) > 400

    expect(@mock, :chat, fn _c, _m, _o -> {:ok, %{content: reply}} end)

    view = open(ctx.conn, ctx.space)
    settle(view)

    {text, key} = suggestion_attrs(view)
    assert key == last.id
    assert text == Enum.join(List.duplicate(sentence, 5), " ")
    assert String.ends_with?(text, ".")
    refute String.contains?(text, "…")
  end

  describe "the per-user throttle" do
    test "two open pages for one user within 30 seconds make one request", ctx do
      configure!()
      Application.put_env(:platform, :composer_suggest_throttle_ms, 30_000)
      post!(ctx.space, ctx.other, "Who's reviewing?")

      expect(@mock, :chat, 1, fn _c, _m, _o -> {:ok, %{content: "I'll review it."}} end)

      first = open(ctx.conn, ctx.space)
      settle(first)
      assert {"I'll review it.", _} = suggestion_attrs(first)

      # A second tab: entering the space wants a suggestion, the throttle
      # holds it (a retry is scheduled for when the window ends).
      second = open(ctx.conn, ctx.space)
      settle(second)
      assert suggestion_attrs(second) == {nil, nil}
    end
  end
end

defmodule PlatformWeb.ChatLiveComposerSuggestionTest do
  @moduledoc """
  The composer's next-message suggestion in `ChatLive` (task 01a2b499):
  `ComposerSuggestionHooks` asks `Platform.Chat.ComposerSuggest` on entering
  a space and after a message from someone else, and the composer renders
  the answer into `#compose-suggestion`'s `data-text` / `data-key`, which
  the `ComposeSuggestion` JS hook paints.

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
  alias Platform.Chat.ContextSummaryCache
  alias Platform.Repo

  Mox.defmock(PlatformWeb.ComposerSuggestionProviderMock,
    for: Platform.Agents.Providers.Provider
  )

  @mock PlatformWeb.ComposerSuggestionProviderMock

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{conn: conn} do
    keys = [
      :chat_composer_suggest_provider,
      :chat_composer_suggest,
      :composer_suggest_debounce_ms
    ]

    prev = Map.new(keys, &{&1, Application.get_env(:platform, &1)})

    Application.put_env(:platform, :chat_composer_suggest_provider, @mock)
    Application.put_env(:platform, :composer_suggest_debounce_ms, 0)
    ContextSummaryCache.clear()

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:platform, k)
        {k, v} -> Application.put_env(:platform, k, v)
      end)

      ContextSummaryCache.clear()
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
    do: Application.put_env(:platform, :chat_composer_suggest, %{provider: :anthropic})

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

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
    settle(view)

    assert suggestion_attrs(view) == {"Sure, looking now.", last.id}
    assert has_element?(view, "#compose-suggestion[phx-hook=ComposeSuggestion]")
  end

  test "a new message from someone else replaces the suggestion", ctx do
    configure!()
    post!(ctx.space, ctx.other, "Morning!")

    expect(@mock, :chat, fn _c, _m, _o -> {:ok, %{content: "Morning!"}} end)
    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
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
    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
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

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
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

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
    settle(view)

    assert suggestion_attrs(view) == {nil, nil}
  end

  test "a provider failure renders nothing and no error", ctx do
    configure!()
    post!(ctx.space, ctx.other, "Status?")

    expect(@mock, :chat, fn _c, _m, _o -> {:error, :overloaded} end)
    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
    settle(view)

    assert suggestion_attrs(view) == {nil, nil}
    refute has_element?(view, "#flash-group [role=alert]", "suggest")
  end
end

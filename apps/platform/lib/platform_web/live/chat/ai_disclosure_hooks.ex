defmodule PlatformWeb.ChatLive.AiDisclosureHooks do
  @moduledoc """
  The first-use AI disclosure gate on the chat send path (task 01a1934d
  stage 5, App Store guideline 5.1.2(i)). The rules and the consent record
  live in `Platform.Chat.AiDisclosure`; this module only holds a send until
  the person has seen the notice.

  Attached first thing in `PlatformWeb.ChatLive.AttachHooks.attach/1`, so
  it runs AHEAD of `AttachHooks`, `LargeUploadHooks` and `MessagesHooks`
  and a held send has consumed no upload and posted nothing. The sheet renders from `:ai_disclosure` in
  `PlatformWeb.ChatLive.Partials.Overlays.ai_disclosure_sheet/1`.

  ## Assigns owned

    * `:ai_disclosure_ok?` — true once consent is known, so later sends cost
      no query. Seeded from the `%User{}` ShellLive loaded.
    * `:ai_disclosure` — nil when the sheet is closed, else
      `%{event: "send_message" | "send_inline_thread_message", params: map}`,
      the held send.

  ## Events

    * `send_message`, `send_inline_thread_message` — held (`:halt`) and the
      sheet opened when the person has not consented and the message can
      reach an agent; otherwise passed on (`:cont`) untouched.
    * `ai_disclosure_continue` — records consent, closes the sheet and sends
      the held message. The space composer still holds its text (nothing
      cleared it), so the browser is asked to submit it again
      (`ai_disclosure_resubmit`), which runs the full send chain, uploads
      included. A thread reply box clears itself on submit, so its held
      params are posted here through `MessagesHooks`.
    * `ai_disclosure_cancel` — closes the sheet; nothing is sent and the
      space composer keeps the draft.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, push_event: 3]

  alias Platform.Chat.AiDisclosure
  alias PlatformWeb.ChatLive.MessagesHooks

  @gated ~w(send_message send_inline_thread_message)

  @doc "Attach the disclosure gate. Must run before the send hooks."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(
      :ai_disclosure_ok?,
      AiDisclosure.acknowledged?(socket.assigns[:current_user_record])
    )
    |> assign(:ai_disclosure, nil)
    |> attach_hook(:ai_disclosure_events, :handle_event, &handle_event/3)
  end

  defp handle_event(event, params, socket) when event in @gated do
    if hold?(socket, content(event, params)) do
      {:halt, assign(socket, :ai_disclosure, %{event: event, params: params})}
    else
      {:cont, socket}
    end
  end

  defp handle_event("ai_disclosure_continue", _params, socket) do
    with user_id when is_binary(user_id) <- MessagesHooks.viewer_user_id(socket),
         {:ok, _user} <- AiDisclosure.acknowledge(user_id) do
      held = socket.assigns[:ai_disclosure]

      socket =
        socket
        |> assign(:ai_disclosure_ok?, true)
        |> assign(:ai_disclosure, nil)

      {:halt, release(socket, held)}
    else
      _ -> {:halt, assign(socket, :ai_disclosure, nil)}
    end
  end

  defp handle_event("ai_disclosure_cancel", _params, socket),
    do: {:halt, assign(socket, :ai_disclosure, nil)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp hold?(socket, content) do
    cond do
      socket.assigns[:ai_disclosure_ok?] -> false
      not is_binary(MessagesHooks.viewer_user_id(socket)) -> false
      not AiDisclosure.reaches_agent?(socket.assigns[:active_space], content) -> false
      # Consent given on another device of the same person on this install.
      AiDisclosure.acknowledged?(MessagesHooks.viewer_user_id(socket)) -> false
      true -> true
    end
  end

  defp content("send_message", %{"compose" => %{"text" => text}}) when is_binary(text), do: text

  defp content("send_inline_thread_message", %{"inline_thread_compose" => %{"text" => text}})
       when is_binary(text),
       do: text

  defp content(_event, _params), do: ""

  defp release(socket, %{event: "send_message"}),
    do: push_event(socket, "ai_disclosure_resubmit", %{form: "compose-form"})

  defp release(socket, %{event: "send_inline_thread_message", params: params}),
    do: MessagesHooks.send_inline_thread_message(socket, params)

  defp release(socket, _held), do: socket
end

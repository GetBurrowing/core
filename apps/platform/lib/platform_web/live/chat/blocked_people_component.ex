defmodule PlatformWeb.ChatLive.BlockedPeopleComponent do
  @moduledoc """
  Settings > Blocked people (task 01a1934d stages 3-4, App Store guideline
  1.2): the bottom sheet listing the people the viewer blocked and the agents
  they muted (`Platform.Chat.Moderation.list_blocks/1`), each with Unblock or
  Unmute. Moved out of `PlatformWeb.SettingsLive`, which renders it and owns
  only the row that opens it and the `@sheet` state; the chat side of the same
  feature is `PlatformWeb.ChatLive.ModerationHooks`.

  ## Assigns

    * `:open` — whether the sheet is open (the parent's `@sheet == :blocked_people`).
    * `:user_id` — the signed-in user. The only blocker id this component ever
      uses: Unblock never takes one from a param, so a person can only undo
      their own blocks.

  Closing (the handle, a swipe, Done) sends `close_settings_sheet` to the
  parent.
  """
  use PlatformWeb, :live_component

  alias Platform.Chat.Moderation

  @sheet_row_class "flex w-full min-h-11 items-center justify-between gap-3 px-[18px] py-3 " <>
                     "text-left text-[15px] text-base-content active:bg-base-200 focus-visible-ring"

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    blocks = if socket.assigns.open, do: Moderation.list_blocks(socket.assigns.user_id), else: []

    {:ok, assign(socket, :blocks, blocks)}
  end

  @impl true
  def handle_event("unblock", %{"kind" => kind, "id" => id}, socket)
      when kind in ["user", "agent"] and is_binary(id) do
    case socket.assigns.user_id do
      user_id when is_binary(user_id) ->
        if kind == "user",
          do: Moderation.unblock(user_id, id),
          else: Moderation.unmute_agent(user_id, id)

        {:noreply, assign(socket, :blocks, Moderation.list_blocks(user_id))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("unblock", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :row_class, @sheet_row_class)

    ~H"""
    <div id={@id}>
      <.sheet
        id="settings-blocked-people-sheet"
        open={@open}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Blocked people</:title>
        <p
          class="px-[18px] pt-1 pb-2 text-[17px] font-semibold text-base-content"
          aria-hidden="true"
          data-role="settings-blocked-people-title"
        >
          Blocked people
        </p>
        <p class="px-[18px] pb-2 text-[13px] text-subtle">
          You don't see their messages or get their DMs and notifications on this install.
        </p>
        <p
          :if={@blocks == []}
          data-role="settings-blocked-people-empty"
          class="px-[18px] pb-4 text-[15px] text-base-content"
        >
          You haven't blocked anyone.
        </p>
        <ul :if={@blocks != []} data-role="settings-blocked-people-list" class="pb-2">
          <li
            :for={block <- @blocks}
            data-role="settings-blocked-person"
            data-kind={block.kind}
            class={@row_class}
          >
            <span class="min-w-0">
              <span class="block truncate">{block.name}</span>
              <span :if={block.kind == :agent} class="block text-xs text-subtle">Agent, muted</span>
            </span>
            <button
              type="button"
              phx-click="unblock"
              phx-target={@myself}
              phx-value-kind={block.kind}
              phx-value-id={block.id}
              data-role="settings-unblock"
              class="btn btn-sm min-h-11 shrink-0 rounded-[var(--radius-field)]"
            >
              {if block.kind == :agent, do: "Unmute", else: "Unblock"}
            </button>
          </li>
        </ul>
        <button
          type="button"
          phx-click="close_settings_sheet"
          data-role="settings-blocked-people-done"
          class={[@row_class, "min-h-[52px]"]}
        >
          Done
        </button>
      </.sheet>
    </div>
    """
  end
end

defmodule PlatformWeb.Components.Meetings.MoveMeeting do
  @moduledoc """
  The meeting's Project row and its "Move meeting to another project"
  dialog (task 01a23c2b stage 3, design direction canvas 01a23c30 rev 3,
  part 2, states m1-m8). Shared by the /meetings detail (list view, and the
  calendar view's rail and phone sheet), Calendar's meeting details and the
  room's title popover, so the control has one look and one set of events
  everywhere, as `PlatformWeb.Components.Meetings.CancelMeeting` does.

  ## Two components

    * `project_row/1` is drawn wherever the meeting is described: `Project
      <A> [Move…]` (m1), or the row without the action (m2), plus the
      `Moved from <A>.` / `Moved to <B> by <person>.` line (m5, m8).
    * `move_dialog/1` is drawn ONCE per page: a dialog at `lg`, a bottom
      sheet below it. Both the rail and the phone sheet render a row, so the
      dialog cannot live inside the row without being drawn twice.

  ## Move… is gated on `can_move`, never on what the viewer can see

  `can_move` is `Platform.Meetings.can_move_meeting?/2` and `targets` is
  `Platform.Meetings.move_targets_for_user/2`, which does NOT apply the
  people rule: a same-org member who may not move the meeting still has
  targets. The button needs both. The server re-checks everything anyway
  (`Platform.Meetings.move_meeting_for_user/3`); this only decides whether
  the button is drawn.

  ## Events

  `move_meeting_open`, `move_meeting_pick` (`project_id`),
  `move_meeting_close` and `move_meeting` (`project_id`). None carries a
  meeting id: the LiveView acts on the meeting it is showing or has
  selected, so a forged payload cannot point the move at another meeting.
  State lives in `PlatformWeb.MeetingLive.MoveMeeting`.

  ## DOM contract

  `data-role` values `meeting-project-row`, `meeting-project-name`,
  `meeting-move-open`, `meeting-moved-note`, `meeting-move-dialog`,
  `meeting-move-select`, `meeting-move-changes`, `meeting-move-error`,
  `meeting-move-cancel` and `meeting-move-submit`. Tests key on these.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  The Project row. `move` is the caller's `:meeting_move` map
  (`PlatformWeb.MeetingLive.MoveMeeting`); nil, or a map for another
  meeting, draws nothing.
  """
  attr(:move, :map, default: nil)
  attr(:id_prefix, :string, required: true)
  attr(:class, :any, default: nil)

  def project_row(assigns) do
    ~H"""
    <div
      :if={@move && @move.meeting_id && @move.project_name}
      id={"#{@id_prefix}-meeting-project"}
      class={["flex flex-col gap-1", @class]}
      data-role="meeting-project-row"
    >
      <div class="flex items-center gap-3 max-lg:flex-col max-lg:items-stretch max-lg:gap-1">
        <span class="w-16 shrink-0 text-xs font-medium text-subtle">Project</span>
        <div class="flex min-w-0 flex-1 items-center gap-2">
          <span
            class="min-w-0 flex-1 truncate text-sm text-base-content"
            title={@move.project_name}
            data-role="meeting-project-name"
          >
            {@move.project_name}
          </span>
          <button
            :if={@move.can_move and @move.targets != []}
            id={"#{@id_prefix}-meeting-move-open"}
            type="button"
            class="inline-flex h-8 shrink-0 items-center whitespace-nowrap rounded-full border border-subtle px-3 text-xs font-medium text-base-content hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-primary max-lg:!h-11"
            phx-click="move_meeting_open"
            data-role="meeting-move-open"
          >
            Move…
          </button>
        </div>
      </div>
      <p
        :if={@move.moved}
        class="m-0 text-sm text-secondary"
        role="status"
        data-role="meeting-moved-note"
      >
        {@move.moved}
      </p>
    </div>
    """
  end

  @doc """
  The Move dialog (m3, m4, m6, m7). Drawn while `move.state` is not
  `:closed`.

  `escape` binds Escape to `move_meeting_close` here. A page that already
  binds Escape (CalendarLive's `escape`) passes false and closes it there,
  so one key press is one event.
  """
  attr(:move, :map, default: nil)
  attr(:escape, :boolean, default: true)

  def move_dialog(assigns) do
    assigns =
      case assigns.move do
        %{state: state} = move when state != :closed ->
          target = Enum.find(move.targets, &(&1.id == move.selected_id))

          assign(assigns,
            open?: true,
            target: target,
            moving?: state == :moving
          )

        _ ->
          assign(assigns, open?: false, target: nil, moving?: false)
      end

    ~H"""
    <div
      :if={@open?}
      id="meeting-move-dialog"
      class="fixed inset-0 z-[80] flex items-end justify-center lg:items-center"
      phx-window-keydown={@escape && !@moving? && "move_meeting_close"}
      phx-key={@escape && "Escape"}
      data-move-state={@move.state}
    >
      <div
        class="absolute inset-0 bg-scrim"
        phx-click={!@moving? && "move_meeting_close"}
        aria-hidden="true"
        data-role="meeting-move-scrim"
      >
      </div>
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="meeting-move-title"
        class="relative flex max-h-[75vh] w-full max-w-lg flex-col gap-3 overflow-y-auto rounded-t-2xl bg-base-100 p-4 pb-[calc(1rem+env(safe-area-inset-bottom))] text-base-content shadow-2xl lg:max-w-md lg:rounded-box lg:pb-4"
        data-role="meeting-move-dialog"
      >
        <div class="flex justify-center lg:hidden" aria-hidden="true">
          <span class="h-1 w-8 rounded-full bg-subtle"></span>
        </div>
        <h2 id="meeting-move-title" class="m-0 text-base font-semibold">
          Move meeting to another project
        </h2>

        <form
          id="meeting-move-form"
          class="flex flex-col gap-3"
          phx-change="move_meeting_pick"
          phx-submit="move_meeting"
        >
          <div class="flex items-center gap-3">
            <label for="meeting-move-select" class="shrink-0 text-sm font-medium">To</label>
            <select
              id="meeting-move-select"
              name="project_id"
              class="select select-sm min-h-11 min-w-0 flex-1 lg:min-h-9"
              phx-mounted={JS.focus()}
              aria-disabled={@moving? && "true"}
              data-role="meeting-move-select"
            >
              <option value="" selected={is_nil(@move.selected_id)}>Choose a project</option>
              <option value={@move.project_id} disabled>{@move.project_name} (current)</option>
              <option
                :for={project <- @move.targets}
                value={project.id}
                selected={project.id == @move.selected_id}
              >
                {project.name}
              </option>
            </select>
          </div>

          <div aria-live="polite" data-role="meeting-move-changes-region">
            <div :if={@target} class="flex flex-col gap-1.5" data-role="meeting-move-changes">
              <p class="m-0 text-sm font-medium">Moving to {@target.name}:</p>
              <ul class="m-0 flex list-none flex-col gap-1.5 p-0 text-sm">
                <li
                  :for={line <- what_changes(@move.project_name, @target.name, @move.live?)}
                  class="flex gap-2"
                  data-cost={to_string(line.cost?)}
                >
                  <span
                    :if={line.cost?}
                    class="hero-exclamation-triangle-mini mt-0.5 size-4 shrink-0 text-warning"
                    aria-label="Warning:"
                    role="img"
                  >
                  </span>
                  <span :if={!line.cost?} class="mt-0.5 w-4 shrink-0 text-center" aria-hidden="true">
                    ·
                  </span>
                  <span>{line.text}</span>
                </li>
              </ul>
            </div>
          </div>

          <%!-- Focus moves to the line when it appears (m6: "focus stays in
             the dialog"). Left where it was, it sat on the submit button,
             which Safari never focuses on click, or on the page body. --%>
          <p
            :if={@move.state == :error}
            id="meeting-move-error"
            class="m-0 flex gap-2 text-sm text-base-content focus:outline-none"
            role="alert"
            tabindex="-1"
            phx-mounted={JS.focus()}
            data-role="meeting-move-error"
          >
            <span class="hero-x-circle-mini mt-0.5 size-4 shrink-0 text-error" aria-hidden="true">
            </span>
            <span>{error_text(@move.error, @target && @target.name)}</span>
          </p>

          <div class="flex flex-wrap justify-end gap-2">
            <button
              type="button"
              class="inline-flex h-9 items-center whitespace-nowrap rounded-full border border-subtle px-4 text-sm font-medium text-base-content hover:bg-base-200 disabled:opacity-50 max-lg:!h-11"
              phx-click="move_meeting_close"
              disabled={@moving?}
              data-role="meeting-move-cancel"
            >
              Cancel
            </button>
            <button
              type="submit"
              class={[
                "inline-flex h-9 items-center gap-1.5 whitespace-nowrap rounded-full bg-primary px-4 text-sm font-semibold text-primary-content max-lg:!h-11",
                if(@target && !@moving?,
                  do: "hover:brightness-110",
                  else: "cursor-not-allowed opacity-60"
                )
              ]}
              aria-disabled={to_string(is_nil(@target) or @moving?)}
              aria-busy={@moving? && "true"}
              data-role="meeting-move-submit"
            >
              <span
                :if={@moving?}
                class="loading loading-spinner loading-xs"
                aria-hidden="true"
              >
              </span>
              {if @moving?, do: "Moving…", else: "Move meeting"}
            </button>
          </div>
        </form>
      </div>
    </div>
    """
  end

  @doc """
  The "what changes" lines for a move from `from` to `to`, from stage 2's
  facts. Only the tasks line costs something (`cost?: true`, drawn with the
  warning triangle). A live call adds the call line (m7). Nothing here is
  irreversible, so the button never reads `Move anyway`.
  """
  @spec what_changes(String.t(), String.t(), boolean()) :: [%{text: String.t(), cost?: boolean()}]
  def what_changes(from, to, live?) do
    [
      %{text: "Everyone who can see it now still can.", cost?: false},
      %{text: "The meeting link stays the same, and guests' links keep working.", cost?: false},
      %{text: "Transcript, summary and chat move with it.", cost?: false},
      %{
        text:
          "Tasks already made from it stay in #{from}, and its briefing can't undo them while it's in #{to}.",
        cost?: true
      }
    ] ++
      if live?,
        do: [%{text: "The call keeps going; nobody is disconnected.", cost?: false}],
        else: []
  end

  @doc """
  The m6 line for a refused move, after the error mark. `target` is the
  picked project's name (nil when unknown).
  """
  @spec error_text(term(), String.t() | nil) :: String.t()
  def error_text(reason, target), do: "Couldn't move the meeting. " <> reason_text(reason, target)

  defp reason_text(:link_taken, target) when is_binary(target),
    do: "#{target} already has a meeting with this link."

  defp reason_text(:link_taken, _target),
    do: "That project already has a meeting with this link."

  defp reason_text(:forbidden, _), do: "You can't move this meeting."
  defp reason_text(:not_a_target, _), do: "You can't move it to that project."
  defp reason_text(:conflict, _), do: "Someone else moved it. Close this and check where it is."
  defp reason_text(_, _), do: "Something went wrong. Try again."
end

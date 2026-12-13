defmodule PlatformWeb.Tasks.MarkDoneComponent do
  @moduledoc """
  The confirm step behind the task panel's Mark Done on an `in_review` task
  (task 01a23eab stage 3). Mirrors `PlatformWeb.Tasks.SupersedeComponent`.

  ## Ownership

  Owns its dialog state outright: `:show`, `:phase`, `:checks`,
  `:review_agent?`, `:failure`, `:new_status` and `:attempt`. The shell holds
  none of it. `selected_task`, `access_scope` and `current_user_id` arrive as
  read-only attrs. Messages to the user go up as
  `{:mark_done_flash, kind, message}`, success as
  `{:mark_done_completed, message}`, and a task that left review underneath
  the dialog as `{:mark_done_stale}` so the shell re-reads it.

  ## The write

  `mark_done_confirm` is the only write. It re-asks
  `Selection.writable_selected_task/1`, reads the row afresh, and then calls
  `Tasks.complete_task(task, {:user, uid}, via: "task_panel",
  from_statuses: ["in_review"])` and nothing else, so a forged pushEvent
  from a viewer without `tasks.write` changes nothing, and a task that is no
  longer in review is refused inside the same locked transaction.

  The call runs through `start_async/3`, so the "Marking done…" state renders
  before the work starts and the dialog stays responsive: while `:marking`,
  Close, Escape, the backdrop and Keep in review are no-ops. The call is
  bounded at 15 seconds; past that the dialog falls through to the error
  state without claiming that nothing changed.

  ## Phases

    * `:confirm` (state 3, and state 8 when every check has passed);
    * `:marking` (state 4);
    * `:error` (state 6), with `:failure` `:error` or `:timeout`;
    * `:status_changed` (state 7), with `:new_status`.

  Success (state 5) closes the dialog and reports up.
  """
  use PlatformWeb, :live_component

  alias Platform.Orchestration.RuntimeSupervision
  alias Platform.Tasks
  alias Platform.Tasks.Task, as: TaskSchema
  alias PlatformWeb.Tasks.MarkDoneCopy
  alias PlatformWeb.Tasks.Selection

  @limit_ms 15_000

  @impl true
  def mount(socket), do: {:ok, reset(socket)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <div
        :if={@show && @selected_task}
        id="mark-done-modal"
        class="fixed inset-0 z-50 flex items-end sm:items-center justify-center"
        phx-window-keydown={close_js(@phase)}
        phx-key="Escape"
      >
        <div class="absolute inset-0 bg-black/40" phx-click={close_js(@phase)} />

        <div
          role="dialog"
          aria-modal="true"
          aria-labelledby="mark-done-title"
          aria-describedby="mark-done-body"
          data-role="mark-done-dialog"
          class="relative w-full max-w-lg rounded-t-2xl sm:rounded-2xl bg-base-100 shadow-2xl pb-[env(safe-area-inset-bottom)] max-h-[90vh] overflow-y-auto"
        >
          <div class="flex flex-col gap-3 px-4 py-4">
            <h2 id="mark-done-title" class="text-base font-semibold">
              {MarkDoneCopy.title(@checks)}
            </h2>

            <p
              :if={@phase == :status_changed}
              id="mark-done-body"
              data-role="mark-done-status-changed"
              tabindex="-1"
              phx-mounted={JS.focus()}
              class="text-sm text-base-content"
            >
              {MarkDoneCopy.status_changed(@new_status)}
            </p>

            <div :if={@phase != :status_changed} id="mark-done-body" class="flex flex-col gap-2">
              <p data-role="mark-done-copy" class="text-sm text-base-content">
                {MarkDoneCopy.body(@checks)}
              </p>
              <ul
                :if={MarkDoneCopy.list(@checks) != []}
                data-role="mark-done-list"
                class="max-h-40 overflow-y-auto text-sm text-base-content"
              >
                <li :for={line <- MarkDoneCopy.list(@checks)}>{line}</li>
              </ul>
              <p
                :if={@review_agent?}
                data-role="mark-done-agent-line"
                class="text-sm text-secondary"
              >
                {MarkDoneCopy.agent_line()}
              </p>
            </div>

            <div role="status" aria-live="polite" data-role="mark-done-live" class="text-sm">
              <span :if={@phase == :marking} class="sr-only">Marking done</span>
              <span :if={@phase == :error} data-role="mark-done-error">
                <span class="text-error" aria-hidden="true">✕</span>
                <span class="text-base-content">{MarkDoneCopy.failed(@failure)}</span>
              </span>
            </div>

            <div
              :if={@phase == :status_changed}
              class="flex flex-col sm:flex-row sm:justify-end gap-2 pt-1"
            >
              <button
                type="button"
                data-role="mark-done-close"
                phx-click={close_js(@phase)}
                class="btn btn-ghost btn-sm max-sm:w-full max-sm:min-h-11"
              >
                Close
              </button>
            </div>

            <div
              :if={@phase != :status_changed}
              class="flex flex-col-reverse sm:flex-row sm:justify-end gap-2 pt-1"
            >
              <button
                id="mark-done-keep"
                type="button"
                data-role="mark-done-keep"
                phx-click={close_js(@phase)}
                phx-mounted={JS.focus()}
                aria-disabled={to_string(@phase == :marking)}
                class="btn btn-ghost btn-sm max-sm:w-full max-sm:min-h-11"
              >
                Keep in review
              </button>
              <button
                id={"mark-done-confirm-#{@attempt}"}
                type="button"
                data-role="mark-done-confirm"
                phx-click="mark_done_confirm"
                phx-target={@myself}
                phx-mounted={@phase == :error && JS.focus()}
                aria-busy={to_string(@phase == :marking)}
                aria-disabled={to_string(@phase == :marking)}
                class="btn btn-primary btn-sm min-w-36 max-sm:w-full max-sm:min-h-11"
              >
                <%= if @phase == :marking do %>
                  <span>Marking done…</span>
                <% else %>
                  <span class="phx-click-loading:hidden">Mark Done</span>
                  <span class="hidden phx-click-loading:inline">Marking done…</span>
                <% end %>
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("mark_done_open", _params, socket) do
    case socket.assigns[:selected_task] do
      %{id: id} when is_binary(id) ->
        {:noreply,
         socket
         |> reset()
         |> assign(:show, true)
         |> assign(:checks, MarkDoneCopy.checks(Tasks.unpassed_checks(id)))
         |> assign(:review_agent?, review_agent?(id))}

      _ ->
        {:noreply, reset(socket)}
    end
  end

  # Keep in review, Close, Escape and the backdrop. Ignored while marking,
  # so the person is never told "kept" about a write that is under way.
  def handle_event("mark_done_close", _params, %{assigns: %{phase: :marking}} = socket),
    do: {:noreply, socket}

  def handle_event("mark_done_close", _params, socket), do: {:noreply, reset(socket)}

  def handle_event("mark_done_confirm", _params, %{assigns: %{phase: :marking}} = socket),
    do: {:noreply, socket}

  def handle_event("mark_done_confirm", _params, socket) do
    uid = socket.assigns[:current_user_id]

    with %TaskSchema{id: id} <- Selection.writable_selected_task(socket),
         true <- is_binary(uid),
         %TaskSchema{} = task <- Tasks.get_task_record(id) do
      {:noreply,
       socket
       |> assign(:phase, :marking)
       |> start_async(:mark_done, fn -> complete_within_limit(task, uid) end)}
    else
      # Refused (no longer writable, or gone). With the dialog open this is
      # state 6: nothing was written. A confirm pushed with no dialog open
      # answers as a missing selection does.
      _ when socket.assigns.show ->
        {:noreply, failed(socket, :error)}

      _ ->
        flash(:error, "No task selected.")
        {:noreply, reset(socket)}
    end
  end

  @impl true
  def handle_async(:mark_done, {:ok, {:ok, task, _summary}}, socket) do
    # State 5: the detail panel learns which task to focus BEFORE the shell
    # reloads it, so the Done badge remounts with the focus flag set.
    send_update(PlatformWeb.Tasks.TaskDetailComponent,
      id: "tasks-detail",
      mark_done_focus: task.id
    )

    send(self(), {:mark_done_completed, "Task marked done."})
    {:noreply, reset(socket)}
  end

  def handle_async(:mark_done, {:ok, {:error, {:status_changed, status}}}, socket) do
    send(self(), {:mark_done_stale})
    {:noreply, socket |> assign(:phase, :status_changed) |> assign(:new_status, status)}
  end

  def handle_async(:mark_done, {:ok, :timeout}, socket), do: {:noreply, failed(socket, :timeout)}

  # A crash may have landed after the commit, so it is reported like a
  # time-out: the outcome is unknown and "Nothing changed." is not said.
  def handle_async(:mark_done, {:exit, _reason}, socket), do: {:noreply, failed(socket, :timeout)}

  def handle_async(:mark_done, {:ok, _error}, socket), do: {:noreply, failed(socket, :error)}

  defp complete_within_limit(task, uid) do
    work =
      Elixir.Task.async(fn ->
        Tasks.complete_task(task, {:user, uid}, via: "task_panel", from_statuses: ["in_review"])
      end)

    case Elixir.Task.yield(work, @limit_ms) || Elixir.Task.shutdown(work, :brutal_kill) do
      {:ok, result} -> result
      _ -> :timeout
    end
  end

  # The secondary line is shown only while a review-phase agent holds a live
  # lease: `complete_task/3` abandons it, so only then is the line true.
  defp review_agent?(task_id) do
    task_id
    |> RuntimeSupervision.list_active_leases_for_task()
    |> Enum.any?(&(&1.phase == "review"))
  end

  # Close, Keep in review, Escape and the backdrop (task 01a23eab stage 5):
  # the server resets the dialog, and focus goes back to the panel's Mark
  # Done. Where that button no longer exists (state 7, the task left review;
  # or tasks.write was lost) the status badge holds focus instead: it is
  # focused first, and Mark Done, when present, takes it over. While marking
  # (state 4) the push is a server no-op and focus is not moved.
  # The literal target (this component's fixed id, mounted by the shell)
  # keeps the push visible to the /tasks event-wiring guard.
  defp close_js(:marking), do: JS.push("mark_done_close", target: "#tasks-mark-done")

  defp close_js(_phase) do
    JS.push("mark_done_close", target: "#tasks-mark-done")
    |> JS.focus(to: "[data-role=task-status-badge]")
    |> JS.focus(to: "[data-role=mark-done-in-review-button]")
  end

  defp failed(socket, failure) do
    socket
    |> assign(:phase, :error)
    |> assign(:failure, failure)
    |> update(:attempt, &(&1 + 1))
  end

  defp reset(socket) do
    socket
    |> assign(:show, false)
    |> assign(:phase, :confirm)
    |> assign(:checks, [])
    |> assign(:review_agent?, false)
    |> assign(:failure, :error)
    |> assign(:new_status, nil)
    |> assign_new(:attempt, fn -> 0 end)
  end

  defp flash(kind, message), do: send(self(), {:mark_done_flash, kind, message})
end

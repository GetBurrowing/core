defmodule PlatformWeb.AdminUpdatesLive do
  @moduledoc """
  `/admin/updates` (task 01a1b7b6 stage 3): the install's root admin turns
  automatic updates on or off, reads the channel, presses Update now and sees
  the last result. Everything goes through `Platform.Updates`, which talks to
  the host updater only through its inbox and its status file.

  ## Authorization

  The route is in the `:admin` live_session (ModuleGate), which admits any
  holder of the admin module. This page is narrower: `mount/3` AND every
  `handle_event/3` re-check `Platform.Tenancy.root_admin?/1`. A non-root
  event writes nothing and gets a flash error. `Platform.Updates` itself does
  not authorize; this view is its only caller.

  ## Refresh

  No PubSub topic: the view re-reads status.json every 5 s while connected.

  ## Copy and colour (design canvas 01a1b7b9)

  Orange (`primary`) is only the Update now button. A rollback is the safety
  net working, so it reads in the warning outline and never in red. A failed
  update always says why ("update failed · rollback blocked by migration").

  ## Held updates (task 01a24683 stage 3, design canvas 01a24689)

  The auto-update line always carries a qualifier ("Auto-update: On · Up to
  date", "On · Waiting for you"), so it never reads as a bare On. While the
  updater holds a release, the held block (`id="held"`, where the Inbox
  notice lands) says what is waiting, why, what is backed up and since when,
  and carries Update now. Its words come from `Platform.Updates.HoldCopy`;
  its facts from the status file plus `Platform.Updates.Holds.current/0`,
  which this page only reads (the hold watcher is the one writer). A hold
  row counts only while the status still points at its release, so the
  block goes on the first refresh after the updater reports otherwise.
  """

  use PlatformWeb, :live_view

  alias Platform.Tenancy
  alias Platform.Updates
  alias Platform.Updates.Hold
  alias Platform.Updates.HoldCopy
  alias Platform.Updates.Holds

  @refresh_ms 5_000

  @impl true
  def mount(_params, _session, socket) do
    if root?(socket) do
      if connected?(socket), do: schedule_refresh()

      {:ok,
       socket
       |> assign(:page_title, "Updates")
       |> assign(:pending_auto_update, nil)
       |> assign(:requested_at, nil)
       |> assign(:requested_from, nil)
       |> assign(:now, DateTime.utc_now())
       |> load_status()}
    else
      {:ok,
       socket
       |> put_flash(:error, "Only this install's root admin can manage updates.")
       |> redirect(to: ~p"/admin")}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if root?(socket) do
      handle_root_event(event, params, socket)
    else
      {:noreply, put_flash(socket, :error, "Only this install's root admin can manage updates.")}
    end
  end

  defp handle_root_event("set_auto_update", params, socket) do
    enabled = get_in(params, ["updates", "auto_update"]) == "true"

    case Updates.set_auto_update(enabled, socket.assigns[:current_user_record]) do
      :ok ->
        {:noreply,
         socket
         |> assign(:pending_auto_update, enabled)
         |> assign(:form, form_for(enabled))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:form, form_for(socket.assigns.auto_update))
         |> put_flash(:error, "The setting was not saved: the updater's inbox is unavailable.")}
    end
  end

  defp handle_root_event("update_now", _params, socket) do
    if socket.assigns.status_kind == :ok and socket.assigns.status.channel == "pinned" do
      {:noreply, put_flash(socket, :error, "Pinned: this server does not move.")}
    else
      case Updates.request(:update, socket.assigns[:current_user_record]) do
        {:ok, _request_id} ->
          {:noreply,
           socket
           |> assign(:requested_at, DateTime.utc_now())
           |> assign(:requested_from, {:checked_at, socket.assigns.status.last_checked_at})
           |> put_flash(:info, "Update requested.")}

        {:error, _reason} ->
          {:noreply,
           put_flash(socket, :error, "Update not requested: the updater's inbox is unavailable.")}
      end
    end
  end

  defp handle_root_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, socket |> assign(:now, DateTime.utc_now()) |> load_status()}
  end

  # A stray message (a shell broadcast, a late reply) must not crash an
  # admin page.
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  defp root?(socket), do: Tenancy.root_admin?(socket.assigns[:current_user_record])

  defp load_status(socket) do
    {kind, status} =
      case Updates.status() do
        %{} = status -> {:ok, status}
        :not_installed -> {:not_installed, nil}
        {:error, _} -> {:unreadable, nil}
      end

    published = status && status.auto_update
    pending = socket.assigns[:pending_auto_update]
    # Show what the admin chose until the updater publishes it.
    pending = if pending == published, do: nil, else: pending
    auto_update = if is_nil(pending), do: published != false, else: pending

    held = if kind == :ok, do: held(status, Holds.current())

    # Updating while the status is still the one Update now was pressed on:
    # the updater rewrites status.json only when its run ends.
    requested_from = socket.assigns[:requested_from]

    requested_from =
      if kind == :ok and requested_from == {:checked_at, status.last_checked_at},
        do: requested_from

    socket
    |> assign(:status_kind, kind)
    |> assign(:status, status)
    |> assign(:held, held)
    |> assign(:requested_from, requested_from)
    |> assign(:pending_auto_update, pending)
    |> assign(:auto_update, auto_update)
    |> assign(:form, form_for(auto_update))
  end

  # A hold row stays open until the watcher's next sweep, so the status
  # decides whether it still stands.
  @hold_stands ~w(held_irreversible checked deferred_meeting_live refused no_release_on_channel failed_rollback_blocked low_disk)

  @doc false
  # The held update as the page shows it, or nil: %{ids, last_try, since}.
  # `since` is nil until the hold watcher has recorded the hold.
  def held(%{} = status, hold) do
    digest = status.available && status.available.digest

    hold =
      case hold do
        %Hold{release_digest: ^digest} when is_binary(digest) -> hold
        _ -> nil
      end

    held? =
      status.last_result == "held_irreversible" or
        (hold != nil and status.last_result in @hold_stands)

    if held? do
      ids =
        case status.pending_irreversible do
          [_ | _] = ids -> ids
          _ -> (hold && hold.pending_irreversible) || []
        end

      %{ids: ids, last_try: last_try(status, hold), since: hold && hold.held_since}
    end
  end

  defp last_try(%{last_result: "refused", last_request: %{reason: "dump_failed"}}, _hold),
    do: "backup_failed"

  defp last_try(%{last_result: "failed_rollback_blocked"}, _hold), do: "update_failed"
  defp last_try(_status, %Hold{last_try: last_try}), do: last_try
  defp last_try(_status, nil), do: nil

  @doc false
  # The auto-update line's qualifier: {HoldCopy key, tone, glyph}. Tone
  # :warning only when something waits on a person (or the check failed).
  def qualifier(status, held, auto_update, updating?) do
    cond do
      status.channel == "pinned" -> {:pinned, :plain, nil}
      updating? -> {:updating, :plain, nil}
      held != nil and auto_update -> {:waiting, :warning, "hero-clock"}
      held != nil -> {:available, :plain, nil}
      status.error != nil -> {:couldnt_check, :warning, "hero-exclamation-triangle"}
      status.last_result == "deferred_meeting_live" -> {:meeting, :plain, nil}
      status.last_result == "never_run" -> {:not_checked, :plain, nil}
      status.last_result == "rolled_back" -> {:rolled_back, :plain, nil}
      status.last_result in ~w(rollback_failed failed_rollback_blocked) -> {:failed, :plain, nil}
      status.last_result == "not_pinnable" -> {:cant_update, :plain, nil}
      status.available != nil -> {:available, :plain, nil}
      true -> {:up_to_date, :plain, nil}
    end
  end

  defp form_for(enabled), do: to_form(%{"auto_update" => enabled}, as: :updates)

  # -- copy -------------------------------------------------------------------

  @doc false
  def short(nil), do: nil
  def short(commit) when is_binary(commit), do: String.slice(commit, 0, 7)

  @doc false
  # {glyph, words, tone}. Tone :error only when an update failed and the
  # server could not go back; a rollback is :warning, never :error.
  def result_line(%{last_result: result} = status) do
    reason = status.last_request && status.last_request.reason

    case result do
      "never_run" ->
        {"·", "not checked yet", :subtle}

      "ok" ->
        {"●", "updated", :success}

      "up_to_date" ->
        {"●", "up to date", :success}

      "checked" ->
        {"○", "checked", :subtle}

      "no_release_on_channel" ->
        {"·", "no release on this channel yet", :subtle}

      "skipped_bad_digest" ->
        {"·", "skipped a release that failed on this server", :subtle}

      "deferred_meeting_live" ->
        {"○", "waiting for the live meeting to end", :subtle}

      "held_irreversible" ->
        {"▲", "held · this release can't be rolled back automatically", :warning}

      "low_disk" ->
        {"▲", "not enough free disk to download the update", :warning}

      "rolled_back" ->
        {"↶", "rolled back", :warning}

      "rollback_failed" ->
        {"✕", "update failed · rollback did not restore health", :error}

      "failed_rollback_blocked" ->
        {"✕", "update failed · rollback blocked by migration", :error}

      "pinned" ->
        {"·", "pinned", :subtle}

      "not_pinnable" ->
        {"·", "can't update · this server's image has no registry digest", :subtle}

      "refused" ->
        {"·", refused_words(reason), :subtle}

      _ ->
        {"·", "unknown", :subtle}
    end
  end

  defp refused_words(nil), do: "request refused"
  defp refused_words(reason), do: "request refused · " <> String.replace(reason, "_", " ")

  @doc false
  # "2026-11-07T21:48:00Z" -> "2026-11-07 21:48" (UTC, minutes).
  def stamp(iso) when is_binary(iso), do: iso |> String.slice(0, 16) |> String.replace("T", " ")
  def stamp(_), do: nil

  @doc false
  def ago(nil, _now), do: nil

  def ago(iso, now) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} ->
        seconds = max(DateTime.diff(now, at), 0)

        cond do
          seconds < 60 -> "just now"
          seconds < 3600 -> "#{div(seconds, 60)} min ago"
          seconds < 86_400 -> "#{div(seconds, 3600)} h ago"
          true -> "#{div(seconds, 86_400)} d ago"
        end

      _ ->
        nil
    end
  end

  defp tone_class(:success), do: "text-success"
  defp tone_class(:warning), do: "rounded border border-warning px-1 text-warning"
  defp tone_class(:error), do: "text-error"
  defp tone_class(_), do: "text-subtle"

  defp headline(%{channel: channel} = status) do
    cond do
      channel == "pinned" ->
        nil

      status.available ->
        {"A newer #{channel} release is ready.", "text-info"}

      status.last_result in ["up_to_date", "ok"] ->
        {"You are on the latest #{channel} release.", nil}

      true ->
        nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full min-h-0 flex-col">
      <.breadcrumb segments={[
        %{label: "Admin", navigate: ~p"/admin"},
        %{label: "Updates", navigate: nil}
      ]} />
      <div class="flex items-center justify-between border-b border-edge px-4 py-3">
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Updates
        </h1>
      </div>

      <div class="flex-1 min-h-0 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto max-w-2xl space-y-4" data-role="updates-page">
          <%= case @status_kind do %>
            <% :not_installed -> %>
              <section
                class="rounded-xl border border-edge bg-base-100 p-4"
                data-role="updates-not-installed"
              >
                <p class="text-sm font-medium text-base-content">
                  The updater isn't installed on this server yet
                </p>
                <p class="mt-2 text-sm text-subtle">
                  Whoever holds this server's root key installs it once. The steps are under
                  "Updates" in the install guide (docs/burrow/installs.md).
                </p>
              </section>
            <% :unreadable -> %>
              <section
                class="rounded-xl border border-edge bg-base-100 p-4"
                data-role="updates-unreadable"
              >
                <p class="text-sm text-base-content">
                  The updater's status can't be read right now. It is rewritten after every check;
                  this page tries again every few seconds.
                </p>
              </section>
            <% :ok -> %>
              <.updates_card
                status={@status}
                held={@held}
                updating?={@requested_from != nil}
                form={@form}
                auto_update={@auto_update}
                pending_auto_update={@pending_auto_update}
                requested_at={@requested_at}
                now={@now}
              />
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  attr :status, :map, required: true
  attr :held, :map, default: nil
  attr :updating?, :boolean, default: false
  attr :form, :any, required: true
  attr :auto_update, :boolean, required: true
  attr :pending_auto_update, :any, default: nil
  attr :requested_at, :any, default: nil
  attr :now, :any, required: true

  defp updates_card(assigns) do
    status = assigns.status
    pinned? = status.channel == "pinned"
    deferred? = status.last_result == "deferred_meeting_live"
    held? = assigns.held != nil
    {glyph, words, tone} = result_line(status)

    {qualifier, qualifier_tone, qualifier_glyph} =
      qualifier(status, assigns.held, assigns.auto_update, assigns.updating?)

    assigns =
      assigns
      |> assign(:pinned?, pinned?)
      |> assign(:deferred?, deferred?)
      |> assign(:held?, held?)
      |> assign(:qualifier, HoldCopy.qualifier(qualifier))
      |> assign(:qualifier_tone, qualifier_tone)
      |> assign(:qualifier_glyph, qualifier_glyph)
      |> assign(:glyph, glyph)
      |> assign(:words, words)
      |> assign(:tone, tone)
      # The held block says what is waiting; the info headline would repeat
      # it in a colour the hold never uses.
      |> assign(:headline, if(held?, do: nil, else: headline(status)))
      |> assign(:running, short(status.current && status.current.commit))
      |> assign(:checked, ago(status.last_checked_at, assigns.now))
      |> assign(:result_at, stamp(status.last_checked_at))

    ~H"""
    <section class="rounded-xl border border-edge bg-base-100" data-role="updates-card">
      <div class="space-y-3 p-4">
        <p class="font-mono text-sm tabular-nums text-base-content" data-role="updates-meta">
          <span data-role="updates-channel">{@status.channel || "unknown"}</span>
          <span :if={@running}>{" · running " <> @running}</span>
          <span :if={@checked}>{" · checked " <> @checked}</span>
        </p>

        <p :if={@headline} class="text-sm text-base-content" data-role="updates-headline">
          <span :if={elem(@headline, 1)} class={elem(@headline, 1)}>○</span>
          {elem(@headline, 0)}
        </p>

        <%!-- One text run ("Auto-update: On · Waiting for you"): the spaces
             are text, not layout, so a screen reader never hears a bare On.
             "On · <qualifier>" is one unit that never wraps apart. --%>
        <p class="text-sm text-base-content" data-role="updates-auto-line">
          {HoldCopy.auto_label()}{" "}<span class="inline-block shrink-0 whitespace-nowrap"><span data-role="updates-auto-state">{HoldCopy.on_off(@auto_update)}</span><%= if @qualifier do %>{" · "}<span
              :if={@qualifier_glyph}
              class={[@qualifier_glyph, "size-4 align-[-3px] text-warning"]}
              aria-hidden="true"
            ></span>{if @qualifier_glyph, do: " "}<span
              class={@qualifier_tone == :warning && "text-warning"}
              data-role="updates-auto-qualifier"
            >{@qualifier}</span><% end %></span>
        </p>

        <div class="sr-only" aria-live="polite" data-role="updates-announce">
          {@held && HoldCopy.announcement(@held.last_try)}
        </div>

        <p
          :if={@held && HoldCopy.fault(@held.last_try)}
          class="text-sm text-error"
          data-role="updates-fault"
          data-last-try={@held.last_try}
        >
          {HoldCopy.fault(@held.last_try)}
        </p>

        <.held_block
          :if={@held}
          held={@held}
          auto_update={@auto_update}
          now={@now}
        />

        <p class="text-sm" data-role="updates-last-result" data-result={@status.last_result}>
          <span class="text-subtle">Last result:</span>
          <span class={tone_class(@tone)}>{@glyph} {@words}</span>
          <span :if={@result_at} class="font-mono text-xs tabular-nums text-subtle">
            {@result_at} UTC
          </span>
        </p>

        <p
          :if={@status.last_rollback}
          class="text-sm text-base-content"
          data-role="updates-last-rollback"
        >
          <span class="rounded border border-warning px-1 text-warning">↶ rolled back</span>
          <span class="font-mono text-xs tabular-nums">
            {short(Updates.commit(@status.last_rollback.from)) || "?"} → {short(
              Updates.commit(@status.last_rollback.to)
            ) || "?"}
            <span :if={@status.last_rollback.at} class="text-subtle">
              · {stamp(@status.last_rollback.at)} UTC
            </span>
          </span>
        </p>

        <p :if={@deferred?} class="text-sm text-base-content" data-role="updates-deferred">
          Waiting: a meeting is live<span :if={@status.deferred_since}>
            (since <span class="font-mono tabular-nums">{stamp(@status.deferred_since)} UTC</span>)</span>.
          Starts when the live meeting ends.
        </p>
      </div>

      <.form
        for={@form}
        id="admin-updates-form"
        phx-change="set_auto_update"
        class="flex items-center justify-between gap-4 border-t border-edge p-4"
      >
        <div class="min-w-0">
          <p class="text-sm font-medium text-base-content">Update automatically</p>
          <p class="text-xs text-subtle" data-role="updates-auto-note">
            <%= cond do %>
              <% @pending_auto_update != nil -> %>
                Saved. The server picks it up in a moment.
              <% @pinned? -> %>
                A pinned server never updates on its own.
              <% @held? -> %>
                {HoldCopy.toggle_note_held()}
              <% true -> %>
                Checks for a new {@status.channel || ""} release every hour.
            <% end %>
          </p>
        </div>
        <.input
          field={@form[:auto_update]}
          type="checkbox"
          class="toggle toggle-sm"
          aria-label="Update automatically"
          data-role="updates-auto-update"
        />
      </.form>

      <div class="space-y-2 border-t border-edge p-4">
        <p :if={@pinned?} class="text-sm text-base-content" data-role="updates-pinned">
          Pinned: this server does not move.
        </p>
        <button
          :if={not @held?}
          type="button"
          phx-click="update_now"
          class="btn btn-primary btn-sm"
          disabled={@pinned?}
          data-role="updates-update-now"
        >
          Update now
        </button>
        <p :if={@requested_at} class="text-xs text-subtle" data-role="updates-requested">
          Requested. The result shows here when the server finishes.
        </p>
        <p :if={not @pinned?} class="text-xs leading-relaxed text-subtle">
          Burrow downloads the new version and restarts, which takes a few minutes. It waits for
          any live meeting to end first. If the new version does not report healthy within
          10 minutes, Burrow switches back to the version you are on now.
        </p>
      </div>
    </section>
    """
  end

  attr :held, :map, required: true
  attr :auto_update, :boolean, required: true
  attr :now, :any, required: true

  # The held block: warning wash and left warning rule while auto-update is
  # on (U3); plain when it is off (U7b), because then the admin chose to
  # update by hand. Update now sits on its own row below What changes, so
  # opening the disclosure never moves it.
  defp held_block(assigns) do
    assigns =
      assigns
      |> assign(:listed, HoldCopy.listed(assigns.held.ids))
      |> assign(:unlisted?, HoldCopy.unlisted?(assigns.held.ids))
      |> assign(:changes, HoldCopy.changes_line(assigns.held.ids))

    ~H"""
    <div
      id="held"
      class={[
        "space-y-2 rounded-box p-3 text-sm text-base-content",
        @auto_update &&
          "border-l border-warning bg-[color-mix(in_srgb,var(--color-warning)_10%,var(--color-base-100))]"
      ]}
      data-role="updates-held"
      data-wash={to_string(@auto_update)}
    >
      <h2 class="text-base font-semibold" data-role="updates-held-heading">
        {HoldCopy.page_heading()}
      </h2>
      <p :if={@changes} class="text-secondary" data-role="updates-held-changes">{@changes}</p>
      <p data-role="updates-held-why">{HoldCopy.page_why(@auto_update)}</p>
      <p data-role="updates-held-backup">{HoldCopy.page_backup()}</p>
      <p :if={@held.since} class="text-secondary" data-role="updates-held-since">
        {HoldCopy.page_since(@held.since, @now)}
      </p>
      <details data-role="updates-what-changes">
        <summary class="min-h-11 cursor-pointer py-2 sm:min-h-0">
          {HoldCopy.what_changes()}
        </summary>
        <ul class="space-y-2 pt-1">
          <li :for={id <- @listed} data-role="updates-change">
            <span class="block">{HoldCopy.change_entry()}</span>
            <span class="block break-all font-mono text-xs text-secondary">{id}</span>
          </li>
          <li :if={@unlisted?} data-role="updates-change-unlisted">{HoldCopy.unlisted()}</li>
        </ul>
      </details>
      <div class="pt-1">
        <button
          type="button"
          phx-click="update_now"
          class="btn btn-primary min-h-11 w-full sm:w-auto"
          data-confirm={HoldCopy.update_now_confirm()}
          data-role="updates-update-now"
        >
          {HoldCopy.update_now()}
        </button>
      </div>
    </div>
    """
  end
end

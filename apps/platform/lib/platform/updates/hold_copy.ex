defmodule Platform.Updates.HoldCopy do
  @moduledoc """
  Every word a held update shows, in one module (task 01a24683 stage 2).

  The notice an install admin gets in the Inbox (`Platform.Updates.HoldNotices`)
  reads its title and body from here, and so do the Inbox row's action and
  fault line. Later surfaces (the Updates page) add their strings here too, so
  a change to what a held update says is one edit.

  Whether a held update applies itself is not decided; these strings describe
  today's rule only (the update waits for an admin), and nothing here presumes
  when it runs.

  Dates read `22 Nov`; elapsed time reads `(today)`, `(1 day)`, `(13 days)`.
  Times are shown in UTC.
  """

  alias Platform.Updates.Hold

  @waiting_title "An update is waiting for you"
  @replaced_title "Replaced by a newer update"

  @why "This update waits for an admin because it changes stored data in a way only the backup can reverse."
  # The updater's backup is a dump of the core database, so the sentence names
  # the database rather than promising a full backup.
  @backup "Burrow backs up the database first."
  @auto_on "Auto-update is on."
  @auto_off "Auto-update is now off."

  @backup_failed "The backup didn't finish, so the update wasn't started. Your install is unchanged."
  # The updater reports `failed_rollback_blocked` and restores nothing, so the
  # sentence claims no restore.
  @update_failed "The update didn't finish."
  @see_updates "See Updates."

  @open_label "Open Updates"
  @open_accessible_name "Open Updates to review the waiting update"
  @notice_url "/admin/updates#held"

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc "The Inbox row's url: Admin -> Updates with the held block in view."
  @spec notice_url() :: String.t()
  def notice_url, do: @notice_url

  @doc "The Inbox row's action label."
  @spec open_label() :: String.t()
  def open_label, do: @open_label

  @doc "The Inbox row's action, as a screen reader names it."
  @spec open_accessible_name() :: String.t()
  def open_accessible_name, do: @open_accessible_name

  @doc """
  The notice's `%{title, body}` for a hold as it stands:

    * open: the waiting title; the body is the fault sentence (when a try
      failed) followed by the why, the backup, the auto-update sentence and
      the since date;
    * replaced: `Replaced by a newer update`, no body;
    * applied: `Updated on <date>. Nothing more to do.`, no body.
  """
  @spec notice(Hold.t()) :: %{title: String.t(), body: String.t() | nil}
  def notice(%Hold{resolution: "replaced"}), do: %{title: @replaced_title, body: nil}

  def notice(%Hold{resolution: "applied"} = hold),
    do: %{title: applied_title(hold.resolved_at), body: nil}

  def notice(%Hold{} = hold) do
    sentences = [
      notice_fault(hold.last_try),
      @why,
      @backup,
      auto_sentence(hold.auto_update),
      "Waiting since #{date(hold.held_since)}."
    ]

    %{title: @waiting_title, body: sentences |> Enum.reject(&is_nil/1) |> Enum.join(" ")}
  end

  @doc "`Updated on <date>. Nothing more to do.`"
  @spec applied_title(DateTime.t() | nil) :: String.t()
  def applied_title(%DateTime{} = at), do: "Updated on #{date(at)}. Nothing more to do."
  def applied_title(nil), do: "Updated. Nothing more to do."

  @doc """
  The notice's fault sentence for a `last_try`, ending in `See Updates.`, or
  nil when no try failed. The Inbox row renders it in the `error` slot.
  """
  @spec notice_fault(String.t() | nil) :: String.t() | nil
  def notice_fault(last_try) do
    case fault(last_try) do
      nil -> nil
      sentence -> sentence <> " " <> @see_updates
    end
  end

  @doc "The fault sentence for a `last_try`, without the pointer to Updates."
  @spec fault(String.t() | nil) :: String.t() | nil
  def fault("backup_failed"), do: @backup_failed
  def fault("update_failed"), do: @update_failed
  def fault(_), do: nil

  @doc "The notice's auto-update sentence."
  @spec auto_sentence(boolean() | nil) :: String.t()
  def auto_sentence(false), do: @auto_off
  def auto_sentence(_on_or_unknown), do: @auto_on

  @doc "A date as `22 Nov` (UTC)."
  @spec date(DateTime.t()) :: String.t()
  def date(%DateTime{} = at) do
    %DateTime{day: day, month: month} = DateTime.shift_zone!(at, "Etc/UTC")
    "#{day} #{Enum.at(@months, month - 1)}"
  end

  @doc "Whole days from `since` to `now` in words: `(today)`, `(1 day)`, `(13 days)`."
  @spec elapsed(DateTime.t(), DateTime.t()) :: String.t()
  def elapsed(%DateTime{} = since, %DateTime{} = now) do
    days =
      Date.diff(
        DateTime.to_date(DateTime.shift_zone!(now, "Etc/UTC")),
        DateTime.to_date(DateTime.shift_zone!(since, "Etc/UTC"))
      )

    case max(days, 0) do
      0 -> "(today)"
      1 -> "(1 day)"
      n -> "(#{n} days)"
    end
  end

  @doc "`22 Nov (13 days)`."
  @spec since(DateTime.t(), DateTime.t()) :: String.t()
  def since(%DateTime{} = since, %DateTime{} = now), do: "#{date(since)} #{elapsed(since, now)}"
end

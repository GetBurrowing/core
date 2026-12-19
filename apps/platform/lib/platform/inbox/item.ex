defmodule Platform.Inbox.Item do
  @moduledoc """
  Schema for the `inbox_items` table — one durable per-user attention row.

  An inbox item is a single notification addressed to exactly one user. It
  points back at the source that produced it via the `(source_type, source_id)`
  pair, which is a deliberately loose cross-schema pointer (NOT a foreign key):
  the source may live in `chat_messages`, `tasks`, `review_requests`,
  `meetings`, etc.

  `kind` and `source_type` are extensible string enums guarded by the changeset
  (`@kinds` / `@source_types`). Read status (`read_at`) is orthogonal to
  dismissal (`dismissed_at`): dismissal removes a row from the unread list,
  reading does not. Dismissal is per-ROW — see `Platform.Inbox` for the
  "dismiss = gone; @mention = back" semantics.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  # `meeting_invited` and `meeting_starting` are deliberately distinct kinds:
  # an INVITE is asynchronous ("you are on the list for a meeting later"),
  # while `meeting_starting` fires when the meeting is beginning NOW. Different
  # trigger, different urgency, different copy — and only a typed invite row can
  # be grouped or counted as an invite. No migration is needed to add a kind:
  # `inbox_items.kind` is a plain string column with no DB CHECK; the enum is
  # guarded solely by `validate_inclusion(:kind, @kinds)` below.
  # `lifecycle_step_failed` (task 019fe1b6-f1ee-73d4-8e6f-bd9f191c6a95 stage 4)
  # is the destination for a NON-AWAITED lifecycle hook step that fails after
  # the edge has already reported its outcome. It cannot be folded into the
  # edge's own `complete / not_applicable / failed` result — by the time it
  # fails the task has moved on and that result is history — so without a
  # durable row of its own the failure would be a log line nobody reads. See
  # `Platform.Lifecycle.Executor.settle_detached/2`.
  # `briefing` (task 01a15ee1-48c8-7000-a8f1-33a5586cb458 stage 1) is the
  # day's insight briefing: ONE row per person per `digest_date`, written and
  # refreshed only by `Platform.Inbox.upsert_briefing_item/2`, with
  # `source_type: "briefing"` and `source_id` = the `memory_briefings` id.
  # `meeting_briefing` (task 01a1694a stage 2) is a concluded meeting's
  # after-action briefing: ONE row per attendee per meeting, written and
  # refreshed only by `Platform.Inbox.upsert_meeting_briefing_item/3`, with
  # `source_type: "meeting_briefing"` and `source_id` = the
  # `meeting_briefings` id.
  # `meeting_cancelled` (task 01a19e7f stage 2) is a meeting being called
  # off, emitted by `Platform.Meetings.MeetingNotifier` for every recipient.
  # It is a final fact, so `Platform.Inbox` gives it no `row_stale?/1`
  # clause: the row stays until the person dismisses it.
  # `ux_decision` (task 01a1af00 stage 3) is one question the UX friction
  # watch puts to one human (`Platform.Ux.Decisions`), with
  # `source_type: "ux_finding"` and `source_id` = the `ux_findings` id. It is
  # NOT an approval: it is answered in the Inbox (Build it / Try the other
  # option / Not now), never approved or rejected.
  # `mailbox_reassigned` (task 01a1ea5b stage 4) tells the previous owner of
  # a personal mailbox that an org admin moved it (`Platform.Mail.Ownership.
  # set_owner/3`), with `source_type: "mail_account"` and `source_id` = the
  # `mail_accounts` id. Its title names the admin, the address and the new
  # owner and carries no mail content. A final fact: no `row_stale?/1`
  # clause, acknowledged on open.
  # `mail_priority` (task 01a1f426 stage 3) tells a reader a top-tier email
  # landed between briefings (`Platform.Mail.Triage.notify_top/2`), with
  # `source_type: "mail_triage_item"` and `source_id` = the
  # `mail_triage_items` id. Like `mailbox_reassigned` it carries no mail
  # content: "An email needs you" / "In <mailbox name>. Open the briefing to
  # see why." Acknowledged on open.
  # `content_report` (task 01a1934d stage 3) tells each install admin a
  # person reported a chat message (`Platform.Chat.Moderation.report_message/3`),
  # with `source_type: "content_report"` and `source_id` = the
  # `content_reports` id. It links to `/admin/reports`, where the report is
  # resolved; resolving dismisses every admin's row. Acknowledged on open.
  # `update_held` (task 01a24683 stage 2) tells each root-org admin
  # (`Platform.Accounts.install_admins/0`) that the host updater is holding a
  # release for an admin (`Platform.Updates.HoldNotices`), with
  # `source_type: "update_hold"` and `source_id` = the `update_holds` id. It
  # links to `/admin/updates#held`. Sent once per held release and then
  # changed in place (`Platform.Inbox.update_by_source/3`) as the hold is
  # replaced, applied, or a try fails. Acknowledged on open.
  # `agent_sign_in_expired` (task 01a27560 stage 3) tells each root-org admin
  # that a native agent's Claude sign-in failed and needs renewing
  # (`Platform.AgentHost.SignInNotices`), with `source_type: "agent_sign_in"`
  # and `source_id` = the agent id. It links to the agent's sign-in screen.
  # One row per admin per episode; dismissed when the sign-in is renewed.
  # Listed on open.
  # `meeting_completion_parked` (task 01a28658 stage 1) tells the person who
  # ran a meeting (else its creator, else the first install admin) that its
  # scribe or triage officer stopped being redelivered after the cap
  # (`Platform.Meetings.Completion`), with `source_type: "meeting"` and
  # `source_id` = the meeting id. One row per park. Acknowledged on open.
  @kinds ~w(chat_mention task_plan_review review_request_pending meeting_starting meeting_invited meeting_cancelled task_sponsor_assigned lifecycle_step_failed briefing meeting_briefing ux_decision mailbox_reassigned mail_priority content_report update_held agent_sign_in_expired meeting_completion_parked)
  # `task_review` is the per-task rollup source for review-gate attention rows:
  # one durable row per (sponsor, task) regardless of how many review requests
  # the task fans out (see `Platform.Tasks.ReviewRequests`). Kept distinct from
  # the plain `task` source so a rollup dismissal never touches a
  # `task_sponsor_assigned` / `task_plan_review` row that shares the task id.
  @source_types ~w(chat_message task review_request meeting task_review briefing meeting_briefing ux_finding mail_account mail_triage_item content_report update_hold agent_sign_in)

  # `inbox_items.title` is `varchar(255)` (`add(:title, :string)` in
  # `20260723185711_create_inbox_items.exs`). Producers build titles as a
  # prefix plus user text ("You're now sponsoring: <task title>", where
  # `tasks.title` is itself up to 255), so an over-long title must be cut
  # here, for every producer, rather than reach Postgres: a 22001 inside a
  # caller's transaction aborts that transaction even when the producer
  # rescues it (prod 2026-10-23: every long-titled task insight rolled back).
  @title_max 255
  @ellipsis "…"

  @type t :: %__MODULE__{}

  schema "inbox_items" do
    belongs_to(:user, Platform.Accounts.User)
    field(:kind, :string)
    field(:source_type, :string)
    # Plain uuid, not a belongs_to — the source lives in another schema.
    field(:source_id, Ecto.UUID)
    field(:title, :string)
    field(:body, :string)
    field(:url, :string)
    field(:read_at, :utc_datetime_usec)
    field(:dismissed_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  The allowed `kind` values (extensible enum guarded by the changeset):
  core's own, then every registered extension's (`Platform.Extension`
  `inbox_kinds/0`). Read per call, never captured in an attribute, so a kind
  is accepted only while its extension is registered.
  """
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds ++ Enum.map(Platform.Extensions.inbox_kinds(), & &1.kind)

  @doc """
  The allowed `source_type` values: core's own, then every registered
  extension's, read per call like `kinds/0`.
  """
  @spec source_types() :: [String.t()]
  def source_types,
    do: Enum.uniq(@source_types ++ Enum.map(Platform.Extensions.inbox_kinds(), & &1.source_type))

  @doc "Core's own kinds, without any extension's (the clash check's reference list)."
  @spec core_kinds() :: [String.t()]
  def core_kinds, do: @kinds

  @doc "Core's own source types, without any extension's."
  @spec core_source_types() :: [String.t()]
  def core_source_types, do: @source_types

  @doc """
  Build a changeset for an inbox item.

  Requires `user_id`, `kind`, `source_type`, `source_id` and `title`; guards
  `kind` / `source_type` against their enums and asserts the `user_id` foreign
  key. A `title` longer than the column is truncated (see `truncate_title/1`),
  never rejected.
  """
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(item, attrs) do
    item
    |> cast(attrs, [
      :user_id,
      :kind,
      :source_type,
      :source_id,
      :title,
      :body,
      :url,
      :read_at,
      :dismissed_at
    ])
    |> update_change(:title, &truncate_title/1)
    |> validate_required([:user_id, :kind, :source_type, :source_id, :title])
    |> validate_inclusion(:kind, kinds())
    |> validate_inclusion(:source_type, source_types())
    |> foreign_key_constraint(:user_id)
  end

  @doc """
  Fit `title` into the `varchar(255)` column. Unchanged when it fits;
  otherwise cut on a grapheme boundary and ended with "…", the whole at most
  255 characters. Postgres counts code points, not graphemes, so the budget
  is measured in code points and a grapheme is never split.
  """
  @spec truncate_title(String.t() | nil) :: String.t() | nil
  def truncate_title(title) when is_binary(title) do
    if codepoints(title) <= @title_max do
      title
    else
      budget = @title_max - codepoints(@ellipsis)

      title
      |> String.graphemes()
      |> Enum.reduce_while({[], 0}, fn g, {acc, used} ->
        used = used + codepoints(g)
        if used <= budget, do: {:cont, {[g | acc], used}}, else: {:halt, {acc, used}}
      end)
      |> elem(0)
      |> Enum.reverse()
      |> IO.iodata_to_binary()
      |> Kernel.<>(@ellipsis)
    end
  end

  def truncate_title(title), do: title

  defp codepoints(string), do: string |> String.codepoints() |> length()
end

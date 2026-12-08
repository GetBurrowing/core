defmodule Platform.Mobile.WidgetFeed do
  @moduledoc """
  The one read behind `GET /api/app/widgets` (task 01a21e75 stage 1): the
  data for the iOS Waiting on you, Blocked for you, Recent and Shipped today
  widgets, in ONE response, so a widget refresh costs one request per install
  however many of those widgets are placed.

  Mirrors `Platform.Mobile.counts_for_user/1`: keyed off the caller's own
  user only, `as_of` read BEFORE every section.

  ## Sections

    * `waiting` (task 01a23870): everything waiting on the user, from two
      halves read after ONE `Platform.Inbox.reconcile_for_user/1` (ADR 0049,
      the single owner of clearing; this module adds no staleness rule):
      - APPROVALS: `Platform.Mobile.AppEntities.approvals_scope/1`, the same
        query the app's approvals list (`GET /api/app/approvals`) reads, so
        the two cannot disagree: plan reviews (`task_plan_review`) and
        review rollups (`review_request_pending`) in the reachable inbox
        LIST, so an opened but undecided approval still counts. Both rows
        go to the task SPONSOR (nothing records a plan approver before
        approval). A row whose task cannot be found stays counted, as
        /inbox shows it. Row `kind` is `plan`, `sign_off` (the newest
        pending review request is on a `manual_approval` validation) or
        `review` (any other validation kind, or none found in a race). On
        main the only producer of review requests is the
        `review_request_create` tool, documented for `manual_approval`
        gates; it does not refuse other kinds, so `review` is reachable.
      - MENTIONS: agent messages that tag the user and that the user has
        not answered. An inbox row of kind `chat_mention` (`source_type:
        "chat_message"`) in the same reachable LIST, whose message is not
        deleted, is agent-authored (the `Inbox.mention_authors/1` test:
        `author_participant_type == "agent"` or an `author_agent_id`), was
        posted in the last 30 days, and has NO later message by the user in
        the same space (`Platform.Chat.user_posted_after_query/1`). A
        mention row opened in /inbox but unanswered still counts; a mention
        whose message the user has READ IN CHAT does not, because the
        reconcile dismisses it (`row_stale?/1`), so it leaves the widget on
        the next fetch exactly as it leaves /inbox on the next shell mount.
      `count` is approvals plus mentions. At most 5 rows: approvals first,
      oldest-waiting first (they hold up work for others), then mentions
      newest first. Every row has `kind` (`plan` | `review` | `sign_off` |
      `mention`), `task_id` (nil for a mention) and `title` (the task title
      for an approval, nil for a mention), plus `item_id`,
      `space_path_segment`, `asker`, `summary` and `at`, which are never
      nil on an approval row: build 23 of the iOS app decodes them as
      non-optional strings, and one null fails its decode of the WHOLE
      feed. On an approval `asker` is the kind words (`Plan to approve`,
      `Review requested`, `Sign-off needed`), `summary` the task title cut
      by `summary/1`, `space_path_segment` the task's execution space or
      `""`. `counted` lists the kinds counted (`mention`, `plan`,
      `review`, `sign_off`) so a client can tell this core from an older
      one (key absent) and draw a dash, never 0.
    * `blocked`: the blocked tasks the person can act on. A task with
      `status == "blocked"`, not soft-deleted, that the user sponsors
      (`sponsor_user_id`) or is the user assignee of (`assignee_type ==
      "user"`), in a project the user can see (`Platform.Tasks.
      list_projects_for_user/1`, the visibility the app's project picker
      uses). `count` plus the 3 most recently updated, each with the first
      line of `metadata["blocked_reason"]` (stamped by the orchestration
      layer) cut to 80 characters.
    * `recent`: the user's 4 Chat conversations (`Chat.chat_surface_kinds/0`,
      not archived, on the rail) with the newest non-deleted message, newest
      first, each with an `unread` flag from `Chat.unread_counts_for_user/1`.
    * `shipped`: tasks in visible projects, not soft-deleted, with a phase
      transition to `done` at or after the start of today in
      `Platform.Memory.Insights.Disseminator.timezone/0` (the briefing's
      zone). `count` and the newest one's title.
    * `agents` ("Agents now", task 01a21e75 device rev 5): work that is
      moving RIGHT NOW. A row needs BOTH: (1) the task's current plan (the
      latest approved or completed version) has a stage whose status is
      `running`, and (2) a sign of life within the last 60 minutes
      (`@active_within_minutes`): a stage started or completed, a validation
      evaluated, or a runtime ack, heartbeat, progress, start or finish
      event. `tasks.updated_at` is NOT a sign of life (batch touches bump
      it). The task: an agent is its current assignee (`assignee_type ==
      "agent"`), not soft-deleted, in a visible project (the same
      visibility as `blocked`), status `in_progress`, `in_review` or
      `deploying`. Blocked tasks are LEFT OUT, as is a task whose
      `metadata["blocked_reason"]` (no ack, safety net, dead letter) was
      stamped at or after its last sign of life. ONE row per agent, its most
      recently active such task; newest first, at most 6. Idle agents have
      no row. Each row: `agent_id`, `agent` (the agent's name), `task_id`,
      `label` (the title cut to 24 characters on a word boundary with an
      ellipsis, `label/1`), `title` (whole, the on-device summary's input
      and cache key), `task_status`, `stage` (`%{position, total}`),
      `stage_status` (`state/2`: `review`, `deploying`, or `running`),
      `active_at` (the last sign of life, so clients can merge installs), and
      `brief`: the first 300 characters of the description on one line
      (markup stripped), the ONLY description text sent, as input for the
      app's on-device summary (the app writes a 2 to 4 word label from the
      title and brief and never sends either anywhere).

  ## Message text

  A mention row never carries the message body: `summary` is ONE line (the
  content with `@[...]` mention tokens reduced to their names, markdown
  markers stripped and all whitespace, newlines included, collapsed), cut to
  100 characters with an ellipsis. Nothing in this module logs.

  Options: `:now` (DateTime, default `DateTime.utc_now/0`).
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.Inbox
  alias Platform.Memory.Insights.Disseminator
  alias Platform.Mobile.AppEntities
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Agents.Agent
  alias Platform.Orchestration.RuntimeEvent
  alias Platform.Tasks.{PhaseTransition, Plan, ReviewRequests, Stage, Task, Validation}

  @window_days 30
  @waiting_rows 5
  @blocked_rows 3
  @recent_rows 4
  @summary_max 100
  @reason_max 80
  @agent_rows 6
  @label_max 24
  @brief_max 300
  # Agents now shows only work moving NOW: a sign of life this recent.
  @active_within_minutes 60
  @runtime_activity ~w(execution.acked execution.heartbeat execution.progress execution.started execution.finished)
  @working_statuses ~w(in_progress in_review deploying)
  @ellipsis "…"
  # Every kind `waiting` counts, sent as `waiting.counted` so a client can
  # tell a core that counts approvals from an older one (key absent).
  @counted_kinds ~w(mention plan review sign_off)
  @kind_words %{
    "plan" => "Plan to approve",
    "review" => "Review requested",
    "sign_off" => "Sign-off needed"
  }

  @type t :: %{
          as_of: DateTime.t(),
          waiting: %{count: non_neg_integer(), rows: [map()], counted: [String.t()]},
          blocked: %{count: non_neg_integer(), rows: [map()]},
          recent: %{rows: [map()]},
          shipped: %{count: non_neg_integer(), newest_title: String.t() | nil},
          agents: %{rows: [map()]}
        }

  @spec for_user(User.t(), keyword()) :: t()
  def for_user(%User{} = user, opts \\ []) do
    as_of = DateTime.utc_now()
    now = Keyword.get(opts, :now) || as_of
    project_ids = visible_project_ids(user)

    %{
      as_of: as_of,
      waiting: waiting(user, now),
      blocked: blocked(user, project_ids),
      recent: recent(user),
      shipped: shipped(project_ids, now),
      agents: agents(project_ids, now)
    }
  end

  # ── waiting ────────────────────────────────────────────────────────────

  defp waiting(%User{id: user_id} = user, now) do
    # ONE reconcile, before both halves (ADR 0049): a decided plan, a
    # resolved review and a mention read in chat leave, as on /inbox.
    Inbox.reconcile_for_user(user_id)

    approvals = AppEntities.approvals_scope(user)
    mentions = mention_scope(user, now)

    approval_count = Repo.aggregate(approvals, :count)
    mention_count = Repo.aggregate(mentions, :count)

    approval_rows = approval_rows(approvals)
    mention_rows = mention_rows(mentions, @waiting_rows - length(approval_rows))

    %{
      count: approval_count + mention_count,
      rows: approval_rows ++ mention_rows,
      counted: @counted_kinds
    }
  end

  # Approvals first, oldest-waiting first: they hold up work for others.
  defp approval_rows(approvals) do
    approvals
    |> order_by([i], asc: i.inserted_at, asc: i.id)
    |> limit(@waiting_rows)
    |> Repo.all()
    |> AppEntities.describe_approvals()
    |> Enum.map(fn a ->
      kind = display_kind(a.kind, a.task_id)

      %{
        item_id: a.id,
        kind: kind,
        task_id: a.task_id,
        title: a.title,
        space_path_segment: a.space_path_segment || "",
        asker: Map.fetch!(@kind_words, kind),
        summary: summary(a.title),
        at: a.inserted_at
      }
    end)
  end

  # Review vs sign-off is DISPLAY only: the kind of the validation behind the
  # task's newest pending review request. No request found (resolved in a
  # race) reads as a review.
  defp display_kind("plan", _task_id), do: "plan"

  defp display_kind("review", task_id) when is_binary(task_id) do
    case ReviewRequests.list_pending_for_task(task_id) do
      [request | _] ->
        case Repo.preload(request, :validation).validation do
          %Validation{kind: "manual_approval"} -> "sign_off"
          _ -> "review"
        end

      [] ->
        "review"
    end
  end

  defp display_kind("review", _task_id), do: "review"

  defp mention_scope(%User{id: user_id} = user, now) do
    since = DateTime.add(now, -@window_days * 86_400, :second)

    answered = Chat.user_posted_after_query(user_id)

    user_id
    |> Inbox.reachable_unread_scope(
      Platform.Tenancy.external_user?(user),
      Platform.Access.Scope.for_user(user)
    )
    |> where([i], i.kind == "chat_mention" and i.source_type == "chat_message")
    |> join(:inner, [i], m in Message, as: :message, on: m.id == i.source_id)
    |> where([message: m], is_nil(m.deleted_at))
    |> where(
      [message: m],
      m.author_participant_type == "agent" or not is_nil(m.author_agent_id)
    )
    |> where([message: m], m.inserted_at >= ^since)
    |> where([i], not exists(subquery(answered)))
  end

  defp mention_rows(_mentions, room) when room <= 0, do: []

  defp mention_rows(mentions, room) do
    mentions
    |> join(:inner, [message: m], s in Space, as: :space, on: s.id == m.space_id)
    |> order_by([message: m], desc: m.id)
    |> limit(^room)
    |> select([i, message: m, space: s], %{
      item_id: i.id,
      space: %{id: s.id, org_id: s.org_id, slug: s.slug},
      asker: m.author_display_name,
      content: m.content,
      at: m.inserted_at
    })
    |> Repo.all()
    |> Enum.map(fn row ->
      %{
        item_id: row.item_id,
        kind: "mention",
        task_id: nil,
        title: nil,
        space_path_segment: Chat.space_path_segment(row.space),
        asker: row.asker,
        summary: summary(row.content),
        at: row.at
      }
    end)
  end

  @doc """
  One line of `content`: `@[Name]` tokens reduced to `Name`, markdown links
  to their text, markdown markers stripped, whitespace (newlines included)
  collapsed to single spaces, cut to #{@summary_max} characters with an
  ellipsis. `nil` and blank content give `""`.
  """
  @spec summary(String.t() | nil) :: String.t()
  def summary(content), do: one_line(content, @summary_max)

  defp one_line(nil, _max), do: ""

  defp one_line(content, max) when is_binary(content) do
    content
    |> strip_markup()
    |> collapse_whitespace()
    |> cut(max)
  end

  defp strip_markup(text) do
    text
    |> then(&Regex.replace(~r/@\[([^\[\]]+)\]/u, &1, "\\1"))
    |> then(&Regex.replace(~r/!?\[([^\[\]]*)\]\([^)\s]*\)/u, &1, "\\1"))
    |> then(&Regex.replace(~r/^[ \t]*(?:\#{1,6}|>+|[-*+]|\d+[.)])[ \t]+/mu, &1, ""))
    |> then(&Regex.replace(~r/```[^\n]*|\*\*|__|~~|`|\*/u, &1, ""))
  end

  defp collapse_whitespace(text), do: text |> String.split() |> Enum.join(" ")

  defp cut(text, max) do
    if String.length(text) > max do
      String.trim_trailing(String.slice(text, 0, max)) <> @ellipsis
    else
      text
    end
  end

  # ── blocked ────────────────────────────────────────────────────────────

  defp blocked(%User{id: user_id}, project_ids) do
    base =
      from(t in Task,
        where: t.status == "blocked" and is_nil(t.deleted_at),
        where: t.project_id in ^project_ids,
        where:
          t.sponsor_user_id == ^user_id or
            (t.assignee_type == "user" and t.assignee_id == ^user_id)
      )

    count = Repo.aggregate(base, :count)

    rows =
      base
      |> order_by([t], desc: t.updated_at, desc: t.id)
      |> limit(@blocked_rows)
      |> select([t], %{id: t.id, title: t.title, metadata: t.metadata})
      |> Repo.all()
      |> Enum.map(fn t -> %{id: t.id, title: t.title, reason: reason(t.metadata)} end)

    %{count: count, rows: rows}
  end

  defp reason(%{"blocked_reason" => text}) when is_binary(text) do
    line =
      text
      |> String.split(["\r\n", "\n", "\r"], parts: 2)
      |> hd()
      |> String.trim()

    if line == "", do: nil, else: cut(line, @reason_max)
  end

  defp reason(_metadata), do: nil

  # ── recent ─────────────────────────────────────────────────────────────

  defp recent(%User{id: user_id}) do
    latest =
      from(m in Message,
        where: is_nil(m.deleted_at),
        group_by: m.space_id,
        select: %{space_id: m.space_id, at: max(m.inserted_at)}
      )

    spaces =
      from(p in Participant,
        join: s in Space,
        as: :space,
        on: s.id == p.space_id,
        join: l in subquery(latest),
        on: l.space_id == s.id,
        where: p.participant_type == "user" and p.participant_id == ^user_id,
        where: is_nil(s.archived_at),
        order_by: [desc: l.at, desc: s.id],
        select: s
      )
      # The chat kinds, minus spaces another surface owns: the one
      # people-visible rule (task 01a246e2 stage 2).
      |> Platform.Chat.PeopleVisible.scope()
      |> limit(@recent_rows)
      |> Repo.all()

    space_ids = Enum.map(spaces, & &1.id)

    participants =
      from(p in Participant, where: p.space_id in ^space_ids)
      |> Repo.all()
      |> Enum.group_by(& &1.space_id)

    unread = Chat.unread_counts_for_user(user_id)

    rows =
      Enum.map(spaces, fn space ->
        members = Map.get(participants, space.id, [])

        %{
          space_id: space.id,
          path_segment: Chat.space_path_segment(space),
          kind: space.kind,
          name: Chat.display_name_for_space(space, members, user_id),
          counterpart: counterpart(space, members, user_id),
          unread: Map.get(unread, space.id, 0) > 0
        }
      end)

    %{rows: rows}
  end

  defp counterpart(%Space{kind: "dm"}, members, user_id) do
    case Enum.find(members, &(&1.participant_id != user_id)) do
      %Participant{participant_type: type, participant_id: id} -> %{type: type, id: id}
      nil -> nil
    end
  end

  defp counterpart(_space, _members, _user_id), do: nil

  # ── shipped ────────────────────────────────────────────────────────────

  defp shipped(project_ids, now) do
    start = start_of_today(now)

    done_today =
      from(pt in PhaseTransition,
        where: pt.to_status == "done" and pt.occurred_at >= ^start,
        group_by: pt.task_id,
        select: %{task_id: pt.task_id, at: max(pt.occurred_at)}
      )

    base =
      from(t in Task,
        join: d in subquery(done_today),
        on: d.task_id == t.id,
        where: is_nil(t.deleted_at) and t.project_id in ^project_ids
      )

    count = Repo.aggregate(base, :count)

    newest_title =
      base
      |> order_by([t, d], desc: d.at, desc: t.id)
      |> limit(1)
      |> select([t], t.title)
      |> Repo.one()

    %{count: count, newest_title: newest_title}
  end

  @doc """
  The first instant of `now`'s calendar date in
  `Disseminator.timezone/0`, in UTC.
  """
  @spec start_of_today(DateTime.t()) :: DateTime.t()
  def start_of_today(%DateTime{} = now) do
    date = Disseminator.local_date(now)

    case DateTime.new(date, ~T[00:00:00.000000], Disseminator.timezone()) do
      {:ok, local} -> DateTime.shift_zone!(local, "Etc/UTC")
      {:ambiguous, first, _second} -> DateTime.shift_zone!(first, "Etc/UTC")
      {:gap, _before, after_gap} -> DateTime.shift_zone!(after_gap, "Etc/UTC")
      {:error, _} -> DateTime.new!(date, ~T[00:00:00.000000], "Etc/UTC")
    end
  end

  # ── agents ─────────────────────────────────────────────────────────────

  defp agents(project_ids, now) do
    since = DateTime.add(now, -@active_within_minutes * 60, :second)
    activity = activity_since(since)

    latest =
      from(t in Task,
        join: act in subquery(activity),
        on: act.task_id == t.id,
        where: t.assignee_type == "agent" and not is_nil(t.assignee_id),
        where: is_nil(t.deleted_at) and t.status in ^@working_statuses,
        where: t.project_id in ^project_ids,
        distinct: t.assignee_id,
        order_by: [asc: t.assignee_id, desc: act.at, desc: t.id],
        select: %{
          id: t.id,
          title: t.title,
          description: t.description,
          status: t.status,
          metadata: t.metadata,
          agent_id: t.assignee_id,
          at: act.at
        }
      )

    candidates =
      from(l in subquery(latest),
        join: a in Agent,
        on: a.id == l.agent_id,
        order_by: [desc: l.at, desc: l.id],
        select: %{task: l, agent: a.name}
      )
      |> Repo.all()
      |> Enum.reject(&blocked_since?(&1.task.metadata, &1.task.at))

    stages = current_stages(Enum.map(candidates, & &1.task.id))

    # Only a task whose current plan has a stage RUNNING right now.
    tasks =
      candidates
      |> Enum.filter(&("running" in Map.get(stages, &1.task.id, [])))
      |> Enum.take(@agent_rows)

    rows =
      Enum.map(tasks, fn %{task: task, agent: agent} ->
        plan_stages = Map.get(stages, task.id, [])
        current = current_stage(plan_stages)
        status = task.status

        %{
          agent_id: task.agent_id,
          agent: agent,
          task_id: task.id,
          label: label(task.title),
          title: task.title,
          task_status: task.status,
          stage: current && %{position: current.index, total: length(plan_stages)},
          stage_status: state(status, current && current.status),
          brief: one_line(task.description, @brief_max),
          active_at: task.at
        }
      end)

    %{rows: rows}
  end

  # A task's newest REAL work since `since`, per task: a stage started or
  # completed, a validation evaluated, or the runtime's own word (an ack, a
  # heartbeat, progress, a start or a finish). Never `tasks.updated_at`,
  # which batch touches bump.
  defp activity_since(since) do
    stage_starts =
      from(s in Stage,
        join: p in Plan,
        on: p.id == s.plan_id,
        where: s.started_at >= ^since,
        select: %{task_id: p.task_id, at: s.started_at}
      )

    stage_ends =
      from(s in Stage,
        join: p in Plan,
        on: p.id == s.plan_id,
        where: s.completed_at >= ^since,
        select: %{task_id: p.task_id, at: s.completed_at}
      )

    validations =
      from(v in Validation,
        join: s in Stage,
        on: s.id == v.stage_id,
        join: p in Plan,
        on: p.id == s.plan_id,
        where: v.evaluated_at >= ^since,
        select: %{task_id: p.task_id, at: v.evaluated_at}
      )

    runtime =
      from(e in RuntimeEvent,
        where: e.event_type in ^@runtime_activity and e.occurred_at >= ^since,
        where: not is_nil(e.task_id),
        select: %{task_id: e.task_id, at: e.occurred_at}
      )

    all =
      stage_starts
      |> union_all(^stage_ends)
      |> union_all(^validations)
      |> union_all(^runtime)

    from(a in subquery(all), group_by: a.task_id, select: %{task_id: a.task_id, at: max(a.at)})
  end

  # Blocked (left out): the orchestration layer stamped a blocked reason
  # (no ack, safety net, dead letter) at or after the task's last sign of
  # life. The stamp persists past an unblock, so an older one does not count.
  defp blocked_since?(%{"blocked_reason" => reason} = metadata, at) when is_binary(reason) do
    case DateTime.from_iso8601(metadata["blocked_reason_at"] || "") do
      {:ok, stamped, _} -> DateTime.compare(stamped, at) != :lt
      _ -> false
    end
  end

  defp blocked_since?(_metadata, _at), do: false

  # The stages of each task's current plan (the highest approved or
  # completed version), in position order.
  defp current_stages([]), do: %{}

  defp current_stages(task_ids) do
    plans =
      from(p in Plan,
        where: p.task_id in ^task_ids and p.status in ["approved", "completed"],
        distinct: p.task_id,
        order_by: [asc: p.task_id, desc: p.version],
        select: %{id: p.id, task_id: p.task_id}
      )

    from(s in Stage,
      join: p in subquery(plans),
      on: p.id == s.plan_id,
      order_by: [asc: s.position, asc: s.id],
      select: %{task_id: p.task_id, status: s.status}
    )
    |> Repo.all()
    |> Enum.group_by(& &1.task_id, & &1.status)
  end

  # The running stage, else the first that has not passed or been
  # skipped, else the last; 1-based.
  defp current_stage([]), do: nil

  defp current_stage(statuses) do
    indexed = Enum.with_index(statuses, 1)

    {status, index} =
      Enum.find(indexed, fn {s, _} -> s == "running" end) ||
        Enum.find(indexed, fn {s, _} -> s not in ["passed", "skipped"] end) ||
        List.last(indexed)

    %{index: index, status: status}
  end

  @doc """
  The short state an Agents now row shows: the task's own state where it
  says more than the stage (`blocked`, `review`, `deploying`, `planning`),
  else the stage's status (`running`, `pending`, ...), else the task status.
  """
  @spec state(String.t(), String.t() | nil) :: String.t()
  def state("blocked", _stage), do: "blocked"
  def state("in_review", _stage), do: "review"
  def state("deploying", _stage), do: "deploying"
  def state("planning", _stage), do: "planning"
  def state(_task_status, stage) when is_binary(stage), do: stage
  def state(task_status, nil), do: task_status

  @doc """
  A task title as an Agents now label: one line, at most #{@label_max}
  characters, cut on a word boundary with an ellipsis (a single word longer
  than that is cut inside it). The same label for every client.
  """
  @spec label(String.t() | nil) :: String.t()
  def label(nil), do: ""

  def label(title) when is_binary(title) do
    text = collapse_whitespace(title)

    if String.length(text) <= @label_max do
      text
    else
      room = String.slice(text, 0, @label_max - 1)

      cut =
        cond do
          String.at(text, @label_max - 1) == " " -> room
          match = Regex.run(~r/^(.*\S)\s+\S*$/u, room) -> Enum.at(match, 1)
          true -> room
        end

      String.trim_trailing(cut, ",;:-–—.") <> @ellipsis
    end
  end

  # ── shared ─────────────────────────────────────────────────────────────

  defp visible_project_ids(user), do: user |> Tasks.list_projects_for_user() |> Enum.map(& &1.id)
end

defmodule Platform.SpaceGoals.CheckIns do
  @moduledoc """
  Which goals are checked in, and sending it (task 01a2cdeb-95e6). The timer is
  `Platform.SpaceGoals.Scheduler`; the clock columns are those of
  `chat_space_goals`.

  ## The rules

    * DUE: the mode is not off, `next_check_at` has passed, nothing pauses the
      goal (`SpaceGoals.get/2`'s `paused_reason`), no module drives it, and the
      leader's runtime is connected. A goal whose leader is away stays due.
    * OPEN: from sending until the leader posts anything in that space, or 60
      minutes, whichever is first. A goal with an open check-in is not sent
      again, so missed slots collapse into one, and a goal nobody answers is
      prodded at most once an hour whatever its cadence. A line the agent's
      client posts about a failed turn is no answer
      (`Platform.Chat.ReplyFailure.ClientNotice`).
    * ONE AT A TIME: while a leader has an open check-in for any goal, its other
      goals wait. They are delayed, never skipped.
    * ORDER: a free leader gets its due goal with the highest priority number;
      on a tie the one due longest, then the lowest id. The same order decides
      across leaders, and at most 25 go out per tick.
    * NOBODY WAITS FOREVER: `passed_over_since` says since when a due goal has
      been held back by ANOTHER goal of its leader. After 24 hours it goes next
      whatever its priority, the longest wait first. Time during which the
      leader could not be reached does not count: it clears the column.

  ## Claim, then send

  `claim_due/1` picks and stamps in one transaction, under an advisory lock that
  a second node skips, so one check-in goes out once. `deliver/1` runs after the
  commit and reads the goal again: one cleared, changed hands or paused in
  between sends nothing and is due again. A hand-off that fails puts the clock
  back and is tried again in 5 minutes. A prompt already handed over cannot be
  recalled. If this node stops between the two, that check-in is lost and counts
  as unanswered.

  ## Beside the previous release

  During a rollover, or after a rollback, the previous release beats the rail
  goal on its own clock and leaves only a stamp in the space's metadata. A stamp
  newer than `last_check_at` is that: it is adopted as the last check-in.

  Nothing here logs a goal's text, or a changeset or database error that could
  hold it.
  """

  import Ecto.Query

  require Logger

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.Responsibilities.Router
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Cadence
  alias Platform.SpaceGoals.Setting

  @open_minutes 60
  @passed_over_hours 24
  @retry_minutes 5
  @max_per_tick 25
  @lock "chat_space_goals:check_ins"
  @clock [
    :last_check_at,
    :next_check_at,
    :answered_at,
    :unanswered_since,
    :passed_over_since
  ]

  @enforce_keys [:space_id, :leader_id, :at, :manual?, :claimed, :prior, :prior_beat]
  defstruct @enforce_keys

  @typedoc """
  A check-in that is claimed and not yet sent: `claimed` and `prior` are the
  clock columns as the claim left and found them.
  """
  @type t :: %__MODULE__{}

  @type refusal :: :no_goal | :paused | :claimed | :off | :leader_offline | :still_waiting

  @doc """
  One tick at `now`: note the answers, then claim every check-in that goes out
  now, in order. `[]` when another node is ticking.
  """
  @spec claim_due(DateTime.t()) :: [t()]
  def claim_due(%DateTime{} = now) do
    {:ok, claims} =
      Repo.transaction(fn ->
        %{rows: [[locked?]]} =
          Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [@lock])

        if locked?, do: claim_goals(now), else: []
      end)

    claims
  end

  @doc """
  Claim the check-in of one goal now, whatever its cadence says and although its
  leader may have another one open. A goal without a settings row gets one that
  is off.
  """
  @spec claim_now(binary(), DateTime.t()) :: {:ok, t()} | {:error, refusal()}
  def claim_now(space_id, %DateTime{} = now) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [@lock])

      with %Space{} = space <- Chat.get_space(space_id),
           {:ok, leader} <- leader_to_prompt(space, true, now),
           row = ensure_row(space),
           {row, space} = record_answer({row, space}),
           false <- open?(row, now) do
        claim({row, space}, leader, now, true)
      else
        nil -> Repo.rollback(:no_goal)
        true -> Repo.rollback(:still_waiting)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Send a claimed check-in, or put its clock back. Blocks for the hand-off to the
  runtime, so call it outside the scheduler.
  """
  @spec deliver(t()) :: :ok | {:error, :not_sent}
  def deliver(%__MODULE__{} = claim) do
    with {:ok, leader} <- still_wanted(claim),
         {:ok, :dispatched} <- fire(claim, leader) do
      :ok
    else
      {:error, :superseded} ->
        release(claim, claim.prior.next_check_at)
        {:error, :not_sent}

      _not_dispatched ->
        # The beat first: a stamp newer than `last_check_at` would read as one
        # of the previous release.
        AgentsGoalHeartbeat.undo_beat(claim.space_id, claim.at, claim.prior_beat)

        retry_at =
          if claim.manual?,
            do: claim.prior.next_check_at,
            else: DateTime.add(claim.at, @retry_minutes, :minute)

        release(claim, retry_at)
        Logger.warning("[SpaceGoals] check-in not sent space=#{claim.space_id}")
        {:error, :not_sent}
    end
  end

  defp fire(claim, leader) do
    Router.fire_for(AgentsGoalHeartbeat.key(), leader, %{
      kind: :cron,
      fired_at: claim.at,
      goal_space_id: claim.space_id
    })
  end

  # ── A tick ──────────────────────────────────────────────────────────────

  defp claim_goals(now) do
    goals =
      for goal <- load_goals() do
        goal |> adopt_previous_release(now) |> record_answer()
      end

    busy =
      for {row, %{leader_agent_id: id}} <- goals,
          open?(row, now),
          into: MapSet.new(),
          do: id

    {waiting, leaders} = due(goals, now)

    {next, held} =
      waiting
      |> Enum.group_by(fn {_row, space} -> space.leader_agent_id end)
      |> Enum.reduce({[], []}, fn {leader_id, mine}, {next, held} ->
        [first | rest] = mine = Enum.sort_by(mine, &order(&1, now))

        if MapSet.member?(busy, leader_id),
          do: {next, mine ++ held},
          else: {[first | next], rest ++ held}
      end)

    for {%{passed_over_since: nil} = row, _space} <- held,
        do: change(row, passed_over_since: now)

    next
    |> Enum.sort_by(&order(&1, now))
    |> Enum.take(@max_per_tick)
    |> Enum.map(fn {_row, space} = goal ->
      claim(goal, leaders[space.leader_agent_id], now, false)
    end)
  end

  # The rows are locked first and the spaces read after that, so a goal write
  # this waited for is seen whole.
  defp load_goals do
    rows = Repo.all(from(g in Setting, order_by: g.id, lock: "FOR UPDATE"))
    ids = Enum.map(rows, & &1.space_id)
    spaces = Map.new(Repo.all(from(s in Space, where: s.id in ^ids)), &{&1.id, &1})

    for %{space_id: id} = row <- rows, space = spaces[id], do: {row, space}
  end

  # The due goals whose leader can be reached, and those leaders by id. A goal
  # whose leader cannot be reached is not being passed over by another goal.
  defp due(goals, now) do
    Enum.reduce(goals, {[], %{}}, fn {row, space} = goal, {waiting, leaders} = acc ->
      due? = due?(row, now)

      if due? or row.passed_over_since do
        case leader_to_prompt(space, false, now) do
          {:ok, leader} when due? ->
            {[goal | waiting], Map.put(leaders, leader.id, leader)}

          {:ok, _leader} ->
            acc

          {:error, _reason} ->
            if row.passed_over_since, do: change(row, passed_over_since: nil)
            acc
        end
      else
        acc
      end
    end)
  end

  defp due?(%{mode: :off}, _now), do: false
  defp due?(%{next_check_at: nil}, _now), do: false

  defp due?(row, now),
    do: DateTime.compare(row.next_check_at, now) != :gt and not open?(row, now)

  # `unanswered_since` is set by sending and cleared by an answer, and by a new
  # leader, who owes nothing for the previous one's check-in.
  defp open?(%{unanswered_since: nil}, _now), do: false
  defp open?(%{last_check_at: nil}, _now), do: false

  defp open?(%{last_check_at: at}, now),
    do: DateTime.diff(now, at, :microsecond) < @open_minutes * 60 * 1_000_000

  defp order({row, _space}, now) do
    if passed_over_too_long?(row, now),
      do: {0, unix(row.passed_over_since), 0, row.id},
      else: {1, -row.priority, unix(row.next_check_at), row.id}
  end

  defp passed_over_too_long?(%{passed_over_since: nil}, _now), do: false

  defp passed_over_too_long?(%{passed_over_since: since}, now),
    do: DateTime.diff(now, since, :second) >= @passed_over_hours * 3600

  defp unix(at), do: DateTime.to_unix(at, :microsecond)

  # ── The clock ───────────────────────────────────────────────────────────

  defp claim({row, space}, %Agent{} = leader, now, manual?) do
    claimed = %{
      last_check_at: now,
      # Counted from the minute, so that a tick a moment late does not push
      # every later check-in back.
      next_check_at: Cadence.next_check_at(row, minute(now), now),
      answered_at: nil,
      unanswered_since: row.unanswered_since || now,
      passed_over_since: nil
    }

    change(row, claimed)

    %__MODULE__{
      space_id: space.id,
      leader_id: leader.id,
      at: now,
      manual?: manual?,
      claimed: claimed,
      prior: Map.take(row, @clock),
      prior_beat: (space.metadata || %{})["goal_heartbeat"]
    }
  end

  # Nothing was sent. Only what the claim wrote is taken back: a cadence or a
  # leader chosen since then has set its own values.
  defp release(claim, next_check_at) do
    Repo.transaction(fn ->
      row =
        Repo.one(from(g in Setting, where: g.space_id == ^claim.space_id, lock: "FOR UPDATE"))

      if row && same?(row.last_check_at, claim.at) do
        prior = %{claim.prior | next_check_at: next_check_at}

        answers =
          if same?(row.unanswered_since, claim.claimed.unanswered_since),
            do: [:answered_at, :unanswered_since, :passed_over_since],
            else: []

        next =
          if same?(row.next_check_at, claim.claimed.next_check_at),
            do: [:next_check_at],
            else: []

        change(row, Map.take(prior, [:last_check_at] ++ next ++ answers))
      end
    end)
  end

  defp record_answer({%{unanswered_since: nil}, _space} = goal), do: goal
  defp record_answer({%{last_check_at: nil}, _space} = goal), do: goal
  defp record_answer({_row, %{leader_agent_id: nil}} = goal), do: goal

  defp record_answer({row, space}) do
    case Chat.latest_agent_message_since(space.id, [space.leader_agent_id], row.last_check_at) do
      nil -> {row, space}
      %{inserted_at: at} -> {change(row, answered_at: at, unanswered_since: nil), space}
    end
  end

  defp adopt_previous_release({row, space} = goal, now) do
    beat = AgentsGoalHeartbeat.last_beat_at(space)

    if beat && DateTime.after?(beat, row.last_check_at || row.inserted_at) do
      # A stamp without microseconds would not fit the column.
      beat = DateTime.add(beat, 0, :microsecond)

      {change(row,
         last_check_at: beat,
         next_check_at: Cadence.next_check_at(row, minute(beat), now),
         answered_at: nil,
         unanswered_since: row.unanswered_since || beat
       ), space}
    else
      goal
    end
  end

  defp ensure_row(space) do
    unset = SpaceGoals.unset(space)
    Repo.insert!(unset, on_conflict: :nothing, conflict_target: :space_id)
    Repo.one!(from(g in Setting, where: g.space_id == ^space.id, lock: "FOR UPDATE"))
  end

  defp change(row, changes), do: Repo.update!(Ecto.Changeset.change(row, changes))

  defp minute(at), do: %{at | second: 0, microsecond: {0, 6}}

  defp same?(nil, nil), do: true
  defp same?(nil, _), do: false
  defp same?(_, nil), do: false
  defp same?(a, b), do: DateTime.compare(a, b) == :eq

  # ── Whom to send it to ──────────────────────────────────────────────────

  # Read again right before sending: the same claim, the same leader, and
  # nothing in the way.
  defp still_wanted(claim) do
    row = Repo.one(from(g in Setting, where: g.space_id == ^claim.space_id))
    space = Chat.get_space(claim.space_id)

    with true <- not is_nil(row) and same?(row.last_check_at, claim.at),
         {:ok, %Agent{id: id} = leader} when id == claim.leader_id <-
           leader_to_prompt(space, claim.manual?, claim.at) do
      {:ok, leader}
    else
      _ -> {:error, :superseded}
    end
  end

  defp leader_to_prompt(space, manual?, now) do
    case SpaceGoals.get(space, now: now) do
      nil ->
        {:error, :no_goal}

      %{paused_reason: reason} when not is_nil(reason) ->
        {:error, :paused}

      %{mode: :off} when not manual? ->
        {:error, :off}

      %{space_id: space_id, leader: %{agent_id: agent_id}} ->
        leader = Repo.one!(from(a in Agent, where: a.id == ^agent_id))

        cond do
          Platform.Extensions.space_goal_claimed?(space_id) -> {:error, :claimed}
          not online?(leader) -> {:error, :leader_offline}
          true -> {:ok, leader}
        end
    end
  end

  defp online?(%Agent{runtime_id: runtime_id}) do
    runtime = Federation.get_runtime(runtime_id)
    not is_nil(runtime) and RuntimePresence.online?(runtime.runtime_id)
  end
end

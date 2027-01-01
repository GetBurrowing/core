defmodule PlatformWeb.ChatLive.SpaceGoalForm do
  @moduledoc """
  The pure half of the Goal page in a space's settings (task 01a2cdeb-95e6
  stage 4): the draft behind its form, the slider tracks, and every line that
  depends on the goal's state or the viewer's clock. No database and no
  permission: `Platform.SpaceGoals` decides, `SpaceGoalHooks` calls it.

  ## The draft

  A form is `%{base: draft, draft: draft}`: what is stored, in form shape, and
  what the person has on screen. They differ when there is something to save.
  `rebase/2` moves the base under an open form when somebody else changed the
  goal: a field this person touched keeps their value, every other one follows.

  ## The cadence track

  The slider's raw value is a position from 0 to 1000, logarithmic in
  minutes, so that one minute and two days both have room. Only the stops of
  `Platform.SpaceGoals.Cadence` can be chosen: `stop_at/1` picks the nearest
  one for any position, with or without the client code that does the same
  while the thumb moves. `cadence_stops/0` hands the client the positions and
  words, so neither exists twice.

  ## Time

  `zone` is the viewer's IANA zone as `time_zone/1` read it from the connect
  params, or nil, which reads as UTC. A daily hour is stored in UTC and shown
  in the viewer's zone.
  """

  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Cadence

  @track_max 1000
  @default_local_hour 9
  @default_priority 50

  @type draft :: %{
          text: String.t(),
          leader: String.t(),
          mode: Cadence.mode(),
          minutes: pos_integer(),
          hour_utc: 0..23,
          priority: 1..100,
          project: String.t()
        }
  @type form :: %{base: draft(), draft: draft()}

  # ── The draft ─────────────────────────────────────────────────────────

  @doc """
  The draft that matches a stored goal (`Platform.SpaceGoals.get/2`), or the
  one a new goal starts from when `goal` is nil: every day, priority 50.

  `leaders` is `Platform.SpaceGoals.leader_options/1`. A leader who is no
  longer listed there (archived, or left the space) is not pre-selected, so
  saving asks for a new one. In a one-agent DM that agent is filled in.
  `opts`: `:zone`, `:now`, `:project` (the stored project, for a new goal).
  """
  @spec draft(map() | nil, map(), keyword()) :: draft()
  def draft(goal, leaders, opts \\ [])

  def draft(nil, leaders, opts) do
    %{
      text: "",
      leader: locked_leader(leaders),
      mode: :every,
      minutes: Cadence.default_minutes(),
      hour_utc: default_hour_utc(opts[:zone], opts[:now] || DateTime.utc_now()),
      priority: @default_priority,
      project: opts[:project] || ""
    }
  end

  def draft(goal, leaders, opts) do
    new = draft(nil, leaders, opts)
    stored = goal.leader && goal.leader.agent_id
    listed? = Enum.any?(leaders.options, &(&1.agent_id == stored))

    %{
      text: SpaceGoals.one_line(goal.text || ""),
      leader: if(listed?, do: stored, else: new.leader),
      mode: goal.mode,
      minutes: goal.every_minutes || new.minutes,
      hour_utc: goal.at_hour_utc || new.hour_utc,
      priority: goal.priority,
      project: goal.project_id || ""
    }
  end

  defp locked_leader(%{locked?: true, options: [%{agent_id: id}]}), do: id
  defp locked_leader(_leaders), do: ""

  @doc "A form with nothing to save yet."
  @spec new(draft()) :: form()
  def new(draft), do: %{base: draft, draft: draft}

  @doc "Whether the form holds something that is not stored."
  @spec dirty?(form()) :: boolean()
  def dirty?(%{base: same, draft: same}), do: false
  def dirty?(_form), do: true

  @doc "The form on a new base; touched fields keep what the person entered."
  @spec rebase(form(), draft()) :: form()
  def rebase(%{base: old, draft: draft}, base) do
    %{
      base: base,
      draft:
        Map.new(base, fn {field, stored} ->
          {field, if(draft[field] == old[field], do: stored, else: draft[field])}
        end)
    }
  end

  @doc """
  The form with the submitted `params` applied. A field that is missing (its
  control is disabled, or not shown in this mode) and a value no control can
  produce keep what the draft holds. The leader and the project are taken as
  they come: whether they are allowed is for `Platform.SpaceGoals`.
  """
  @spec change(form(), map()) :: form()
  def change(%{draft: draft} = form, params) when is_map(params) do
    draft = %{
      draft
      | text: string(params["text"], draft.text),
        leader: string(params["leader"], draft.leader),
        mode: mode(params["mode"], draft.mode),
        minutes:
          case integer(params["cadence"], 0..@track_max) do
            nil -> draft.minutes
            position -> stop_at(position)
          end,
        hour_utc: integer(params["hour"], 0..23) || draft.hour_utc,
        priority: integer(params["priority"], 1..100) || draft.priority,
        project: string(params["project"], draft.project)
    }

    %{form | draft: draft}
  end

  @doc """
  The attributes `Platform.SpaceGoals.set/4` takes. The leader always goes
  along: a blank one is refused there, where a missing one would leave the goal
  paused. `project?` is false when this person may not choose the project (it
  is hidden from them, or tied to the space), and it then stays as it is.
  """
  @spec attrs(draft(), boolean()) :: map()
  def attrs(draft, project?) do
    cadence =
      case draft.mode do
        :every -> %{every_minutes: draft.minutes}
        :daily -> %{at_hour_utc: draft.hour_utc}
        :off -> %{}
      end

    %{
      text: draft.text,
      leader_agent_id: draft.leader,
      mode: draft.mode,
      priority: draft.priority
    }
    |> Map.merge(cadence)
    |> Map.merge(if(project?, do: %{project_id: draft.project}, else: %{}))
  end

  defp string(value, _kept) when is_binary(value), do: value
  defp string(_value, kept), do: kept

  defp mode("every", _kept), do: :every
  defp mode("daily", _kept), do: :daily
  defp mode("off", _kept), do: :off
  defp mode(_value, kept), do: kept

  defp integer(value, range) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> if number in range, do: number
      _ -> nil
    end
  end

  defp integer(_value, _range), do: nil

  # ── The tracks ────────────────────────────────────────────────────────

  @doc "The last position of the cadence track; the first is 0."
  @spec track_max() :: pos_integer()
  def track_max, do: @track_max

  @doc "Where `minutes` sits on the cadence track."
  @spec position(pos_integer()) :: 0..1000
  def position(minutes),
    do: round(@track_max * :math.log(minutes) / :math.log(Cadence.max_minutes()))

  @doc "The stop nearest to a position of the cadence track."
  @spec stop_at(0..1000) :: pos_integer()
  def stop_at(position), do: Enum.min_by(Cadence.stops(), &abs(position(&1) - position))

  @doc "Every stop for the client: `%{at: position, words: text, hint: text}`."
  @spec cadence_stops() :: [%{at: 0..1000, words: String.t(), hint: String.t()}]
  def cadence_stops do
    for minutes <- Cadence.stops() do
      %{at: position(minutes), words: every_words(minutes), hint: per_day(minutes)}
    end
  end

  @doc "The priority bands for the client: `%{to: last number, words: text}`."
  @spec priority_bands() :: [%{to: 1..100, words: String.t()}]
  def priority_bands do
    1..100
    |> Enum.chunk_by(&Cadence.priority_label/1)
    |> Enum.map(&%{to: List.last(&1), words: Cadence.priority_label(List.last(&1))})
  end

  @doc "The labels under the cadence track, as `{position, text}`."
  @spec ticks() :: [{0..1000, String.t()}]
  def ticks do
    for {minutes, text} <- [
          {1, "1 min"},
          {15, "15 min"},
          {60, "1 h"},
          {360, "6 h"},
          {1440, "1 day"},
          {2880, "2 days"}
        ],
        do: {position(minutes), text}
  end

  @doc "How many check-ins a cadence makes."
  @spec per_day(pos_integer()) :: String.t()
  def per_day(2160), do: "About 2 check-ins every 3 days"
  def per_day(2880), do: "About 1 check-in every 2 days"
  def per_day(1440), do: "About 1 check-in a day"

  def per_day(minutes) do
    count =
      round(1440 / minutes) |> Integer.to_string() |> String.replace(~r/(\d)(\d{3})$/, "\\1,\\2")

    "About #{count} check-ins a day"
  end

  # ── Words ─────────────────────────────────────────────────────────────

  @doc "A cadence in words, a daily hour in the viewer's zone."
  @spec cadence_words(map(), String.t() | nil, DateTime.t()) :: String.t()
  def cadence_words(%{mode: :daily, at_hour_utc: hour}, zone, now) when is_integer(hour),
    do:
      "Once a day at #{now |> DateTime.to_date() |> utc_hour_on(hour) |> to_zone(zone) |> clock()}"

  def cadence_words(cadence, _zone, _now), do: Cadence.words(cadence)

  @doc "The short rhythm after the goal's sentence, or nil for every hour."
  @spec tail(map()) :: String.t() | nil
  def tail(%{mode: :off}), do: "· not checked automatically"
  def tail(%{mode: :daily}), do: "· checked daily"
  def tail(%{every_minutes: 1440}), do: "· checked daily"
  def tail(%{every_minutes: 720}), do: "· checked twice a day"
  def tail(%{every_minutes: 60}), do: nil

  def tail(%{every_minutes: minutes}) do
    words =
      minutes
      |> every_words()
      |> String.downcase()
      |> String.replace(" hours", " h")
      |> String.replace(" minutes", " min")

    "· checked #{words}"
  end

  defp every_words(minutes),
    do: Cadence.words(%{mode: :every, every_minutes: minutes, at_hour_utc: nil})

  @doc """
  The line that says when the next check-in comes, for `draft` on top of the
  stored `goal` (nil for a new one) with `leader`, the name of the draft's
  leader or nil.

  The schedule the goal already has is read from the goal, so the line says
  what will happen, including that a check-in is due and waits for its leader.
  A changed one counts from the last check-in, as saving it does.
  """
  @spec next_line(draft(), map() | nil, String.t() | nil, String.t() | nil, DateTime.t()) ::
          String.t()
  def next_line(%{mode: :off}, _goal, _leader, _zone, _now),
    do: "Agents will not check progress on this goal until you turn it back on."

  def next_line(_draft, _goal, nil, _zone, _now), do: "Paused until a leader is chosen."

  def next_line(draft, goal, leader, zone, now) do
    cadence = %{mode: draft.mode, every_minutes: draft.minutes, at_hour_utc: draft.hour_utc}

    at =
      if goal && goal.next_check_at && Cadence.same?(goal, cadence),
        do: goal.next_check_at,
        else: Cadence.next_check_at(cadence, goal && goal.last_check_at, now)

    if DateTime.after?(at, now),
      do: "Next check: #{day(at, zone, now)} at #{at |> to_zone(zone) |> clock()}",
      else: "Due now, waiting for #{leader}"
  end

  defp day(at, zone, now) do
    case days_between(now, at, zone) do
      0 -> "today"
      1 -> "tomorrow"
      days -> "in #{days} days"
    end
  end

  @doc """
  A past moment: "Today, 4:00 PM", "Yesterday, 4:00 PM", "12 Dec", and with its
  year when that is not this one.
  """
  @spec moment(DateTime.t(), String.t() | nil, DateTime.t()) :: String.t()
  def moment(at, zone, now) do
    local = to_zone(at, zone)

    case days_between(at, now, zone) do
      0 -> "Today, #{clock(local)}"
      1 -> "Yesterday, #{clock(local)}"
      _ -> date(local, to_zone(now, zone))
    end
  end

  defp date(%{year: year} = local, %{year: year}), do: Calendar.strftime(local, "%-d %b")
  defp date(local, _now), do: Calendar.strftime(local, "%-d %b %Y")

  @doc """
  24 `{label, utc_hour}` options for the daily hour, in the viewer's local
  order (12:00 AM first). The label is the local time of that UTC hour today.
  """
  @spec hour_options(String.t() | nil, DateTime.t()) :: [{String.t(), 0..23}]
  def hour_options(zone, %DateTime{} = now) do
    date = DateTime.to_date(now)

    0..23
    |> Enum.map(fn hour ->
      local = date |> utc_hour_on(hour) |> to_zone(zone)
      {local.hour * 60 + local.minute, {clock(local), hour}}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  The viewer's IANA zone from the LiveSocket connect params
  (`assets/js/app.js`), validated at `CalendarWindow`'s single choke point.
  nil on the dead render and for a zone Tzdata does not know.
  """
  @spec time_zone(map() | nil) :: String.t() | nil
  def time_zone(%{"timezone" => zone}),
    do: PlatformWeb.MeetingLive.CalendarWindow.resolve_time_zone(zone)

  def time_zone(_connect_params), do: nil

  # ── Refusals ──────────────────────────────────────────────────────────

  @doc """
  What to tell a person whose save, clear or check-in `Platform.SpaceGoals`
  refused, and where: `{field, text}`, `field` one of `:text`, `:leader`,
  `:project` or `:form`. `place` is "channel" or "conversation".

  A changeset holds the goal's text, so only its field names are read.
  """
  @spec refusal(atom() | Ecto.Changeset.t(), String.t()) ::
          {:text | :leader | :project | :form, String.t()}
  def refusal(%Ecto.Changeset{errors: errors}, _place) do
    if errors[:goal],
      do: {:text, "Write the goal in at most 500 characters."},
      else: {:form, "The goal could not be saved. Try again."}
  end

  def refusal(:text_required, _), do: {:text, "Write the goal first."}
  def refusal(:leader_required, _), do: {:leader, "Choose an agent to lead this goal."}

  def refusal(:leader_locked, _),
    do: {:leader, "In a one-to-one DM, the agent you are talking to leads the goal."}

  def refusal(:leader_not_in_space, _),
    do: {:leader, "That agent is not in this space any more. Choose another one."}

  def refusal(:leader_not_active, _),
    do: {:leader, "That agent is not active. Choose another one, or make it active again."}

  def refusal(:leader_cannot_receive, _),
    do: {:leader, "That agent can't receive check-ins. Choose another one."}

  def refusal(:unknown_project, place),
    do: {:project, "That project is not available in this #{place}'s org."}

  def refusal(:project_locked, _), do: {:project, "This channel always counts its own project."}

  def refusal(:forbidden, _),
    do: {:form, "You can't change this goal. Ask someone who can, or an admin of this install."}

  def refusal(:space_archived, _),
    do: {:form, "This space is archived. Restore it to change its goal."}

  def refusal(:not_a_goal_space, _),
    do: {:form, "Goals are only for channels, groups and DMs."}

  def refusal(:no_goal, _),
    do: {:form, "This goal was already cleared. Set a new one to start check-ins again."}

  def refusal(:paused, _),
    do: {:form, "Check-ins for this goal are paused, so nothing was sent. See above for why."}

  def refusal(:still_waiting, _), do: {:form, "Still waiting for a reply to the last check-in."}

  def refusal(:leader_offline, _),
    do: {:form, "The leader is offline, so nothing was sent. Try again when it is back."}

  def refusal(:claimed, _),
    do:
      {:form,
       "A module of this install runs the check-ins of this space, so nothing was sent. Check in from there."}

  def refusal(:not_sent, _),
    do: {:form, "The check-in could not be handed over, so nothing was sent. Try again."}

  def refusal(_reason, _), do: {:form, "That did not work. Try again."}

  # ── Clock ─────────────────────────────────────────────────────────────

  defp default_hour_utc(zone, %DateTime{} = now) do
    local_date = now |> to_zone(zone) |> DateTime.to_date()

    case DateTime.new(local_date, Time.new!(@default_local_hour, 0, 0), zone_name(zone)) do
      {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC").hour
      {:ambiguous, dt, _} -> DateTime.shift_zone!(dt, "Etc/UTC").hour
      {:gap, _, dt} -> DateTime.shift_zone!(dt, "Etc/UTC").hour
      {:error, _} -> @default_local_hour
    end
  end

  defp utc_hour_on(date, hour), do: DateTime.new!(date, Time.new!(hour, 0, 0), "Etc/UTC")

  defp to_zone(dt, zone) do
    case DateTime.shift_zone(dt, zone_name(zone)) do
      {:ok, shifted} -> shifted
      {:error, _} -> dt
    end
  end

  defp zone_name(zone), do: if(zone in [nil, "", "UTC"], do: "Etc/UTC", else: zone)

  defp days_between(from, to, zone) do
    Date.diff(DateTime.to_date(to_zone(to, zone)), DateTime.to_date(to_zone(from, zone)))
  end

  defp clock(dt), do: Calendar.strftime(dt, "%-I:%M %p")
end

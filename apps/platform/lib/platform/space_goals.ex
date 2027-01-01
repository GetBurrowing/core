defmodule Platform.SpaceGoals do
  @moduledoc """
  The goal of a space (task 01a2cdeb-95e6): one outcome that one agent keeps
  working toward, with regular check-ins. Any channel, group or DM can have
  one. This module is the ONLY write path; every rule below is enforced here,
  never only in a screen or a tool.

  Not `experiment_goals`, and not the personal and shared goals a build-time
  module may add. Those are different things.

  ## Where a goal lives

  The text and the leader are `chat_spaces.goal` and `leader_agent_id`; the
  project scope is `chat_spaces.metadata["goal_project_id"]`. Everything else
  (cadence, priority, who set it, the check-in clock) is one row of
  `chat_space_goals`, `Platform.SpaceGoals.Setting`. A goal WITHOUT a row is
  text from before this table existed: it reads as off with an unknown
  setter, and is never prodded until someone turns check-ins on.

  ## Who may write

    * A person: a participant of the space who is an install admin, or any
      member of this install when `Platform.SpaceGoals.Policy` says
      `"everyone"`. Never a guest, nor a person from another install (a
      "system" participant with no account here). The setting is read inside
      the write.
    * An install admin through `admin: true` (the admin page), whatever the
      setting and without being a participant: `clear/3` on every goal,
      `set/4` on all but the hidden ones (below).
    * Both rules are `may_set_goal?/3`, and only that.
    * An agent: a participant. It may set a goal where there is none, and
      leads it. Changing or clearing a goal is for its current leader; a goal
      without a usable leader is for people. An agent never names a leader.

  A leader is an active agent in the space that can receive check-ins
  (`can_lead?/1`). In a DM with exactly one agent, that agent leads.

  ## Refusals

  `set/4` and `clear/3` return `{:error, reason}`:

    * `:forbidden` - may not write here (not in the space, a guest, or not an
      admin while the setting is `"admins"`);
    * `:private_space` - an `admin: true` set on a space whose goal is hidden
      from that admin;
    * `:not_found` - an `admin: true` write on a space that does not exist;
    * `:not_a_goal_space` - not a channel, group or DM;
    * `:space_archived` - archived or scheduled for deletion;
    * `:not_leader` - an agent, on a goal another agent leads;
    * `:no_usable_leader` - an agent, on a goal only a person can change;
    * `:leader_is_for_people` - an agent passed a leader;
    * `:leader_locked` - another leader in a one-agent DM;
    * `:leader_required` - a blank leader;
    * `:leader_not_in_space`, `:leader_not_active`, `:leader_cannot_receive` -
      the chosen agent cannot lead here;
    * `:text_required` - no goal text;
    * `:too_often` - an agent asked for a shorter cadence than
      `Cadence.agent_min_minutes/0`;
    * `:unknown_project` - a project this space may not use, or one the
      person may not see (`project_options/2`);
    * `:project_locked` - another project, or none, in a game's development
      channel, which its project ties to the game;
    * `:project_is_for_people` - an agent passed a project;
    * `:no_goal` - nothing to clear;
    * an `Ecto.Changeset` - a value out of range. Its data holds the goal
      text, so do not log it.

  ## What leaves this module

  A goal in a private conversation is private. The audit row (one per write)
  and the broadcast on `topic/0` carry ids and settings, never the text. A
  person who is not in the space does not read it either:
  `hidden_space_ids/2` is the one place that decides it, and a read on behalf
  of a person passes `viewer:` to `get/2`.
  """

  import Ecto.Query

  alias Platform.Access
  alias Platform.Access.Scope
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Audit
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Chat.SpaceAccess
  alias Platform.Repo
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.SpaceGoals.Cadence
  alias Platform.SpaceGoals.CheckIns
  alias Platform.SpaceGoals.Policy
  alias Platform.SpaceGoals.Setting
  alias Platform.Tasks

  @topic "space_goals"
  @goal_kinds ~w(channel group dm)
  @fields [
    :text,
    :leader_agent_id,
    :mode,
    :every_minutes,
    :at_hour_utc,
    :priority,
    :project_id
  ]
  @setting_fields [:mode, :every_minutes, :at_hour_utc, :priority]
  @quiet_after_hours 24
  @rail_lock "chat_space_goals:rail"
  @project_key "goal_project_id"

  @type actor :: {:user, binary()} | {:agent, binary()}
  @type paused_reason ::
          :none
          | :archived
          | :left
          | :agent_paused
          | :cannot_receive
          | :agents_off
          | :leader_silenced
          | :space_archived
  @type state :: :active | :quiet | :claimed | :off | {:paused, paused_reason()}
  @type person :: %{type: String.t(), id: binary(), name: String.t() | nil}
  @type t :: %{
          space_id: binary(),
          hidden: boolean(),
          text: String.t() | nil,
          leader:
            nil
            | %{
                agent_id: binary(),
                name: String.t(),
                avatar_url: String.t() | nil,
                status: String.t()
              },
          mode: Cadence.mode(),
          every_minutes: pos_integer() | nil,
          at_hour_utc: 0..23 | nil,
          cadence_words: String.t(),
          priority: 1..100,
          priority_label: String.t(),
          rail: boolean(),
          project_id: binary() | nil,
          project_hidden: boolean(),
          set_by: person() | nil,
          set_at: DateTime.t() | nil,
          changed_by: person() | nil,
          changed_at: DateTime.t() | nil,
          next_check_at: DateTime.t() | nil,
          last_check_at: DateTime.t() | nil,
          answered_at: DateTime.t() | nil,
          unanswered_since: DateTime.t() | nil,
          passed_over_since: DateTime.t() | nil,
          paused_reason: paused_reason() | nil,
          state: state()
        }
  @type listed :: %{
          goal: t(),
          next: String.t() | nil,
          name: String.t(),
          kind: String.t(),
          path: String.t() | nil
        }

  defdelegate stops, to: Cadence
  defdelegate snap(minutes), to: Cadence
  defdelegate default_minutes, to: Cadence
  defdelegate priority_label(priority), to: Cadence
  defdelegate cadence_words(cadence), to: Cadence, as: :words

  # ── Change notifications ────────────────────────────────────────────────

  @doc """
  The topic that carries `{:space_goal_changed, %{space_id: id, action: a}}`,
  `a` one of `:set | :changed | :cleared`, after a write commits. Ids only:
  a subscriber reads what its viewer may see. And `:space_goal_policy_changed`,
  after `Platform.SpaceGoals.Policy` changed who may set goals.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Subscribe the calling process to `topic/0`."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Platform.PubSub, @topic)

  # ── Reads ───────────────────────────────────────────────────────────────

  @doc """
  The goal of a space (a `%Space{}` or its id), or nil without goal text.

  `opts[:viewer]` (an actor) is who it is read for. When the goal is hidden
  from them (`hidden_space_ids/2`), `hidden` is true and `text` is nil, and
  the rest stays, so an admin can still see that it exists and clear it.
  When only the project it counts is one that person may not see,
  `project_hidden` is true and `project_id` nil: a form then leaves
  `:project_id` out of its write, and the project stays.
  Without a viewer nothing is hidden and nothing is checked: that is for the
  check-in and for a caller that has already decided. `opts[:now]` is the clock
  `state` is computed against.
  """
  @spec get(Space.t() | binary() | nil, keyword()) :: t() | nil
  def get(space, opts \\ [])

  def get(space_id, opts) when is_binary(space_id), do: space_id |> Chat.get_space() |> get(opts)

  def get(%Space{goal: goal} = space, opts) when is_binary(goal) and goal != "" do
    [goal] = read([space], opts)
    goal
  end

  def get(_space, _opts), do: nil

  @doc """
  Every goal of this install, for the admin page: of each channel, group and DM
  that is not archived nor scheduled for deletion, by id. Install admins only,
  whether or not they are in the space.

  Each entry is:

    * `goal` - as `get/2` reads it for this admin: a hidden one has `hidden`
      true and no text;
    * `next` - the leader's last "Next:" line; nil without one, and for a hidden
      goal;
    * `name` - the space: "#name" for a channel, the members of a group, and
      "AGENT (DM with PERSON)";
    * `kind` - "channel", "group" or "dm";
    * `path` - the segment of its page under `/chat`, or nil where this admin
      can't open it.

  The queries do not grow with the goals, but for one per goal that is not
  hidden: its "Next:" line. `opts[:now]` as in `get/2`.
  """
  @spec list_all(actor() | term(), keyword()) :: {:ok, [listed()]} | {:error, :forbidden}
  def list_all(actor, opts \\ [])

  def list_all({:user, user_id} = viewer, opts) do
    user = live_user(user_id)

    if user && may_set_goal?(user, nil, true) do
      spaces =
        Repo.all(
          from(s in Space,
            where: s.kind in @goal_kinds and not is_nil(s.goal) and s.goal != "",
            where: is_nil(s.archived_at) and is_nil(s.deletion_scheduled_at),
            order_by: s.id
          )
        )

      names = space_names(spaces)
      goals = read(spaces, Keyword.put(opts, :viewer, viewer))

      {:ok,
       for {space, goal} <- Enum.zip(spaces, goals) do
         %{
           goal: goal,
           next: next_line(goal),
           name: names[space.id],
           kind: space.kind,
           path: if(goal.hidden, do: nil, else: Chat.space_path_segment(space))
         }
       end}
    else
      {:error, :forbidden}
    end
  end

  def list_all(_actor, _opts), do: {:error, :forbidden}

  @doc """
  The ids among `spaces` whose goal is hidden from `viewer` (an actor), as a
  MapSet, in a fixed number of queries. Hidden are the text and anything
  quoted from the space, such as the leader's last "Next:" line; not that the
  goal exists.

  Nothing is hidden from a participant. From anyone else:

    * a DM and a group are, always: both kinds are private conversations;
    * a channel is when the viewer cannot open it, which is
      `Platform.Access.restricted_space_ids/2` (a channel limited to roles the
      viewer does not hold);
    * any other channel is not.

  An agent or an unknown viewer outside the space sees no goal.
  """
  @spec hidden_space_ids(actor() | nil, [Space.t()]) :: MapSet.t(binary())
  def hidden_space_ids(viewer, spaces) when is_list(spaces) do
    inside = participant_space_ids(viewer, Enum.map(spaces, & &1.id))
    outside = Enum.reject(spaces, &MapSet.member?(inside, &1.id))
    channels = for %Space{kind: "channel", id: id} <- outside, do: id

    closed =
      with {:user, user_id} <- viewer, %User{} = user <- live_user(user_id) do
        Access.restricted_space_ids(Scope.for_user(user), channels)
      else
        _ -> MapSet.new(channels)
      end

    for %Space{kind: kind, id: id} <- outside,
        kind != "channel" or MapSet.member?(closed, id),
        into: MapSet.new(),
        do: id
  end

  @doc "Whether the goal of `space` is hidden from `viewer`: `hidden_space_ids/2` for one."
  @spec hidden?(actor() | nil, Space.t()) :: boolean()
  def hidden?(viewer, %Space{id: id} = space),
    do: MapSet.member?(hidden_space_ids(viewer, [space]), id)

  @doc """
  The state of a goal, read fresh from the database (a goal map, a `%Space{}`
  or a space id); nil when there is no goal. Never stored, so a leader that
  comes back resumes by itself.

    * `:off` - check-ins are off, whatever else is true;
    * `{:paused, reason}` - nothing may be sent: `:none` (no leader),
      `:archived`, `:left` (the leader is not in the space), `:agent_paused`,
      `:cannot_receive` (`can_lead?/1`), `:agents_off` (agents are switched
      off in the space), `:leader_silenced` (the leader is silenced there),
      `:space_archived`;
    * `:claimed` - a module drives this space's goal;
    * `:quiet` - the leader has not answered for more than 24 hours;
    * `:active` - otherwise.

  A goal that is off still carries its `paused_reason` in `get/2`.
  """
  @spec state(t() | Space.t() | binary(), keyword()) :: state() | nil
  def state(goal, opts \\ [])
  def state(%Space{id: id}, opts), do: state(id, opts)
  def state(%{space_id: id}, opts), do: state(id, opts)

  def state(space_id, opts) when is_binary(space_id) do
    with %{state: state} <- get(space_id, opts), do: state
  end

  @doc """
  The space the agents rail block shows: the live space whose settings row is
  marked `rail`, or nil.
  """
  @spec rail_space() :: Space.t() | nil
  def rail_space do
    Repo.one(
      from(s in Space,
        join: g in Setting,
        on: g.space_id == s.id,
        where: g.rail and not is_nil(s.goal) and s.goal != "" and is_nil(s.archived_at)
      )
    )
  end

  @doc "Whether `space_id` is `rail_space/0`."
  @spec rail?(binary()) :: boolean()
  def rail?(space_id), do: match?(%Space{id: ^space_id}, rail_space())

  @doc """
  Whether an agent can answer a check-in at all: a connected runtime of its
  own. A built-in agent drops system events, and the reply of an agent behind
  an HTTP endpoint is never posted in the space.
  """
  @spec can_lead?(Agent.t() | nil) :: boolean()
  def can_lead?(%Agent{runtime_type: "external", runtime_id: runtime_id, kind: kind}),
    do: is_binary(runtime_id) and kind != "external"

  def can_lead?(_agent), do: false

  @doc """
  The agents a person may choose from as leader of `space`, by name.

  `locked?` is true in a DM with exactly one agent, which leads whatever is
  asked. `unavailable` is nil for an agent that can lead, else
  `:agent_paused` or `:cannot_receive`. Archived agents are not listed.
  """
  @spec leader_options(Space.t()) :: %{
          locked?: boolean(),
          options: [
            %{
              agent_id: binary(),
              name: String.t(),
              unavailable: nil | :agent_paused | :cannot_receive
            }
          ]
        }
  def leader_options(%Space{} = space) do
    agents = space_agents(space.id)

    %{
      locked?: match?(%Agent{}, locked_leader(space, agents)),
      options:
        for agent <- agents, agent.status != "archived" do
          %{agent_id: agent.id, name: agent.name, unavailable: unavailable(agent)}
        end
    }
  end

  @doc """
  The projects `actor` may choose for the goal of `space` to count, by name.
  `set/4` accepts exactly these, so a picker lists exactly these.

  A person's are the live projects the space's org can see
  (`AgentsGoalHeartbeat.goal_scope_projects/1`) that this person may see too:
  in a space of the root org the first list is every project on the install.
  An agent has none.

  `locked?` is true in a game's development channel: its project ties the
  channel to the game, so neither `set/4` nor `clear/3` changes it.
  """
  @spec project_options(actor(), Space.t()) :: %{
          locked?: boolean(),
          options: [%{project_id: binary(), name: String.t()}]
        }
  def project_options(actor, %Space{} = space) do
    visible = visible_project_ids(actor)

    %{
      locked?: project_locked?(space),
      options:
        for project <- AgentsGoalHeartbeat.goal_scope_projects(space),
            MapSet.member?(visible, project.id) do
          %{project_id: project.id, name: project.name}
        end
    }
  end

  @doc """
  Whether `actor` may set the goal of `space` as it is now. It says nothing
  about the values: `set/4` checks those, and this again. An install admin may
  `clear/3` with `admin: true` even where this is false.
  """
  @spec can_edit?(actor() | nil, Space.t(), keyword()) :: boolean()
  def can_edit?(actor, space, opts \\ [])

  def can_edit?(actor, %Space{} = space, opts) do
    check_edit(actor, space, opts) == :ok
  end

  def can_edit?(_actor, _space, _opts), do: false

  @doc """
  The last "Next:" line the goal's leader posted in its space since the goal was
  set (ever, when nobody recorded when), at most 280 characters, for `viewer`
  (an actor). Read from the messages each time and never stored, so a deleted
  message takes its line along. Nil without one, without a leader, and when the
  goal is hidden from the viewer.
  """
  @spec last_next_line(Space.t() | binary(), actor()) :: String.t() | nil
  def last_next_line(space, viewer), do: space |> get(viewer: viewer) |> next_line()

  # `goal` as it was read for whoever gets the line.
  defp next_line(goal) do
    with %{hidden: false, leader: %{agent_id: leader_id}} <- goal,
         %{content: content} <-
           Chat.latest_agent_message_since(goal.space_id, [leader_id], goal.set_at,
             matching: "(^|\n)[ \t]*next:[ \t]*[^[:space:]]"
           ) do
      AgentsGoalHeartbeat.next_line(content)
    else
      _ -> nil
    end
  end

  @doc """
  The text the leader would get if it were checked in now, for `viewer` (an
  actor), recording nothing. Nil without a goal and when it is hidden from the
  viewer. For someone who may not see the project it counts, the measurement is
  left out.
  """
  @spec preview_prompt(Space.t() | binary(), actor()) :: String.t() | nil
  def preview_prompt(space_id, viewer) when is_binary(space_id) do
    with %Space{} = space <- Chat.get_space(space_id), do: preview_prompt(space, viewer)
  end

  def preview_prompt(%Space{} = space, viewer) do
    with %{hidden: false} = goal <- get(space, viewer: viewer) do
      context = AgentsGoalHeartbeat.preview_context(space)

      context =
        if goal.project_hidden,
          do: %{context | measurement: %{missing?: true, kind: :uncounted}},
          else: context

      {:ok, %{user: text}} = AgentsGoalHeartbeat.build_prompt(context)
      text
    else
      _ -> nil
    end
  end

  @doc """
  A goal's text as it is stored: one line, every run of white space one space.

  People edit it in a single-line field, where a browser drops a line break and
  leaves nothing in its place, so the words on either side would grow together.
  A goal stored before this rule can still hold one: a form shows it through
  this function.
  """
  @spec one_line(String.t()) :: String.t()
  def one_line(text) when is_binary(text), do: text |> String.split() |> Enum.join(" ")

  # ── Writes ──────────────────────────────────────────────────────────────

  @doc """
  Set or change the goal of a space. Returns `{:ok, goal}` as `get/2` does.

  `attrs` (atom keys, all optional except `:text` on a new goal; an omitted
  field keeps its value, an unknown one raises):

    * `:text` - stored as `one_line/1`
    * `:leader_agent_id` - people only. Omitted on a new goal, a one-agent DM
      takes its agent and any other space starts without a leader; a form
      that asks for one passes its value, blank included, and is refused with
      `:leader_required`.
    * `:mode` - `:every`, `:daily` or `:off`. Implied by `:every_minutes` or
      `:at_hour_utc` when only that is given.
    * `:every_minutes` - 1..2880, stored as the nearest stop
    * `:at_hour_utc` - 0..23
    * `:priority` - 1..100
    * `:project_id` - people only: the project the measurement counts, one of
      `project_options/2`; blank for all. The stored value always passes, also
      for a person who may not see that project.

  A new goal checks in every day at priority 50 unless told otherwise. Old
  goal text without a settings row stays off, with its setter unknown, until
  a write turns it on.

  A changed cadence moves the next check-in to the last one plus the new
  interval (from now when there was none). Changed text or priority does not
  move it. A new leader starts with a clean slate: the previous leader's
  unanswered check-in is not held against it.

  A write that changes nothing stores, audits and broadcasts nothing.

  `opts`: `:admin` (see the moduledoc), `:now`.
  """
  @spec set(actor(), binary(), map(), keyword()) ::
          {:ok, t()} | {:error, atom() | Ecto.Changeset.t()}
  def set(actor, space_id, attrs, opts \\ []) when is_map(attrs) do
    case Map.keys(attrs) -- @fields do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown space goal fields: #{inspect(unknown)}"
    end

    actor
    |> write(space_id, opts, fn space ->
      with :ok <- check_admin_sees(actor, space, opts),
           do: do_set(actor, space, attrs, now(opts))
    end)
    |> case do
      {:ok, _action} -> {:ok, get(space_id, Keyword.put_new(opts, :viewer, actor))}
      error -> error
    end
  end

  @doc """
  Clear the goal of a space: its text, leader, settings row, measurement
  baseline and project scope. Messages stay.

  The project scope of a game's development channel stays too: there the same
  metadata key ties the channel to its project.
  """
  @spec clear(actor(), binary(), keyword()) :: :ok | {:error, atom() | Ecto.Changeset.t()}
  def clear(actor, space_id, opts \\ []) do
    with {:ok, _action} <- write(actor, space_id, opts, &do_clear/1), do: :ok
  end

  @doc """
  Check in with the leader now, off the schedule: also when check-ins are off,
  and while the leader has a check-in of another goal open. The next one is
  counted from this one. Returns the goal as `get/2` does.

  Whoever may change the goal may do this (`set/4`'s refusals, `opts` too).
  Further:

    * `:no_goal`;
    * `:paused` - see `state/2` for the reasons;
    * `:claimed` - a module drives this space's goal;
    * `:still_waiting` - the last check-in of this goal is not answered yet, and
      is less than an hour old;
    * `:leader_offline` - the leader's runtime is not connected;
    * `:not_sent` - the hand-off failed, and nothing changed.
  """
  @spec check_in_now(actor(), binary(), keyword()) :: {:ok, t()} | {:error, atom()}
  def check_in_now(actor, space_id, opts \\ []) do
    space = if Platform.UUID.valid?(space_id), do: Chat.get_space(space_id)

    with :ok <- check_edit(actor, space, opts),
         {:ok, check_in} <- CheckIns.claim_now(space_id, now(opts)),
         :ok <- CheckIns.deliver(check_in) do
      {:ok, get(space_id, Keyword.put_new(opts, :viewer, actor))}
    end
  end

  # One transaction per write. The space row is locked and read again inside
  # it, so a check-in that writes the metadata at the same time is not lost.
  #
  # FOR NO KEY UPDATE, never FOR UPDATE: a message insert takes FOR KEY SHARE
  # on its space through the foreign key, and FOR UPDATE would hold up every
  # message in the space until this commits.
  defp write(actor, space_id, opts, fun) do
    result =
      Repo.transaction(fn ->
        space = locked_space(space_id)

        with :ok <- authorize(actor, space, opts),
             :ok <- check_space(space),
             :ok <- check_agent_leads(actor, space),
             {:ok, action, audit} <- fun.(space),
             {:ok, _event} <- record_audit(actor, space, action, audit, opts) do
          action
        else
          {:error, reason} -> Repo.rollback(reason)
          :unchanged -> :unchanged
        end
      end)

    with {:ok, action} when action != :unchanged <- result do
      Phoenix.PubSub.broadcast(
        Platform.PubSub,
        @topic,
        {:space_goal_changed, %{space_id: space_id, action: action}}
      )

      result
    end
  end

  defp locked_space(space_id) do
    if Platform.UUID.valid?(space_id) do
      Repo.one(from(s in Space, where: s.id == ^space_id, lock: "FOR NO KEY UPDATE"))
    end
  end

  defp do_set(actor, space, attrs, now) do
    new? = blank?(space.goal)
    stored = Repo.one(from(g in Setting, where: g.space_id == ^space.id, lock: "FOR UPDATE"))

    # A row whose text something else blanked belongs to no goal.
    if new? && stored, do: Repo.delete!(stored)
    stored = if new?, do: nil, else: stored
    base = stored || if(new?, do: fresh(space), else: unset(space))

    with {:ok, text} <- text(space, attrs),
         {:ok, leader_id} <- leader(actor, space, attrs, new?),
         :ok <- check_cadence(actor, attrs),
         {:ok, metadata} <- metadata(actor, space, attrs) do
      space_changes = %{goal: text, leader_agent_id: leader_id, metadata: metadata}
      leader_changed? = leader_id != space.leader_agent_id

      changeset =
        base
        |> Setting.changeset(setting_attrs(attrs))
        |> reset_answers(leader_changed? and not is_nil(stored))
        |> claim_rail(space)

      if stored && changeset.valid? && changeset.changes == %{} &&
           Map.take(space, Map.keys(space_changes)) == space_changes do
        :unchanged
      else
        changeset = changeset |> reschedule(base, stored, now) |> stamp(actor, new?, now)

        with {:ok, _space} <- Chat.update_space(space, space_changes),
             {:ok, setting} <- Repo.insert_or_update(changeset) do
          {:ok, if(new?, do: :set, else: :changed),
           %{
             "text_changed" => text != space.goal,
             "before" => if(new?, do: nil, else: audited(space.leader_agent_id, base)),
             "after" => audited(leader_id, setting)
           }}
        end
      end
    end
  end

  defp do_clear(space) do
    if blank?(space.goal) do
      {:error, :no_goal}
    else
      setting = setting(space.id) || unset(space)
      metadata = Map.delete(space.metadata || %{}, "goal_heartbeat")

      metadata =
        if project_locked?(space), do: metadata, else: Map.delete(metadata, @project_key)

      with {:ok, _space} <-
             Chat.update_space(space, %{goal: nil, leader_agent_id: nil, metadata: metadata}) do
        Repo.delete_all(from(g in Setting, where: g.space_id == ^space.id))

        {:ok, :cleared, %{"before" => audited(space.leader_agent_id, setting), "after" => nil}}
      end
    end
  end

  # ── Permission ──────────────────────────────────────────────────────────

  # Whether a PERSON may set, change or clear the goal of `space`. The one
  # place that rule lives. It runs inside the write, after the space is locked,
  # so it reads the setting as it is now and not as it was when a page opened.
  defp may_set_goal?(%User{} = user, space, admin_entry?) do
    scope = Scope.for_user(user)
    admin? = Access.authorize_install(scope) == :ok

    cond do
      Scope.guest?(scope) -> false
      admin_entry? -> admin?
      check_participant({:user, user.id}, space) != :ok -> false
      true -> admin? or (Policy.get() == "everyone" and member?(user))
    end
  end

  # A member of this install: at least one membership. A guest was already
  # refused; an account still waiting to be set up has none.
  defp member?(%User{org_memberships: memberships}), do: memberships != []

  defp live_user(user_id) do
    case Accounts.get_user(user_id) do
      %User{archived_at: nil, deleted_at: nil} = user -> user
      _ -> nil
    end
  end

  # Everything about who and where, nothing about the values.
  defp check_edit(actor, space, opts) do
    with :ok <- authorize(actor, space, opts),
         :ok <- check_space(space),
         :ok <- check_agent_leads(actor, space),
         do: check_admin_sees(actor, space, opts)
  end

  defp authorize({:user, user_id}, space, opts) do
    admin_entry? = opts[:admin] == true
    user = live_user(user_id)

    cond do
      is_nil(user) or not may_set_goal?(user, space, admin_entry?) -> {:error, :forbidden}
      is_nil(space) -> {:error, :not_found}
      true -> :ok
    end
  end

  defp authorize({:agent, agent_id} = actor, space, _opts) when is_binary(agent_id),
    do: check_participant(actor, space)

  defp authorize(_actor, _space, _opts), do: {:error, :forbidden}

  # The admin page does not show a hidden goal's text, so it may not rewrite
  # it either. Clearing it stays possible.
  defp check_admin_sees(actor, space, opts) do
    if opts[:admin] == true and hidden?(actor, space), do: {:error, :private_space}, else: :ok
  end

  defp check_participant(actor, %Space{id: id}) do
    with {:ok, _participant} <- SpaceAccess.authorize_writer(id, actor), do: :ok
  end

  defp check_participant(_actor, nil), do: {:error, :forbidden}

  defp check_space(%Space{kind: kind}) when kind not in @goal_kinds,
    do: {:error, :not_a_goal_space}

  defp check_space(%Space{archived_at: nil, deletion_scheduled_at: nil}), do: :ok
  defp check_space(%Space{}), do: {:error, :space_archived}

  defp check_agent_leads({:agent, agent_id}, %Space{goal: goal} = space)
       when is_binary(goal) and goal != "" do
    leader = Enum.find(space_agents(space.id), &(&1.id == space.leader_agent_id))

    cond do
      is_nil(leader) or check_can_lead(leader) != :ok -> {:error, :no_usable_leader}
      leader.id == agent_id -> :ok
      true -> {:error, :not_leader}
    end
  end

  defp check_agent_leads(_actor, _space), do: :ok

  # ── The leader ──────────────────────────────────────────────────────────

  defp leader({:agent, agent_id}, space, attrs, new?) do
    cond do
      Map.has_key?(attrs, :leader_agent_id) -> {:error, :leader_is_for_people}
      new? -> check_leader(space_agents(space.id), agent_id)
      true -> {:ok, space.leader_agent_id}
    end
  end

  defp leader({:user, _}, space, attrs, new?) do
    agents = space_agents(space.id)
    asked = Map.fetch(attrs, :leader_agent_id)
    kept = if new?, do: nil, else: space.leader_agent_id

    case locked_leader(space, agents) do
      %Agent{id: id} ->
        cond do
          asked not in [:error, {:ok, id}] -> {:error, :leader_locked}
          kept == id -> {:ok, id}
          true -> check_leader(agents, id)
        end

      nil ->
        case asked do
          :error -> {:ok, space.leader_agent_id}
          {:ok, blank} when blank in [nil, ""] -> {:error, :leader_required}
          # Untouched: an archived or departed leader keeps its name on the goal.
          {:ok, ^kept} -> {:ok, kept}
          {:ok, id} -> check_leader(agents, id)
        end
    end
  end

  defp check_leader(agents, id) do
    case Enum.find(agents, &(&1.id == id)) do
      nil -> {:error, :leader_not_in_space}
      agent -> with :ok <- check_can_lead(agent), do: {:ok, agent.id}
    end
  end

  defp check_can_lead(agent) do
    cond do
      agent.status != "active" -> {:error, :leader_not_active}
      not can_lead?(agent) -> {:error, :leader_cannot_receive}
      true -> :ok
    end
  end

  defp locked_leader(%Space{kind: "dm"}, [%Agent{} = agent]), do: agent
  defp locked_leader(_space, _agents), do: nil

  defp unavailable(%Agent{status: "paused"}), do: :agent_paused
  defp unavailable(agent), do: if(can_lead?(agent), do: nil, else: :cannot_receive)

  # ── State ───────────────────────────────────────────────────────────────

  defp state_of(setting, paused_reason, now) do
    cond do
      setting.mode == :off -> :off
      paused_reason -> {:paused, paused_reason}
      Platform.Extensions.space_goal_claimed?(setting.space_id) -> :claimed
      quiet?(setting.unanswered_since, now) -> :quiet
      true -> :active
    end
  end

  defp quiet?(nil, _now), do: false
  defp quiet?(since, now), do: DateTime.diff(now, since, :second) > @quiet_after_hours * 3600

  defp paused_reason(%Space{archived_at: at, deletion_scheduled_at: deletion}, _leader, _seat)
       when not is_nil(at) or not is_nil(deletion),
       do: :space_archived

  defp paused_reason(_space, nil, _seat), do: :none
  defp paused_reason(_space, %Agent{status: "archived"}, _seat), do: :archived

  # Core has no "may this agent be reached here" function: the attention router
  # decides inline, and an @mention still routes with either switch off, where a
  # check-in must not.
  defp paused_reason(_space, leader, seat) do
    cond do
      is_nil(seat) -> :left
      leader.status != "active" -> :agent_paused
      not can_lead?(leader) -> :cannot_receive
      not seat.agents_awake -> :agents_off
      seat.silenced -> :leader_silenced
      true -> nil
    end
  end

  # ── The settings row ────────────────────────────────────────────────────

  defp fresh(space) do
    %Setting{
      space_id: space.id,
      mode: :every,
      every_minutes: Cadence.default_minutes(),
      priority: 50
    }
  end

  # Goal text with no row: off, setter unknown.
  @doc false
  def unset(space), do: %{fresh(space) | mode: :off}

  defp setting(space_id), do: Repo.one(from(g in Setting, where: g.space_id == ^space_id))

  # What an agent asks for. A shorter one a person chose stays when the agent
  # changes something else.
  defp check_cadence({:agent, _}, %{every_minutes: minutes}) when is_integer(minutes) do
    if minutes < Cadence.agent_min_minutes(), do: {:error, :too_often}, else: :ok
  end

  defp check_cadence(_actor, _attrs), do: :ok

  defp setting_attrs(attrs) do
    case Map.take(attrs, @setting_fields) do
      %{mode: _} = given -> given
      %{every_minutes: _} = given -> Map.put(given, :mode, :every)
      %{at_hour_utc: _} = given -> Map.put(given, :mode, :daily)
      given -> given
    end
  end

  defp reschedule(changeset, base, stored, now) do
    wanted = Ecto.Changeset.apply_changes(changeset)

    if changeset.valid? and (is_nil(stored) or not Cadence.same?(base, wanted)) do
      Ecto.Changeset.put_change(
        changeset,
        :next_check_at,
        Cadence.next_check_at(wanted, wanted.last_check_at, now)
      )
    else
      changeset
    end
  end

  defp reset_answers(changeset, false), do: changeset

  defp reset_answers(changeset, true),
    do:
      Ecto.Changeset.change(changeset,
        answered_at: nil,
        unanswered_since: nil,
        passed_over_since: nil
      )

  # The first goal on a channel becomes the rail space, as it does today. A
  # row on an archived space, or on one whose text is gone, holds nothing.
  # The lock keeps two first goals on two channels from both claiming it.
  defp claim_rail(%Ecto.Changeset{valid?: true, data: %{rail: false}} = changeset, %Space{
         kind: "channel"
       }) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [@rail_lock])

    if rail_space() do
      changeset
    else
      Repo.update_all(from(g in Setting, where: g.rail), set: [rail: false])
      Ecto.Changeset.put_change(changeset, :rail, true)
    end
  end

  defp claim_rail(changeset, _space), do: changeset

  # `new?` is about the GOAL, not the row: the first write on old text without
  # a row changes a goal whose setter nobody recorded.
  defp stamp(changeset, {type, id}, true, now) do
    Ecto.Changeset.change(changeset, set_by_type: to_string(type), set_by_id: id, set_at: now)
  end

  defp stamp(changeset, {type, id}, false, now) do
    Ecto.Changeset.change(changeset,
      changed_by_type: to_string(type),
      changed_by_id: id,
      changed_at: now
    )
  end

  # ── The space's own columns ─────────────────────────────────────────────

  defp text(space, attrs) do
    case Map.get(attrs, :text, space.goal) do
      text when is_binary(text) ->
        case one_line(text) do
          "" -> {:error, :text_required}
          line -> {:ok, line}
        end

      _ ->
        {:error, :text_required}
    end
  end

  defp metadata({:agent, _}, _space, %{project_id: _}), do: {:error, :project_is_for_people}

  defp metadata(actor, space, %{project_id: project_id}) do
    %{locked?: locked?, options: options} = project_options(actor, space)

    if locked? and project_id != space.metadata[@project_key],
      do: {:error, :project_locked},
      else:
        AgentsGoalHeartbeat.put_goal_scope(space, project_id, Enum.map(options, & &1.project_id))
  end

  defp metadata(_actor, space, _attrs), do: {:ok, space.metadata}

  # The one guard on a game's development channel, for `set/4` and `clear/3`:
  # there the same metadata key ties the channel to its project.
  defp project_locked?(space), do: Platform.Gaming.development_channel?(space)

  # Only a person is refused a project: nil is a trusted read, and an agent in
  # the space is given the count in its check-in anyway.
  defp seen_project_ids({:user, _} = viewer, project_ids) do
    if Enum.any?(project_ids, &is_binary/1), do: visible_project_ids(viewer), else: MapSet.new()
  end

  defp seen_project_ids(_viewer, _project_ids), do: :all

  defp may_see_project?(:all, _project_id), do: true
  defp may_see_project?(_seen, project_id) when not is_binary(project_id), do: true
  defp may_see_project?(seen, project_id), do: MapSet.member?(seen, project_id)

  defp visible_project_ids({:user, user_id}) do
    case live_user(user_id) do
      %User{} = user ->
        user
        |> Tasks.list_projects_for_user(access_scope: Scope.for_user(user))
        |> MapSet.new(& &1.id)

      nil ->
        MapSet.new()
    end
  end

  defp visible_project_ids(_actor), do: MapSet.new()

  defp blank?(text), do: is_nil(text) or String.trim(text) == ""

  # ── Audit ───────────────────────────────────────────────────────────────

  # In the transaction, so a write and its audit row commit together.
  defp record_audit({type, id}, space, action, detail, opts) do
    Audit.record(%{
      event_type: "platform.chat.space_goal_#{action}",
      action: "space_goal_#{action}",
      actor_type: to_string(type),
      actor_id: id,
      resource_type: "chat_space",
      resource_id: space.id,
      metadata: Map.merge(detail, %{"space_id" => space.id, "via_admin" => opts[:admin] == true})
    })
  end

  defp audited(leader_id, setting) do
    %{
      "leader_agent_id" => leader_id,
      "mode" => to_string(setting.mode),
      "every_minutes" => setting.every_minutes,
      "at_hour_utc" => setting.at_hour_utc,
      "priority" => setting.priority
    }
  end

  # ── Lookups ─────────────────────────────────────────────────────────────

  # `get/2` for several spaces that all have goal text, in their order and in a
  # fixed number of queries.
  defp read(spaces, opts) do
    viewer = opts[:viewer]
    now = now(opts)
    ids = Enum.map(spaces, & &1.id)

    settings =
      Map.new(Repo.all(from(g in Setting, where: g.space_id in ^ids)), &{&1.space_id, &1})

    leaders = agents(Enum.map(spaces, & &1.leader_agent_id))
    seats = seats(spaces)

    names =
      settings |> Map.values() |> Enum.flat_map(&[&1.set_by_id, &1.changed_by_id]) |> names()

    hidden =
      if Keyword.has_key?(opts, :viewer), do: hidden_space_ids(viewer, spaces), else: MapSet.new()

    seen_projects =
      seen_project_ids(viewer, Enum.map(spaces, &(&1.metadata || %{})[@project_key]))

    for space <- spaces do
      setting = settings[space.id] || unset(space)
      leader = leaders[space.leader_agent_id]
      paused_reason = paused_reason(space, leader, seats[{space.id, space.leader_agent_id}])
      hidden? = MapSet.member?(hidden, space.id)
      project_id = (space.metadata || %{})[@project_key]
      project_hidden? = not may_see_project?(seen_projects, project_id)

      setting
      |> Map.take([
        :space_id,
        :mode,
        :every_minutes,
        :at_hour_utc,
        :priority,
        :rail,
        :set_at,
        :changed_at,
        :next_check_at,
        :last_check_at,
        :answered_at,
        :unanswered_since,
        :passed_over_since
      ])
      |> Map.merge(%{
        hidden: hidden?,
        text: if(hidden?, do: nil, else: space.goal),
        leader: leader_map(leader),
        cadence_words: Cadence.words(setting),
        priority_label: Cadence.priority_label(setting.priority),
        project_id: if(project_hidden?, do: nil, else: project_id),
        project_hidden: project_hidden?,
        set_by: person(setting.set_by_type, setting.set_by_id, names),
        changed_by: person(setting.changed_by_type, setting.changed_by_id, names),
        paused_reason: paused_reason,
        state: state_of(setting, paused_reason, now)
      })
    end
  end

  defp agents(ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> %{}
      ids -> Map.new(Repo.all(from(a in Agent, where: a.id in ^ids)), &{&1.id, &1})
    end
  end

  # The leaders that are in their space, with the two switches people have
  # there, by `{space id, agent id}`. Read fresh, as `Chat.agent_attention_state/1`
  # does: the space at hand can be as old as a page.
  defp seats(spaces) do
    led = Enum.reject(spaces, &is_nil(&1.leader_agent_id))

    if led == [] do
      %{}
    else
      from(p in Participant,
        join: s in Space,
        on: s.id == p.space_id,
        where: p.space_id in ^Enum.map(led, & &1.id) and p.participant_type == "agent",
        where: p.participant_id in ^Enum.map(led, & &1.leader_agent_id),
        select:
          {{p.space_id, p.participant_id}, %{silenced: p.silenced, agents_awake: s.agents_awake}}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  # What the admin page calls each space, by id.
  defp space_names(spaces) do
    ids = for %Space{kind: kind, id: id} <- spaces, kind != "channel", do: id

    members =
      from(p in Participant,
        left_join: a in Agent,
        on: p.participant_type == "agent" and a.id == p.participant_id,
        left_join: u in User,
        on: p.participant_type == "user" and u.id == p.participant_id,
        where: p.space_id in ^ids,
        order_by: [asc: p.joined_at, asc: p.id],
        select:
          {p.space_id, {p.participant_type, coalesce(a.name, coalesce(u.name, p.display_name))}}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(spaces, &{&1.id, space_name(&1, members[&1.id] || [])})
  end

  defp space_name(%Space{kind: "channel"} = space, _members),
    do: "#" <> (space.name || space.slug || "channel")

  defp space_name(%Space{kind: "dm"}, members) do
    {agents, people} = Enum.split_with(members, fn {type, _name} -> type == "agent" end)

    case {joined(agents), joined(people)} do
      {"", ""} -> "DM"
      {agents, ""} -> "#{agents} (DM)"
      {"", people} -> "#{people} (DM)"
      {agents, people} -> "#{agents} (DM with #{people})"
    end
  end

  defp space_name(%Space{kind: "group"} = space, members) do
    name = if blank?(space.name), do: joined(members), else: space.name
    if name == "", do: "Group", else: "#{name} (group)"
  end

  defp joined(members),
    do: Enum.map_join(members, ", ", fn {_type, name} -> name || "Unnamed" end)

  # The agents in the space, by name. A participant row whose agent was
  # deleted is no agent, and a person from another install is a "system" one.
  defp space_agents(space_id) do
    Repo.all(
      from(p in Participant,
        join: a in Agent,
        on: a.id == p.participant_id,
        where: p.space_id == ^space_id and p.participant_type == "agent",
        order_by: [asc: a.name, asc: a.id],
        select: a
      )
    )
  end

  defp participant_space_ids({type, id}, space_ids) when type in [:user, :agent] do
    if Platform.UUID.valid?(id) do
      from(p in Participant,
        where:
          p.space_id in ^space_ids and p.participant_type == ^to_string(type) and
            p.participant_id == ^id,
        select: p.space_id
      )
      |> Repo.all()
      |> MapSet.new()
    else
      MapSet.new()
    end
  end

  defp participant_space_ids(_viewer, _space_ids), do: MapSet.new()

  defp leader_map(nil), do: nil

  defp leader_map(%Agent{} = agent),
    do: %{
      agent_id: agent.id,
      name: agent.name,
      avatar_url: agent.avatar_url,
      status: agent.status
    }

  defp names(ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        users = from(u in User, where: u.id in ^ids, select: {{"user", u.id}, u.name})
        agents = from(a in Agent, where: a.id in ^ids, select: {{"agent", a.id}, a.name})
        Map.new(Repo.all(users) ++ Repo.all(agents))
    end
  end

  defp person(type, id, names) when is_binary(type) and is_binary(id),
    do: %{type: type, id: id, name: names[{type, id}]}

  defp person(_type, _id, _names), do: nil

  defp now(opts), do: opts[:now] || DateTime.utc_now()
end

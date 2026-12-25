defmodule Platform.Chat.RecentElsewhere.Index do
  @moduledoc """
  Per-agent index of recent conversation, the source of the "Recently,
  elsewhere" dispatch block (task 01a233b6 stage 1).

  A GenServer owns a named, public `:ordered_set` ETS table with two key
  shapes:

    * `{:space, space_id}` holds `%{kind, org_id, name, is_direct, last_at,
      entries}`. `entries` is a newest-first ring of at most 20 maps
      `%{message_id, author_name, author_type, author_user_id, content,
      inserted_at, thread_id}`, each `content` capped at 600 bytes on a
      grapheme boundary (`Platform.Chat.AgentResponder.cap_history_entry/2`).
    * `{:agent, agent_id, space_id}` holds the space's `last_at`: the
      agent's rolling index of spaces with activity. `agent_spaces/2` reads
      it as a prefix range, which an `:ordered_set` answers without a scan.

  ## What is indexed

  Messages in spaces of kind `channel`, `dm` and `group` only, with
  `content_type` `"text"`, not deleted, and not a TaskRouter post
  (`metadata["source"] == "task_router"`). Execution, system and meeting
  spaces are skipped: they carry task-router noise or face guests.

  ## Update path

  Attached to `[:platform, :chat, :message_posted]` (and its relay twin)
  through `Platform.Role.Relay.attach_many/4`, as `Platform.Chat.ContextPlane`
  is. The handler only `send/2`s to this process and rescues: a raise or exit
  inside a telemetry handler detaches it for the whole VM, so no DB read runs
  there. This process loads the message, its space and the space's agent
  participants in one query and upserts the ring and one agent row per agent
  participant.

  ## Rebuild

  `init/1` returns `{:continue, :rebuild}`. The rebuild runs one windowed
  query (the newest 20 qualifying messages per space inside
  `window_hours`, for the most recently active spaces up to the ring cap)
  and one query for those spaces' agent participants. Live updates queue
  behind it in the mailbox, and until it finishes the table is empty, so a
  read answers "nothing elsewhere", never an error.

  ## Bounds

  At most `max_rings` space rings (default 5,000). An insert past the cap
  evicts the 10% with the oldest `last_at`, with their agent rows. A sweep
  every 10 minutes drops rings and agent rows older than `window_hours`.

  ## Reads off this node

  The index is a background child. Reads go through
  `Platform.Role.Peer.read/5` under the web role, and with no table answer
  the empty default, mirroring `Platform.Chat.ContextPlane`.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Chat.{AgentResponder, Message, Participant, Space}
  alias Platform.Chat.RecentElsewhere.Config
  alias Platform.Repo

  @table :chat_recent_elsewhere
  @handler_id "chat-recent-elsewhere-index"
  @indexed_kinds ["channel", "dm", "group"]
  @ring_size 20
  @content_max_bytes 600
  @max_rings 5_000
  @sweep_ms :timer.minutes(10)

  @relayed_events [[:platform, :chat, :message_posted]]

  @type entry :: %{
          message_id: Ecto.UUID.t(),
          author_name: String.t() | nil,
          author_type: String.t() | nil,
          author_user_id: Ecto.UUID.t() | nil,
          content: String.t(),
          inserted_at: DateTime.t(),
          thread_id: Ecto.UUID.t() | nil
        }

  @type ring :: %{
          kind: String.t(),
          org_id: Ecto.UUID.t() | nil,
          name: String.t() | nil,
          is_direct: boolean(),
          last_at: DateTime.t(),
          entries: [entry()]
        }

  # ── Public API ──────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The telemetry events this index consumes (see `Platform.Role.Relay`)."
  @spec relayed_events() :: [:telemetry.event_name()]
  def relayed_events, do: @relayed_events

  @doc "The space kinds whose messages are indexed."
  @spec indexed_kinds() :: [String.t()]
  def indexed_kinds, do: @indexed_kinds

  @doc "The most entries a space ring holds."
  @spec ring_size() :: pos_integer()
  def ring_size, do: @ring_size

  @doc "The byte cap on one entry's content."
  @spec content_max_bytes() :: pos_integer()
  def content_max_bytes, do: @content_max_bytes

  @doc """
  The ring for `space_id`, or nil when the space has no indexed activity.
  `opts[:table]` names a non-default table (tests).
  """
  @spec space(Ecto.UUID.t(), keyword()) :: ring() | nil
  def space(space_id, opts \\ []), do: read(:local_space, [space_id, table(opts)], nil)

  @doc """
  The spaces with indexed activity that `agent_id` participates in, newest
  first, as `%{space_id, last_at}`. `opts[:table]` names a non-default table.
  """
  @spec agent_spaces(Ecto.UUID.t(), keyword()) :: [
          %{space_id: Ecto.UUID.t(), last_at: DateTime.t()}
        ]
  def agent_spaces(agent_id, opts \\ []),
    do: read(:local_agent_spaces, [agent_id, table(opts)], [])

  @doc false
  # Rebuild the table from the DB now, synchronously (tests).
  def rebuild_now(server \\ __MODULE__), do: GenServer.call(server, :rebuild, 60_000)

  defp table(opts), do: Keyword.get(opts, :table, @table)

  defp read(fun, args, default) do
    if Platform.Role.Peer.remote?(),
      do: Platform.Role.Peer.read(__MODULE__, fun, args, default),
      else: apply(__MODULE__, fun, args)
  end

  @doc false
  def local_space(space_id, table) do
    if :ets.whereis(table) == :undefined do
      nil
    else
      case :ets.lookup(table, {:space, space_id}) do
        [{_, ring}] -> ring
        [] -> nil
      end
    end
  end

  @doc false
  def local_agent_spaces(agent_id, table) do
    if :ets.whereis(table) == :undefined do
      []
    else
      table
      |> :ets.select([{{{:agent, agent_id, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.sort_by(fn {_space_id, last_at} -> last_at end, {:desc, DateTime})
      |> Enum.map(fn {space_id, last_at} -> %{space_id: space_id, last_at: last_at} end)
    end
  end

  # ── GenServer callbacks ─────────────────────────────────────────────

  @impl true
  def init(opts) do
    # Trap exits so `terminate/2` detaches the handler on a supervised stop.
    Process.flag(:trap_exit, true)

    name = Keyword.get(opts, :name, __MODULE__)
    table = Keyword.get(opts, :table, @table)
    :ets.new(table, [:named_table, :public, :ordered_set, read_concurrency: true])

    state = %{
      name: name,
      table: table,
      handler_id: handler_id(name),
      max_rings: Keyword.get(opts, :max_rings, env(:max_rings, @max_rings)),
      sweep_ms: Keyword.get(opts, :sweep_ms, env(:sweep_ms, @sweep_ms)),
      rings: 0
    }

    attach_telemetry(state)
    schedule_sweep(state)
    {:ok, state, {:continue, :rebuild}}
  end

  @impl true
  def handle_continue(:rebuild, state), do: {:noreply, safely_rebuild(state)}

  @impl true
  def handle_call(:rebuild, _from, state), do: {:reply, :ok, safely_rebuild(state)}

  # Synchronous barrier for test cleanup (`Platform.SandboxHelpers`).
  def handle_call(:__drain__, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info({:recent_elsewhere_posted, %{message_id: message_id}}, state) do
    {:noreply, safely(state, "index #{message_id}", fn -> index_message(message_id, state) end)}
  end

  def handle_info(:rebuild, state), do: {:noreply, safely_rebuild(state)}

  def handle_info(:sweep, state) do
    state = safely(state, "sweep", fn -> sweep(state) end)
    schedule_sweep(state)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Platform.Role.Relay.detach_many(state.handler_id)
    :ok
  end

  # ── Telemetry ───────────────────────────────────────────────────────

  defp handler_id(__MODULE__), do: @handler_id
  defp handler_id(name), do: @handler_id <> ":" <> inspect(name)

  defp attach_telemetry(state) do
    # A previous process that was killed without `terminate/2` left its
    # handler attached; drop it so this attach cannot return :already_exists.
    Platform.Role.Relay.detach_many(state.handler_id)

    Platform.Role.Relay.attach_many(
      state.handler_id,
      @relayed_events,
      &__MODULE__.handle_telemetry_event/4,
      %{server: state.name}
    )
  end

  @doc false
  def handle_telemetry_event([:platform, :role_relay | event], measurements, metadata, config),
    do: handle_telemetry_event(event, measurements, metadata, config)

  def handle_telemetry_event([:platform, :chat, :message_posted], _measurements, metadata, config) do
    case Process.whereis(config.server) do
      nil -> :ok
      pid -> send(pid, {:recent_elsewhere_posted, metadata})
    end

    :ok
  rescue
    error ->
      Logger.error(
        "[RecentElsewhere.Index] telemetry handler crashed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  end

  # ── Update path ─────────────────────────────────────────────────────

  defp index_message(message_id, state) do
    query =
      from(m in Message,
        join: s in Space,
        on: s.id == m.space_id,
        left_join: p in Participant,
        on: p.id == m.participant_id,
        where: m.id == ^message_id,
        select: %{
          message: m,
          space: s,
          author: p,
          agent_ids:
            type(
              fragment(
                "ARRAY(SELECT cp.participant_id FROM chat_participants cp WHERE cp.space_id = ? AND cp.participant_type = 'agent')",
                s.id
              ),
              {:array, Ecto.UUID}
            )
        }
      )

    case Repo.one(query) do
      %{message: message, space: space} = row ->
        if indexable?(message, space) do
          upsert(state, space, entry(message, row.author), row.agent_ids)
        else
          state
        end

      nil ->
        state
    end
  end

  defp indexable?(%Message{} = message, %Space{kind: kind}) do
    kind in @indexed_kinds and message.content_type == "text" and is_nil(message.deleted_at) and
      not task_router_post?(message)
  end

  # Same predicate as AgentResponder's `task_router_post?/1`.
  defp task_router_post?(%Message{metadata: %{"source" => "task_router"}}), do: true
  defp task_router_post?(_message), do: false

  defp entry(%Message{} = m, author) do
    author_type = m.author_participant_type || (author && author.participant_type)

    author_user_id =
      m.author_user_id ||
        if(author && author.participant_type == "user", do: author.participant_id)

    %{
      message_id: m.id,
      author_name: m.author_display_name || (author && author.display_name),
      author_type: author_type,
      author_user_id: author_user_id,
      content: AgentResponder.cap_history_entry(m.content || "", @content_max_bytes),
      inserted_at: m.inserted_at,
      thread_id: m.thread_id
    }
  end

  defp upsert(state, %Space{} = space, entry, agent_ids) do
    key = {:space, space.id}

    {ring, new?} =
      case :ets.lookup(state.table, key) do
        [{_, ring}] -> {ring, false}
        [] -> {nil, true}
      end

    entries =
      [entry | (ring && ring.entries) || []]
      |> Enum.uniq_by(& &1.message_id)
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
      |> Enum.take(@ring_size)

    last_at = hd(entries).inserted_at

    :ets.insert(state.table, {key, ring_value(space, last_at, entries)})
    Enum.each(agent_ids, &:ets.insert(state.table, {{:agent, &1, space.id}, last_at}))

    state = if new?, do: %{state | rings: state.rings + 1}, else: state
    maybe_evict(state)
  end

  defp ring_value(space, last_at, entries) do
    %{
      kind: space.kind,
      org_id: space.org_id,
      name: space.name,
      is_direct: space.is_direct || false,
      last_at: last_at,
      entries: entries
    }
  end

  # ── Bound ───────────────────────────────────────────────────────────

  defp maybe_evict(%{rings: rings, max_rings: max} = state) when rings <= max, do: state

  defp maybe_evict(state) do
    count = max(1, ceil(state.max_rings / 10))

    evicted =
      state
      |> ring_last_ats()
      |> Enum.sort_by(fn {_space_id, last_at} -> last_at end, {:asc, DateTime})
      |> Enum.take(count)
      |> MapSet.new(fn {space_id, _} -> space_id end)

    drop_spaces(state, evicted)
  end

  defp ring_last_ats(state) do
    state.table
    |> :ets.select([{{{:space, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.map(fn {space_id, ring} -> {space_id, ring.last_at} end)
  end

  defp drop_spaces(state, space_ids) do
    if MapSet.size(space_ids) == 0 do
      state
    else
      Enum.each(space_ids, &:ets.delete(state.table, {:space, &1}))

      :ets.select_delete(state.table, [
        {{{:agent, :_, :"$1"}, :_},
         [{:is_map_key, :"$1", {:const, Map.from_keys(Enum.to_list(space_ids), true)}}], [true]}
      ])

      %{state | rings: :ets.select_count(state.table, [{{{:space, :_}, :_}, [], [true]}])}
    end
  end

  defp sweep(state) do
    cutoff = cutoff()

    stale =
      state
      |> ring_last_ats()
      |> Enum.filter(fn {_space_id, last_at} -> DateTime.before?(last_at, cutoff) end)
      |> MapSet.new(fn {space_id, _} -> space_id end)

    state = drop_spaces(state, stale)

    stale_agent_keys =
      state.table
      |> :ets.select([{{{:agent, :_, :_}, :_}, [], [:"$_"]}])
      |> Enum.filter(fn {_key, last_at} -> DateTime.before?(last_at, cutoff) end)

    Enum.each(stale_agent_keys, fn {key, _} -> :ets.delete(state.table, key) end)
    state
  end

  defp schedule_sweep(state), do: Process.send_after(self(), :sweep, state.sweep_ms)

  # ── Rebuild ─────────────────────────────────────────────────────────

  # Without the database the index stays as it is, empty at the start, and is
  # built later.
  defp safely_rebuild(state) do
    safely(state, "rebuild", fn ->
      case BackgroundSweep.turn(__MODULE__, "index not built yet", fn -> rebuild(state) end) do
        {:ok, state} ->
          state

        :database_away ->
          Process.send_after(self(), :rebuild, BackgroundSweep.again_ms())
          state
      end
    end)
  end

  defp rebuild(state) do
    rows = Repo.all(rebuild_query(cutoff(), state.max_rings))
    space_ids = rows |> Enum.map(& &1.space.id) |> Enum.uniq()

    agent_rows =
      if space_ids == [] do
        []
      else
        Repo.all(
          from(p in Participant,
            where: p.space_id in ^space_ids and p.participant_type == "agent",
            select: {p.space_id, p.participant_id}
          )
        )
      end

    :ets.delete_all_objects(state.table)

    rings =
      rows
      |> Enum.group_by(& &1.space.id)
      |> Enum.map(fn {space_id, space_rows} ->
        entries =
          space_rows
          |> Enum.map(&entry(&1.message, &1.author))
          |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
          |> Enum.take(@ring_size)

        space = hd(space_rows).space
        last_at = hd(entries).inserted_at
        :ets.insert(state.table, {{:space, space_id}, ring_value(space, last_at, entries)})
        {space_id, last_at}
      end)
      |> Map.new()

    for {space_id, agent_id} <- agent_rows, Map.has_key?(rings, space_id) do
      :ets.insert(state.table, {{:agent, agent_id, space_id}, Map.fetch!(rings, space_id)})
    end

    %{state | rings: map_size(rings)}
  end

  # One statement: the most recently active qualifying spaces (up to the
  # ring cap), the newest `@ring_size` qualifying messages of each, joined to
  # their space and author participant.
  defp rebuild_query(cutoff, max_rings) do
    qualifying =
      from(m in Message,
        join: s in Space,
        on: s.id == m.space_id,
        where:
          m.inserted_at >= ^cutoff and s.kind in ^@indexed_kinds and m.content_type == "text" and
            is_nil(m.deleted_at) and
            fragment("coalesce(?->>'source', '') <> 'task_router'", m.metadata)
      )

    active =
      from([m, _s] in qualifying,
        group_by: m.space_id,
        order_by: [desc: max(m.inserted_at)],
        limit: ^max_rings,
        select: %{space_id: m.space_id}
      )

    ranked =
      from([m, _s] in qualifying,
        join: a in subquery(active),
        on: a.space_id == m.space_id,
        windows: [per_space: [partition_by: m.space_id, order_by: [desc: m.inserted_at]]],
        select: %{id: m.id, rn: over(row_number(), :per_space)}
      )

    from(r in subquery(ranked),
      join: m in Message,
      on: m.id == r.id,
      join: s in Space,
      on: s.id == m.space_id,
      left_join: p in Participant,
      on: p.id == m.participant_id,
      where: r.rn <= ^@ring_size,
      select: %{message: m, space: s, author: p}
    )
  end

  # ── helpers ─────────────────────────────────────────────────────────

  defp cutoff do
    hours = Config.resolve(nil).window_hours
    DateTime.add(DateTime.utc_now(), -hours * 3_600, :second)
  end

  defp env(key, default) do
    :platform
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end

  # A DB error (or a sandbox owner exiting under a query in test) must never
  # crash the index: a crash loop would take its supervisor down.
  defp safely(state, what, fun) do
    fun.()
  rescue
    error ->
      Logger.debug("[RecentElsewhere.Index] #{what} skipped: #{Exception.message(error)}")
      state
  catch
    :exit, reason ->
      Logger.debug("[RecentElsewhere.Index] #{what} skipped (exit: #{inspect(reason, limit: 5)})")
      state
  end
end

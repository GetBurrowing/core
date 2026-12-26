defmodule PlatformWeb.ExecutionActivity do
  @moduledoc """
  When an open page reads how its tasks' work is going (task 01a2b0ee-ad97).
  Shared by the task board (`PlatformWeb.Tasks.BoardHooks`) and a task's
  conversation (`PlatformWeb.ChatLive.ExecutionActivityHooks`).

  The page holds the rows `ExecutionStatus.read/2` returned and works the
  statuses out from them. Each second it works them out again with the clock
  (`ExecutionStatus.calculate/2`), which reads nothing. It reads when:

    * a board event names a task it shows, or one such a task waits for:
      at most once a second, and always once more after the last event;
    * a minute has passed, for a change no event told it about;
    * the page itself loads (`reload/1`, `put/2`).

  With nothing in progress there is no tick, and with nothing to follow
  there is no timer at all.

  Every timer is one of `:erlang.start_timer/3`, whose message carries its
  reference. A message whose reference is not the one held is from a timer
  that was cancelled too late, and is dropped, so a page never runs two loops.

  The page module says what it shows. Whatever permission stands between the
  viewer and a task is asked in `c:tasks/1`, so it is asked at every read.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_private: 3]

  alias Platform.Orchestration.ExecutionStatus

  @tick_ms 1_000
  @read_gap_ms 1_000
  @reload_ms 60_000

  @doc "The tasks the page shows and the viewer may read."
  @callback tasks(Phoenix.LiveView.Socket.t()) :: [Platform.Tasks.Task.t()]

  @doc "Put the statuses, by task id, on the page."
  @callback show(Phoenix.LiveView.Socket.t(), %{optional(binary()) => map()}) ::
              Phoenix.LiveView.Socket.t()

  # `follow`: a task the page is about whatever its status, so that the event
  # that starts it is heard. `stale`: tasks to read when `read` fires.
  defstruct [
    :page,
    :follow,
    :read_at,
    snapshot: %{},
    statuses: %{},
    stale: MapSet.new(),
    timers: %{}
  ]

  def attach(socket, page) do
    socket
    |> store(%__MODULE__{page: page})
    |> attach_hook(:execution_timers, :handle_info, &timer/2)
  end

  @doc "Follow one task, or none, and forget the one before. Reads at once."
  def follow(socket, task_id) do
    held = held(socket)
    Enum.each(held.timers, fn {_name, ref} -> :erlang.cancel_timer(ref) end)

    socket = store(socket, %__MODULE__{page: held.page, follow: task_id})
    if task_id, do: reload(socket), else: held.page.show(socket, %{})
  end

  @doc "The task followed. `nil` before `attach/2` too: a mount assigns no space first."
  def following(socket), do: with(%{follow: id} <- held(socket), do: id)

  @doc "Read everything the page shows, now."
  def reload(socket) do
    snapshot =
      ExecutionStatus.read(held(socket).page.tasks(socket), socket.assigns[:access_scope])

    socket |> put(snapshot) |> render()
  end

  @doc "Hold a snapshot of everything the page shows, which the page has just read."
  def put(socket, snapshot) do
    socket
    |> store(%{
      held(socket)
      | snapshot: snapshot,
        statuses: ExecutionStatus.calculate(snapshot, DateTime.utc_now()),
        stale: MapSet.new(),
        read_at: now_ms()
    })
    |> disarm(:execution_read)
    |> arm()
  end

  @doc """
  The page opens `task`: read it unless it is held already, and return it with
  its status. For a page that keeps no activity, the task comes back as it is.
  """
  def open(socket, task) do
    case held(socket) do
      %{snapshot: snapshot, stale: stale} ->
        # Held exactly when it is in progress, and no event is waiting for it.
        held? = Map.has_key?(snapshot, task.id) == (task.status == "in_progress")
        socket = if held? and task.id not in stale, do: socket, else: add(socket, task)
        {socket, Map.put(task, :execution_activity, statuses(socket)[task.id])}

      nil ->
        {socket, task}
    end
  end

  defp add(socket, task) do
    held = held(socket)
    read = ExecutionStatus.read([task], socket.assigns[:access_scope])
    snapshot = held.snapshot |> Map.delete(task.id) |> Map.merge(read)

    socket
    |> store(%{
      held
      | snapshot: snapshot,
        statuses: ExecutionStatus.calculate(snapshot, DateTime.utc_now())
    })
    |> arm()
  end

  @doc "The statuses the page holds, by task id."
  def statuses(socket), do: held(socket).statuses

  @doc """
  A board event. Reads the tasks it concerns, now or as soon as a second has
  passed since the last read. An event about anything else costs nothing.
  """
  def event(socket, message) do
    held = held(socket)

    case concerned(held, message) do
      [] ->
        socket

      ids ->
        socket = store(socket, %{held | stale: MapSet.union(held.stale, MapSet.new(ids))})

        cond do
          Map.has_key?(held.timers, :execution_read) -> socket
          (wait = wait_ms(held)) > 0 -> start(socket, :execution_read, wait)
          true -> read_stale(socket)
        end
    end
  end

  defp wait_ms(%{read_at: nil}), do: 0
  defp wait_ms(%{read_at: at}), do: at + @read_gap_ms - now_ms()

  # The page's tasks an event concerns. A stage carries its plan's id only.
  defp concerned(held, {:stage_transitioned, %{plan_id: plan_id}}) do
    for {id, %{plan_id: ^plan_id}} <- held.snapshot, not is_nil(plan_id), do: id
  end

  defp concerned(held, message) do
    named = named(message)
    followed = if held.follow in named, do: [held.follow], else: []
    followed ++ Enum.flat_map(named, &ExecutionStatus.resting_on(held.snapshot, &1))
  end

  defp named({evt, %{task_id: id}})
       when evt in [:runtime_event, :plan_updated, :blocker_verification_requested] and
              is_binary(id),
       do: [id]

  defp named({evt, %{id: id}}) when evt in [:task_updated, :task_deleted], do: [id]
  defp named({:dependency_completed, id}) when is_binary(id), do: [id]
  defp named({:tasks_batch_deleted, ids, _meta}) when is_list(ids), do: ids
  defp named(_message), do: []

  defp read_stale(socket) do
    held = held(socket)
    tasks = Enum.filter(held.page.tasks(socket), &MapSet.member?(held.stale, &1.id))
    read = ExecutionStatus.read(tasks, socket.assigns[:access_scope])
    kept = Map.drop(held.snapshot, MapSet.to_list(held.stale))

    socket |> put(Map.merge(kept, read)) |> render()
  end

  defp render(socket) do
    held = held(socket)
    held.page.show(socket, held.statuses)
  end

  defp timer({:timeout, ref, name}, socket)
       when name in [:execution_tick, :execution_read, :execution_reload] do
    held = held(socket)

    if held.timers[name] == ref do
      {:halt, fired(name, store(socket, %{held | timers: Map.delete(held.timers, name)}))}
    else
      {:halt, socket}
    end
  end

  defp timer(_message, socket), do: {:cont, socket}

  defp fired(:execution_read, socket), do: read_stale(socket)
  defp fired(:execution_reload, socket), do: reload(socket)

  defp fired(:execution_tick, socket) do
    held = held(socket)
    statuses = ExecutionStatus.calculate(held.snapshot, DateTime.utc_now())
    socket = socket |> store(%{held | statuses: statuses}) |> arm()

    # The board walks every task to put them on: only when one has changed.
    if statuses == held.statuses, do: socket, else: render(socket)
  end

  # Start what should run and isn't; stop what runs and shouldn't.
  defp arm(socket) do
    held = held(socket)
    working? = held.snapshot != %{}

    socket
    |> keep(:execution_tick, @tick_ms, working?)
    |> keep(:execution_reload, @reload_ms, working? or not is_nil(held.follow))
  end

  defp keep(socket, name, ms, wanted?) do
    case {wanted?, Map.has_key?(held(socket).timers, name)} do
      {true, false} -> start(socket, name, ms)
      {false, true} -> disarm(socket, name)
      _ -> socket
    end
  end

  defp start(socket, name, ms) do
    if connected?(socket) do
      held = held(socket)
      ref = :erlang.start_timer(ms, self(), name)
      store(socket, %{held | timers: Map.put(held.timers, name, ref)})
    else
      socket
    end
  end

  defp disarm(socket, name) do
    held = held(socket)
    {ref, timers} = Map.pop(held.timers, name)
    if ref, do: :erlang.cancel_timer(ref)
    store(socket, %{held | timers: timers})
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp held(socket), do: socket.private[__MODULE__]
  defp store(socket, held), do: put_private(socket, __MODULE__, held)
end

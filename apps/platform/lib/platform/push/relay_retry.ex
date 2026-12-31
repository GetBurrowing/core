defmodule Platform.Push.RelayRetry do
  @moduledoc """
  Notifications the push relay could not take just now, waiting for their next try
  (task 01a2b0fc). `Platform.Push.Relay` puts one here when the relay is away or busy.
  It is tried again after 2, 5, 15, 30 and 60 s, each wait up to 30 percent longer at
  random, so that not every server comes back in the same second after a restart of the
  relay. Then it is given up. The message itself is in Burrow all along.

  In memory only and per node: a restart loses what waits. At most 256 wait. Beyond
  that the oldest is dropped, and one log line counts them.

  A timer here is set only by a push from this node and only sends that push again, so
  `Platform.Role` lists it under web.
  """
  use GenServer

  require Logger

  alias Platform.Push.Relay

  @schedule_ms [2_000, 5_000, 15_000, 30_000, 60_000]
  @max_waiting 256
  @count_ms 10_000

  @typedoc "One request to the relay: whose devices, each with its item, and tries so far."
  @type job :: %{
          user_id: binary(),
          platform: :ios | :android,
          pairs: [{Ecto.Schema.t(), map()}],
          tries: pos_integer()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The waits before each further try, without their random part."
  @spec schedule_ms() :: [non_neg_integer()]
  def schedule_ms, do: Application.get_env(:platform, :push_relay_retry_schedule_ms, @schedule_ms)

  @doc "How many can wait at once."
  @spec max_waiting() :: pos_integer()
  def max_waiting, do: @max_waiting

  @doc "The wait after `tries` tries, its random part included, or nil when that was the last."
  @spec wait_ms(pos_integer()) :: non_neg_integer() | nil
  def wait_ms(tries) do
    case Enum.at(schedule_ms(), tries - 1) do
      nil -> nil
      ms -> ms + :rand.uniform(div(ms * 3, 10) + 1) - 1
    end
  end

  @doc "Try `job` again after its wait. `:last` when it has had its last try."
  @spec later(job()) :: :ok | :last
  def later(%{tries: tries} = job) do
    case wait_ms(tries) do
      nil -> :last
      ms -> GenServer.cast(__MODULE__, {:later, job, ms})
    end
  end

  @doc "How many wait now."
  @spec waiting() :: non_neg_integer()
  def waiting, do: GenServer.call(__MODULE__, :waiting)

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  # ── Server ──────────────────────────────────────────────────────────────

  # waiting: number => {job, timer}. The numbers rise, so the smallest is the oldest.
  @empty %{waiting: %{}, dropped: 0}

  @impl true
  def init(_opts), do: {:ok, @empty}

  @impl true
  def handle_cast({:later, job, ms}, state) do
    n = System.unique_integer([:monotonic])
    timer = Process.send_after(self(), {:due, n}, ms)
    {:noreply, state |> put_in([:waiting, n], {job, timer}) |> drop_oldest()}
  end

  @impl true
  def handle_call(:waiting, _from, state), do: {:reply, map_size(state.waiting), state}

  def handle_call(:reset, _from, state) do
    for {_n, {_job, timer}} <- state.waiting, do: Process.cancel_timer(timer)
    {:reply, :ok, @empty}
  end

  @impl true
  def handle_info({:due, n}, state) do
    case Map.pop(state.waiting, n) do
      {nil, _waiting} ->
        {:noreply, state}

      {{job, _timer}, waiting} ->
        # In a process of its own, never in this server.
        :ok = Relay.try_again(job)
        {:noreply, %{state | waiting: waiting}}
    end
  end

  def handle_info(:count_dropped, state) do
    if state.dropped > 0,
      do:
        Logger.warning(
          "[PushRelay] #{state.dropped} notifications dropped: more than #{@max_waiting} waited"
        )

    {:noreply, %{state | dropped: 0}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp drop_oldest(%{waiting: waiting} = state) when map_size(waiting) <= @max_waiting, do: state

  defp drop_oldest(%{waiting: waiting, dropped: dropped} = state) do
    {{_job, timer}, waiting} = Map.pop(waiting, waiting |> Map.keys() |> Enum.min())
    Process.cancel_timer(timer)
    if dropped == 0, do: Process.send_after(self(), :count_dropped, @count_ms)
    %{state | waiting: waiting, dropped: dropped + 1}
  end
end

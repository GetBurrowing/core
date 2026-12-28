defmodule Platform.Chat.ComposerSuggest.Throttle do
  @moduledoc """
  Per-user throttle for the composer's next-message suggestion (task
  01a2b499): at most one suggestion request per user per window (default
  30 seconds, app env `:composer_suggest_throttle_ms`), across every tab and
  device the person has open on this node.

  One ETS row per user, `{user_id, last_claim_ms}`, in a public table this
  GenServer owns purely for its lifecycle (the `Platform.Push.RelayRateLimit`
  shape). `claim/2` runs in the caller and is atomic without the server:
  the first claim is `:ets.insert_new/2`, later ones `:ets.select_replace/2`
  conditioned on the exact old timestamp, so two tabs racing for the same
  window cannot both win. Per node and lost on restart, by design: it bounds
  provider calls, it is not an audit. Rows older than a window are swept.
  """

  use GenServer

  @table :chat_composer_suggest_throttle
  @default_window_ms 30_000
  @sweep_ms 300_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The window in milliseconds."
  @spec window_ms() :: non_neg_integer()
  def window_ms,
    do: Application.get_env(:platform, :composer_suggest_throttle_ms, @default_window_ms)

  @doc """
  Take this user's slot for the current window. `:ok`, or
  `{:error, {:throttled, retry_in_ms}}` when a request was made less than a
  window ago (nothing recorded).
  """
  @spec claim(binary(), integer()) :: :ok | {:error, {:throttled, pos_integer()}}
  def claim(user_id, now_ms \\ System.monotonic_time(:millisecond)) when is_binary(user_id) do
    window = window_ms()

    if :ets.insert_new(@table, {user_id, now_ms}) do
      :ok
    else
      case :ets.lookup(@table, user_id) do
        [{^user_id, last}] when now_ms - last >= window ->
          replaced =
            :ets.select_replace(@table, [
              {{user_id, last}, [], [{:const, {user_id, now_ms}}]}
            ])

          if replaced == 1, do: :ok, else: throttled(window, now_ms, user_id)

        [{^user_id, last}] ->
          {:error, {:throttled, max(window - (now_ms - last), 1)}}

        [] ->
          claim(user_id, now_ms)
      end
    end
  end

  defp throttled(window, now_ms, user_id) do
    case :ets.lookup(@table, user_id) do
      [{^user_id, last}] -> {:error, {:throttled, max(window - (now_ms - last), 1)}}
      [] -> {:error, {:throttled, 1}}
    end
  end

  @doc "Forget every claim. For tests."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.monotonic_time(:millisecond) - window_ms()
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end

defmodule Platform.SignIn.EmailSetupRateLimit do
  @moduledoc """
  Bounded per-node counters for public first-sign-in requests. Email keys are
  hashed.

  This process also owns `:email_setup_redeemed_redirects`, the short-lived
  store of redirects that redeemed emailed codes produced (see
  `Platform.SignIn.EmailSetup.remember_redirect/3`). The table is protected:
  anyone may read it, only this process writes it, and this process keeps no
  state of its own, so a crash report never prints an entry.
  """
  use GenServer
  alias Platform.SignIn.RedeemedRedirect
  @table :sign_in_email_setup_rate
  @redirects :email_setup_redeemed_redirects
  @window 1800

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def request(ip, email) do
    with :ok <- count({:ip, ip}, 120), do: count({:email, :crypto.hash(:sha256, email)}, 3)
  end

  def verify(ip), do: count({:verify, ip}, 300)

  defp count(key, limit) do
    key = {key, div(System.system_time(:second), @window)}

    if :ets.info(@table, :size) >= 20_000 and not :ets.member(@table, key),
      do: :ets.delete(@table, :ets.first(@table))

    if :ets.update_counter(@table, key, {2, 1}, {key, 0}) <= limit,
      do: :ok,
      else: {:error, :rate_limited}
  end

  @doc false
  def redirects_table, do: @redirects

  @doc false
  # First write wins, so a closed repeat path is never reopened by a late store.
  def store_redirect(%RedeemedRedirect{} = entry),
    do: GenServer.call(__MODULE__, {:store_redirect, entry})

  @doc false
  def close_redirect(challenge_id, expires_at) when is_integer(expires_at),
    do: GenServer.call(__MODULE__, {:close_redirect, challenge_id, expires_at})

  @impl true
  def init(_) do
    :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])
    :ets.new(@redirects, [:set, :protected, :named_table, read_concurrency: true])
    Process.send_after(self(), :sweep, 60_000)
    {:ok, nil}
  end

  @impl true
  def handle_call({:store_redirect, %RedeemedRedirect{} = entry}, _from, state) do
    :ets.insert_new(@redirects, {entry.challenge_id, entry.expires_at, entry})
    {:reply, :ok, state}
  end

  def handle_call({:close_redirect, challenge_id, expires_at}, _from, state) do
    :ets.insert(@redirects, {challenge_id, expires_at, :closed})
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    window = div(System.system_time(:second), @window)
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", window}], [true]}])
    # Redirect deadlines are unix milliseconds (EmailSetup.repeat_deadline/1).
    now_ms = System.system_time(:millisecond)
    :ets.select_delete(@redirects, [{{:_, :"$1", :_}, [{:<, :"$1", now_ms}], [true]}])
    Process.send_after(self(), :sweep, 60_000)
    {:noreply, state}
  end
end

defmodule Platform.AI.ModelResolver.Cache do
  @moduledoc """
  A short per-node cache in front of `Platform.AI.ModelResolver`'s two
  database reads: the feature's settings row and whether its vault
  principal holds a grant on the row's credential (task 01a2b8da stage 1,
  Moore's plan review).

  Why: `override/1` and `usable?/1` sit behind feature `enabled?` gates, and
  `ComposerSuggest.enabled?` runs in every open chat page on each new
  message. Without a cache that is a query per connected LiveView per
  message.

  Shape: one public ETS table, entries `{key, inserted_at_ms, value}`, read
  in the caller's process. An entry older than the TTL is a miss. The TTL is
  `config :platform, Platform.AI.ModelResolver, cache_ttl_ms:` (default
  #{5_000} ms; `0` disables the cache, which is what `config/test.exs` sets
  so async tests in separate sandboxes never see each other's rows).

  Busting: `bust/0` deletes every entry on THIS node synchronously, then
  broadcasts on `#{"install_models:cache"}` so every other clustered node
  (web and worker are separate BEAMs) drops its entries too. A node that
  misses the broadcast serves at most one TTL of a stale row.

  Besides the `Platform.AI.InstallModels` writes, `Platform.Vault.Shared`
  busts after it deletes or rotates a shared secret or adds or removes a
  system grant (its `:on_change` callbacks in `config/config.exs`, task
  01a2b8da stage 5), so a key revoked on /admin/vault stops reading as
  usable at once rather than after one TTL. `bypass/1` lets a status read
  skip the cache altogether. The key
  itself is never cached: `ModelResolver.credentials/1` reads it from the
  Vault on every provider call.
  """

  use GenServer

  @table :install_model_resolver_cache
  @topic "install_models:cache"
  @default_ttl_ms 5_000
  @bypass_key {__MODULE__, :bypass}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The configured TTL in ms (0 means no caching)."
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms do
    case Keyword.get(Application.get_env(:platform, Platform.AI.ModelResolver, []), :cache_ttl_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_ttl_ms
    end
  end

  @doc """
  The cached value for `key` when younger than the TTL, else the result of
  `fun`, stored for next time.
  """
  @spec fetch(term(), (-> term())) :: term()
  def fetch(key, fun) when is_function(fun, 0) do
    ttl = if Process.get(@bypass_key), do: 0, else: ttl_ms()

    case ttl do
      0 ->
        fun.()

      ttl ->
        now = System.monotonic_time(:millisecond)

        case lookup(key) do
          {:ok, at, value} when now - at < ttl ->
            value

          _ ->
            # A bust that lands while `fun` runs bumps the generation, and
            # the (possibly pre-bust) value is then not stored.
            gen = generation()
            value = fun.()
            if generation() == gen, do: store(key, now, value)
            value
        end
    end
  end

  @doc """
  Run `fun` with every `fetch/2` in THIS process going to the database,
  neither reading nor storing an entry. For status reads that must never be
  stale and are not hot, such as `Platform.AI.InstallModels.list/1` behind
  /admin/models (task 01a2b8da stage 5): a key deleted or a grant revoked by
  a path that does not bust the cache still shows at once.
  """
  @spec bypass((-> result)) :: result when result: term()
  def bypass(fun) when is_function(fun, 0) do
    previous = Process.put(@bypass_key, true)

    try do
      fun.()
    after
      if previous, do: Process.put(@bypass_key, previous), else: Process.delete(@bypass_key)
    end
  end

  @doc "Drop every entry on this node now, and tell every other node to."
  @spec bust() :: :ok
  def bust do
    clear_local()

    if Process.whereis(Platform.PubSub) do
      Phoenix.PubSub.broadcast_from(Platform.PubSub, self(), @topic, :bust)
    end

    :ok
  end

  @doc """
  `Platform.Vault.Shared`'s change callback (`config :platform,
  Platform.Vault.Shared, on_change:`): a shared secret was deleted or
  rotated, or a system grant on one was added or removed. Same as `bust/0`.
  """
  @spec shared_secret_changed() :: :ok
  def shared_secret_changed, do: bust()

  @doc "Drop every entry on this node only."
  @spec clear_local() :: :ok
  def clear_local do
    :ets.update_counter(@table, :generation, 1, {:generation, 0})
    :ets.match_delete(@table, {:_, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp generation do
    case :ets.lookup(@table, :generation) do
      [{:generation, n}] -> n
      _ -> 0
    end
  rescue
    ArgumentError -> 0
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, at, value}] -> {:ok, at, value}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp store(key, at, value) do
    :ets.insert(@table, {key, at, value})
  rescue
    ArgumentError -> true
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Phoenix.PubSub.subscribe(Platform.PubSub, @topic)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:bust, state) do
    clear_local()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end

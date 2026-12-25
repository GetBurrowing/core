defmodule Platform.Rollup.Link do
  @moduledoc """
  This install's place in a franchise rollup, as Burrow Cloud last answered
  it on the install link (ADR 0062, task 01a23287 stage 3; the cloud side is
  burrow-cloud's `BurrowCloud.Rollup.Links.link_answer/1`).

  `Platform.Hosting.CloudLink` polls the link and hands the answer here
  (`apply_link/1`) right after `Platform.Hosting.GatewayRoute.apply_link/1`.
  The `rollup` value is one of:

    * `null` (or absent): this install was never rollup-linked. With no
      state held, NOTHING is written: no vault row, no process, no request.
      A never-linked install is byte-for-byte the install it was before
      this module existed (`rollup_unlinked_pages_identical_test.exs`).
    * a child answer, `{"role": "child", "status": "linked" | "unlinked",
      "counterpart_name", "linked_by", "linked_at", "unlinked_by",
      "unlinked_at", "hq": {"feed_url", "token": "brf_..." | null}}`: this
      install is a location and pushes its feed to `hq.feed_url`
      (`Platform.Rollup.Pusher`).
    * a parent answer, `{"role": "parent", "status": "linked" | "lapsed",
      "curator": {"base_url", "token": "brl_..." | null}, "children": [...]}`:
      this install is headquarters. It accepts pushes from its children
      (`PlatformWeb.RollupFeedController`, each verified against
      `children[].feed_token_sha256`) and calls the curator (stage 4).

  A token arrives once, sealed, and is `null` on every later answer after
  the install acks it (`{"status": "rollup_token_applied",
  "token_sha256_prefix": <12 hex>}`); this module keeps the token it holds
  when the answer carries `null`, exactly as `GatewayRoute` keeps its `bgw_`.

  ## Storage

  ONE encrypted vault row, `hosting.rollup_link` (`Platform.Vault.put_inline/2`),
  read through a `:persistent_term` cache re-read after `@cache_ttl_ms`, the
  shape of `Platform.Hosting.GatewayRoute`. When a linked install's answer
  goes back to `null` (an unlinked record is answered for 30 days, then
  `null`), the row is rewritten to the empty state and `state/0` is `:none`.

  Reading the row has three answers: what is stored, nothing stored, couldn't be
  read. After the last one readers get the empty state, uncached, so the next
  read retries, and `apply_link/1` changes nothing: made to an empty state, the
  change would replace the token that is stored.

  ## The licence

  `licensed?/0` is for the screens only. The curator refuses an unlicensed
  `brl_` token server-side (`409 rollup_lapsed`), so a fork that deletes
  this check gains nothing.

  Tokens never leave this module except to an outbound `authorization`
  header (`child_feed_token/0`, `curator_token/0`); `inspect/1` of the
  public state and every log line carry `fingerprint/1`, a sha256 prefix.
  """

  require Logger

  alias Platform.DatabaseAway
  alias Platform.Vault

  @vault_key "hosting.rollup_link"
  @cache_key {__MODULE__, :state}
  @lock {__MODULE__, :write}
  @cache_ttl_ms 30_000

  @empty %{"role" => nil, "answer" => nil, "token" => nil, "applied_at" => nil}

  @type public :: %{optional(String.t()) => term()}
  @type state :: :none | {:child, public()} | {:parent, public()}

  @doc "The vault slug this module writes (and the only one)."
  @spec vault_key() :: String.t()
  def vault_key, do: @vault_key

  @doc """
  This install's role now: `:none`, `{:child, answer}` or `{:parent, answer}`.
  The answer is the cloud's map WITHOUT any token: a held token shows only
  as `"token_held"` and `"token_fingerprint"`. Never calls Burrow Cloud.
  """
  @spec state() :: state()
  def state, do: public_state(load_cached())

  @doc """
  As `state/0`, for a background worker: a database that is away
  (`Platform.DatabaseAway`) is raised, not answered with `:none`.
  """
  @spec state!() :: state()
  def state! do
    case cached() || read() do
      {:ok, held} -> held |> cache() |> public_state()
      {:error, why} -> why |> log_failed() |> public_state()
      held -> public_state(held)
    end
  end

  @doc "As `role/0`, raising like `state!/0`."
  @spec role!() :: :none | :child | :parent
  def role!, do: role_of(state!())

  defp public_state(held) do
    case held do
      %{"role" => "child", "answer" => %{} = answer} = held ->
        {:child, public(answer, held)}

      %{"role" => "parent", "answer" => %{} = answer} = held ->
        {:parent, public(answer, held)}

      _ ->
        :none
    end
  end

  @doc "The role alone: `:none`, `:child` or `:parent`."
  @spec role() :: :none | :child | :parent
  def role, do: role_of(state())

  defp role_of({role, _answer}), do: role
  defp role_of(:none), do: :none

  @doc "Is this install rollup headquarters? (The Locations rail item's switch.)"
  @spec parent?() :: boolean()
  def parent?, do: role() == :parent

  @doc """
  UX only: whether headquarters' rollup licence is current (role parent,
  status `linked`). The curator enforces the licence server-side.
  """
  @spec licensed?() :: boolean()
  def licensed? do
    match?({:parent, %{"status" => "linked"}}, state())
  end

  @doc "The `brf_` this child pushes with, or nil. Outbound header only."
  @spec child_feed_token() :: String.t() | nil
  def child_feed_token do
    case load_cached() do
      %{"role" => "child", "answer" => %{"status" => "linked"}, "token" => token}
      when is_binary(token) ->
        token

      _ ->
        nil
    end
  end

  @doc "The `brl_` headquarters calls the curator with, or nil. Outbound header only."
  @spec curator_token() :: String.t() | nil
  def curator_token do
    case load_cached() do
      %{"role" => "parent", "token" => token} when is_binary(token) -> token
      _ -> nil
    end
  end

  @doc """
  Apply the link answer's `rollup` value. `link` is the whole decoded link
  answer (string or atom keys). Returns:

    * `{:ok, :none}` - `rollup` is null or absent and no state was held:
      nothing was written;
    * `{:ok, :cleared}` - `rollup` went back to null: the held state was
      emptied;
    * `{:ok, {role, fingerprint | nil}}` - a child or parent answer was
      applied; `fingerprint` is the sha256 prefix of a token received IN
      THIS ANSWER (the caller acks it), else nil;
    * `{:error, reason}` - nothing was changed: `:malformed`, `:persist_failed`,
      `:database_away`, or `:unreadable` (the stored row couldn't be read or
      decrypted).
  """
  @spec apply_link(map()) ::
          {:ok, :none | :cleared | {:child | :parent, String.t() | nil}}
          | {:error, :malformed | :persist_failed | :database_away | :unreadable}
  def apply_link(link) when is_map(link) do
    case value(link, :rollup) do
      nil -> clear()
      %{} = rollup -> apply_rollup(rollup)
      _ -> {:error, :malformed}
    end
  end

  def apply_link(_), do: {:error, :malformed}

  defp clear do
    case load_cached() do
      %{"role" => nil} ->
        {:ok, :none}

      _held ->
        update(fn
          %{"role" => nil} = current -> {current, :none}
          _current -> {%{@empty | "applied_at" => now_iso()}, :cleared}
        end)
    end
  end

  defp apply_rollup(rollup) do
    case {value(rollup, :role), token_in(rollup)} do
      {role, token} when role in ["child", "parent"] ->
        answer = rollup |> stringify() |> strip_tokens()

        update(fn current ->
          kept =
            cond do
              token != nil -> token
              current["role"] == role -> current["token"]
              true -> nil
            end

          next = %{
            "role" => role,
            "answer" => answer,
            "token" => kept,
            "applied_at" => current["applied_at"]
          }

          next =
            if next == current, do: current, else: Map.put(next, "applied_at", now_iso())

          {next, {String.to_existing_atom(role), token && fingerprint(token)}}
        end)

      _ ->
        {:error, :malformed}
    end
  end

  defp token_in(rollup) do
    token =
      case value(rollup, :role) do
        "child" -> rollup |> value(:hq) |> value(:token)
        "parent" -> rollup |> value(:curator) |> value(:token)
        _ -> nil
      end

    if is_binary(token) and String.trim(token) != "", do: token, else: nil
  end

  # The answer as held: every token value replaced by nil.
  defp strip_tokens(%{"hq" => %{} = hq} = answer),
    do: %{answer | "hq" => Map.put(hq, "token", nil)}

  defp strip_tokens(%{"curator" => %{} = curator} = answer),
    do: %{answer | "curator" => Map.put(curator, "token", nil)}

  defp strip_tokens(answer), do: answer

  defp public(answer, held) do
    answer
    |> Map.put("token_held", is_binary(held["token"]))
    |> Map.put("token_fingerprint", fingerprint(held["token"]))
    |> Map.put("applied_at", held["applied_at"])
  end

  @doc "A sha256 prefix of a token (12 hex), safe in logs and acks; nil for none."
  @spec fingerprint(String.t() | nil) :: String.t() | nil
  def fingerprint(token) when is_binary(token) and token != "" do
    :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  def fingerprint(_), do: nil

  @doc "Test seam: forget the in-memory copy (the vault row stays), as a restart does."
  @spec reset_cache() :: :ok
  def reset_cache do
    _ = :persistent_term.erase(@cache_key)
    :ok
  end

  # ── State ───────────────────────────────────────────────────────────────

  defp load_cached, do: cached() || load()

  defp cached do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, :unset) do
      {loaded_at, state} when now - loaded_at < @cache_ttl_ms -> state
      _ -> nil
    end
  end

  # For those who only read: a row that couldn't be read answers like none, and
  # is never cached. A raise and an exit are the same failure arriving by two
  # channels: the pool can also EXIT the caller (e.g. a checkout redirected to an
  # ownership proxy that has already stopped), and a render of the rail must not
  # crash on either.
  defp load do
    case read() do
      {:ok, state} -> cache(state)
      {:error, why} -> log_failed(why)
    end
  rescue
    error -> log_failed(inspect(error.__struct__))
  catch
    :exit, reason -> log_failed("exit #{inspect(exit_tag(reason))}")
  end

  # Never carries a value.
  defp log_failed(why) do
    Logger.warning("[rollup] link load_failed #{why}")
    @empty
  end

  # The vault row: `{:ok, state}`, `@empty` when nothing is stored, or
  # `{:error, why}` for a value that couldn't be decrypted or decoded. A database
  # that is away is raised.
  defp read do
    case Vault.get(@vault_key) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{} = held} -> {:ok, Map.merge(@empty, Map.take(held, Map.keys(@empty)))}
          _ -> {:error, "not_json"}
        end

      {:error, :not_found} ->
        {:ok, @empty}

      {:error, code} ->
        {:error, Atom.to_string(code)}
    end
  rescue
    error ->
      if DatabaseAway.away?(:error, error),
        do: reraise(error, __STACKTRACE__),
        else: {:error, inspect(error.__struct__)}
  end

  # Only the reason's leading atom is logged: the full exit term carries the
  # pool's options.
  defp exit_tag(reason) when is_atom(reason), do: reason
  defp exit_tag({reason, _detail}) when is_atom(reason), do: reason
  defp exit_tag(_reason), do: :other

  # Writes start from the vault row, never from a cache another node may have
  # moved past, and never from a row that couldn't be read.
  defp update(fun) do
    :global.trans(@lock, fn ->
      case read() do
        {:ok, current} -> store(current, fun.(current))
        {:error, _why} -> {:error, :unreadable}
      end
    end)
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason),
        do: {:error, :database_away},
        else: :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp store(current, {current, result}) do
    _ = cache(current)
    {:ok, result}
  end

  defp store(_current, {next, result}) do
    case Vault.put_inline(@vault_key, Jason.encode!(next)) do
      {:ok, _} ->
        _ = cache(next)
        {:ok, result}

      {:error, _changeset} ->
        Logger.warning("[rollup] link persist_failed")
        {:error, :persist_failed}
    end
  end

  defp cache(state) do
    :persistent_term.put(@cache_key, {System.monotonic_time(:millisecond), state})
    state
  end

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_, _), do: nil

  defp stringify(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp stringify(%{} = map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  end

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end

defmodule Platform.Hosting.GatewayRoute do
  @moduledoc """
  Where this install's metered AI traffic goes right now (task 01a22918
  stage 1): the Burrow Cloud usage gateway, the install's own key, or
  nowhere. Meeting transcription is the first caller
  (`PlatformWeb.MeetingSttRelayController`); later credit work routes agent
  traffic through the same module, so nothing here is speech-specific
  except the customer endpoint's config key.

  ## Routes

    * `{:gateway, base_url}` - the install's AI credits are on
      (`agent_credits`) and Burrow Cloud handed it a `bgw_` token.
    * `{:customer, base_url}` - credits are off (or Burrow Cloud has never
      answered) and the install's owner configured their own key
      (`MEETINGS_STT_CUSTOMER_BASE_URL` / `MEETINGS_STT_CUSTOMER_API_KEY`,
      rendered by the installer from `[meetings] stt_own_endpoint`). This is
      exactly today's behaviour for a hosted install with its own key, and it
      holds while Burrow Cloud is unreachable.
    * `:none` - neither: rooms transcribe on each participant's device.

  A gateway refusal NEVER selects another route. The hosting operator never
  pays for a customer's usage and core holds no operator key, so a refused request is
  refused; the refusal is recorded (`record_refusal/1`) for readiness and
  the room notices, and cleared by the next gateway success or a new token.

  ## Storage

  The entitlement Burrow Cloud last answered (`Platform.Hosting.CloudLink`
  applies it), the `bgw_` token and the last refusal live in ONE encrypted
  vault row (`Platform.Vault.put_inline/2`, slug `hosting.gateway_route`),
  so a restart with Burrow Cloud down keeps the last known answer. Reads go
  through a `:persistent_term` cache loaded from the vault and re-read after
  `@cache_ttl_ms` (so a web node sees what the full node's CloudLink
  applied), so the relay's request path never waits on Burrow Cloud and
  never reads the vault per request.

  The token never leaves this module except to the relay's outbound
  `authorization` header; logs and acknowledgements carry
  `fingerprint/1`, a sha256 prefix.
  """

  require Logger

  alias Platform.DatabaseAway
  alias Platform.Vault

  @vault_key "hosting.gateway_route"
  @cache_key {__MODULE__, :state}
  @failed_key {__MODULE__, :failed}
  @lock {__MODULE__, :write}
  @cache_ttl_ms 30_000

  # Every code the usage gateway refuses with (burrow-cloud
  # docs/usage-gateway.md). Closed list: any other text is never atomized.
  @refusal_codes %{
    "monthly_cap_reached" => :monthly_cap_reached,
    "ai_usage_suspended" => :ai_usage_suspended,
    "out_of_credits" => :out_of_credits,
    "insufficient_credits_for_estimate" => :insufficient_credits_for_estimate,
    "gateway_provider_unavailable" => :gateway_provider_unavailable,
    "price_not_configured" => :price_not_configured,
    "invalid_gateway_token" => :invalid_gateway_token
  }

  # Codes the gateway sends that are NOTICES, never refusals: the request
  # was served, the room stays where it is, no route changes. A declined
  # reload card on a prepaid account warns the admin; it stops nothing.
  @notice_codes %{"reload_card_declined" => :reload_card_declined}

  # `billing_mode` is per-account data Burrow Cloud answers on the link;
  # prepaid is the default whenever the answer omits it or says anything else.
  @billing_modes ["prepaid", "postpaid"]
  @default_billing_mode "prepaid"

  @empty %{
    "agent_credits" => false,
    "support_credits" => false,
    "ai_usage_suspended" => false,
    "billing_mode" => @default_billing_mode,
    "gateway_base_url" => nil,
    "gateway_token" => nil,
    "applied_at" => nil,
    "refusal" => nil
  }

  @type route :: :none | {:gateway, String.t()} | {:customer, String.t()}

  @doc "The refusal codes, string to atom."
  @spec refusal_codes() :: %{String.t() => atom()}
  def refusal_codes, do: @refusal_codes

  @doc "The notice codes (never refusals), string to atom."
  @spec notice_codes() :: %{String.t() => atom()}
  def notice_codes, do: @notice_codes

  @doc "The route a request would take now. Never calls Burrow Cloud."
  @spec current() :: route()
  def current do
    case resolve() do
      {:gateway, base_url, _token} -> {:gateway, base_url}
      {:customer, base_url, _key} -> {:customer, base_url}
      :none -> :none
    end
  end

  @doc """
  The route with its credential, for the relay's outbound call only. The
  credential is never logged; `{:customer, base_url, nil}` is a keyless
  own endpoint (a local server the owner declared).
  """
  @spec resolve() :: :none | {:gateway | :customer, String.t(), String.t() | nil}
  def resolve do
    state = state()

    cond do
      state["agent_credits"] == true and present?(state["gateway_token"]) and
          present?(state["gateway_base_url"]) ->
        {:gateway, state["gateway_base_url"], state["gateway_token"]}

      state["agent_credits"] != true and customer_endpoint() != nil ->
        {base_url, key} = customer_endpoint()
        {:customer, base_url, key}

      true ->
        :none
    end
  end

  @doc """
  The install's own STT endpoint as `{base_url, api_key | nil}`, or nil.
  Read from `config :platform, :meetings_stt_customer` (runtime.exs fills it
  from `MEETINGS_STT_CUSTOMER_BASE_URL` / `MEETINGS_STT_CUSTOMER_API_KEY`).
  """
  @spec customer_endpoint() :: {String.t(), String.t() | nil} | nil
  def customer_endpoint do
    cfg = Application.get_env(:platform, :meetings_stt_customer) || %{}
    base_url = cfg[:base_url]

    if present?(base_url), do: {base_url, blank_to_nil(cfg[:api_key])}, else: nil
  end

  @doc """
  The entitlement last applied, WITHOUT the token: `agent_credits`,
  `support_credits`, `ai_usage_suspended`, `billing_mode` (`"prepaid"`
  unless Burrow Cloud said `"postpaid"`), `applied_at`, `token_held` and
  `token_fingerprint`.
  """
  @spec entitlement() :: map()
  def entitlement do
    state = state()

    %{
      agent_credits: state["agent_credits"] == true,
      support_credits: state["support_credits"] == true,
      ai_usage_suspended: state["ai_usage_suspended"] == true,
      billing_mode: state["billing_mode"],
      applied_at: state["applied_at"],
      token_held: present?(state["gateway_token"]),
      token_fingerprint: fingerprint(state["gateway_token"])
    }
  end

  @doc """
  Apply Burrow Cloud's link answer. Returns what changed for the caller to
  acknowledge:

    * `{:ok, {:stored, fingerprint}}` - credits on and a token held;
    * `{:ok, :token_missing}` - credits on, no token sent and none held;
    * `{:ok, :off}` - credits off: the token and the gateway route dropped.

  An error changed nothing and must not be acknowledged: `:database_away`,
  `:unreadable` (the stored row couldn't be read or decrypted) or `:persist_failed`.
  """
  @spec apply_link(map()) ::
          {:ok, {:stored, String.t()} | :token_missing | :off} | {:error, atom()}
  def apply_link(link) when is_map(link) do
    agent? = link_value(link, :agent_credits) == true
    gateway = link_value(link, :gateway) || %{}
    base_url = blank_to_nil(link_value(gateway, :base_url))
    token = blank_to_nil(link_value(gateway, :token))

    update(fn state ->
      base = %{
        state
        | "agent_credits" => agent?,
          "support_credits" => link_value(link, :support_credits) == true,
          "ai_usage_suspended" => link_value(link, :ai_usage_suspended) == true,
          "billing_mode" => billing_mode(link_value(link, :billing_mode)),
          "applied_at" => now_iso()
      }

      cond do
        not agent? ->
          {%{base | "gateway_token" => nil, "gateway_base_url" => nil, "refusal" => nil}, :off}

        token != nil ->
          refusal = if token == state["gateway_token"], do: state["refusal"], else: nil

          next = %{
            base
            | "gateway_token" => token,
              "gateway_base_url" => base_url || state["gateway_base_url"],
              "refusal" => refusal
          }

          {next, {:stored, fingerprint(token)}}

        present?(state["gateway_token"]) ->
          next = %{base | "gateway_base_url" => base_url || state["gateway_base_url"]}
          {next, {:stored, fingerprint(state["gateway_token"])}}

        true ->
          {%{base | "gateway_base_url" => base_url}, :token_missing}
      end
    end)
  end

  @doc """
  Record a gateway refusal (a code from `refusal_codes/0`). `details` may
  carry the gateway's own fields, each read through a closed list and
  dropped otherwise (task 01a22918 stage 4, burrow-cloud 6306f44):

    * `mode` (`"prepaid"` / `"postpaid"`), which `monthly_cap_reached`
      always reports;
    * `limit` (`"agent"` / `"dictation"` / `"auto_reload"`): which bound a
      `monthly_cap_reached` hit;
    * `raised_by` (`"install_admin"` / `"owner"`): who can raise it;
    * `action` (`"buy_agent_credits"`): what an empty agent pool offers;
    * `notice` (`"reload_card_declined"`): a declined card rode on an
      `out_of_credits`;
    * `cap_millicredits` (a non-negative integer): the cap that was hit,
      shown to admins only.
  """
  @spec record_refusal(atom(), map()) :: :ok
  def record_refusal(code, details \\ %{}) when is_atom(code) and is_map(details) do
    if code in Map.values(@refusal_codes) do
      refusal =
        details
        |> refusal_details()
        |> Map.merge(%{
          "code" => Atom.to_string(code),
          "mode" => refusal_mode(code, link_value(details, :mode))
        })

      note_refusal(
        update(fn state ->
          if same_refusal?(state["refusal"], refusal),
            do: {state, :ok},
            else: {%{state | "refusal" => Map.put(refusal, "at", now_iso())}, :ok}
        end)
      )
    end

    :ok
  end

  @refusal_detail_words [
    {:limit, ["agent", "dictation", "auto_reload"]},
    {:raised_by, ["install_admin", "owner"]},
    {:action, ["buy_agent_credits"]},
    {:notice, ["reload_card_declined"]}
  ]

  defp refusal_details(details) do
    words =
      for {key, allowed} <- @refusal_detail_words,
          value = link_value(details, key),
          value in allowed,
          into: %{},
          do: {Atom.to_string(key), value}

    case link_value(details, :cap_millicredits) do
      cap when is_integer(cap) and cap >= 0 -> Map.put(words, "cap_millicredits", cap)
      _ -> words
    end
  end

  defp same_refusal?(%{} = held, refusal), do: Map.delete(held, "at") == refusal
  defp same_refusal?(_held, _refusal), do: false

  @doc "Clear a standing refusal (a later gateway success)."
  @spec clear_refusal() :: :ok
  def clear_refusal do
    if state()["refusal"] != nil do
      note_refusal(update(fn state -> {%{state | "refusal" => nil}, :ok} end))
    end

    :ok
  end

  @doc """
  The standing refusal as `%{code: atom, at: iso8601, mode: "prepaid" |
  "postpaid" | nil, limit, raised_by, action, notice, cap_millicredits}`
  (each detail nil when the gateway did not send it), or nil. `mode` is set
  for `monthly_cap_reached`.
  """
  @spec last_refusal() :: map() | nil
  def last_refusal do
    case state()["refusal"] do
      %{"code" => code, "at" => at} = refusal ->
        case Map.fetch(@refusal_codes, code) do
          {:ok, atom} ->
            %{
              code: atom,
              at: at,
              mode: Map.get(refusal, "mode"),
              limit: Map.get(refusal, "limit"),
              raised_by: Map.get(refusal, "raised_by"),
              action: Map.get(refusal, "action"),
              notice: Map.get(refusal, "notice"),
              cap_millicredits: Map.get(refusal, "cap_millicredits")
            }

          :error ->
            nil
        end

      _ ->
        nil
    end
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
    _ = :persistent_term.erase(@failed_key)
    :ok
  end

  # ── State ───────────────────────────────────────────────────────────────

  defp state do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, :unset) do
      {loaded_at, state} when now - loaded_at < @cache_ttl_ms -> state
      _ -> load()
    end
  end

  # For those who only read: a row that couldn't be read answers like none, and is
  # never cached, so the next read tries again.
  defp load do
    case read() do
      {:ok, state} ->
        cache(state)

      {:error, _code, why} ->
        Logger.warning("[hosting] gateway_route load_failed #{why}")
        @empty
    end
  end

  @doc """
  Whether the stored row is there but can't be read or decrypted, so that the
  gateway isn't used although Burrow Cloud handed out a token. A database that is
  away is not that. Asks the row at most once in #{div(@cache_ttl_ms, 1000)} s, whatever the answer.
  """
  @spec unreadable?() :: boolean()
  def unreadable? do
    if not failed_lately?(), do: state()
    match?({_at, :unreadable}, :persistent_term.get(@failed_key, nil))
  end

  defp failed_lately? do
    case :persistent_term.get(@failed_key, nil) do
      {at, _code} -> System.monotonic_time(:millisecond) - at < @cache_ttl_ms
      nil -> false
    end
  end

  defp read do
    row = read_row()

    case row do
      {:ok, _state} ->
        :persistent_term.erase(@failed_key)

      {:error, code, _why} ->
        :persistent_term.put(@failed_key, {System.monotonic_time(:millisecond), code})
    end

    row
  end

  # The vault row: `{:ok, state}`, `@empty` when nothing is stored; or
  # `{:error, code, why}` when it couldn't be read, with `:database_away`, or
  # `:unreadable` for a value that couldn't be decrypted and anything else. `why` never
  # carries a value.
  defp read_row do
    case Vault.get(@vault_key) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{} = held} -> {:ok, Map.merge(@empty, Map.take(held, Map.keys(@empty)))}
          _ -> {:error, :unreadable, "not_json"}
        end

      {:error, :not_found} ->
        {:ok, @empty}

      {:error, code} ->
        {:error, :unreadable, Atom.to_string(code)}
    end
  catch
    kind, reason ->
      cond do
        DatabaseAway.away?(kind, reason) -> {:error, :database_away, "database_away"}
        kind == :error -> {:error, :unreadable, error_name(reason)}
        true -> :erlang.raise(kind, reason, __STACKTRACE__)
      end
  end

  defp error_name(%name{}), do: inspect(name)
  defp error_name(_reason), do: "error"

  # Writes start from the vault row, never from a cache another node may have moved
  # past. A row that couldn't be read is left alone: a change made to an empty state
  # would replace the token and the refusal that are stored.
  defp update(fun) do
    :global.trans(@lock, fn ->
      case read() do
        {:ok, current} -> store(current, fun.(current))
        {:error, code, _why} -> {:error, code}
      end
    end)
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
        Logger.warning("[hosting] gateway_route persist_failed")
        {:error, :persist_failed}
    end
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason),
        do: {:error, :database_away},
        else: :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # A refusal that couldn't be recorded or cleared: the next call of the gateway does
  # it again.
  defp note_refusal({:ok, _result}), do: :ok

  defp note_refusal({:error, code}),
    do: Logger.warning("[hosting] gateway_route refusal_not_stored #{code}")

  defp cache(state) do
    :persistent_term.put(@cache_key, {System.monotonic_time(:millisecond), state})
    state
  end

  defp billing_mode(mode) when mode in @billing_modes, do: mode
  defp billing_mode(_), do: @default_billing_mode

  # A monthly cap is only ever reached on a known billing mode; an absent or
  # unknown mode on that code reads as the default. Other codes carry none.
  defp refusal_mode(:monthly_cap_reached, mode), do: billing_mode(mode)
  defp refusal_mode(_code, mode) when mode in @billing_modes, do: mode
  defp refusal_mode(_code, _mode), do: nil

  defp link_value(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp link_value(_, _), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_), do: nil

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end

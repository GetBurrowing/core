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

  The row also keeps what Burrow Cloud last said of the install's latest credit
  purchase and where its people reach support (task 01a29583 stage 4), so a
  payment that is settling still shows after a restart. `subscribe/0` tells a
  page when any of it changed.

  The token never leaves this module except to the relay's outbound
  `authorization` header; logs and acknowledgements carry
  `fingerprint/1`, a sha256 prefix.
  """

  require Logger

  alias Platform.Vault

  @vault_key "hosting.gateway_route"
  @cache_key {__MODULE__, :state}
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
    "refusal" => nil,
    "credit_purchase" => nil,
    "support_contact" => nil
  }

  @topic "hosting:entitlement"
  @purchase_states %{
    "open" => :open,
    "confirming" => :confirming,
    "unresolved" => :unresolved,
    "credited" => :credited,
    "failed" => :failed,
    "closed" => :closed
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
  def resolve, do: resolve(state())

  defp resolve(state) do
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
  Whether the install has its gateway route and nothing stands refused there. Both
  come from ONE read, so an unreadable database is never taken for the end of a
  refusal.
  """
  @spec unrefused?() :: boolean()
  def unrefused? do
    state = state()
    match?({:gateway, _, _}, resolve(state)) and state["refusal"] == nil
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
  unless Burrow Cloud said `"postpaid"`), `applied_at`, `token_held`,
  `token_fingerprint`, `credit_purchase` (`credit_purchase/0`) and
  `support_contact` (a `mailto:` or `https:` address, or nil).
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
      token_fingerprint: fingerprint(state["gateway_token"]),
      credit_purchase: purchase(state["credit_purchase"]),
      support_contact: state["support_contact"]
    }
  end

  @doc """
  The install's latest credit purchase as Burrow Cloud last told it:
  `%{id, state, since}` (never an amount), or nil. `since` is when it entered
  that state.
  """
  @spec credit_purchase() :: %{id: String.t(), state: atom(), since: DateTime.t()} | nil
  def credit_purchase, do: purchase(state()["credit_purchase"])

  @doc """
  Get `:hosting_entitlement` whenever credits, the gateway token, suspension, the
  latest purchase or the standing refusal changed: once per change, nothing for a
  repeated answer.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Platform.PubSub, @topic)

  @doc false
  def broadcast, do: Phoenix.PubSub.broadcast(Platform.PubSub, @topic, :hosting_entitlement)

  defp purchase(%{"id" => id, "state" => word, "since" => since}) do
    with {:ok, state} <- Map.fetch(@purchase_states, word),
         {:ok, since, _} <- DateTime.from_iso8601(since) do
      %{id: id, state: state, since: since}
    else
      _ -> nil
    end
  end

  defp purchase(_none), do: nil

  @doc """
  Apply Burrow Cloud's link answer. Returns what changed for the caller to
  acknowledge:

    * `{:ok, {:stored, fingerprint}}` - credits on and a token held;
    * `{:ok, :token_missing}` - credits on, no token sent and none held;
    * `{:ok, :off}` - credits off: the token and the gateway route dropped.
  """
  @spec apply_link(map()) ::
          {:ok, {:stored, String.t()} | :token_missing | :off} | {:error, term()}
  def apply_link(link) when is_map(link) do
    agent? = link_value(link, :agent_credits) == true
    gateway = link_value(link, :gateway) || %{}
    base_url = blank_to_nil(link_value(gateway, :base_url))
    token = blank_to_nil(link_value(gateway, :token))

    telling(fn -> apply_state(link, agent?, base_url, token) end)
  end

  # Runs `change` and tells everybody once if a page would now show something else.
  defp telling(change) do
    before = shown(state())
    result = change.()
    if shown(state()) != before, do: broadcast()
    result
  end

  # What a page shows of the state: a change of anything else tells nobody.
  defp shown(state) do
    {state["agent_credits"], present?(state["gateway_token"]), state["ai_usage_suspended"],
     state["refusal"]["code"], Map.take(state["credit_purchase"] || %{}, ["id", "state"])}
  end

  defp apply_state(link, agent?, base_url, token) do
    update(fn state ->
      base =
        %{
          state
          | "agent_credits" => agent?,
            "support_credits" => link_value(link, :support_credits) == true,
            "ai_usage_suspended" => link_value(link, :ai_usage_suspended) == true,
            "billing_mode" => billing_mode(link_value(link, :billing_mode)),
            "applied_at" => now_iso(),
            "credit_purchase" =>
              told_purchase(link_value(link, :credit_purchase), state["credit_purchase"]),
            "support_contact" => told_contact(link_value(link, :support_contact))
        }
        |> forget_settled(state["credit_purchase"])

      cond do
        not agent? ->
          {%{base | "gateway_token" => nil, "gateway_base_url" => nil, "refusal" => nil}, :off}

        token != nil ->
          refusal = if token == state["gateway_token"], do: base["refusal"], else: nil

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

  # `since` is counted back from the age once and kept while the purchase stays
  # as it is, so a poll doesn't move it.
  defp told_purchase(%{} = told, held) do
    id = link_value(told, :id)
    word = link_value(told, :state)
    age = link_value(told, :age_seconds)

    cond do
      not (is_binary(id) and is_map_key(@purchase_states, word)) ->
        nil

      match?(%{"id" => ^id, "state" => ^word}, held) ->
        held

      true ->
        age = if is_integer(age) and age >= 0, do: age, else: 0
        since = DateTime.utc_now() |> DateTime.add(-age, :second) |> DateTime.to_iso8601()
        %{"id" => id, "state" => word, "since" => since}
    end
  end

  defp told_purchase(_none, _held), do: nil

  @empty_refusals ["out_of_credits", "insufficient_credits_for_estimate"]

  # News that ends a standing refusal. A gateway success would clear it too, but
  # nothing may be asked of the gateway while it stands. If the news was wrong the
  # next call records the refusal again.
  #
  # An answer that says "not suspended" ends one over an unpaid invoice.
  defp forget_settled(
         %{"ai_usage_suspended" => false, "refusal" => %{"code" => "ai_usage_suspended"}} = state,
         _held
       ),
       do: %{state | "refusal" => nil}

  # Credits just bought end one for having none.
  defp forget_settled(
         %{
           "credit_purchase" => %{"id" => id, "state" => "credited"},
           "refusal" => %{"code" => code}
         } = state,
         held
       )
       when code in @empty_refusals do
    if match?(%{"id" => ^id, "state" => "credited"}, held),
      do: state,
      else: %{state | "refusal" => nil}
  end

  defp forget_settled(state, _held), do: state

  # It becomes a link people press: these two kinds and nothing else.
  defp told_contact("mailto:" <> rest = contact) when rest != "", do: contact
  defp told_contact("https://" <> rest = contact) when rest != "", do: contact
  defp told_contact(_other), do: nil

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

      _ =
        telling(fn ->
          update(fn state ->
            if same_refusal?(state["refusal"], refusal),
              do: {state, :ok},
              else: {%{state | "refusal" => Map.put(refusal, "at", now_iso())}, :ok}
          end)
        end)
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

  # The limit that doesn't stop such a call, so its success says nothing about it.
  @others_limit %{agent: "dictation", transcription: "agent"}

  @doc """
  A later gateway success ends the standing refusal, if that refusal would have
  stopped this call too. There is one record for the whole install: an agent's
  answer doesn't end the monthly transcription limit, nor a transcribed piece the
  agents' limit. Everything else (credits, an unpaid invoice, auto-reload's limit)
  either of them ends.
  """
  @spec clear_refusal(:agent | :transcription) :: :ok
  def clear_refusal(by) when is_map_key(@others_limit, by) do
    if ends?(state()["refusal"], by) do
      _ =
        telling(fn ->
          update(fn state ->
            if ends?(state["refusal"], by),
              do: {%{state | "refusal" => nil}, :ok},
              else: {state, :ok}
          end)
        end)
    end

    :ok
  end

  defp ends?(nil, _by), do: false
  defp ends?(refusal, by), do: refusal["limit"] != @others_limit[by]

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

  defp load do
    state =
      case Vault.get(@vault_key) do
        {:ok, json} ->
          case Jason.decode(json) do
            {:ok, %{} = decoded} -> Map.merge(@empty, Map.take(decoded, Map.keys(@empty)))
            _ -> @empty
          end

        {:error, _} ->
          @empty
      end

    cache(state)
  rescue
    error ->
      # The database is unreachable: answer from nothing held, cache nothing,
      # so the next read retries.
      Logger.warning("[hosting] gateway_route load_failed #{inspect(error.__struct__)}")
      @empty
  catch
    # The connection went away while this waited for one: an exit, no exception.
    :exit, {_reason, {DBConnection.Holder, :checkout, _args}} ->
      Logger.warning("[hosting] gateway_route load_failed no_connection")
      @empty
  end

  defp update(fun) do
    :global.trans(@lock, fn ->
      current = load_fresh()
      {next, result} = fun.(current)

      if next == current do
        {:ok, result}
      else
        case Vault.put_inline(@vault_key, Jason.encode!(next)) do
          {:ok, _} ->
            _ = cache(next)
            {:ok, result}

          {:error, _changeset} ->
            Logger.warning("[hosting] gateway_route persist_failed")
            {:error, :persist_failed}
        end
      end
    end)
  end

  # Writes start from the vault row, never a cache another node may have
  # moved past.
  defp load_fresh do
    _ = reset_cache()
    state()
  end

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

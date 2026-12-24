defmodule Platform.Hosting.AgentUsage do
  @moduledoc """
  Metered native agents (task 01a22e24 stage 3): whether this install may
  offer them, which models the usage gateway sells, and this month's usage.

  Everything about the Burrow Cloud link and the install's `bgw_` gateway
  token is read through ONE seam, `Platform.Hosting.AgentUsage.Gateway`,
  which delegates to step 2's `GatewayRoute`/`CloudLink` (no second token
  store, no second link client).

  ## Token rule

  The `bgw_` token is never exposed through any Burrow surface; if an agent
  with root takes it, spend is bounded by the per-install monthly limit.
  Hosted agents have `%burrow-agents NOPASSWD:ALL` (research 01a22e44); a
  root agent can read the install's bgw_ or imitate the relay; the
  per-install monthly limit bounds spend. In this stage core IS the
  install's relay: the gateway route is bound to it and nothing else. A
  metered agent holds only its own `brk_` relay key
  (`Platform.Hosting.AgentUsage.RelayKey`).

  ## Reads

  `models/0`, `usage/0` and `balance/0` call the gateway server-side with
  the held token, bounded at 5 s. `models/0` is cached for 5 minutes per
  token. A self-hosted or team install (no link) answers without any HTTP.
  """

  require Logger

  alias Platform.Hosting.AgentUsage.Gateway

  @timeout_ms 5_000
  @models_ttl_ms 5 * 60 * 1000
  @models_cache {__MODULE__, :models}

  @doc """
  True only when the install is linked to Burrow Cloud, its agent credits
  are on, the route holds a gateway token and usage is not suspended.
  Never makes a request.
  """
  @spec metered_available?() :: boolean()
  def metered_available? do
    gateway = Gateway.impl()

    with true <- gateway.linked?(),
         %{agent_credits: true, token_held: true, ai_usage_suspended: false} <-
           gateway.entitlement() do
      true
    else
      _ -> false
    end
  end

  @doc """
  True when the install's usage figures can be READ: linked, agent credits
  on and a token held, suspended or not. Burrow Cloud keeps `/balance` and
  `/usage` readable while usage is suspended (task 01a22918 stage 3), so
  the admin panel still shows figures under "invoice unpaid". Never makes a
  request.
  """
  @spec readable?() :: boolean()
  def readable? do
    gateway = Gateway.impl()

    with true <- gateway.linked?(),
         %{agent_credits: true, token_held: true} <- gateway.entitlement() do
      true
    else
      _ -> false
    end
  end

  @doc """
  The install's AI state for the admin panel, without any request:
  `:self_hosted` (not linked to Burrow Cloud), `:credits_off` (hosted,
  agent credits off: transcription runs on each person's device),
  `:suspended`, `:on`, or `:pending` (credits on, no token delivered yet).
  """
  @spec hosting_state() :: :self_hosted | :credits_off | :suspended | :on | :pending
  def hosting_state do
    gateway = Gateway.impl()

    if gateway.linked?() do
      case gateway.entitlement() do
        %{agent_credits: false} -> :credits_off
        %{token_held: false} -> :pending
        %{ai_usage_suspended: true} -> :suspended
        _ -> :on
      end
    else
      :self_hosted
    end
  end

  @doc """
  The install's billing mode as the link last applied it, without any
  request: `:prepaid`, `:postpaid`, or `:unknown` when the entitlement does
  not say (task 01a22918 stage 5: the panel's fetch-failure line).
  """
  @spec billing_mode() :: :prepaid | :postpaid | :unknown
  def billing_mode do
    case Gateway.impl().entitlement() do
      %{billing_mode: "prepaid"} -> :prepaid
      %{billing_mode: "postpaid"} -> :postpaid
      _ -> :unknown
    end
  end

  @doc "The standing gateway refusal (`GatewayRoute.last_refusal/0`), or nil."
  @spec last_refusal() :: map() | nil
  def last_refusal, do: Gateway.impl().last_refusal()

  @doc """
  The gateway's offer, `{:ok, [model]}` with each model as the gateway
  answers it (string keys: `model`, `label`, `good_for`, `is_default`,
  `price_per_million_micros`, `short_reply_charged_micros`, ...), or
  `{:error, :unavailable}` (metered usage off) / `{:error, code}`.
  Cached 5 minutes per token.
  """
  @spec models() :: {:ok, [map()]} | {:error, atom()}
  def models do
    with true <- metered_available?() || {:error, :unavailable},
         {:gateway, base_url, token} <- Gateway.impl().resolve() do
      fp = Gateway.fingerprint(token)
      now = System.monotonic_time(:millisecond)

      case :persistent_term.get(@models_cache, nil) do
        {^fp, at, models} when now - at < @models_ttl_ms ->
          {:ok, models}

        _ ->
          fetch_models(base_url, token, fp, now)
      end
    else
      :none -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  @doc "The offered model `id`, or nil."
  @spec model(String.t() | nil) :: map() | nil
  def model(id) when is_binary(id) do
    case models() do
      {:ok, models} -> Enum.find(models, &(&1["model"] == id))
      _ -> nil
    end
  end

  def model(_), do: nil

  @doc """
  The model `id` as the gateway last listed it for the token held, however long ago,
  or nil. Never makes a request: for a model call, which must not wait for one.
  """
  @spec known_model(String.t() | nil) :: map() | nil
  def known_model(id) when is_binary(id) do
    with {:gateway, _base_url, token} <- Gateway.impl().resolve(),
         {fp, _at, models} <- :persistent_term.get(@models_cache, nil),
         true <- fp == Gateway.fingerprint(token) do
      Enum.find(models, &(&1["model"] == id))
    else
      _ -> nil
    end
  end

  def known_model(_), do: nil

  @doc """
  The harness a metered agent on `model` runs, from the model's `wire`
  (task 01a22e45 stage 3): `anthropic_messages` -> `"claude_code"`,
  `openai_responses` -> `"codex"`. A model with no `wire` is a step-3 row
  (the gateway backfills those to `anthropic_messages`). Any other wire is
  `{:error, :unsupported_wire}`: core has no harness for it.
  """
  @spec harness_for(map() | nil) :: {:ok, String.t()} | {:error, :unsupported_wire}
  def harness_for(%{} = model) do
    case Map.get(model, "wire") do
      wire when wire in [nil, "anthropic_messages"] -> {:ok, "claude_code"}
      "openai_responses" -> {:ok, "codex"}
      _ -> {:error, :unsupported_wire}
    end
  end

  def harness_for(_), do: {:error, :unsupported_wire}

  @doc """
  `estimate_millicredits/3` for an OpenAI Responses `usage` (task 01a22e45
  stage 3): `input_tokens` INCLUDES `input_tokens_details.cached_tokens`,
  so the cached part is priced at the cache-read price and the rest at the
  input price. An OpenRouter answer also reports `cost` (USD, at cost):
  the guard takes the larger of that and the token estimate at the
  listing's marked-up ceiling prices, so it never counts less than the
  provider charged. The ledger stays the truth; this feeds the guard only.
  """
  @spec estimate_responses_millicredits(map(), map() | nil, pos_integer()) ::
          non_neg_integer()
  def estimate_responses_millicredits(usage, model, micros_per_credit)
      when is_map(usage) and is_integer(micros_per_credit) and micros_per_credit > 0 do
    input = tokens(usage, "input_tokens")
    cached = min(tokens(Map.get(usage, "input_tokens_details") || %{}, "cached_tokens"), input)

    by_tokens =
      estimate_millicredits(
        %{
          "input_tokens" => input - cached,
          "cache_read_input_tokens" => cached,
          "output_tokens" => tokens(usage, "output_tokens")
        },
        model,
        micros_per_credit
      )

    by_cost =
      case Map.get(usage, "cost") do
        cost when is_number(cost) and cost > 0 -> ceil(cost * 1_000_000_000 / micros_per_credit)
        _ -> 0
      end

    max(by_tokens, by_cost)
  end

  def estimate_responses_millicredits(_usage, _model, _micros_per_credit), do: 0

  @doc """
  This month's usage: `{:ok, %{usage: <GET /usage>, balance: <GET
  /balance>}}` or `{:error, code}`. Never cached: a failed read is an
  error, never a stale figure.
  """
  @spec usage() :: {:ok, %{usage: map(), balance: map()}} | {:error, atom()}
  def usage do
    with {:ok, usage} <- get_json("/usage"),
         {:ok, balance} <- balance() do
      {:ok, %{usage: usage, balance: balance}}
    end
  end

  @doc "`GET /balance` (`used_pct`, `monthly_limit_millicredits`, ...)."
  @spec balance() :: {:ok, map()} | {:error, atom()}
  def balance, do: get_json("/balance")

  @doc """
  Set this install's monthly agent usage limit to `millicredits`, as
  `actor` (task 01a22e24 stage 4, ruling of 30 Nov 21:33Z): install admins
  (root-org admins) may move the LIMIT up to the owner's CEILING, which only
  the owner sets on Burrow Cloud. Refused here, before any request:

    * `{:error, :forbidden}` unless `Platform.Tenancy.root_admin?(actor)`;
    * `{:error, :unavailable}` when metered usage is off;
    * `{:error, :invalid}` for a non-positive amount;
    * `{:error, :above_ceiling}` above the ceiling `/balance` reports
      (Burrow Cloud refuses it too, never clamps).

  Sends `PUT <gateway>/limit` `{"monthly_limit_millicredits": n}` with the
  held token. Records `agent_usage.limit_changed` (who and when) on success.
  Returns `{:ok, balance}` re-read after the change.
  """
  @spec set_limit(map() | nil, integer()) :: {:ok, map()} | {:error, atom()}
  def set_limit(actor, millicredits) do
    with true <- Platform.Tenancy.root_admin?(actor) || {:error, :forbidden},
         true <- (is_integer(millicredits) and millicredits > 0) || {:error, :invalid},
         true <- metered_available?() || {:error, :unavailable},
         {:ok, balance} <- balance(),
         :ok <- within_ceiling(balance, millicredits),
         {:gateway, base_url, token} <- Gateway.impl().resolve(),
         :ok <- put_limit(base_url, token, millicredits) do
      _ = record_limit_change(actor, balance["monthly_limit_millicredits"], millicredits)
      balance()
    else
      :none -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  defp within_ceiling(%{"ceiling_millicredits" => ceiling}, n)
       when is_integer(ceiling) and n > ceiling,
       do: {:error, :above_ceiling}

  defp within_ceiling(_balance, _n), do: :ok

  defp put_limit(base_url, token, millicredits) do
    url = String.trim_trailing(base_url, "/") <> "/limit"

    case Req.put(req(),
           url: url,
           headers: [{"authorization", "Bearer " <> token}],
           json: %{monthly_limit_millicredits: millicredits}
         ) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.warning("[hosting] agent_usage /limit status=#{status}")
        {:error, limit_error(body)}

      {:error, _} ->
        {:error, :unreachable}
    end
  rescue
    _ -> {:error, :unreachable}
  end

  defp limit_error(body) do
    code =
      case decode(body) do
        {:ok, %{"error" => %{"code" => code}}} -> code
        _ -> nil
      end

    case code do
      "above_ceiling" -> :above_ceiling
      "below_spent" -> :below_spent
      _ -> :gateway_error
    end
  end

  defp record_limit_change(actor, from, to) do
    Platform.Audit.record(%{
      event_type: "agent_usage.limit_changed",
      action: "limit_changed",
      actor_type: "user",
      actor_id: actor_id(actor),
      resource_type: "install",
      resource_id: nil,
      metadata: %{"from_millicredits" => from, "to_millicredits" => to}
    })
  rescue
    _ -> :error
  end

  defp actor_id(%{id: id}), do: id
  defp actor_id(id) when is_binary(id), do: id
  defp actor_id(_), do: nil

  @doc "Test seam: drop the cached model list."
  @spec reset_cache() :: :ok
  def reset_cache do
    _ = :persistent_term.erase(@models_cache)
    :ok
  end

  @doc """
  Approximate millicredits for one call's reported `usage` (Anthropic
  shape: `input_tokens`, `output_tokens`, `cache_creation_input_tokens`,
  `cache_read_input_tokens`) at `model`'s marked-up per-million prices.
  `micros_per_credit` converts. The ledger stays the truth; this feeds the
  per-agent guard only.
  """
  @spec estimate_millicredits(map(), map() | nil, pos_integer()) :: non_neg_integer()
  def estimate_millicredits(usage, model, micros_per_credit)
      when is_map(usage) and is_map(model) and is_integer(micros_per_credit) and
             micros_per_credit > 0 do
    prices = Map.get(model, "price_per_million_micros") || %{}
    input = per_million(prices, "input_token")
    output = per_million(prices, "output_token")
    cache_write = per_million(prices, "cache_write_token", input)
    cache_read = per_million(prices, "cache_read_token", input)

    micros =
      tokens(usage, "input_tokens") * input + tokens(usage, "output_tokens") * output +
        tokens(usage, "cache_creation_input_tokens") * cache_write +
        tokens(usage, "cache_read_input_tokens") * cache_read

    ceil(micros / 1_000_000 * 1000 / micros_per_credit)
  end

  def estimate_millicredits(_usage, _model, _micros_per_credit), do: 0

  defp tokens(usage, key) do
    case Map.get(usage, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  defp per_million(prices, unit, default \\ 0) do
    case Map.get(prices, unit) do
      nil -> default
      n when is_number(n) -> n
      s when is_binary(s) -> parse_number(s, default)
      _ -> default
    end
  end

  defp parse_number(s, default) do
    case Float.parse(s) do
      {n, _} -> n
      :error -> default
    end
  end

  # ── HTTP ────────────────────────────────────────────────────────────────

  defp fetch_models(base_url, token, fp, now) do
    case request(base_url, token, "/models") do
      {:ok, %{"models" => models}} when is_list(models) ->
        models = Enum.filter(models, &(is_map(&1) and is_binary(&1["model"])))
        :persistent_term.put(@models_cache, {fp, now, models})
        {:ok, models}

      {:ok, _} ->
        {:error, :malformed}

      {:error, _} = error ->
        error
    end
  end

  defp get_json(path) do
    with true <- readable?() || {:error, :unavailable},
         {:gateway, base_url, token} <- Gateway.impl().resolve() do
      request(base_url, token, path)
    else
      :none -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  end

  defp request(base_url, token, path) do
    url = String.trim_trailing(base_url, "/") <> path

    case Req.get(req(), url: url, headers: [{"authorization", "Bearer " <> token}]) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        decode(body)

      {:ok, %Req.Response{status: status}} ->
        Logger.warning("[hosting] agent_usage #{path} status=#{status}")
        {:error, :gateway_error}

      {:error, _} ->
        Logger.warning("[hosting] agent_usage #{path} unreachable")
        {:error, :unreachable}
    end
  rescue
    _ -> {:error, :unreachable}
  end

  defp decode(%{} = body), do: {:ok, body}

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :malformed}
    end
  end

  defp decode(_), do: {:error, :malformed}

  defp req do
    [
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(Application.get_env(:platform, :agent_usage_req_options, []))
    |> Req.new()
  end
end

defmodule Platform.Hosting.AgentUsage.Gateway do
  @moduledoc """
  The ONE seam between metered agent usage (task 01a22e24 stage 3) and the
  install's Burrow Cloud link and usage gateway route (task 01a22918, step
  2: `Platform.Hosting.CloudLink` and `Platform.Hosting.GatewayRoute`).

  Metered agents never hold the install's `bgw_` gateway token and never
  build a second token store or link client: every read of the link state
  and the token goes through this behaviour, and the implementation in
  production delegates to step 2's modules. `impl/0` reads
  `config :platform, Platform.Hosting.AgentUsage, gateway: <module>`.

  The default implementation is `Platform.Hosting.AgentUsage.Gateway.Live`.
  Tests select a stub (`config/test.exs`).
  """

  @typedoc "What the link last applied, without the token."
  @type entitlement :: %{
          required(:agent_credits) => boolean(),
          required(:ai_usage_suspended) => boolean(),
          required(:token_held) => boolean(),
          optional(:billing_mode) => String.t() | nil,
          optional(:credit_purchase) => map() | nil,
          optional(:support_contact) => String.t() | nil
        }

  @doc "Whether this install is linked to Burrow Cloud (both link env names set)."
  @callback linked?() :: boolean()

  @doc "The entitlement the link last applied, never the token."
  @callback entitlement() :: entitlement()

  @doc """
  The gateway route with its token, for an outbound server-side call only:
  `{:gateway, base_url, token}` or `:none`. Never logged, never assigned.
  """
  @callback resolve() :: {:gateway, String.t(), String.t()} | :none

  @doc """
  Record a gateway refusal code (an atom from `refusal_codes/0`) with the
  gateway's details (`mode` for `monthly_cap_reached`).
  """
  @callback record_refusal(atom(), map()) :: :ok

  @doc "An agent's call succeeded: `GatewayRoute.clear_refusal/1`."
  @callback clear_refusal() :: :ok

  @doc "The standing refusal (`GatewayRoute.last_refusal/0`'s shape), or nil."
  @callback last_refusal() :: map() | nil

  @doc "The gateway's refusal codes, string to atom (closed list)."
  @callback refusal_codes() :: %{String.t() => atom()}

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl do
    :platform
    |> Application.get_env(Platform.Hosting.AgentUsage, [])
    |> Keyword.get(:gateway, Platform.Hosting.AgentUsage.Gateway.Live)
  end

  @doc "A sha256 prefix (12 hex) of a secret, safe in logs; nil for none."
  @spec fingerprint(String.t() | nil) :: String.t() | nil
  defdelegate fingerprint(secret), to: Platform.Hosting.GatewayRoute
end

defmodule Platform.Hosting.AgentUsage.Gateway.Live do
  @moduledoc """
  The seam's production implementation (see
  `Platform.Hosting.AgentUsage.Gateway`): step 2's `Platform.Hosting.CloudLink`
  (is the install linked) and `Platform.Hosting.GatewayRoute` (entitlement,
  the held `bgw_` token, refusals). Metered agents only ever use the
  gateway route: an install's own STT key (`{:customer, ...}`) is never an
  LLM route, so it reads as `:none` here.
  """

  @behaviour Platform.Hosting.AgentUsage.Gateway

  alias Platform.Hosting.{CloudLink, GatewayRoute}

  @impl true
  def linked?, do: CloudLink.configured?()

  @impl true
  def entitlement do
    Map.take(GatewayRoute.entitlement(), [
      :agent_credits,
      :ai_usage_suspended,
      :token_held,
      :billing_mode,
      :credit_purchase,
      :support_contact
    ])
  end

  @impl true
  def resolve do
    case GatewayRoute.resolve() do
      {:gateway, base_url, token} when is_binary(token) -> {:gateway, base_url, token}
      _ -> :none
    end
  end

  @impl true
  def record_refusal(code, details), do: GatewayRoute.record_refusal(code, details)

  @impl true
  def clear_refusal, do: GatewayRoute.clear_refusal(:agent)

  @impl true
  def last_refusal, do: GatewayRoute.last_refusal()

  @impl true
  def refusal_codes, do: GatewayRoute.refusal_codes()
end

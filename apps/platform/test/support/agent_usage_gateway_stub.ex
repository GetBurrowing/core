defmodule Platform.Hosting.AgentUsage.GatewayStub do
  @moduledoc """
  Test implementation of `Platform.Hosting.AgentUsage.Gateway` (task
  01a22e24 stage 3). `config/test.exs` selects it. Its default state is
  UNLINKED, so every test that does not set it sees a self-hosted install.

  State lives in the application env (`set/1`, `reset/0`), so a test that
  sets it must be `async: false`. Recorded refusals are kept in the same
  state under `:refusals`.
  """

  @behaviour Platform.Hosting.AgentUsage.Gateway

  @key :agent_usage_gateway_stub

  @unlinked %{
    linked: false,
    agent_credits: false,
    ai_usage_suspended: false,
    billing_mode: nil,
    base_url: nil,
    token: nil,
    refusals: [],
    refusal: nil,
    credit_purchase: nil,
    support_contact: nil
  }

  @doc "A linked install with credits on and a token held (overridable)."
  @spec linked(map()) :: map()
  def linked(overrides \\ %{}) do
    Map.merge(
      %{
        @unlinked
        | linked: true,
          agent_credits: true,
          base_url: "https://cloud.test/api/gateway/v1",
          token: "bgw_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      },
      overrides
    )
  end

  @spec set(map()) :: :ok
  def set(state), do: Application.put_env(:platform, @key, Map.merge(@unlinked, state))

  @spec reset() :: :ok
  def reset, do: Application.delete_env(:platform, @key)

  @spec state() :: map()
  def state, do: Application.get_env(:platform, @key, @unlinked)

  @doc "The refusal codes recorded, oldest first."
  def refusals, do: Enum.reverse(state().refusals)

  @impl true
  def linked?, do: state().linked == true

  @impl true
  def entitlement do
    s = state()

    %{
      agent_credits: s.agent_credits == true,
      ai_usage_suspended: s.ai_usage_suspended == true,
      token_held: is_binary(s.token) and s.token != "",
      billing_mode: s[:billing_mode],
      credit_purchase: s[:credit_purchase],
      support_contact: s[:support_contact]
    }
  end

  @impl true
  def resolve do
    s = state()

    if s.agent_credits == true and is_binary(s.token) and is_binary(s.base_url),
      do: {:gateway, s.base_url, s.token},
      else: :none
  end

  @impl true
  def record_refusal(code, details) do
    s = state()
    entry = if details == %{}, do: code, else: {code, details}
    Application.put_env(:platform, @key, %{s | refusals: [entry | s.refusals]})
    :ok
  end

  @impl true
  def clear_refusal, do: :ok

  @doc "The standing refusal a test set (`set(%{refusal: ...})`), or nil."
  @impl true
  def last_refusal, do: state()[:refusal]

  @impl true
  def refusal_codes, do: Platform.Hosting.GatewayRoute.refusal_codes()
end

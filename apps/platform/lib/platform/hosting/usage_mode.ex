defmodule Platform.Hosting.UsageMode do
  @moduledoc """
  What `/control/usage` counts on this install (task 01a29583 stage 2):
  Burrow credits, or the calls agents make on the install's own keys. The
  two are never shown side by side.

  `config :platform, :usage_mode` decides when it is set (runtime.exs fills it
  from `BURROW_USAGE_MODE`, `credits` or `api_key`). Unset, the install's own
  state does: credits once Burrow Cloud turned them on, a suspended install
  and one still waiting for its token included.
  """

  alias Platform.Hosting.AgentUsage

  @type mode :: :credits | :api_key

  @spec mode() :: mode()
  def mode do
    case Application.get_env(:platform, :usage_mode) do
      mode when mode in [:credits, :api_key] -> mode
      _unset -> from_hosting(AgentUsage.hosting_state())
    end
  end

  defp from_hosting(state) when state in [:on, :suspended, :pending], do: :credits
  defp from_hosting(_state), do: :api_key
end

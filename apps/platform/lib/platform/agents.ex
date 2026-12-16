defmodule Platform.Agents do
  @moduledoc """
  Public read functions for agent rows, for callers outside the agents
  namespace that would otherwise query `Platform.Agents.Agent` directly.
  """

  alias Platform.Agents.Agent
  alias Platform.Repo

  @doc """
  Fetch an agent by id.

  Total: returns `nil` for any input that is not an existing agent id, and
  never raises. That includes malformed ids such as agent slugs, `""` and
  non-binaries, which are checked with `Platform.UUID.valid?/1` before the
  lookup.
  """
  @spec get_agent(term()) :: Agent.t() | nil
  def get_agent(id) when is_binary(id) do
    if Platform.UUID.valid?(id), do: Repo.get(Agent, id)
  end

  def get_agent(_), do: nil
end

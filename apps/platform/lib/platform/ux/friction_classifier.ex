defmodule Platform.Ux.FrictionClassifier do
  @moduledoc """
  Which agent's model `Platform.Ux.FrictionWatch` calls (task 01a29fec).

  The designer that holds `ux.friction_watch` is a native agent with no
  model endpoint of its own, so it cannot be the model call. The watch keeps
  the designer for everything it READS and WRITES (scope, signals,
  recipient, findings) and sends the one tool-less model call through a
  separate classifier agent.

  The setting is a `responsibility_overrides` row on the dedicated key
  `"ux.friction_classify"`, read with `Platform.Roles.assignee_for/1` and set
  with `Platform.Roles.set_override/2` — the same mechanism
  `Platform.Feedback.Classifier` uses for `"feedback.intake"`. No
  `responsibilities` row backs the key. The override's agent FK cascades on
  delete, so a deleted classifier clears the setting.

  A usable classifier is an EXTERNAL agent (`kind == "external"`) whose
  `Platform.Agents.ModelRoute.endpoint/1` resolves. Anything else is refused;
  the watch never falls back to the designer for the model call.
  """

  alias Platform.Agents.ModelRoute
  alias Platform.Roles

  @key "ux.friction_classify"

  @type reason :: :unset | :not_external | :no_endpoint

  @doc "The `responsibility_overrides` key that names the classifier agent."
  @spec key() :: String.t()
  def key, do: @key

  @doc """
  The configured classifier agent, checked with `check/1`. A missing
  override (or a failed lookup) is `{:error, :unset}`.
  """
  @spec resolve() :: {:ok, map()} | {:error, reason()}
  def resolve do
    @key |> safe_assignee() |> check()
  end

  @doc """
  Whether `agent` may serve as the classifier: nil is `:unset`, a
  non-external agent `:not_external`, an agent without a model endpoint
  `:no_endpoint`.
  """
  @spec check(map() | nil) :: {:ok, map()} | {:error, reason()}
  def check(nil), do: {:error, :unset}

  def check(%{} = agent) do
    cond do
      Map.get(agent, :kind) != "external" ->
        {:error, :not_external}

      match?({:error, _}, ModelRoute.endpoint(agent)) ->
        {:error, :no_endpoint}

      true ->
        {:ok, agent}
    end
  end

  def check(_other), do: {:error, :unset}

  defp safe_assignee(key) do
    Roles.assignee_for(key)
  rescue
    _ -> nil
  end
end

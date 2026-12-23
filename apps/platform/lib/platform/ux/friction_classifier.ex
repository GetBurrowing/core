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

  ## Setting it (operators)

  From a release console (`bin/platform rpc`):

      Platform.Ux.FrictionClassifier.set("<agent slug or id>")
      Platform.Ux.FrictionClassifier.clear()

  `set/1` refuses before writing anything: an unknown slug or id is
  `:not_found`, a slug held by more than one agent `:ambiguous_slug`, a
  native agent `:not_external`, an agent whose model endpoint does not
  resolve `:no_endpoint`.

  The classifier must be an external agent with its own vault grant on its
  own `vault_key` (`Platform.Agents.ToollessChat.agent_credentials/1`
  resolves the key as that agent). The designer needs no grant: it never
  makes the model call.
  """

  alias Platform.Agents.Agent
  alias Platform.Agents.ModelRoute
  alias Platform.Agents.SlugLookup
  alias Platform.Repo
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
  def resolve, do: configured() |> check()

  @doc """
  The agent the override names, UNCHECKED: nil only when no override row
  exists (or the lookup fails). Callers that hand it to
  `Platform.Ux.FrictionWatch.run/2` leave the check to `run/2`, so a native
  or endpoint-less agent is reported with its own reason, not as `:unset`.
  """
  @spec configured() :: Agent.t() | nil
  def configured, do: safe_assignee(@key)

  @doc """
  Point the friction watch at the agent `slug_or_id` names. A UUID is looked
  up by id; anything else by slug (`Platform.Agents.SlugLookup.resolve/1`,
  fail-closed). Refuses, writing nothing, unless `check/1` passes.
  """
  @spec set(term()) ::
          {:ok, Agent.t()}
          | {:error, :not_found | :ambiguous_slug | :not_external | :no_endpoint | term()}
  def set(slug_or_id) do
    with {:ok, agent} <- lookup(slug_or_id),
         {:ok, agent} <- refuse_unset(check(agent)),
         {:ok, _override} <- Roles.set_override(@key, agent.id) do
      {:ok, agent}
    end
  end

  @doc "Remove the setting; the next pass ends `:no_classifier`."
  @spec clear() :: :ok
  def clear, do: Roles.clear_override(@key)

  defp lookup(value) when is_binary(value) and value != "" do
    # `Platform.UUID.valid?/1` (canonical 36-char form only), not
    # `Ecto.UUID.cast/1`, which also accepts any 16-byte binary as a raw UUID
    # and would read a 16-character slug as an id.
    if Platform.UUID.valid?(value) do
      case Repo.get(Agent, value) do
        %Agent{} = agent -> {:ok, agent}
        nil -> {:error, :not_found}
      end
    else
      SlugLookup.resolve(value)
    end
  end

  defp lookup(_value), do: {:error, :not_found}

  # `check/1` on a found agent never answers `:unset`; kept total anyway.
  defp refuse_unset({:error, :unset}), do: {:error, :not_found}
  defp refuse_unset(result), do: result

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

defmodule Platform.AgentHost.Condition do
  @moduledoc """
  The conditions an `openai_compatible` agent reports through the agent host
  (task 01a2337d stage 4), read from an observation's `detail`.

  They are DETAILS, not new states: the host keeps its five observed states
  (`services/agent-host/src/agents.ts` `observePi`) and says why in the
  detail's prefix:

    * `crashed`, detail `"sandbox_unavailable: <why>"`: the runner's sandbox
      self-test failed, so the agent was not started (fail closed);
    * `crashed`, detail `"config_invalid: <why>"`: the engine refused the
      endpoint settings before its first launch;
    * `running`, detail `"endpoint_unreachable: <why>"`: the agent is up and
      answers every turn that it cannot reach its model.

  One more is core's own, not the host's (task 01a29ad3): `stopped`, detail
  `"host_outdated"`. The connected agent host cannot run a metered Gemini
  agent, so `Platform.AgentHost.Reconciler` did not start it. It starts by
  itself when a host that can connects.

  A METERED agent on that harness has no endpoint of its own, so nobody here can
  fix one. `for_agent/2` turns `endpoint_unreachable` and `config_invalid` into
  `model_unreachable` and `model_settings_refused` for it, whose words name no
  endpoint, setting or page. The host's reason is dropped with them, because it
  can name an address inside the install (task 01a29ad3).

  `of/1` parses an observation into `{kind, reason}`; `label/1`,
  `explanation/3` and `fix/1` are the words Control Center and the doctor
  show for it. The reason is the host's own text, already scrubbed there, and
  it passes `Platform.AgentHost.Redact.endpoint_line/1` again here.

  The sandbox wording says WHY (this install's agent host cannot create the
  per-agent sandbox) and WHAT WOULD CHANGE IT (this kind of agent runs on
  full-machine installs). It never tells anyone to loosen the container's
  security: that is an operator decision, and the answer for this slice is
  that a contained install refuses honestly.
  """

  alias Platform.AgentHost.Redact
  alias Platform.Agents.Agent
  alias Platform.Agents.NativeLogin

  @type kind ::
          :sandbox_unavailable
          | :config_invalid
          | :endpoint_unreachable
          | :host_outdated
          | :model_unreachable
          | :model_settings_refused
  @type t :: {kind(), String.t() | nil}

  @max_reason 300

  @doc """
  The condition an observation reports, or nil. Only these prefixes, and each
  only on the state it is reported with.
  """
  @spec of(map() | nil) :: t() | nil
  def of(%{state: :crashed, detail: "sandbox_unavailable" <> rest}),
    do: condition(:sandbox_unavailable, rest)

  def of(%{state: :crashed, detail: "config_invalid" <> rest}),
    do: condition(:config_invalid, rest)

  def of(%{state: :running, detail: "endpoint_unreachable" <> rest}),
    do: condition(:endpoint_unreachable, rest)

  def of(%{state: :stopped, detail: "host_outdated" <> rest}),
    do: condition(:host_outdated, rest)

  def of(_observed), do: nil

  # The prefix must end there or be followed by ": <why>", so that a detail
  # that merely starts with the same letters is not read as a condition.
  defp condition(kind, ""), do: {kind, nil}

  defp condition(kind, ": " <> why) do
    case why |> Redact.endpoint_line() |> String.trim() |> String.slice(0, @max_reason) do
      "" -> {kind, nil}
      reason -> {kind, reason}
    end
  end

  defp condition(_kind, _other), do: nil

  @doc "`of/1`'s answer as it reads for `agent`: a metered one has no endpoint."
  @spec for_agent(t() | nil, Agent.t() | nil) :: t() | nil
  def for_agent({kind, _reason} = condition, %Agent{} = agent)
      when kind in [:endpoint_unreachable, :config_invalid] do
    if NativeLogin.metered?(agent), do: {metered_kind(kind), nil}, else: condition
  end

  def for_agent(condition, _agent), do: condition

  defp metered_kind(:endpoint_unreachable), do: :model_unreachable
  defp metered_kind(:config_invalid), do: :model_settings_refused

  @doc "The condition in two or three words, for a status tag."
  @spec label(kind()) :: String.t()
  def label(:sandbox_unavailable), do: "Sandbox unavailable"
  def label(:config_invalid), do: "Endpoint settings refused"
  def label(:endpoint_unreachable), do: "Endpoint unreachable"
  def label(:host_outdated), do: "Agent host needs an update"
  def label(:model_unreachable), do: "Model service unreachable"
  def label(:model_settings_refused), do: "Model settings refused"

  @doc """
  The condition as a row's status tag: short enough to sit beside the name
  and the Restart button in Control Center's agent list, whose narrow column
  truncated the name to one letter behind "Sandbox unavailable".
  """
  @spec tag(kind()) :: String.t()
  def tag(:sandbox_unavailable), do: "No sandbox"
  def tag(:config_invalid), do: "Settings refused"
  def tag(:endpoint_unreachable), do: "Endpoint unreachable"
  def tag(:host_outdated), do: "Host needs update"
  def tag(:model_unreachable), do: "Model unreachable"
  def tag(:model_settings_refused), do: "Settings refused"

  @doc "What happened, in a sentence, with the host's reason when it gave one."
  @spec explanation(kind(), String.t() | nil, String.t()) :: String.t()
  def explanation(:sandbox_unavailable, reason, name),
    do:
      "This install's agent host can't create the per-agent sandbox #{name} runs in, " <>
        "so #{name} was not started." <> reason_sentence(reason)

  def explanation(:config_invalid, reason, name),
    do:
      "#{name}'s engine refused its endpoint settings, so it was not started." <>
        reason_sentence(reason)

  def explanation(:endpoint_unreachable, reason, name),
    do:
      "#{name} is running but can't reach its model endpoint, so it answers that it can't " <>
        "reach its model." <> reason_sentence(reason)

  def explanation(:host_outdated, reason, name),
    do:
      "This install's agent host can't run #{name}'s model yet, so #{name} was not started." <>
        reason_sentence(reason)

  def explanation(:model_unreachable, _reason, _name),
    do: "The model service can't be reached."

  def explanation(:model_settings_refused, _reason, name),
    do: "#{name}'s engine refused its model settings, so it was not started."

  @doc "What would change it."
  @spec fix(kind()) :: String.t()
  def fix(:sandbox_unavailable),
    do:
      "This kind of agent runs on full-machine installs. On this install the agent host " <>
        "doesn't allow the sandbox yet, so it stays stopped until that changes."

  def fix(:config_invalid),
    do:
      "Open Connect your AI, check the base URL and model, run Test connection and save " <>
        "again."

  def fix(:endpoint_unreachable),
    do:
      "Check that the endpoint is up and reachable from this install, or change it in " <>
        "Connect your AI."

  def fix(:host_outdated),
    do:
      "Nothing is lost. The agent starts by itself once an up-to-date agent host on a " <>
        "full-machine install is connected."

  def fix(:model_unreachable),
    do: "There is nothing to change here. The agent answers again once the service is back."

  def fix(:model_settings_refused),
    do: "Burrow sets these, so there is nothing to change here. Restart the agent to try again."

  defp reason_sentence(nil), do: ""

  defp reason_sentence(reason) do
    stop = if String.ends_with?(reason, [".", "!", "?"]), do: "", else: "."
    " Reason: " <> reason <> stop
  end
end

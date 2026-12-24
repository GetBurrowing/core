defmodule Platform.AgentHost.Condition do
  @moduledoc """
  The conditions an agent reports through the agent host, read from an
  observation's `detail`: three of an `openai_compatible` agent (task 01a2337d
  stage 4) and one of a Codex agent (task 01a2a006).

  They are DETAILS, not new states: the host keeps its five observed states
  (`services/agent-host/src/agents.ts` `observePi`) and says why in the
  detail's prefix:

    * `crashed`, detail `"sandbox_unavailable: <why>"`: the runner's sandbox
      self-test failed, so the agent was not started (fail closed);
    * `crashed`, detail `"config_invalid: <why>"`: the engine refused the
      endpoint settings before its first launch;
    * `running`, detail `"endpoint_unreachable: <why>"`: the agent is up and
      answers every turn that it cannot reach its model;
    * `crashed`, detail `"credits_login_left: <why>"`: a Codex agent left agent
      credits, and its old login or settings could not be removed, so it was not
      started. The words for it carry no reason: it is for whoever runs the
      install, who finds it in the detail and the journal, and the way out in
      docs/runbooks/codex-leaving-credits.md.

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

  @type kind ::
          :sandbox_unavailable | :config_invalid | :endpoint_unreachable | :credits_login_left
  @type t :: {kind(), String.t() | nil}

  @max_reason 300

  @doc """
  The condition an observation reports, or nil. Only the prefixes above, and
  each only on the state the host reports it with.
  """
  @spec of(map() | nil) :: t() | nil
  def of(%{state: :crashed, detail: "sandbox_unavailable" <> rest}),
    do: condition(:sandbox_unavailable, rest)

  def of(%{state: :crashed, detail: "config_invalid" <> rest}),
    do: condition(:config_invalid, rest)

  def of(%{state: :running, detail: "endpoint_unreachable" <> rest}),
    do: condition(:endpoint_unreachable, rest)

  def of(%{state: :crashed, detail: "credits_login_left" <> rest}) do
    with {kind, _reason} <- condition(:credits_login_left, rest), do: {kind, nil}
  end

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

  @doc "The condition in two or three words, for a status tag."
  @spec label(kind()) :: String.t()
  def label(:sandbox_unavailable), do: "Sandbox unavailable"
  def label(:config_invalid), do: "Endpoint settings refused"
  def label(:endpoint_unreachable), do: "Endpoint unreachable"
  def label(:credits_login_left), do: "Can't start"

  @doc """
  The condition as a row's status tag: short enough to sit beside the name
  and the Restart button in Control Center's agent list, whose narrow column
  truncated the name to one letter behind "Sandbox unavailable".
  """
  @spec tag(kind()) :: String.t()
  def tag(:sandbox_unavailable), do: "No sandbox"
  def tag(:config_invalid), do: "Settings refused"
  def tag(:endpoint_unreachable), do: "Endpoint unreachable"
  def tag(:credits_login_left), do: "Can't start"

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

  def explanation(:credits_login_left, _reason, name),
    do: "#{name} can't start because its old Burrow credits login couldn't be removed."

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

  def fix(:credits_login_left), do: "Ask whoever runs this install for help."

  defp reason_sentence(nil), do: ""

  defp reason_sentence(reason) do
    stop = if String.ends_with?(reason, [".", "!", "?"]), do: "", else: "."
    " Reason: " <> reason <> stop
  end
end

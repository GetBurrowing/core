defmodule Platform.SupportAccess.AgentTools do
  @moduledoc """
  The tools a vendor support agent may NOT call (task 01a232d8 stage 3, ADR
  0064).

  Once invited, the support agent has full install admin in the app (the
  plumber rule), EXCEPT the tool families whose effect would outlive the
  session:

    * creating runtimes or agents;
    * creating API keys or tokens;
    * changing roles and grants (`access_propose`, `access_apply`,
      `access_undo`, and any role/grant writer);
    * `admin_rpc`, which runs arbitrary code in the app and so could do any
      of the above.

  `Platform.Access.Tools.effective_tools/1` drops these for a support
  runtime, so they are neither listed nor callable; a direct call is refused
  by `Platform.Federation.ToolCall` as any unheld tool is, and audited as
  `support.tool_call` with outcome `denied`.

  The rule is by name: the explicit list below, plus any tool (including an
  extension's) whose name pairs one of the persistent nouns with a writing
  verb, so a tool added later in one of these families is withheld without
  an edit here.
  """

  @explicit ~w(access_propose access_apply access_undo admin_rpc)

  @nouns ~w(runtime runtimes agent agents api_key api_keys apikey key keys token tokens
            credential credentials role roles grant grants access permission permissions)

  @verbs ~w(create add register provision mint issue generate rotate assign set update
            apply grant revoke delete link)

  @doc "The family names this rule covers, for documentation and tests."
  def families, do: ~w(runtime agent api_key token role grant admin_rpc)

  @doc "Whether a support agent is refused the tool named `name`."
  @spec excluded?(String.t()) :: boolean()
  def excluded?(name) when is_binary(name) do
    name in @explicit or persistent_writer?(name)
  end

  def excluded?(_), do: true

  defp persistent_writer?(name) do
    parts = String.split(name, ["_", ".", "-"], trim: true)
    joined = Enum.chunk_every(parts, 2, 1, :discard) |> Enum.map(&Enum.join(&1, "_"))
    nouns = parts ++ joined

    Enum.any?(nouns, &(&1 in @nouns)) and Enum.any?(parts, &(&1 in @verbs))
  end
end

defmodule Platform.Agents.Harness.OpenaiCompatible do
  @moduledoc """
  The `openai_compatible` harness (task 01a2337d): an agent that runs against
  any OpenAI-compatible chat-completions endpoint, such as a model served on
  the install's own network.

  The harness name is neutral. The engine that implements it is an agent-host
  image detail pinned in `services/agent-host/versions.env`, chosen by
  measurement in ADR 0063: the pi coding agent, driven over its JSONL
  `--mode rpc` protocol by a burrow-cli bridge. The paths below are the ones
  that engine reads, relative to the agent root (its working directory):

    * `:instructions`: `AGENTS.md`, read from the working directory;
    * `:settings`: `.pi/settings.json`, its project-level settings file.

  Left OUT until a stage renders them faithfully: skills, sub-agents,
  commands and MCP servers. Burrow's own MCP server is configured by the
  bridge at launch and never written here.

  ## Tools

  `default_tools/0` is exactly `read bash edit write`, and the bridge passes
  them explicitly (`tool_args/0`) rather than relying on the engine's implicit
  default, which its own settings (`defaultTools`) can change. No web, sub-agent,
  jobs or PowerShell tool is in the set: the agent keeps shell and file tools,
  bounded by the sandbox it runs in (task 01a2337d stage 3).

  The MCP module profile is `AgentRuntime.default_tool_profile/0`, the same
  bundles every other runtime starts with.

  Restart: the bridge runs the engine with no persisted session, so a restart
  starts fresh.
  """

  @behaviour Platform.Agents.Harness.Adapter

  alias Platform.Agents.AgentRuntime
  alias Platform.Agents.Harness
  alias Platform.Agents.Harness.Config

  @instructions "AGENTS.md"
  @settings ".pi/settings.json"
  @default_tools ~w(read bash edit write)

  @impl true
  def harness, do: "openai_compatible"

  @doc "The engine tools the agent starts with, in order. Exactly these, never the engine's implicit default."
  @spec default_tools() :: [String.t()]
  def default_tools, do: @default_tools

  @doc "The engine argv that selects `default_tools/0` as an explicit allowlist."
  @spec tool_args() :: [String.t()]
  def tool_args, do: ["--tools", Enum.join(@default_tools, ",")]

  @doc "The MCP module profile this harness's runtime starts with."
  @spec mcp_tool_profile() :: [String.t()]
  def mcp_tool_profile, do: AgentRuntime.default_tool_profile()

  @impl true
  def concepts, do: [:instructions, :settings]

  @impl true
  def instructions_path, do: @instructions

  @impl true
  def settings_path, do: @settings

  @impl true
  def settings_seed, do: "{}\n"

  @impl true
  def known_paths do
    [
      {@instructions, :plain},
      {@settings, :secret_bearing},
      {".pi/agent/auth.json", :secret}
    ]
  end

  @impl true
  def restart_resumes?, do: false

  @impl true
  def render(%Config{} = c) do
    instructions =
      if c.instructions in [nil, ""], do: [], else: [{@instructions, c.instructions}]

    settings =
      case Map.merge(stringify(c.settings.raw), stringify(c.settings.known)) do
        empty when map_size(empty) == 0 -> []
        merged -> [{@settings, Harness.encode_json(merged)}]
      end

    Enum.sort_by(instructions ++ settings, &elem(&1, 0))
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  @impl true
  def parse(files) do
    files = Map.new(files)

    with {:ok, settings} <- parse_settings(files[@settings]) do
      {:ok, %Config{instructions: files[@instructions], settings: settings}}
    end
  end

  defp parse_settings(nil), do: {:ok, %{known: %{}, raw: %{}}}

  defp parse_settings(bin) do
    case Jason.decode(bin) do
      # `env` may carry values; it is never read into the config.
      {:ok, %{} = m} -> {:ok, %{known: %{}, raw: Map.delete(m, "env")}}
      _ -> {:error, {:invalid_json, @settings}}
    end
  end

  @impl true
  def redact(@settings, binary) do
    case Jason.decode(binary) do
      {:ok, %{"env" => %{} = env} = m} ->
        names = env |> Map.keys() |> Enum.sort()
        redacted = Map.new(env, fn {k, _} -> {k, "[redacted]"} end)
        {Harness.encode_json(Map.put(m, "env", redacted)), names}

      {:ok, %{}} ->
        {binary, []}

      _ ->
        {"[unparseable file not shown]\n", []}
    end
  end

  def redact(".pi/agent/auth.json", _), do: {"[secret file not shown]\n", []}
  def redact(_path, binary), do: {binary, []}
end

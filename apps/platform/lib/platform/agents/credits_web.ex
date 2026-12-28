defmodule Platform.Agents.CreditsWeb do
  @moduledoc """
  What an agent on Burrow credits can do on the web (task 01a2ac82): open a
  page it has the address of, but not search.

  Claude Code's WebSearch and Codex's web search both need the provider's own
  search service. It is billed per search, which agent credits do not cover, so
  Burrow Cloud refuses the one and core has no route for the other. An agent
  that still had the tool offered it, failed slowly and could answer from
  memory instead. Opening a page needs no such service: the agent's own machine
  fetches it (Claude Code's WebFetch, `curl` for either harness).

  Two places tell the agent, `section/0` in both, and neither is stored:

    * its instructions file, as it goes to the agent host
      (`NativeAgents.start_files/1`);
    * the answer of Burrow's own tool server when the agent connects (MCP's
      `instructions`, `PlatformWeb.MCPController`).

  Each covers for the other. The host leaves a file alone that the agent
  changed on disk since the last start, until its owner resolves the
  difference (`NativeAgents.force_keys/1`), so an agent that edited its own
  instructions gets the section from the connection only. The connection's
  text is not in Claude Code's first request, which leaves before the
  connection stands, and Codex shows it only when it lists Burrow's tools up
  front, not when it loads them on demand (measured, Claude Code 2.1.354 and
  Codex 0.162.0).

  Claude Code's settings file also gets a rule that denies WebSearch: a bare
  tool name in `permissions.deny` takes the tool off the model's list
  (https://code.claude.com/docs/en/permissions). An agent that changed that
  file keeps the tool; its search still fails, and the section says so. When the
  owner then saves the copy from the disk, `for_storing/5` takes the rule out
  again, or it would be stored and outlast the credits.

  Codex's own switch, `web_search = "disabled"`, is not here: the agent host
  writes it with the rest of the relay's settings.

  An agent that leaves credits gets none of this at its next start. The section
  says "while you run on Burrow credits", so that a copy left behind in a
  changed file or an old conversation is not wrong.
  """

  alias Platform.Agents.{Agent, NativeLogin}

  @claude_settings ".claude/settings.json"
  @denied "WebSearch"

  @section """
  ## The web

  While you run on Burrow credits, you can't search the web. If someone asks for
  something current, such as today's news, say that you can't search the web here;
  don't answer from memory as if it were current. You can open a public web page if
  you have its address, so you can ask them for the link to a page they'd like you
  to read.
  """

  @doc "The instructions of an agent on credits, as a Markdown section."
  @spec section() :: String.t()
  def section, do: @section

  @doc """
  What Burrow's own tool server tells the agent when it connects (MCP's
  `instructions`): the section for an agent on credits, else nil. Read from the
  database, so a new connection always gets the current answer.
  """
  @spec server_instructions(Ecto.UUID.t() | nil) :: String.t() | nil
  def server_instructions(agent_id) do
    if NativeLogin.metered?(Platform.Agents.get_agent(agent_id)), do: @section
  end

  @doc """
  The content of `agent`'s file `key` as it starts, where `instructions_key` is
  the instructions file of its harness. Unchanged for an agent that isn't on
  credits, and for every other file.
  """
  @spec for_start(String.t(), Agent.t(), String.t(), String.t() | nil) :: String.t()
  def for_start(content, %Agent{} = agent, key, instructions_key) do
    cond do
      not NativeLogin.metered?(agent) -> content
      key == instructions_key -> with_section(content)
      key == @claude_settings -> deny_search(content)
      true -> content
    end
  end

  @doc """
  What to store when the owner of `agent` saves `content` for a file the agent
  changed on disk: without the WebSearch rule, when `for_start/4` put it there.
  That is so when the agent is on credits and the rule is on the `disk` but not
  in the `stored` copy. A rule the owner wrote is in the stored copy, or is not
  on the disk yet, and stays.
  """
  @spec for_storing(String.t(), Agent.t(), String.t(), String.t() | nil, String.t() | nil) ::
          String.t()
  def for_storing(content, %Agent{} = agent, key, stored, disk) do
    if key == @claude_settings and NativeLogin.metered?(agent) and denies_search?(disk) and
         not denies_search?(stored),
       do: allow_search(content),
       else: content
  end

  defp denies_search?(content) do
    case Jason.decode(content || "") do
      {:ok, %{"permissions" => %{"deny" => deny}}} when is_list(deny) -> @denied in deny
      _ -> false
    end
  end

  # Leaves no empty `deny` or `permissions` behind.
  defp allow_search(content) do
    with {:ok, %Jason.OrderedObject{} = settings} <-
           Jason.decode(content, objects: :ordered_objects),
         %Jason.OrderedObject{} = permissions <- settings["permissions"],
         [_ | _] = deny <- permissions["deny"],
         true <- @denied in deny do
      permissions = put_or_drop(permissions, "deny", Enum.reject(deny, &(&1 == @denied)))
      settings |> put_or_drop("permissions", permissions) |> encode()
    else
      _ -> content
    end
  end

  defp put_or_drop(object, key, value) do
    if value in [[], %Jason.OrderedObject{values: []}],
      do: %Jason.OrderedObject{values: List.keydelete(object.values, key, 0)},
      else: put(object, key, value)
  end

  defp with_section(content) do
    if String.contains?(content, @section),
      do: content,
      else: String.trim_trailing(content) <> "\n\n" <> @section
  end

  # Settings of a shape Claude Code would not accept either stay as they are:
  # they are the owner's to repair. Ordered, so the owner's keys keep their order.
  defp deny_search(content) do
    with {:ok, %Jason.OrderedObject{} = settings} <-
           Jason.decode(content, objects: :ordered_objects),
         %Jason.OrderedObject{} = permissions <-
           settings["permissions"] || %Jason.OrderedObject{},
         deny when is_list(deny) <- permissions["deny"] || [],
         false <- @denied in deny do
      settings
      |> put("permissions", put(permissions, "deny", deny ++ [@denied]))
      |> encode()
    else
      _ -> content
    end
  end

  defp encode(settings), do: Jason.encode!(settings, pretty: true) <> "\n"

  defp put(%Jason.OrderedObject{values: values}, key, value),
    do: %Jason.OrderedObject{values: List.keystore(values, key, 0, {key, value})}
end

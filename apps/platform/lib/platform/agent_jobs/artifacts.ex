defmodule Platform.AgentJobs.Artifacts do
  @moduledoc """
  What core can see of the things an agent says a run produced (task
  01a2a5fc). Facts only; `Platform.AgentJobs.Check` decides.

  A `canvas` is made by the agent in this run when one of its versions is by
  the agent and was written after the start. A `file` is a chat attachment
  (`attachment_upload_inline`, `attachment_upload_start`) that this agent
  uploaded after the start, also when the space already had the same bytes and
  the upload gave the earlier file back. A project file doesn't record who
  added it, so it can't be one.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Attachment, Canvas, CanvasAccess}
  alias Platform.Chat.Canvas.{Server, Versions}
  alias Platform.Repo

  @epoch ~U[1970-01-01 00:00:00.000000Z]

  @doc "Loads `named` (`[%{kind, id}]`) as this agent sees them."
  @spec load([map()], Agent.t(), AgentRuntime.t(), DateTime.t()) ::
          [Platform.AgentJobs.Check.artifact()]
  def load(named, %Agent{} = agent, %AgentRuntime{} = runtime, %DateTime{} = started_at) do
    named
    |> Enum.uniq()
    |> Enum.map(fn %{kind: kind, id: id} ->
      {name, problem} = look(kind, id, agent, runtime, started_at)
      %{kind: kind, id: id, name: name || id, problem: problem}
    end)
  end

  @doc "Whether `id` is a project file, which can't be an artifact."
  @spec project_file?(binary()) :: boolean()
  def project_file?(id) do
    Platform.UUID.valid?(id) and
      Repo.exists?(from(f in Platform.Files.File, where: f.id == ^id))
  end

  defp look("canvas", id, agent, _runtime, started_at) do
    # The agent's last patch may still be on its way to the database.
    if Platform.UUID.valid?(id), do: Server.await_persisted(id)

    case CanvasAccess.fetch_for_viewer(id, {:agent, agent.id}, audit: false) do
      {:ok, %Canvas{deleted_at: nil} = canvas, _level} ->
        problem =
          cond do
            not content?(canvas.document["root"]) -> :empty
            Versions.by_agent_since?(canvas, agent.id, started_at) -> nil
            Versions.by_agent_since?(canvas, agent.id, @epoch) -> :before_start
            true -> :not_by_agent
          end

        {canvas.title, problem}

      _ ->
        {nil, :not_found}
    end
  end

  defp look("file", id, agent, runtime, started_at) do
    with true <- Platform.UUID.valid?(id),
         %Attachment{state: "ready"} = file <-
           Chat.get_visible_attachment_for_principal(id, {:runtime, runtime}) do
      problem =
        cond do
          file.byte_size in [nil, 0] -> :empty
          Chat.agent_uploaded_attachment_since?(file, agent.id, started_at) -> nil
          Chat.agent_uploaded_attachment_since?(file, agent.id, @epoch) -> :before_start
          true -> :not_by_agent
        end

      {file.filename, problem}
    else
      _ -> {nil, :not_found}
    end
  end

  # A canvas has content when some node without children holds a text, a list
  # or a map that isn't empty. A new canvas is one bare `stack`.
  defp content?(%{"children" => [_ | _] = children}), do: Enum.any?(children, &content?/1)

  defp content?(%{"type" => type, "props" => props}) when type != "stack" and is_map(props) do
    Enum.any?(props, fn
      {_key, value} when is_binary(value) -> String.trim(value) != ""
      {_key, value} when is_list(value) or is_map(value) -> Enum.any?(value)
      _ -> false
    end)
  end

  defp content?(_node), do: false
end

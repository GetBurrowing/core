defmodule Platform.AgentJobs.Report do
  @moduledoc """
  Posts the one report of a run that has ended (task 01a2a5fc). The ticker
  calls `post/2` for every run whose report is due.

  ## Exactly once

  The message id was allocated by the same update that ended the run, and the
  message is inserted under it. So a crash at any point leaves one of two
  things: no message, and the next tick posts it; or the message, and the next
  tick finds it and only notes that it is there. Two nodes at once: the
  database refuses the second insert.

  ## Where

  In the space of the run, as a system line that wakes no agent. If that space
  is archived or gone, in the DM the agent's owner already has with it. If
  there is none, nothing is posted and the run stays on the agent's page. A
  report never goes to any other space, and none is opened for it.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.AgentJobs.{Job, Run, Runs, Words}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Message, Space}
  alias Platform.Orchestration.ExecutionSpace
  alias Platform.Repo

  @kind "timed_job_report"

  @doc "The metadata `kind` of a report message."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "Posts the report of `run`, or finds that it is there, and notes it."
  @spec post(Run.t(), DateTime.t()) :: {:ok, binary() | nil} | {:error, term()}
  def post(%Run{report_state: "due"} = run, %DateTime{} = now) do
    with {:ok, space_id} <- posted_in(run) || insert(run) do
      Runs.reported(run.id, space_id, now)
      {:ok, space_id}
    end
  end

  defp posted_in(run) do
    case Repo.one(from(m in Message, where: m.id == ^run.report_message_id, select: m.space_id)) do
      nil -> nil
      space_id -> {:ok, space_id}
    end
  end

  defp insert(run) do
    with %Agent{} = agent <- Repo.one(from(a in Agent, where: a.id == ^run.agent_id)),
         %Job{} = job <- Repo.one(from(j in Job, where: j.id == ^run.job_id)),
         %Space{} = space <- space_for(run, agent) do
      insert(run, job, agent, space)
    else
      nil -> {:ok, nil}
    end
  end

  defp insert(run, job, agent, space) do
    with {:ok, system} <- system_participant(space.id),
         {:ok, message} <-
           Chat.post_message(
             %{
               space_id: space.id,
               participant_id: system.id,
               content_type: "system",
               content: text(run, job, agent.name),
               metadata: %{"kind" => @kind, "run_id" => run.id, "status" => run.status}
             },
             route: :none,
             id: run.report_message_id
           ) do
      {:ok, message.space_id}
    else
      {:error, reason} -> posted_in(run) || {:error, reason}
    end
  end

  @doc """
  What the report `message` is about: the run, its job and the agent's name.
  Nil when the run is gone, and for a message that is not the run's own
  report, whatever its metadata says.
  """
  @spec read(map()) :: {Run.t(), Job.t(), String.t()} | nil
  def read(%{id: id, metadata: %{"kind" => @kind, "run_id" => run_id}}) do
    if Platform.UUID.valid?(id) and Platform.UUID.valid?(run_id) do
      Repo.one(
        from(r in Run,
          join: j in Job,
          on: j.id == r.job_id,
          join: a in Agent,
          on: a.id == r.agent_id,
          where: r.id == ^run_id and r.report_message_id == ^id,
          select: {r, j, a.name}
        )
      )
    end
  end

  def read(_message), do: nil

  defp space_for(run, agent) do
    space = run.space_id && Chat.get_space(run.space_id)
    if live?(space), do: space, else: owner_dm(agent)
  end

  defp live?(%Space{archived_at: nil, deletion_scheduled_at: nil}), do: true
  defp live?(_space), do: false

  defp owner_dm(agent) do
    with %AgentRuntime{owner_user_id: owner_id} when is_binary(owner_id) <-
           Platform.Federation.get_runtime_for_agent(agent),
         %Space{} = dm <- Chat.get_agent_dm(owner_id, agent.id),
         true <- live?(dm) do
      dm
    else
      _ -> nil
    end
  end

  # Two first reports in one space can race on its system participant; the
  # loser finds the winner's row.
  defp system_participant(space_id) do
    with {:error, _reason} <- ExecutionSpace.ensure_system_participant(space_id),
         do: ExecutionSpace.ensure_system_participant(space_id)
  end

  @doc """
  The whole report as text: the outcome and the job, when it was due and what
  happened, why, what else applies, and what the run produced.
  """
  @spec text(Run.t(), Job.t(), String.t()) :: String.t()
  def text(run, job, name) do
    ([
       "#{Words.label(run.status)} · #{run.job_name}",
       Words.due_line(run, job, name),
       Words.reason(run, name)
     ] ++
       Words.extra_lines(run, job, name) ++
       [summary(run), output(run), check(run, name)])
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp summary(%Run{summary: summary}) when is_binary(summary) do
    if String.trim(summary) != "", do: String.trim(summary)
  end

  defp summary(_run), do: nil

  defp output(run) do
    case links(run) do
      [] ->
        nil

      links ->
        "#{Words.ui(:output)}: " <>
          Enum.map_join(links, ", ", fn {name, url} ->
            "[#{String.replace(name, ["[", "]", "\n"], " ")}](#{url})"
          end)
    end
  end

  @doc "Name and address of what the run made: what the agent and core both saw."
  @spec links(Run.t()) :: [{String.t(), String.t()}]
  def links(%Run{artifacts: artifacts}) do
    for %{"problem" => nil, "name" => name} = artifact <- artifacts || [],
        do: {name, url(artifact)}
  end

  defp url(%{"kind" => "canvas", "id" => id}), do: "/canvases/#{id}"
  defp url(%{"kind" => "file", "id" => id}), do: "/chat/attachments/#{id}"

  defp check(run, name) do
    case Words.check_lines(run, name) do
      [] -> nil
      lines -> "#{Words.ui(:check)}: " <> Enum.join(lines, "\n")
    end
  end
end

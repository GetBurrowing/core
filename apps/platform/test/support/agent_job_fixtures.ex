defmodule Platform.AgentJobFixtures do
  @moduledoc "An agent with an owner, a channel it is in, and timed jobs (task 01a2a5fc)."

  import Platform.InsightFixtures, only: [person!: 1]

  alias Platform.Access.Scope
  alias Platform.{AgentJobs, Chat, Repo}
  alias Platform.Agents.Agent

  @doc "`%{agent, owner, scope, runtime, space}`: `scope` is the owner's."
  def agent_with_space!(attrs \\ %{}) do
    owner = person!("member")
    agent = agent!(attrs)
    runtime = Platform.RuntimeProfileFixtures.runtime!(owner.id, ["space"], %{agent_id: agent.id})

    agent =
      agent
      |> Ecto.Changeset.change(runtime_type: "external", runtime_id: runtime.id)
      |> Repo.update!()

    space = channel!()
    join!(space, agent)
    %{agent: agent, owner: owner, scope: Scope.for_user(owner), runtime: runtime, space: space}
  end

  def agent!(attrs \\ %{}) do
    n = System.unique_integer([:positive])

    Repo.insert!(struct!(%Agent{slug: "timed-#{n}", name: "Timed #{n}", status: "active"}, attrs))
  end

  def channel!(attrs \\ %{}) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(
        Map.merge(%{name: "Timed #{n}", slug: "timed-#{n}", kind: "channel"}, attrs)
      )

    space
  end

  def join!(space, agent) do
    {:ok, participant} = Chat.add_agent_participant(space.id, agent)
    participant
  end

  def job_attrs(space, attrs \\ %{}) do
    Map.merge(
      %{
        name: "Job #{System.unique_integer([:positive])}",
        instructions: "Write the report.",
        schedule: "0 2 * * *",
        time_zone: "Etc/UTC",
        check_text: "The report names a source.",
        space_id: space.id
      },
      Map.new(attrs)
    )
  end

  @doc "The agent's runtime is connected, until the test ends."
  def online!(%{runtime: runtime}) do
    :ok = Platform.Federation.RuntimePresence.track(runtime.runtime_id)

    ExUnit.Callbacks.on_exit(fn ->
      Platform.Federation.RuntimePresence.untrack(runtime.runtime_id)
    end)
  end

  def offline!(%{runtime: runtime}),
    do: Platform.Federation.RuntimePresence.untrack(runtime.runtime_id)

  @doc "What a tool call of the agent's runtime carries."
  def tool_context(%{agent: agent, runtime: runtime}),
    do: %{agent_id: agent.id, runtime_id: runtime.runtime_id}

  def job!(%{agent: agent, space: space}, attrs, now) do
    {:ok, job} =
      AgentJobs.create({:agent, agent.id}, agent.id, job_attrs(space, attrs), now: now)

    job
  end
end

defmodule Platform.AgentCapabilityFixtures do
  @moduledoc """
  Fixtures for the agent-capability predicate
  (`Platform.Meetings.AgentCapabilities`, task 01a23353 stage 1).

  The predicate's table test (`Platform.Meetings.AgentCapabilitiesTest`)
  builds every row through these helpers, and the callers that move onto
  the predicate in later stages build their fixtures through the same
  helpers, so what each kind of agent answers is pinned in one table.

  Every helper inserts real rows (agents, agent_runtimes) and, for an
  online runtime, tracks it in `RuntimePresence` with an `on_exit` untrack.
  Call them from a non-async test: presence and the credentials file are
  process-global.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Federation.RuntimePresence
  alias Platform.Meetings
  alias Platform.Meetings.{SenderSeed, VoiceFrontDoor}
  alias Platform.Repo

  import Ecto.Query, only: [from: 2]

  @doc "Starts `RuntimePresence` for the test if the app has not."
  def ensure_presence! do
    pid = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), pid)
    :ok
  end

  @doc """
  Points the model-credentials file at `dir`: `:present` writes a token so
  `CodexAuth.credentials/0` succeeds, `:absent` points at a missing file.
  The previous setting is restored on exit.
  """
  def put_credentials!(dir, presence) when presence in [:present, :absent] do
    previous = Application.fetch_env(:platform, :codex_auth_file)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, :codex_auth_file, value)
        :error -> Application.delete_env(:platform, :codex_auth_file)
      end
    end)

    path =
      case presence do
        :present ->
          path = Path.join(dir, "auth.json")
          File.write!(path, Jason.encode!(%{"tokens" => %{"access_token" => "test-only"}}))
          path

        :absent ->
          Path.join(dir, "absent.json")
      end

    Application.put_env(:platform, :codex_auth_file, path)
    :ok
  end

  @doc "A plain user to own runtimes."
  def capability_user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Capability User",
      email: "capability-#{n}@example.com",
      oidc_sub: "oidc-capability-#{n}"
    })
  end

  @doc """
  An agent with an external runtime (its brain).

  Options:
    * `:online` (default true) - track the runtime in presence;
    * `:features` - `client_info.features` the runtime declared, or nil
      (default) for a runtime that never declared any;
    * `:harness` - e.g. `"openai_compatible"`, default nil;
    * `:never_connected` (default false) - leave `last_connected_at` nil, a
      runtime provisioned but never started; otherwise it has connected
      before, so an offline one is `:runtime_offline`;
    * `:name` - display name.
  """
  def external_agent!(opts \\ []) do
    n = System.unique_integer([:positive])
    owner = Keyword.get_lazy(opts, :owner, &capability_user!/0)

    metadata =
      case Keyword.get(opts, :features) do
        nil -> %{}
        features when is_list(features) -> %{"client_info" => %{"features" => features}}
      end

    runtime =
      Repo.insert!(%AgentRuntime{
        owner_user_id: owner.id,
        status: "active",
        runtime_id: "rt-capability-#{n}",
        display_name: "capability-rt",
        metadata: metadata,
        harness: Keyword.get(opts, :harness),
        last_connected_at:
          if(Keyword.get(opts, :never_connected, false), do: nil, else: DateTime.utc_now())
      })

    if Keyword.get(opts, :online, true) do
      RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
    end

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "capability-agent-#{n}",
        name: Keyword.get(opts, :name, "Capability Agent #{n}"),
        status: "active",
        max_concurrent: 1,
        sandbox_mode: "off",
        runtime_type: "external",
        runtime_id: runtime.id
      })
      |> Repo.insert!()

    Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))
    Repo.reload!(agent)
  end

  @doc "The voice feature a runtime declares to be offered a call seat."
  def voice_features, do: [Meetings.voice_feature()]

  @doc "A built-in agent with no runtime: answers only with model credentials."
  def built_in_agent!(opts \\ []) do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{
      slug: "capability-built-in-#{n}",
      name: Keyword.get(opts, :name, "Built-in Agent #{n}"),
      status: "active",
      kind: "native",
      runtime_type: "built_in"
    })
    |> Repo.insert!()
  end

  @doc "The seeded meetings sender agent."
  def sender_agent! do
    {:ok, agent} = SenderSeed.ensure!()
    agent
  end

  @doc """
  The front-door agent. A migration seeds it on every database, so it is
  read, and only inserted when absent.
  """
  def front_door_agent! do
    slug = VoiceFrontDoor.slug()

    case Repo.one(from(a in Agent, where: a.slug == ^slug, limit: 1)) do
      %Agent{} = agent ->
        agent

      nil ->
        %Agent{}
        |> Agent.changeset(%{
          slug: slug,
          name: "Burrow",
          status: "active",
          kind: "native",
          runtime_type: "built_in"
        })
        |> Repo.insert!()
    end
  end
end

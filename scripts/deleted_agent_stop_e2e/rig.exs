# The core side of scripts/deleted-agent-stop-e2e.sh (task 01a29e24).
#
#   boot                  start core's dev server and stay up
#   create NAME           a hosted agent through NativeAgents.create, started; prints its id
#   delete ID             the Control Center's delete, AgentData.delete_agent/1; prints its ms
#   observed ID           what the agent host last reported
#   joined                when the connected host joined, in ms, or "none"
#   records [ID]          rows in deleted_agents, all or one agent's
#
# `boot` runs as the Erlang node `core`; the other verbs are a second, short
# node that calls it. It uses only functions main also has, so core can be main.
[verb | args] = System.argv()

unless verb == "boot" do
  {:ok, host} = :inet.gethostname()
  IO.puts(:erpc.call(:"core@#{host}", Rig, :run, [String.to_atom(verb), args], 60_000))
  System.halt(0)
end

if Mix.env() != :dev, do: raise("dev only")

defmodule Rig do
  @moduledoc false
  alias Platform.AgentHost
  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Repo

  # Log to core's own output. The caller's would get it otherwise.
  def run(verb, args) do
    Process.group_leader(self(), Process.whereis(:user))
    apply(__MODULE__, verb, args)
  end

  def create(name) do
    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%Platform.Accounts.User{
        email: "rig-#{System.os_time()}-#{n}@example.com",
        name: "Rig owner",
        oidc_sub: "rig-#{System.os_time()}-#{n}"
      })

    {:ok, agent, _runtime} = NativeAgents.create(owner.id, %{name: name, harness: "claude_code"})
    :ok = AgentHost.start_agent(agent)
    agent.id
  end

  def delete(id) do
    agent = Repo.get!(Agent, id)
    {us, :ok} = :timer.tc(PlatformWeb.ControlCenter.AgentData, :delete_agent, [agent])
    nil = Repo.get(Agent, id)
    div(us, 1000)
  end

  def observed(id) do
    case AgentHost.status(id) do
      %{state: state} -> state
      nil -> "none"
    end
  end

  def joined do
    case AgentHost.host() do
      %{connected_at: at} -> DateTime.to_unix(at, :millisecond)
      _ -> "none"
    end
  end

  def records, do: hd(hd(Repo.query!("SELECT count(*) FROM deleted_agents").rows))

  def records(id) do
    {:ok, raw} = Ecto.UUID.dump(id)
    hd(hd(Repo.query!("SELECT count(*) FROM deleted_agents WHERE agent_id = $1", [raw]).rows))
  end

  # Every command the reconciler sends the host, as "<ms> <event> <agent id>".
  # The payload is not written: a start carries the agent's token.
  def write_commands(file) do
    receive do
      {:trace, _pid, :call, {_module, :push, [_host, event, payload]}} ->
        IO.puts(file, "#{System.os_time(:millisecond)} #{event} #{payload["agent_id"]}")
    end

    write_commands(file)
  end
end

# Set before core starts, so the first command after a restart is seen too.
{:module, reconciler} = Code.ensure_loaded(Platform.AgentHost.Reconciler)
file = File.open!("/rig/commands.log", [:append])
tracer = spawn(fn -> Rig.write_commands(file) end)
1 = :erlang.trace_pattern({reconciler, :push, 3}, true, [:local])
:erlang.trace(:new_processes, true, [:call, {:tracer, tracer}])

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(Application.get_env(:platform, PlatformWeb.Endpoint),
    server: true,
    watchers: [],
    code_reloader: false
  )
)

{:ok, _} = Application.ensure_all_started(:platform)
IO.puts("RIG core is up")

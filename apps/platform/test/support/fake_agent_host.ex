defmodule Platform.FakeAgentHost do
  @moduledoc """
  A stand-in for the install's agent host (services/agent-host), for tests. It
  registers as the host with `Platform.AgentHost.Reconciler`, serves
  `agent.file_read` from a tmp directory (the agents' work dirs, one
  sub-directory per agent id) and reports `agent.state`.

  `agent.restart` with a ref (stage 4) is answered `agent.restarted` with the
  `:restart` option: `{outcome, before_tools | nil, after_tools | nil}`
  (default `{"ready", [], []}`).

  A stubbed Claude subscription login (task 01a1b365), the same stub the dev
  fake host runs (`Platform.AgentHost.FakeHost.claude_login_reply/3`): the
  one good code (`FakeHost.claude_login_code/0`) answers `ok` with
  `owner@example.com` / `max`, anything else `bad_code`. The `:claude_login`
  option or `set_claude_login/2` switches a good code to `:no_subscription`,
  or the host to answering nothing (`:timeout`).

  Starts (task 01a289c9): the fake records the agent ids it receives
  `agent.start` for, and `agent.restart` without a ref, which the real host
  treats as a start (services/agent-host host.ts). With the opt-in
  `require_start: true` option (or `set_require_start/2`), an
  `agent.claude_login_start` for an agent never started is answered
  `%{"result" => "failed"}` through `PlatformWeb.AgentHostChannel`, as the
  real host answers when the agent's user does not exist yet. Off by
  default. `started/1` lists the recorded ids.
  """
  use GenServer

  alias Platform.AgentHost.{FakeHost, Reconciler}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Report an agent's observed state, with any extra payload keys."
  def report(pid, agent_id, state, extra \\ %{}),
    do: GenServer.call(pid, {:report, agent_id, state, extra})

  @doc "Switch the stubbed Claude login: `:ok`, `:no_subscription` or `:timeout`."
  def set_claude_login(pid, mode), do: GenServer.call(pid, {:claude_login, mode})

  @doc "Switch whether a Claude login start needs the agent started first."
  def set_require_start(pid, on?) when is_boolean(on?),
    do: GenServer.call(pid, {:require_start, on?})

  @doc "The agent ids this fake host has been asked to start, in no order."
  def started(pid), do: GenServer.call(pid, :started)

  @impl true
  def init(opts) do
    :ok =
      Reconciler.host_joined(self(), %{"profile" => "contained", "features" => ["claude_login"]})

    {:ok,
     %{
       root: Keyword.get(opts, :root),
       restart: Keyword.get(opts, :restart, {"ready", [], []}),
       claude_login: Keyword.get(opts, :claude_login, :ok),
       require_start: Keyword.get(opts, :require_start, false),
       started: MapSet.new()
     }}
  end

  @impl true
  def handle_call({:claude_login, mode}, _from, s), do: {:reply, :ok, %{s | claude_login: mode}}

  def handle_call({:require_start, on?}, _from, s), do: {:reply, :ok, %{s | require_start: on?}}

  def handle_call(:started, _from, s), do: {:reply, MapSet.to_list(s.started), s}

  def handle_call({:report, agent_id, state, extra}, _from, s) do
    payload = Map.merge(%{"agent_id" => agent_id, "state" => state}, extra)
    {:reply, Reconciler.agent_state(self(), payload), s}
  end

  @impl true
  def handle_info(
        {:agent_host_push, "agent.file_read", %{"agent_id" => id, "key" => key, "ref" => ref}},
        s
      ) do
    payload =
      case File.read(Path.join([s.root, id, key])) do
        {:ok, bytes} ->
          %{
            "content" => bytes,
            "sha256" => :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
          }

        {:error, _} ->
          %{"error" => "not_found"}
      end

    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      Platform.AgentHost.file_topic(ref),
      {:agent_host_file, ref, payload}
    )

    {:noreply, s}
  end

  def handle_info({:agent_host_push, "agent.restart", %{"ref" => ref, "agent_id" => id}}, s)
      when is_binary(ref) do
    {outcome, before, after_tools} = s.restart

    snap = fn
      nil -> nil
      tools -> %{"servers" => [], "tools" => tools}
    end

    # Through the real channel handler's sanitising, as the host's reply would be.
    PlatformWeb.AgentHostChannel.handle_in(
      "agent.restarted",
      %{
        "ref" => ref,
        "agent_id" => id,
        "outcome" => outcome,
        "before" => snap.(before),
        "after" => snap.(after_tools)
      },
      %Phoenix.Socket{}
    )

    {:noreply, s}
  end

  def handle_info({:agent_host_push, event, %{"agent_id" => id} = payload}, s)
      when event == "agent.start" or
             (event == "agent.restart" and not is_map_key(payload, "ref")) do
    {:noreply, %{s | started: MapSet.put(s.started, id)}}
  end

  def handle_info({:agent_host_push, event, %{"agent_id" => id, "ref" => ref} = payload}, s)
      when event in ["agent.claude_login_start", "agent.claude_login_code", "agent.claude_logout"] do
    reply =
      if event == "agent.claude_login_start" and s.require_start and
           not MapSet.member?(s.started, id),
         do: %{"result" => "failed"},
         else: FakeHost.claude_login_reply(event, payload, s.claude_login)

    case reply do
      nil ->
        :ok

      reply ->
        PlatformWeb.AgentHostChannel.handle_in(
          "agent.claude_login",
          Map.merge(%{"ref" => ref, "agent_id" => id}, reply),
          %Phoenix.Socket{}
        )
    end

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}
end

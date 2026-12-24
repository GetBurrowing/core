# The core side of scripts/agent-sign-in-e2e.sh (task 01a29d2c): core's dev
# server, and a control port driver.ts sends one command at a time to. Every
# command calls what the app itself calls. It answers ids, states and notices,
# never a token or an env.
if Mix.env() != :dev, do: raise("dev only")

defmodule Rig.Cloud do
  @moduledoc "Burrow Cloud, as far as creating a credits agent needs it."
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    body =
      case List.last(conn.path_info) do
        "models" ->
          %{
            default_model: "claude-sonnet-5-5",
            models: [
              %{
                provider: "anthropic",
                provider_label: "Anthropic",
                wire: "anthropic_messages",
                model: "claude-sonnet-5-5",
                label: "Stub",
                good_for: "Tests",
                is_default: true,
                price_per_million_micros: %{input_token: "1000000", output_token: "1000000"}
              }
            ]
          }

        "balance" ->
          %{used_pct: 0, monthly_limit_millicredits: 50_000}

        _ ->
          %{}
      end

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end
end

defmodule Rig.Record do
  @moduledoc "Every state core recorded for every agent, and who is shown as thinking or busy."
  use GenServer
  alias Platform.AgentHost.State

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def history(id), do: GenServer.call(__MODULE__, {:history, id})
  def watch_space(id), do: GenServer.call(__MODULE__, {:space, id})
  def shown(id), do: GenServer.call(__MODULE__, {:shown, id})

  @impl true
  def init(_) do
    :timer.send_interval(100, :look)
    {:ok, %{agents: %{}, spaces: MapSet.new(), shown: %{}}}
  end

  @impl true
  def handle_info(:look, state) do
    now = System.os_time(:millisecond)

    agents =
      Enum.reduce(State.all(), state.agents, fn {id, entry}, acc ->
        seen = {to_string(entry.state), entry.detail}

        case acc[id] do
          [%{seen: ^seen} | _] -> acc
          list -> Map.put(acc, id, [%{seen: seen, at: now} | list || []])
        end
      end)

    {:noreply, %{state | agents: agents}}
  end

  def handle_info({:agent_typing, %{space_id: s, participant_id: p, typing: on}}, state),
    do: {:noreply, put_in(state, [:shown, {s, p, "thinking"}], on)}

  def handle_info({:agent_busy, %{space_id: s, participant_id: p, busy: busy}}, state),
    do: {:noreply, put_in(state, [:shown, {s, p, "busy"}], busy != nil)}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call({:history, id}, _from, state) do
    list =
      for %{seen: {s, d}, at: at} <- Enum.reverse(state.agents[id] || []),
          do: %{state: s, detail: d, at: at}

    {:reply, list, state}
  end

  def handle_call({:space, id}, _from, state) do
    unless id in state.spaces, do: Platform.Chat.PubSub.subscribe(id)
    {:reply, :ok, %{state | spaces: MapSet.put(state.spaces, id)}}
  end

  def handle_call({:shown, id}, _from, state),
    do: {:reply, for({{^id, _, what}, true} <- state.shown, do: what), state}
end

defmodule Rig do
  import Ecto.Query
  alias Platform.{AgentHost, Chat, Repo}
  alias Platform.Agents.{Agent, NativeAgents, NativeLogin}
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}

  def run("ready", _), do: %{ok: true, host: AgentHost.connected?()}

  def run("person", [name, role]) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "rig-#{n}@example.com",
        name: name,
        oidc_sub: "rig-#{System.os_time()}-#{n}"
      })

    org = Platform.Tenancy.get_root_org()

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{user_id: user.id, org_id: org.id, role: role})
    |> Repo.insert!()

    %{id: user.id}
  end

  def run("agent", [owner, name, kind]) do
    attrs =
      if kind == "credits",
        do: %{name: name, usage: :metered, model: "claude-sonnet-5-5"},
        else: %{name: name, harness: "claude_code"}

    {:ok, agent, _runtime} =
      NativeAgents.create(owner, attrs, actor: owner, path: "control_center")

    %{id: agent.id, name: agent.name, credits: NativeLogin.metered?(agent)}
  end

  def run("start", [id]), do: %{ok: AgentHost.start_agent(agent(id)) == :ok}
  def run("stop", [id]), do: %{ok: AgentHost.stop_agent(agent(id)) == :ok}
  def run("restart", [id]), do: %{ok: AgentHost.restart_agent(agent(id)) == :ok}

  # Burrow's own sign-in, both halves from this one process, as the owner's
  # screen makes them. The stub takes any code. The URL goes nowhere, not even
  # into an error: nothing here matches on it.
  def run("sign_in", [id, person]) do
    with {:ok, _url} <- AgentHost.claude_login_start(person, agent(id)),
         {:ok, code} <- Platform.AgentHost.LoginCode.new("stubcode#stubstate"),
         {:ok, %{plan: plan}} <- AgentHost.claude_login_submit(person, agent(id), code) do
      %{ok: true, plan: plan}
    else
      {:error, reason} -> %{ok: false, reason: inspect(reason)}
    end
  end

  # What the reconciler's send_start/4 pushes, with NativeLogin's own env for a
  # credits agent; only the endpoint is another one, which answers 401.
  def run("start_credits", [id, base_url]) do
    agent = agent(id)
    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    runtime = NativeAgents.get_managed_runtime(agent)
    {:ok, runtime, token} = Platform.Federation.generate_runtime_token(runtime)
    env = NativeLogin.start_env(agent)

    true =
      Map.has_key?(env, "ANTHROPIC_API_KEY") and not Map.has_key?(env, "ANTHROPIC_AUTH_TOKEN")

    %{host: %{pid: host}} = :sys.get_state(Platform.AgentHost.Reconciler)

    send(
      host,
      {:agent_host_push, "agent.start",
       %{
         "agent_id" => agent.id,
         "runtime_id" => runtime.runtime_id,
         "runtime_token" => token,
         "harness" => runtime.harness,
         "core_url" => AgentHost.core_url(),
         "env" => %{env | "ANTHROPIC_BASE_URL" => base_url},
         "files" => NativeAgents.start_files(agent),
         "force_keys" => []
       }}
    )

    %{ok: true}
  end

  def run("history", [id]), do: %{list: Rig.Record.history(id)}

  def run("watchdog", [seconds]) do
    Application.put_env(:platform, :native_reply_watchdog_ms, seconds * 1000)
    %{ok: true}
  end

  def run("dm", [person, agent, text]) do
    {:ok, space} = Chat.find_or_create_dm(person, "agent", agent)
    Rig.Record.watch_space(space.id)
    {:ok, space, message} = Chat.post_to_agent_dm(person, agent, text)
    :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)
    %{space: space.id, id: message.id}
  end

  def run("space", [space, agent]) do
    people = space |> Chat.list_participants() |> Map.new(&{&1.id, &1})
    all = Repo.all(from(m in Message, where: m.space_id == ^space, order_by: m.id))

    %{
      notices:
        for(
          m <- all,
          ReplyFailure.notice?(m),
          do: %{of: m.metadata["message_id"], text: m.content}
        ),
      replies:
        for(
          m <- all,
          not ReplyFailure.notice?(m),
          p = people[m.participant_id],
          p != nil and p.participant_type == "agent" and p.participant_id == agent,
          do: m.content
        ),
      shown: Rig.Record.shown(space)
    }
  end

  def run("admin_notices", [agent]) do
    alias Platform.AgentHost.SignInNotices, as: N

    %{
      admins:
        Enum.count(
          Platform.Accounts.install_admins(),
          &Platform.Inbox.active_source_row?(&1.id, N.source_type(), agent)
        )
    }
  end

  defp agent(id), do: Repo.get!(Agent, id)
end

defmodule Rig.Port do
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    {:ok, raw, conn} = read_body(conn)
    [command | args] = Jason.decode!(raw)

    {status, body} =
      try do
        {200, Rig.run(command, args)}
      rescue
        error ->
          IO.puts("RIG #{command} failed: " <> Exception.format(:error, error, __STACKTRACE__))
          {500, %{error: inspect(error.__struct__)}}
      catch
        :exit, reason ->
          IO.puts("RIG #{command} exited: " <> Exception.format_exit(reason))
          {500, %{error: "exit"}}
      end

    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end

config = Application.get_env(:platform, PlatformWeb.Endpoint)

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(config, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:platform)
{:ok, _} = Bandit.start_link(plug: Rig.Cloud, ip: {127, 0, 0, 1}, port: 4999)

Application.put_env(:platform, :burrow_cloud_link,
  url: "http://127.0.0.1:4999",
  token: "blt_unused"
)

{:ok, {:stored, _}} =
  Platform.Hosting.GatewayRoute.apply_link(%{
    agent_credits: true,
    gateway: %{
      base_url: "http://127.0.0.1:4999/api/gateway/v1",
      token: "bgw_stub_" <> String.duplicate("0", 32)
    }
  })

{:ok, _} = Rig.Record.start_link(nil)
{:ok, _} = Bandit.start_link(plug: Rig.Port, ip: {0, 0, 0, 0}, port: 4998)
IO.puts("RIG ready")
Process.sleep(:infinity)

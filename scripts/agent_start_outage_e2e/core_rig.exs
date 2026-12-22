# Core's side of scripts/agent-start-outage-e2e.sh (task 01a29e5b): core's dev
# server, and a control port driver.ts sends one command at a time to. Every
# command calls what the app itself calls. It answers ids, states and counts,
# never a token or an env. It runs again at every restart of core, on the same
# database.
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
            default_model: "gpt-5.5",
            models: [
              %{
                provider: "openai",
                provider_label: "OpenAI",
                wire: "openai_responses",
                model: "gpt-5.5",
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
  @moduledoc "Every state core recorded for every agent since it started."
  use GenServer
  alias Platform.AgentHost.State

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def history(id), do: GenServer.call(__MODULE__, {:history, id})

  @impl true
  def init(_) do
    :timer.send_interval(100, :look)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:look, seen) do
    now = System.os_time(:millisecond)

    {:noreply,
     Enum.reduce(State.all(), seen, fn {id, entry}, acc ->
       now_is = {to_string(entry.state), entry.detail}

       case acc[id] do
         [%{is: ^now_is} | _] -> acc
         list -> Map.put(acc, id, [%{is: now_is, at: now} | list || []])
       end
     end)}
  end

  @impl true
  def handle_call({:history, id}, _from, seen) do
    list =
      for %{is: {s, d}, at: at} <- Enum.reverse(seen[id] || []),
          do: %{state: s, detail: d, at: at}

    {:reply, list, seen}
  end
end

defmodule Rig do
  import Ecto.Query
  alias Platform.{AgentHost, Chat, Repo}
  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents, NativeLogin}
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}

  def run("ready", _), do: %{ok: true, host: AgentHost.connected?()}

  # The user /dev/login?as=rig signs in, as an install admin.
  def run("person", _) do
    Req.get!("http://localhost:4000/dev/login?as=rig", redirect: false)
    user = Repo.get_by!(Platform.Accounts.User, email: "rig@localhost")
    org = Platform.Tenancy.get_root_org()

    unless Platform.Tenancy.root_admin?(user) do
      Repo.delete_all(
        from(m in Platform.Tenancy.OrgMembership,
          where: m.user_id == ^user.id and m.org_id == ^org.id
        )
      )

      %Platform.Tenancy.OrgMembership{}
      |> Platform.Tenancy.OrgMembership.changeset(%{
        user_id: user.id,
        org_id: org.id,
        role: "admin"
      })
      |> Repo.insert!()
    end

    %{id: user.id}
  end

  def run("agent", [owner, name, kind]) do
    attrs =
      case kind do
        "claude" -> %{name: name, harness: "claude_code"}
        "codex" -> %{name: name, usage: :metered, model: "gpt-5.5"}
        "pi" -> %{name: name, harness: "openai_compatible"}
      end

    {:ok, agent, _runtime} =
      NativeAgents.create(owner, attrs, actor: owner, path: "control_center")

    case kind do
      "claude" ->
        :ok = NativeLogin.put_api_key(owner, agent, "sk-ant-api03-" <> String.duplicate("rig0", 23))

      "pi" ->
        {:ok, _} =
          NativeAgents.set_endpoint(agent, %{
            "base_url" => "http://models:4912/v1",
            "model" => "stub-model"
          })

        :ok = NativeLogin.put_endpoint_key(owner, agent, "sk-rig-" <> String.duplicate("0", 40))

      _ ->
        :ok
    end

    %{id: agent.id, slug: agent.slug, harness: NativeAgents.get_managed_runtime(agent).harness}
  end

  def run("start", [id]), do: %{ok: AgentHost.start_agent(agent(id)) == :ok}
  def run("stop", [id]), do: %{ok: AgentHost.stop_agent(agent(id)) == :ok}
  def run("restart", [id]), do: %{ok: AgentHost.restart_agent(agent(id)) == :ok}
  def run("history", [id]), do: %{list: Rig.Record.history(id)}

  # From now on the token on the agent's host is one core does not know.
  def run("refuse", [id]) do
    hash = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    runtime = NativeAgents.get_managed_runtime(agent(id))

    {1, _} =
      Repo.update_all(from(r in AgentRuntime, where: r.id == ^runtime.id),
        set: [auth_token_hash: hash]
      )

    %{ok: true}
  end

  def run("dm", [person, agent, text]) do
    {:ok, space, message} = Chat.post_to_agent_dm(person, agent, text)
    :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)
    %{space: space.id, id: message.id}
  end

  def run("space", [space, agent]) do
    people = space |> Chat.list_participants() |> Map.new(&{&1.id, &1})
    all = Repo.all(from(m in Message, where: m.space_id == ^space, order_by: m.id))

    %{
      notices: Enum.count(all, &ReplyFailure.notice?/1),
      replies:
        for(
          m <- all,
          not ReplyFailure.notice?(m),
          p = people[m.participant_id],
          p != nil and p.participant_type == "agent" and p.participant_id == agent,
          do: m.content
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
      base_url: "http://models:4913/api/gateway/v1",
      token: "bgw_stub_" <> String.duplicate("0", 32)
    }
  })

{:ok, _} = Rig.Record.start_link(nil)
{:ok, _} = Bandit.start_link(plug: Rig.Port, ip: {0, 0, 0, 0}, port: 4998)
IO.puts("RIG ready")
Process.sleep(:infinity)

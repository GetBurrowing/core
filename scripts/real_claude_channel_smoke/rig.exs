# scripts/real_claude_channel_smoke/rig.exs (core task 01a290c5 stage 3)
#
# Evaluated ON the smoke's dev server node by scripts/real-claude-channel-smoke.sh
# (`elixir --sname ... --rpc-eval`), so every call runs in the server that
# holds the channel sockets and PubSub. `args` is `[command | rest]`. Results
# are printed as one line starting `RIG ` (JSON). NOTHING here prints a key,
# a runtime token or the env's values: `start` writes them to a 0600 file
# the host shim reads and deletes.
#
#   metered?                        -> {"metered": bool}   (the link has been applied)
#   setup <owner_email> <model>     -> {"agent_id", "space_id", "runtime_id"}
#                                       a metered agent created through
#                                       NativeAgents.create/3 with usage: :metered (the
#                                       control center's path) and the owner's DM with it
#   start <agent_id> <out> <env>    -> {"env_names": [...]}; <env> is `current`
#                                       (NativeLogin.start_env/1 as is) or `old_auth_token`
#                                       (the red control: the same key under
#                                       ANTHROPIC_AUTH_TOKEN, as before task 01a290c5)
#                                       or `no_tool_search` (the env as it was before
#                                       task 01a2951d: start_env/1 minus ENABLE_TOOL_SEARCH,
#                                       the tool_count / body size baseline)
#   post <space_id> <email> <text>  -> {"message_id"}
#   reply <space_id> <agent_id> <needle> -> {"found": bool, "message_id"}

alias Platform.Agents.{Agent, NativeAgents, NativeLogin}
alias Platform.Repo

rig = fn map -> IO.puts("RIG " <> Jason.encode!(map)) end

user_by_email = fn email ->
  Repo.get_by(Platform.Accounts.User, email: email) || raise "no user #{email}"
end

case args do
  ["metered?"] ->
    rig.(%{metered: Platform.Hosting.AgentUsage.metered_available?()})

  ["setup", email, model] ->
    user = user_by_email.(email)
    name = "Smoke Credits " <> String.slice(Ecto.UUID.generate(), 0, 6)

    {:ok, agent, runtime} =
      NativeAgents.create(user.id, %{name: name, usage: :metered, model: model},
        actor: user.id,
        path: "control_center"
      )

    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    {:ok, space} = Platform.Chat.find_or_create_dm(user.id, "agent", agent.id)
    rig.(%{agent_id: agent.id, space_id: space.id, runtime_id: runtime.runtime_id})

  ["start", agent_id, out, mode] when mode in ["current", "old_auth_token", "no_tool_search"] ->
    agent = Repo.get!(Agent, agent_id)
    runtime = NativeAgents.get_managed_runtime(agent)

    # What Platform.AgentHost.Reconciler's send_start/4 pushes as agent.start:
    # a fresh runtime token, the agent's start env, the core url.
    {:ok, updated, raw_token} = Platform.Federation.generate_runtime_token(runtime)
    PlatformWeb.Endpoint.broadcast("runtime:#{updated.runtime_id}", "disconnect", %{})
    env = NativeLogin.start_env(agent)

    env =
      case mode do
        "current" ->
          env

        "old_auth_token" ->
          {key, env} = Map.pop(env, "ANTHROPIC_API_KEY")
          Map.put(env, "ANTHROPIC_AUTH_TOKEN", key)

        "no_tool_search" ->
          Map.delete(env, "ENABLE_TOOL_SEARCH")
      end

    payload = %{
      "agent_id" => agent.id,
      "runtime_id" => updated.runtime_id,
      "runtime_token" => raw_token,
      "harness" => updated.harness,
      "core_url" => Platform.AgentHost.core_url(),
      "env" => env
    }

    File.write!(out, Jason.encode!(payload))
    File.chmod!(out, 0o600)
    rig.(%{env_names: env |> Map.keys() |> Enum.sort(), harness: updated.harness})

  ["post", space_id, email, text] ->
    user = user_by_email.(email)

    participant =
      Enum.find(Platform.Chat.list_participants(space_id), &(&1.participant_id == user.id)) ||
        raise "the owner is not in the DM"

    {:ok, message} =
      Platform.Chat.post_message(%{
        space_id: space_id,
        participant_id: participant.id,
        content_type: "text",
        content: text
      })

    rig.(%{message_id: message.id})

  ["reply", space_id, agent_id, needle] ->
    import Ecto.Query

    by_id = space_id |> Platform.Chat.list_participants() |> Map.new(&{&1.id, &1})

    # Straight from the table: a reply in a thread, or one list_messages/2
    # filters out, still counts as the agent's answer, and its shape is reported.
    hits =
      from(m in Platform.Chat.Message,
        where: m.space_id == ^space_id and like(m.content, ^"%#{needle}%"),
        order_by: [asc: m.id]
      )
      |> Repo.all()

    hit =
      Enum.find(hits, fn m ->
        p = Map.get(by_id, m.participant_id)
        p != nil and p.participant_type == "agent" and p.participant_id == agent_id
      end)

    rig.(%{
      found: hit != nil,
      message_id: hit && hit.id,
      in_thread: hit != nil and hit.thread_id != nil,
      log_only: hit != nil and hit.log_only,
      matches: length(hits)
    })
end

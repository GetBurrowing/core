# scripts/federation_rig/runtime.exs (task 01a2caea stage 3, ADR 0054
# "Permission requests and shared channels")
#
# Run on the install whose agent has a real channel client, after share.exs
# and members.exs: `federation-two-install-rig.sh rpc <a|b> runtime.exs`.
# Makes the agent `Rig Client` with a runtime of its own, through
# Federation.register_runtime/2, link_agent/2 and activate_runtime/1, and seats
# it in the shared channel and in two channels that are NOT shared, `rig-local-x`
# and `rig-local-y`, both with the member `Rig Person`.
#
# The runtime's token goes to a 0600 file in this container, which the rig's
# `client start` moves into a podman secret. It is never printed. Run again, the
# script keeps the agent and the channels and makes a new token.

alias Platform.Chat
alias Platform.Federation
alias Platform.Repo

runtime_id = "fed-rig-runtime"
[peer] = Platform.Federation.Peers.list_peers(status: "active")
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
person = Repo.get_by(Platform.Accounts.User, oidc_sub: "fed-rig-person")

agent =
  Repo.get_by(Platform.Agents.Agent, slug: "fed-rig-client") ||
    Repo.insert!(%Platform.Agents.Agent{
      slug: "fed-rig-client",
      name: "Rig Client",
      status: "active"
    })

runtime =
  case Federation.get_runtime_by_runtime_id(runtime_id) do
    nil ->
      {:ok, runtime} = Federation.register_runtime(person.id, %{runtime_id: runtime_id})
      {:ok, _agent} = Federation.link_agent(runtime, agent)
      Federation.get_runtime_by_runtime_id(runtime_id)

    runtime ->
      runtime
  end

{:ok, _runtime, token} = Federation.activate_runtime(runtime)
token_file = "/tmp/fed-rig-runtime-token"
File.touch!(token_file)
File.chmod!(token_file, 0o600)
File.write!(token_file, token)

# One org for both: only then does a message in one get the "Recently,
# elsewhere" block about the other.
%{id: org_id} = Platform.Tenancy.get_root_org()

channel = fn slug ->
  Repo.get_by(Platform.Chat.Space, slug: slug) ||
    elem(Chat.create_space(%{name: slug, slug: slug, kind: "channel", org_id: org_id}), 1)
end

seat = fn space_id ->
  {:ok, _entry} = Chat.add_space_agent(space_id, agent.id, role: "member")

  unless Enum.any?(Chat.list_participants(space_id), &(&1.participant_id == person.id)) do
    {:ok, _participant} =
      Chat.add_participant(space_id, %{
        participant_type: "user",
        participant_id: person.id,
        display_name: "Rig Person",
        joined_at: DateTime.utc_now()
      })
  end

  space_id
end

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "runtime",
      agent_id: agent.id,
      runtime_id: runtime_id,
      shared: seat.(shared.local_space_id),
      x: seat.(channel.("rig-local-x").id),
      y: seat.(channel.("rig-local-y").id)
    })
)

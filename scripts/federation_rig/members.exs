# scripts/federation_rig/members.exs (task 01a2b37e stage 5, ADR 0054
# "Mentions between installs")
#
# Run on either install after share.exs: `federation-two-install-rig.sh rpc
# <a|b> members.exs`. Seats in the shared channel, with the public Chat
# functions and only once: `Rig Admin` (channel admin), `Rig Person`, two
# people both called `Rig Twin`, and the agents `Rig Helper` and
# `Rig Listener`, both on the roster. `Rig Stranger` (a person) and
# `Rig Outsider` (an agent) exist on the install and are NOT in the channel.
# Makes `Rig Listener` the channel's listening agent.
#
# It also installs the stub every built-in agent of this node answers with: no
# model, no credential. The reply goes through AgentResponder's normal path
# (`persist_reply`) and states what the prompt held. It lives in the node's
# memory, so run this script again after a restart.

defmodule FedRig.StubAgent do
  def chat(prompt, _opts) do
    wrapped = prompt =~ "EXTERNAL_UNTRUSTED_CONTENT"
    elsewhere = prompt =~ "Recently, elsewhere"
    {:ok, %{content: "stub answer: wrapped=#{wrapped} elsewhere=#{elsewhere}"}}
  end
end

Application.put_env(:platform, :chat_agent_module, FedRig.StubAgent)

alias Platform.Chat
alias Platform.Repo

[peer] = Platform.Federation.Peers.list_peers(status: "active")
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
space_id = shared.local_space_id

user = fn key, name ->
  sub = "fed-rig-#{key}"

  Repo.get_by(Platform.Accounts.User, oidc_sub: sub) ||
    Repo.insert!(%Platform.Accounts.User{
      oidc_sub: sub,
      email: "#{sub}@example.com",
      name: name
    })
end

agent = fn slug, name ->
  Repo.get_by(Platform.Agents.Agent, slug: slug) ||
    Repo.insert!(%Platform.Agents.Agent{
      slug: slug,
      name: name,
      status: "active",
      model_config: %{"primary" => "none/stub"}
    })
end

seated = fn principal_id ->
  Enum.find(Chat.list_participants(space_id), &(&1.participant_id == principal_id))
end

person = fn key, name, role ->
  %{id: id} = user.(key, name)

  participant =
    seated.(id) ||
      elem(
        Chat.add_participant(space_id, %{
          participant_type: "user",
          participant_id: id,
          display_name: name,
          role: role,
          joined_at: DateTime.utc_now()
        }),
        1
      )

  %{user_id: id, participant_id: participant.id}
end

helper = fn slug, name ->
  %{id: id} = agent.(slug, name)
  {:ok, _entry} = Chat.add_space_agent(space_id, id, role: "member")
  %{agent_id: id, participant_id: seated.(id).id}
end

listener = helper.("fed-rig-listener", "Rig Listener")
Platform.Chat.ActiveAgentStore.set_active(space_id, listener.participant_id)

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "members",
      space_id: space_id,
      admin: person.("admin", "Rig Admin", "admin"),
      person: person.("person", "Rig Person", "member"),
      twins: [
        person.("twin-1", "Rig Twin", "member"),
        person.("twin-2", "Rig Twin", "member")
      ],
      helper: helper.("fed-rig-helper", "Rig Helper"),
      listener: listener,
      not_in_channel: %{
        stranger: user.("stranger", "Rig Stranger").id,
        outsider: agent.("fed-rig-outsider", "Rig Outsider").id
      }
    })
)

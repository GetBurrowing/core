# scripts/federation_rig/mentions_set.exs (task 01a2b37e stage 5, ADR 0054)
#
# Run on either install after members.exs: `federation-two-install-rig.sh rpc
# <a|b> mentions_set.exs <off|people|people_and_agents>`. Changes THIS
# install's setting for mentions that come in from the peer, as the channel
# admin `Rig Admin`, through SharedSpaces.set_inbound_mentions/3. Prints the
# stored value and the audit rows of the setting so far.

[value] = args
[peer] = Platform.Federation.Peers.list_peers(status: "active")
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
space_id = shared.local_space_id

admin =
  Enum.find(
    Platform.Chat.list_participants(space_id, participant_type: "user"),
    &(&1.display_name == "Rig Admin")
  ) || raise "run members.exs first"

{:ok, updated} =
  Platform.Federation.Peers.SharedSpaces.set_inbound_mentions(
    admin.participant_id,
    space_id,
    value
  )

audit =
  Platform.Audit.list(
    event_type: "federation.shared_space.inbound_mentions_changed",
    resource_id: space_id
  )

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "mentions_set",
      inbound_mentions: updated.inbound_mentions,
      changes: Enum.map(audit, &[&1.metadata["from"], &1.metadata["to"]]),
      at: DateTime.utc_now()
    })
)

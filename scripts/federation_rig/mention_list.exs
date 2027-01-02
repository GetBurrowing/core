# scripts/federation_rig/mention_list.exs (task 01a2b37e stage 5, ADR 0054)
#
# Run on either install: `federation-two-install-rig.sh rpc <a|b>
# mention_list.exs`. Prints what the PEER last said about mentioning its
# members in the shared channel (`peer_mentions` is its setting, null when it
# never said), and the entries this install's composer would offer for a bare
# at-sign, from the same functions the web composer uses.

[peer] = Platform.Federation.Peers.list_peers()
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
space = Platform.Chat.get_space(shared.local_space_id)
seen = Platform.Federation.Peers.shared_channel(space, nil)

offered =
  if seen && seen.peer_members do
    PlatformWeb.ChatLive.MentionsHooks.build_suggestions("", %{},
      peer: %{install: seen.install, members: seen.peer_members, off?: seen.peer_off?}
    )
  else
    []
  end

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "mention_list",
      share_status: shared.status,
      peer_mentions: shared.peer_inbound_mentions,
      received_at: shared.peer_mentionables_at,
      members: Enum.map(shared.peer_mentionables, &Map.take(&1, ["name", "kind"])),
      member_keys: shared.peer_mentionables |> Enum.flat_map(&Map.keys/1) |> Enum.uniq(),
      composer: for(s <- offered, s.name != "here", do: s.name)
    })
)

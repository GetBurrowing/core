# scripts/federation_rig/outcome.exs (task 01a2b37e stage 5, ADR 0054)
#
# Run on either install: `federation-two-install-rig.sh rpc <a|b> outcome.exs
# [text]`. For every message in the shared channel (or those whose text holds
# [text]) one line: who was given a `chat_mention` inbox row for it and whom
# the router decided to reach, by display name, read from the inbox and from
# the `chat.attention.routed` audit rows. "Nothing happened" is therefore an
# empty list, not a missing line. The last line is the channel: participants,
# the listening agent and this install's setting.

filter = List.first(args) || ""
[peer] = Platform.Federation.Peers.list_peers()
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
space_id = shared.local_space_id
participants = Platform.Chat.list_participants(space_id)
names = Map.new(participants, &{&1.id, &1.display_name})

inbox =
  for p <- participants,
      p.participant_type == "user",
      item <- Platform.Inbox.list_unread_for_user(p.participant_id, kind: "chat_mention"),
      do: {item.source_id, %{to: p.display_name, title: item.title}}

decisions =
  for e <-
        Platform.Audit.list(
          event_type: "chat.attention.routed",
          resource_id: space_id,
          limit: 1_000
        ),
      do: {e.metadata["message_id"], e.metadata}

for m <- Platform.Chat.list_messages(space_id, limit: 200, order: :asc),
    text = Platform.Chat.human_content(m) || "",
    text =~ filter do
  IO.puts(
    "RIG " <>
      Jason.encode!(%{
        message_id: m.id,
        author: m.author_display_name,
        author_type: m.author_participant_type,
        from_peer: (m.metadata || %{})["source"] == "federation_inbound",
        text: String.slice(text, 0, 90),
        inbox: for({id, row} <- inbox, id == m.id, do: row),
        decisions:
          for(
            {id, d} <- decisions,
            id == m.id,
            do: "#{d["reason"]} #{names[d["recipient_id"]] || d["recipient_id"]}"
          )
      })
  )
end

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "outcome",
      # An install from before the setting existed has none.
      inbound_mentions: Map.get(shared, :inbound_mentions, "no such setting"),
      listening: names[Platform.Chat.ActiveAgentStore.get_active(space_id)],
      participants: Enum.map(participants, &"#{&1.participant_type} #{&1.display_name}"),
      at: DateTime.utc_now()
    })
)

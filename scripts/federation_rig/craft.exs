# scripts/federation_rig/craft.exs (task 01a2b37e stage 5, ADR 0054)
#
# Run on the sending install: `federation-two-install-rig.sh rpc <a|b>
# craft.exs <case> [args]`. Sends correctly signed envelopes the normal sender
# never would, straight through Envelope.build/4 and Client.send_envelope/3:
#
#   outside                names a person and an agent who are not in the channel
#   fields <user> <part>   adds peer_mentions, inbound_mentions and an author
#                          whose id is a local admin's of the receiver
#   no_kind                seven messages naming Rig Helper, author kind left out
#   agent_kind             names Rig Person and Rig Helper, author kind `agent`
#   twice                  the same message id twice
#   twins                  a name two members share, beside Rig Person
#
# Prints, per envelope, the text's tag and what the peer answered.

[craft | rest] = args
[peer] = Platform.Federation.Peers.list_peers(status: "active")
[shared | _] = Platform.Federation.Peers.SharedSpaces.list_for_peer(peer.id)
type = if shared.role == "owner", do: "message.replicate", else: "message.submit"

name = fn who -> "@" <> "[#{who} (via Rig)]" end
person = %{"id" => "rig-crafter", "name" => "Rig Crafter", "kind" => "person"}

payload = fn tag, whom, overrides ->
  Map.merge(
    %{
      "space_id" => shared.remote_space_id,
      "message_id" => Platform.Types.UUIDv7.generate(),
      "author" => person,
      "content" => Enum.join(["craft #{tag}" | Enum.map(whom, name)], " "),
      "sent_at" => DateTime.to_iso8601(DateTime.utc_now())
    },
    overrides
  )
end

payloads =
  case {craft, rest} do
    {"outside", []} ->
      [payload.("outside", ["Rig Stranger", "Rig Outsider"], %{})]

    {"fields", [user_id, participant_id]} ->
      [
        payload.("fields", [], %{
          "author" => %{person | "id" => user_id},
          "author_user_id" => user_id,
          "peer_mentions" => [participant_id],
          "inbound_mentions" => "people_and_agents",
          "metadata" => %{"peer_mentions" => [participant_id]}
        })
      ]

    {"no_kind", []} ->
      for n <- 1..7 do
        payload.("no_kind #{n}", ["Rig Helper"], %{"author" => Map.delete(person, "kind")})
      end

    {"agent_kind", []} ->
      author = %{person | "kind" => "agent"}
      [payload.("agent_kind", ["Rig Person", "Rig Helper"], %{"author" => author})]

    {"twice", []} ->
      once = payload.("twice", ["Rig Person"], %{})
      [once, once]

    {"twins", []} ->
      [payload.("twins", ["Rig Twin", "Rig Person"], %{})]
  end

answers =
  for p <- payloads do
    {:ok, {raw, headers}} = Platform.Federation.Peers.Envelope.build(type, p, peer, [])

    case Platform.Federation.Peers.Client.send_envelope(peer, raw, headers) do
      {:ok, %{status: status, body: body}} ->
        %{status: status, result: body["result"], message_id: body["data"]["message_id"]}

      {:error, reason} ->
        %{error: inspect(reason)}
    end
  end

IO.puts("RIG " <> Jason.encode!(%{script: "craft", case: craft, answers: answers}))

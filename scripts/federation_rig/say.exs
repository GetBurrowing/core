# scripts/federation_rig/say.exs (task 01a2caea stage 3)
#
# `federation-two-install-rig.sh rpc <a|b> say.exs <space id> <text> [name]`.
# Posts <text> with Chat.post_message/2 in any channel of this install, as its
# participant called [name] (default `Rig Person`). post.exs knows only the
# first shared channel.
#
# Prints the message id, and for every attention frame the rig's runtime was
# sent for this message the fields a client chooses a space by.

[space_id, text | as] = args
name = List.first(as) || "Rig Person"
PlatformWeb.Endpoint.subscribe("runtime:fed-rig-runtime")

author =
  Enum.find(Platform.Chat.list_participants(space_id), &(&1.display_name == name)) ||
    raise "nobody in the channel is called #{name}"

{:ok, message} =
  Platform.Chat.post_message(%{
    space_id: space_id,
    participant_id: author.id,
    content_type: "text",
    content: text
  })

frames = fn frames, acc ->
  receive do
    %{event: "attention", payload: %{signal: %{message_id: id} = signal}} when id == message.id ->
      frames.(frames, [
        Map.take(signal, [:space_id, :space_shared, :from_other_install]) | acc
      ])

    _other ->
      frames.(frames, acc)
  after
    2_500 -> acc
  end
end

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "say",
      space_id: space_id,
      message_id: message.id,
      text: text,
      frames: frames.(frames, []),
      inserted_at: message.inserted_at
    })
)

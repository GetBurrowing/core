# scripts/federation_rig/find.exs (task 01a2caea stage 3)
#
# `federation-two-install-rig.sh rpc <a|b> find.exs <text>`. Every message of
# this install, in ANY channel, whose text holds <text>. The one line also says
# how many messages were read, so an empty `found` is a result and not a script
# that looked at nothing.

[text] = args
messages = Platform.Repo.all(Platform.Chat.Message)

found =
  for m <- Enum.sort_by(messages, & &1.id), (m.content || "") =~ text do
    %{
      message_id: m.id,
      space_id: m.space_id,
      author: m.author_display_name,
      from_peer: (m.metadata || %{})["source"] == "federation_inbound",
      permission_request: (m.metadata || %{})["permission_request"] == true
    }
  end

IO.puts(
  "RIG " <> Jason.encode!(%{script: "find", text: text, read: length(messages), found: found})
)

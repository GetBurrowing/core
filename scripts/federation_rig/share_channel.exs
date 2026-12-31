# scripts/federation_rig/share_channel.exs (task 01a2caea stage 3)
#
# `federation-two-install-rig.sh rpc <a|b> share_channel.exs <space id>`.
# Shares a channel that already exists with the only peer, through
# Peers.share_space/2. share.exs makes a new one.

[space_id] = args
[peer] = Platform.Federation.Peers.list_peers(status: "active")
{:ok, shared} = Platform.Federation.Peers.share_space(peer, space_id)

IO.puts(
  "RIG " <>
    Jason.encode!(%{
      script: "share_channel",
      local_space_id: shared.local_space_id,
      remote_space_id: shared.remote_space_id,
      status: shared.status,
      at: DateTime.utc_now()
    })
)

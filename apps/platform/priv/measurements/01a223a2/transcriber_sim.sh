#!/usr/bin/env bash
# A simulated meeting transcriber for the 01a223a2 rig (task 01a223a2 v3
# stage 4). Run ON THE RIG HOST after `rig.sh media-up` and `rig.sh wire`.
#
#   transcriber_sim.sh join  <room>                      join as a transcriber
#   transcriber_sim.sh say   <room> <text> [<user_id>]   post one primary segment
#   transcriber_sim.sh leave                             leave the room
#
# <room> is the meeting room's name (`space-<space uuid>`).
#
# join runs the media server's own CLI image in a named container whose
# participant identity carries the `meeting-transcriber` marker
# (`Meetings.transcriber_identity_markers/0`), with a token the CLI mints
# from the rig's key pair (read from $RIG_DIR/media.env, never printed). The
# join and the leave reach core through the media server's real signed
# webhook, so primary loss and recovery are driven through the real path.
#
# say posts through `POST /api/meetings/segments`. The dev BEAM's
# MEETING_AGENT_TOKEN is read by NAME inside its own VM and piped straight
# into curl's header input: never echoed, never written to a file.
set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=rig.sh
source "$KIT/rig.sh" __lib

IDENTITY="${TRANSCRIBER_IDENTITY:-meeting-transcriber-rig}"

cmd_join() {
  local room=${1:?usage: transcriber_sim.sh join <room>}
  [ -f "$RIG_DIR/media.env" ] || die "run rig.sh media-up first"
  podman container exists "$TRANSCRIBER_CTR" && die "$TRANSCRIBER_CTR already joined; leave first"
  local image
  image="$(media_cli_image)"
  ensure_image "$image"
  podman run -d --name "$TRANSCRIBER_CTR" --network host \
    --env-file "$RIG_DIR/media.env" \
    "$image" room join --identity "$IDENTITY" "$room" >/dev/null
  log "$TRANSCRIBER_CTR joined $room as $IDENTITY"
}

cmd_say() {
  need_dev
  local room=${1:?usage: transcriber_sim.sh say <room> <text> [<user_id>]}
  local text=${2:?usage: transcriber_sim.sh say <room> <text> [<user_id>]}
  local user_id=${3:-}

  local payload
  payload="$(ROOM="$room" TEXT="$text" USER_ID="$user_id" python3 -I -c '
import json, os, time
uid = os.environ["USER_ID"]
seg = {
    "id": "rig-%d" % (time.time_ns() // 1000),
    "participant_identity": ("user:" + uid) if uid else "rig-speaker",
    "speaker_name": "Rig speaker",
    "text": os.environ["TEXT"],
    "start_time": 0,
    "end_time": 0,
    "final": True,
    "metadata": {"stt_source": "primary"},
}
print(json.dumps({"room_sid": "RM_rig", "room_name": os.environ["ROOM"], "segments": [seg]}))
')"

  # The header line is produced inside the dev VM and goes only to curl's
  # stdin. System.get_env touches no database, so nothing else is printed.
  cmd_rpc '"Authorization: Bearer " <> System.fetch_env!("MEETING_AGENT_TOKEN")' |
    curl -sS -o /dev/null -w "segments %{http_code}\n" \
      -H @- -H "Content-Type: application/json" \
      --data-binary "$payload" "http://$RIG_HOST_IP:$DEV_PORT/api/meetings/segments"
}

cmd_leave() {
  if podman rm -f "$TRANSCRIBER_CTR" >/dev/null 2>&1; then
    log "$TRANSCRIBER_CTR left"
  else
    log "$TRANSCRIBER_CTR was not joined"
  fi
}

case "${1:-}" in
  join) shift; cmd_join "$@" ;;
  say) shift; cmd_say "$@" ;;
  leave) cmd_leave ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac

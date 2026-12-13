#!/bin/bash
# Vendor support host setup (core task 01a1b362 stage 3, ADR 0059; the support
# agent: core task 01a232d8 stage 4, ADR 0064). Rendered as
# bin/burrow-support-setup; run by cloud-init on a new install and by
# `burrow_install support enable-host` on a running one. Idempotent.
# Needs the CA PUBLIC key, the staged drop-in and the three scripts (below).
# Creates burrow-support (repair) and burrow-support-agent (bash, NOPASSWD
# sudo, visudo -c), burrow-support-check, the state, log and agent dirs;
# installs the drop-in only if `sshd -t` passes (else puts the old one back
# and exits 1 without a reload); then writes and enables the agent's
# end-of-session drift check units (here, not rendered: user-data cap).
# It never touches root's or any other user's authorized_keys.
set -euo pipefail

install_root=/opt/burrow
staged="$install_root/support/60-burrow-support.conf"
dropin="/etc/ssh/sshd_config.d/60-burrow-support.conf"
sudoers="/etc/sudoers.d/60-burrow-support"
state_dir="/var/lib/burrow-support"
agent_dir="/var/lib/burrow-support-agent"
log_dir="/var/log/burrow-support"
units=/etc/systemd/system
core_uid=1000
core_gid=1000

for f in "/etc/ssh/burrow-support-ca.pub" "$staged" \
  "$install_root/bin/burrow-support-principals" "$install_root/bin/burrow-support-shell" \
  "$install_root/bin/burrow-support-agent-shell"; do
  [ -s "$f" ] || { echo "burrow-support-setup: missing $f" >&2; exit 1; }
done

# sshd refuses an AuthorizedPrincipalsCommand that is not root-owned or is
# group/world writable (and so is every directory above it).
for f in burrow-support-principals burrow-support-shell burrow-support-agent-shell; do
  chown root:root "$install_root/bin/$f"
  chmod 0755 "$install_root/bin/$f"
done
chown root:root "/etc/ssh/burrow-support-ca.pub"
chmod 0644 "/etc/ssh/burrow-support-ca.pub"

if ! id -u burrow-support-check >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /nonexistent \
    --shell /usr/sbin/nologin burrow-support-check
fi
for u in burrow-support burrow-support-agent; do
  if ! id -u "$u" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "$u"
  fi
  usermod --shell /bin/bash "$u"
  # '*': no password can ever match, and sshd does not read it as "locked"
  # (a '!' would refuse every login, certificates included, when UsePAM is no).
  usermod --password '*' "$u"
done

tmp=$(mktemp)
backup=
trap 'rm -f "$tmp" ${backup:+"$backup"}' EXIT
printf '%s\n' \
  '# Vendor support users (ADR 0059, ADR 0064). Rendered by burrow_install; do not edit.' \
  'burrow-support ALL=(ALL) NOPASSWD: ALL' \
  'burrow-support-agent ALL=(ALL) NOPASSWD: ALL' >"$tmp"
visudo -c -q -f "$tmp"
install -o root -g root -m 0440 "$tmp" "$sudoers"
visudo -c -q

install -d -o "$core_uid" -g "$core_gid" -m 0755 "$state_dir"
[ -e "$state_dir/events.jsonl" ] || install -o root -g "$core_gid" -m 0640 /dev/null "$state_dir/events.jsonl"
chown root:"$core_gid" "$state_dir/events.jsonl"
chmod 0640 "$state_dir/events.jsonl"
if [ -e "$state_dir/state.json" ]; then
  chmod 0644 "$state_dir/state.json"
fi
install -d -o root -g root -m 0700 "$log_dir"
install -d -o root -g root -m 0700 "$agent_dir"

if [ -e "$dropin" ]; then
  backup=$(mktemp)
  cp -p "$dropin" "$backup"
fi
install -o root -g root -m 0644 "$staged" "$dropin"
if ! /usr/sbin/sshd -t; then
  if [ -n "$backup" ]; then
    install -o root -g root -m 0644 "$backup" "$dropin"
  else
    rm -f "$dropin"
  fi
  echo "burrow-support-setup: sshd -t failed; drop-in left out, ssh not reloaded" >&2
  exit 1
fi
# Ubuntu 24.04 starts ssh.service from ssh.socket: reload it if it runs, and
# otherwise its next start reads the new drop-in anyway.
systemctl try-reload-or-restart ssh.service

end=burrow-support-agent-end
printf '%s\n' '[Unit]' 'Description=Support agent sessions: drift check and revert at session end' \
  '' '[Service]' 'Type=oneshot' "ExecStart=$install_root/bin/burrow-support-shell --end-check" \
  >"$units/$end.service"
printf '%s\n' '[Unit]' 'Description=Support agent sessions: core rewrote its state file' '' \
  '[Path]' "PathChanged=$state_dir/state.json" "Unit=$end.service" '' \
  '[Install]' 'WantedBy=multi-user.target' >"$units/$end.path"
printf '%s\n' '[Unit]' 'Description=Support agent sessions: check every minute' '' \
  '[Timer]' 'OnBootSec=1min' 'OnUnitActiveSec=1min' "Unit=$end.service" '' \
  '[Install]' 'WantedBy=timers.target' >"$units/$end.timer"
chmod 0644 "$units/$end.service" "$units/$end.path" "$units/$end.timer"
systemctl daemon-reload
systemctl enable --now "$end.path" "$end.timer"
echo "burrow-support-setup: ok"

#!/usr/bin/env bats
# The IronFlock appliance's host part on every root slot and the trial of an
# updated slot (ADR-0024, sections 3 and 4): appliance-host restore runs
# `ironflock appliance restore-host` once per slot; the trial goes back to the
# old slot once when the appliance's device has not connected in time.

repo="$BATS_TEST_DIRNAME/../.."
script="$repo/overlay/usr/lib/ironflockos/appliance-host"
units="$repo/overlay/usr/lib/systemd/system"

setup() {
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/state" "$tmp/agent-run" "$tmp/agent"
  # ironflock: logs its arguments, HOME and stdin; exits with ironflock-exit.
  cat >"$tmp/ironflock" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/ironflock.log"
echo "HOME=\$HOME" >>"$tmp/ironflock.log"
if [ -t 0 ] || ! cat >/dev/null; then echo "stdin is not /dev/null" >>"$tmp/ironflock.log"; fi
[ ! -e "$tmp/ironflock-sleeps" ] || sleep 30
exit \$(cat "$tmp/ironflock-exit" 2>/dev/null || echo 0)
EOF
  # rauc status --output-format=json, and mark-bad.
  cat >"$tmp/bin/rauc" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/rauc.log"
case "\$*" in
  "status --output-format=json") cat "$tmp/rauc.json" ;;
  "status mark-bad booted") [ ! -e "$tmp/mark-bad-fails" ] ;;
  *) exit 1 ;;
esac
EOF
  printf '#!/bin/sh\necho "$*" >>"%s/systemctl.log"\n' "$tmp" >"$tmp/bin/systemctl"
  chmod +x "$tmp/ironflock" "$tmp/bin/"*
  printf 'install-dir=/opt/ironflock\n' >"$tmp/appliance.conf"
  : >"$tmp/agent/enrolled"
  echo "1900.52 100.00" >"$tmp/uptime"
  cat >"$tmp/rauc.json" <<'JSON'
{"booted": "B", "boot_primary": "rootfs.1", "slots": [
  {"rootfs.0": {"class": "rootfs", "bootname": "A", "state": "inactive", "boot_status": "good"}},
  {"rootfs.1": {"class": "rootfs", "bootname": "B", "state": "booted", "boot_status": "good"}}]}
JSON
  export PATH="$tmp/bin:$PATH" IRONFLOCKOS_APPLIANCE_CONF=$tmp/appliance.conf IRONFLOCKOS_STATE=$tmp/state \
    IRONFLOCKOS_IRONFLOCK=$tmp/ironflock IRONFLOCKOS_AGENT_RUN=$tmp/agent-run IRONFLOCKOS_AGENT_DIR=$tmp/agent \
    IRONFLOCKOS_UPTIME=$tmp/uptime IRONFLOCKOS_LOOK_SECONDS=0
}

teardown() { rm -rf "$tmp"; }

@test "restore: without appliance.conf nothing runs" {
  rm "$tmp/appliance.conf"
  run bash "$script" restore
  [ "$status" -eq 0 ]
  [[ "$output" == *"no appliance on this machine"* ]]
  [ ! -e "$tmp/ironflock.log" ] && [ ! -e "$tmp/state/appliance-host" ]
}

@test "restore: once per slot, ironflock appliance restore-host with the install directory, as root's, no input" {
  run bash "$script" restore
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$tmp/ironflock.log")" = "appliance restore-host --install-dir /opt/ironflock" ]
  grep -qx 'HOME=/root' "$tmp/ironflock.log"
  ! grep -q 'stdin is not' "$tmp/ironflock.log"
  [ -s "$tmp/state/appliance-host" ]
  [[ "$output" == *"the appliance's host part is in place in this slot"* ]]
  rm "$tmp/ironflock.log"
  run bash "$script" restore
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/ironflock.log" ]
  grep -qx 'ConditionPathExists=!/var/lib/ironflockos/appliance-host' "$units/ironflockos-appliance-host.service"
}

@test "restore: another install directory, CRLF and keys of the CLI's own" {
  printf '# the appliance\r\nversion=2\r\ninstall-dir=/data/appliance\r\n' >"$tmp/appliance.conf"
  run bash "$script" restore
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$tmp/ironflock.log")" = "appliance restore-host --install-dir /data/appliance" ]
}

@test "restore: a failure is tried again at the next boot; an older CLI without the command too" {
  for code in 1 2 3; do
    echo "$code" >"$tmp/ironflock-exit"
    run bash "$script" restore
    [ "$status" -eq 1 ]
    [[ "$output" == *"ended with exit code $code: the next boot tries again"* ]]
    [ ! -e "$tmp/state/appliance-host" ]
  done
}

@test "restore: stopped after its time" {
  : >"$tmp/ironflock-sleeps"
  IRONFLOCKOS_TIMEOUT=1 run bash "$script" restore
  [ "$status" -eq 1 ]
  [[ "$output" == *"ended with exit code 124"* ]]
  [ ! -e "$tmp/state/appliance-host" ]
}

@test "restore: an appliance.conf it cannot read runs nothing" {
  while IFS= read -r content; do
    printf '%b' "$content" >"$tmp/appliance.conf"
    run bash "$script" restore
    [ "$status" -eq 1 ] || { echo "accepted: $content"; return 1; }
    [[ "$output" == *"the appliance's host part is not restored"* ]]
  done <<'EOF'
version=2
install-dir=/opt/ironflock\ninstall-dir=/opt/other
install-dir=opt/ironflock
install-dir=/opt/../etc
install-dir=/
install-dir=/opt/iron flock
install-dir=/opt/$(reboot)
EOF
  head -c 5000 /dev/zero | tr '\0' '#' >"$tmp/appliance.conf"
  printf '\ninstall-dir=/opt/ironflock\n' >>"$tmp/appliance.conf"
  run bash "$script" restore
  [ "$status" -eq 1 ] && [[ "$output" == *"larger than 4 KiB"* ]]
  [ ! -e "$tmp/ironflock.log" ]
}

@test "trial: none, nothing happens" {
  run bash "$script" trial
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ ! -e "$tmp/systemctl.log" ] && [ ! -e "$tmp/rauc.log" ]
}

@test "trial: the agent has connected, or the slot is proven: it ends, the slot stays" {
  for proof in "$tmp/agent-run/connected" "$tmp/state/slot-proven"; do
    printf 'from=A\n' >"$tmp/state/appliance-trial"
    : >"$proof"
    run bash "$script" trial
    [ "$status" -eq 0 ]
    [[ "$output" == *"the trial ends, the slot stays"* ]]
    [ ! -e "$tmp/state/appliance-trial" ]
    rm "$proof"
  done
  [ ! -e "$tmp/systemctl.log" ] && [ ! -e "$tmp/rauc.log" ]
}

@test "trial: before 30 minutes of uptime it waits" {
  printf 'from=A\n' >"$tmp/state/appliance-trial"
  echo "1799.99 1.00" >"$tmp/uptime"
  run bash "$script" trial
  [ "$status" -eq 0 ]
  [ -e "$tmp/state/appliance-trial" ] && [ ! -e "$tmp/systemctl.log" ]
}

@test "trial: not connected after 30 minutes: the mark goes, the slot is marked bad, the machine restarts, once" {
  printf 'from=A\n' >"$tmp/state/appliance-trial"
  run bash "$script" trial
  [ "$status" -eq 0 ]
  [[ "$output" == *"has not connected within 30 minutes: this slot is marked bad and the machine restarts into rootfs.0"* ]]
  [ ! -e "$tmp/state/appliance-trial" ]
  grep -qx 'status mark-bad booted' "$tmp/rauc.log"
  [ "$(cat "$tmp/systemctl.log")" = reboot ]
  # Once: the mark is gone.
  rm "$tmp/systemctl.log"
  run bash "$script" trial
  [ "$status" -eq 0 ] && [ ! -e "$tmp/systemctl.log" ]
}

@test "trial: a mark-bad that fails restarts all the same; the window is the tests' to set" {
  printf 'from=A\n' >"$tmp/state/appliance-trial"
  : >"$tmp/mark-bad-fails"
  echo "61.00 1.00" >"$tmp/uptime"
  IRONFLOCKOS_APPLIANCE_TRIAL_SECONDS=60 run bash "$script" trial
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not mark the slot bad; restarting all the same"* ]]
  [ "$(cat "$tmp/systemctl.log")" = reboot ]
}

@test "trial: no other good slot, no appliance any more, an agent not enrolled: the trial ends, no restart" {
  printf 'from=A\n' >"$tmp/state/appliance-trial"
  sed -i.bak 's/"inactive", "boot_status": "good"/"inactive", "boot_status": "bad"/' "$tmp/rauc.json"
  run bash "$script" trial
  [ "$status" -eq 1 ]
  [[ "$output" == *"RAUC names no other good root slot: the slot stays"* ]]
  [ ! -e "$tmp/state/appliance-trial" ] && [ ! -e "$tmp/systemctl.log" ]
  mv "$tmp/rauc.json.bak" "$tmp/rauc.json"

  printf 'from=A\n' >"$tmp/state/appliance-trial"
  rm "$tmp/agent/enrolled"
  run bash "$script" trial
  [ "$status" -eq 0 ] && [[ "$output" == *"the agent is not enrolled"* ]]
  : >"$tmp/agent/enrolled"

  printf 'from=A\n' >"$tmp/state/appliance-trial"
  rm "$tmp/appliance.conf"
  run bash "$script" trial
  [ "$status" -eq 0 ] && [[ "$output" == *"the machine has no appliance any more"* ]]
  [ ! -e "$tmp/state/appliance-trial" ] && [ ! -e "$tmp/systemctl.log" ]
  ! grep -q mark-bad "$tmp/rauc.log"
}

@test "trial-watch: looks until the trial has ended" {
  printf 'from=A\n' >"$tmp/state/appliance-trial"
  echo "10.00 1.00" >"$tmp/uptime"
  ( sleep 1 && : >"$tmp/agent-run/connected" ) &
  run timeout 20 bash "$script" trial-watch
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/state/appliance-trial" ] && [ ! -e "$tmp/systemctl.log" ]
  run bash "$script"
  [ "$status" -eq 2 ]
}

@test "the units: the host part before Docker, enroll and the agent; the trial while marked" {
  h=$units/ironflockos-appliance-host.service t=$units/ironflockos-appliance-trial.service
  grep -qx 'ExecStart=/usr/lib/ironflockos/appliance-host restore' "$h"
  grep -qx 'Before=containerd.service docker.service ironflockos-enroll.service ironflock-device-agent.service' "$h"
  grep -qx 'ConditionPathExists=/etc/ironflockos/appliance.conf' "$h"
  grep -qx 'TimeoutStartSec=3min' "$h"
  grep -qx 'ExecStart=/usr/lib/ironflockos/appliance-host trial-watch' "$t"
  grep -qx 'ConditionPathExists=/var/lib/ironflockos/appliance-trial' "$t"
  grep -qx 'Type=simple' "$t"
  grep -q 'ln -sfn /data/ironflockos/appliance.conf "$ROOT/etc/ironflockos/appliance.conf"' "$repo/build/customize.sh"
}

@test "rauc-post-install marks a root slot it writes under an appliance, and never fails for it" {
  pi=$repo/overlay/usr/lib/ironflockos/rauc-post-install
  grep -q 'appliance_conf=${IRONFLOCKOS_APPLIANCE_CONF:-/etc/ironflockos/appliance.conf}' "$pi"
  grep -q 'appliance_trial=/var/lib/ironflockos/appliance-trial' "$pi"
  grep -q 'if \[ -e "$appliance_conf" \]; then' "$pi"
  grep -q '>"$mnt$appliance_trial"; } ||' "$pi"
  grep -q 'echo "rauc-post-install: could not mark slot $i for the appliance'"'"'s trial" >&2' "$pi"
  # Written while the new slot is mounted, before it is unmounted.
  awk '/appliance_trial"; }/ { m = NR } /^      unmount_slot$/ { u = NR } END { exit !(m && u && m < u) }' "$pi"
}

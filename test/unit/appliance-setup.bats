#!/usr/bin/env bats
# The appliance's install staged on the IRONFLOCKOS partition (ADR-0024,
# sections 5 to 7): a good run, a run cut short by a power loss, no network,
# a key the cloud refuses; the state for the CLI over SSH; holds; refusals.

repo="$BATS_TEST_DIRNAME/../.."
script="$repo/overlay/usr/lib/ironflockos/appliance-setup"
units="$repo/overlay/usr/lib/systemd/system"
key=00000000-0000-4000-8000-0000000000aa

setup() {
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/esp/appliance" "$tmp/run" "$tmp/data" "$tmp/opt"
  # ironflock appliance install: logs each run's arguments, one per line,
  # then exits with the next code of exits (0 when none is left); 0 writes
  # appliance.conf as the CLI does, and a result; others an error.
  cat >"$tmp/ironflock" <<EOF
#!/bin/sh
n=\$(( \$(cat "$tmp/runs" 2>/dev/null || echo 0) + 1 ))
echo "\$n" >"$tmp/runs"
for a in "\$@"; do echo "\$a"; done >"$tmp/args.\$n"
echo "HOME=\$HOME" >>"$tmp/args.\$n"
code=\$(sed -n "\${n}p" "$tmp/exits" 2>/dev/null)
code=\${code:-0}
if [ "\$code" -eq 0 ]; then
  echo install-dir=/opt/ironflock >"$tmp/appliance.conf"
  echo '{"url":"http://appliance.local","admin":"admin"}'
else
  echo "{\"error\":{\"kind\":\"failed\",\"message\":\"failure \$n\"}}"
  echo "ironflock: failure \$n" >&2
fi
exit "\$code"
EOF
  printf '#!/bin/sh\necho "$*" >>"%s/notify.log"\n' "$tmp" >"$tmp/bin/systemd-notify"
  printf '#!/bin/sh\necho "$*" >>"%s/nm-online.log"\n' "$tmp" >"$tmp/bin/nm-online"
  printf '#!/bin/sh\necho "$1" >>"%s/screen.log"\n' "$tmp" >"$tmp/screen-message"
  chmod +x "$tmp/ironflock" "$tmp/bin/"* "$tmp/screen-message"
  export PATH="$tmp/bin:$PATH" IRONFLOCKOS_ESP=$tmp/esp IRONFLOCKOS_RUN=$tmp/run \
    IRONFLOCKOS_APPLIANCE_SETUP=$tmp/data/appliance-setup IRONFLOCKOS_APPLIANCE_CONF=$tmp/appliance.conf \
    IRONFLOCKOS_INSTALL_DIR=$tmp/opt/ironflock IRONFLOCKOS_IRONFLOCK=$tmp/ironflock \
    IRONFLOCKOS_SCREEN_MESSAGE=$tmp/screen-message IRONFLOCKOS_APPLIANCE_SETUP_WAITS="0 0" \
    IRONFLOCKOS_APPLIANCE_SETUP_TIMEOUT=20s
  printf '# staged by the test\narg=--version\narg=1.6.60\narg=--tls\narg=--extra-host\narg=\narg=--tls-cert\narg=%s/esp/appliance/tls.crt\n' \
    "$tmp" >"$tmp/esp/appliance/install.conf"
  printf 'LICENSE_KEY=%s\n' "$key" >"$tmp/esp/appliance/license.env"
  echo certificate >"$tmp/esp/appliance/tls.crt"
  state=$tmp/data/appliance-setup/state
}

teardown() { rm -rf "$tmp"; }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
value() { sed -n "s/^$1=//p" "$state"; }
staged_hash() { sha256sum <"$tmp/esp/appliance/install.conf" | cut -d' ' -f1; }
# set_state STATE ATTEMPT: what an earlier boot left, for the staging there.
set_state() {
  mkdir -p "$tmp/data/appliance-setup"
  printf 'state=%s\nattempt=%s\nattempts=3\nstaged=%s\nupdated=2026-12-17T10:00:00Z\n' "$1" "$2" "$(staged_hash)" >"$state"
}

@test "a good run: the install with the staged arguments after the image's, done, no key left on the partition" {
  run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/runs")" = 1 ]
  expected=$(printf '%s\n' appliance install --yes --json --license-file "$tmp/esp/appliance/license.env" \
    --version 1.6.60 --tls --extra-host "" --tls-cert "$tmp/esp/appliance/tls.crt" HOME=/root)
  [ "$(cat "$tmp/args.1")" = "$expected" ]
  [ "$(value state)" = done ] && [ "$(value attempt)" = 1 ] && [ "$(value exit)" = 0 ]
  [ "$(value staged)" = "$(printf '# staged by the test\narg=--version\narg=1.6.60\narg=--tls\narg=--extra-host\narg=\narg=--tls-cert\narg=%s/esp/appliance/tls.crt\n' "$tmp" | sha256sum | cut -d' ' -f1)" ]
  # The partition holds nothing of it any more, the key included.
  [ ! -e "$tmp/esp/appliance" ]
  ! grep -rq "$key" "$tmp/esp" "$tmp/data"
  # The CLI's result for the operator, root only; the state for anyone.
  [ "$(jq -r .url "$tmp/data/appliance-setup/result.json")" = http://appliance.local ]
  [ "$(mode "$tmp/data/appliance-setup/result.json")" = 600 ]
  [ "$(mode "$state")" = 644 ] && [ "$(mode "$tmp/data/appliance-setup")" = 755 ]
  # Ready once, after the message on the splash; a network first.
  [ "$(cat "$tmp/notify.log")" = --ready ]
  [ "$(cat "$tmp/screen.log")" = "The IronFlock appliance is being installed (attempt 1 of 3). This takes a while." ]
  grep -qx -- '-q -t 120' "$tmp/nm-online.log"
  [[ "$output" == *"the appliance is installed (attempt 1 of 3)"* ]]
  # The arguments' values are not logged.
  [[ "$output" != *1.6.60* ]]
}

@test "no network: three attempts, then the key moves to license.env and the staging to /data" {
  printf '1\n1\n1\n' >"$tmp/exits"
  run bash "$script"
  [ "$status" -eq 1 ]
  [ "$(cat "$tmp/runs")" = 3 ]
  [ "$(value state)" = gave-up ] && [ "$(value attempt)" = 3 ] && [ "$(value exit)" = 1 ]
  [ "$(value reason)" = "attempt 3 of 3 ended with exit code 1: failure 3" ]
  [[ "$output" == *"the next attempt in 0 minutes"* ]]
  # The key where `ironflock appliance install` finds it, root only.
  [ "$(cat "$tmp/opt/ironflock/license.env")" = "LICENSE_KEY=$key" ]
  [ "$(mode "$tmp/opt/ironflock/license.env")" = 600 ]
  # What was staged, kept for the operator; the partition holds nothing.
  [ "$(mode "$tmp/data/appliance-setup/staged")" = 700 ]
  for f in install.conf license.env tls.crt; do
    [ "$(mode "$tmp/data/appliance-setup/staged/$f")" = 600 ]
  done
  [ ! -e "$tmp/esp/appliance" ]
  grep -qx "The appliance's install gave up: attempt 3 of 3 ended with exit code 1: failure 3. Log in over SSH and run: sudo ironflock appliance install" "$tmp/screen.log"
  [ "$(grep -c -- --ready "$tmp/notify.log")" -eq 1 ]
}

@test "a key the cloud refuses (exit 3), usage (2), declined (4): given up at once" {
  for code in 2 3 4; do
    rm -rf "$tmp/data/appliance-setup" "$tmp/runs" "$tmp/opt"
    mkdir -p "$tmp/esp/appliance"
    printf 'arg=--tls\n# %s\n' "$code" >"$tmp/esp/appliance/install.conf"
    printf 'LICENSE_KEY=%s\n' "$key" >"$tmp/esp/appliance/license.env"
    echo "$code" >"$tmp/exits"
    run bash "$script"
    [ "$status" -eq 1 ]
    [ "$(cat "$tmp/runs")" = 1 ]
    [ "$(value state)" = gave-up ] && [ "$(value exit)" = "$code" ]
    [ "$(cat "$tmp/opt/ironflock/license.env")" = "LICENSE_KEY=$key" ]
    [ ! -e "$tmp/esp/appliance" ]
  done
}

@test "a power loss during attempt 1: the next boot counts it and runs attempt 2" {
  set_state installing 1
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"attempt 1 of 3 was cut short"* ]]
  [ "$(cat "$tmp/runs")" = 1 ]
  [ "$(value state)" = done ] && [ "$(value attempt)" = 2 ]
  [ ! -e "$tmp/esp/appliance" ]
}

@test "a power loss during attempt 3: given up without another run" {
  set_state installing 3
  run bash "$script"
  [ "$status" -eq 1 ]
  [ ! -e "$tmp/runs" ]
  [ "$(value state)" = gave-up ]
  [ "$(value reason)" = "the last attempt (3 of 3) was cut short by a power loss or a restart" ]
  [ "$(cat "$tmp/opt/ironflock/license.env")" = "LICENSE_KEY=$key" ]
  [ ! -e "$tmp/esp/appliance" ]
}

@test "a power loss after the install had finished: done without another run" {
  set_state installing 2
  echo install-dir=/opt/ironflock >"$tmp/appliance.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/runs" ]
  [ "$(value state)" = done ] && [ ! -e "$tmp/esp/appliance" ]
}

@test "a power loss before the staging left the partition: done or gave-up finish, nothing runs" {
  set_state done 1
  run bash "$script"
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/runs" ] && [ ! -e "$tmp/esp/appliance" ]

  mkdir -p "$tmp/esp/appliance"
  printf 'arg=--tls\n' >"$tmp/esp/appliance/install.conf"
  printf 'LICENSE_KEY=%s\n' "$key" >"$tmp/esp/appliance/license.env"
  set_state gave-up 2
  echo "reason=attempt 2 of 3 ended with exit code 3" >>"$state"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/runs" ] && [ ! -e "$tmp/esp/appliance" ]
  [ "$(cat "$tmp/opt/ironflock/license.env")" = "LICENSE_KEY=$key" ]
  [ -e "$tmp/data/appliance-setup/staged/install.conf" ]
}

@test "waiting for the next attempt across a restart: the next one at once" {
  set_state waiting 1
  echo 'next=2026-12-17T10:02:00Z' >>"$state"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/runs")" = 1 ] && [ "$(value attempt)" = 2 ] && [ "$(value state)" = done ]
}

@test "after giving up: the reason on the splash at every boot, until an appliance is installed" {
  printf '1\n1\n1\n' >"$tmp/exits"
  run bash "$script"
  rm "$tmp/screen.log" "$tmp/notify.log"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/runs")" = 3 ]
  grep -q "^The appliance's install gave up: attempt 3 of 3" "$tmp/screen.log"
  [ "$(cat "$tmp/notify.log")" = --ready ]
  rm "$tmp/screen.log"
  echo install-dir=/opt/ironflock >"$tmp/appliance.conf"
  run bash "$script"
  [ "$status" -eq 0 ] && [ ! -e "$tmp/screen.log" ]
}

@test "a new staging after one that ended starts anew" {
  set_state gave-up 3
  mkdir -p "$tmp/data/appliance-setup/staged"
  echo old >"$tmp/data/appliance-setup/staged/install.conf"
  echo '# staged again' >>"$tmp/esp/appliance/install.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$tmp/runs")" = 1 ] && [ "$(value attempt)" = 1 ] && [ "$(value state)" = done ]
  [ ! -e "$tmp/data/appliance-setup/staged" ]
}

@test "a license.env with a key stays; the key goes to the install directory of the arguments" {
  printf 'arg=--install-dir\narg=%s/opt/other\n' "$tmp" >"$tmp/esp/appliance/install.conf"
  printf '1\n1\n1\n' >"$tmp/exits"
  run bash "$script"
  [ "$(cat "$tmp/opt/other/license.env")" = "LICENSE_KEY=$key" ]

  rm -rf "$tmp/data/appliance-setup" "$tmp/runs"
  mkdir -p "$tmp/esp/appliance" "$tmp/opt/ironflock"
  printf 'arg=--install-dir=%s/opt/ironflock\n' "$tmp" >"$tmp/esp/appliance/install.conf"
  printf 'LICENSE_KEY=%s\n' "$key" >"$tmp/esp/appliance/license.env"
  printf 'LICENSE_KEY="11111111-2222-3333-4444-555555555555"\nINSTANCE_KEY=x\n' >"$tmp/opt/ironflock/license.env"
  run bash "$script"
  [ "$(sed -n 1p "$tmp/opt/ironflock/license.env")" = 'LICENSE_KEY="11111111-2222-3333-4444-555555555555"' ]

  # One without a key gets it, and keeps its other lines.
  rm -rf "$tmp/data/appliance-setup" "$tmp/runs"
  mkdir -p "$tmp/esp/appliance"
  printf 'arg=--tls\n' >"$tmp/esp/appliance/install.conf"
  printf '%s\n' "$key" >"$tmp/esp/appliance/license.env"
  mkdir -p "$tmp/opt/ironflock"
  printf 'LICENSE_KEY=\nINSTANCE_KEY=x\n' >"$tmp/opt/ironflock/license.env"
  IRONFLOCKOS_INSTALL_DIR=$tmp/opt/ironflock run bash "$script"
  [ "$(cat "$tmp/opt/ironflock/license.env")" = "$(printf 'LICENSE_KEY=%s\nINSTANCE_KEY=x' "$key")" ]
}

@test "without license.env no --license-file; a key that is no UUID is not moved" {
  rm "$tmp/esp/appliance/license.env"
  run bash "$script"
  [ "$status" -eq 0 ]
  ! grep -q -- --license-file "$tmp/args.1"

  rm -rf "$tmp/data/appliance-setup" "$tmp/runs"
  mkdir -p "$tmp/esp/appliance"
  printf 'arg=--tls\n' >"$tmp/esp/appliance/install.conf"
  printf 'LICENSE_KEY=not-a-key\n' >"$tmp/esp/appliance/license.env"
  echo 3 >"$tmp/exits"
  run bash "$script"
  [ "$(value state)" = gave-up ] && [ ! -e "$tmp/opt/ironflock/license.env" ]
}

@test "install.conf refused: given up at once, nothing runs" {
  while IFS='|' read -r content reason; do
    rm -rf "$tmp/data/appliance-setup" "$tmp/esp/appliance" "$tmp/opt"
    mkdir -p "$tmp/esp/appliance"
    printf '%b' "$content" >"$tmp/esp/appliance/install.conf"
    printf 'LICENSE_KEY=%s\n' "$key" >"$tmp/esp/appliance/license.env"
    run bash "$script"
    [ "$status" -eq 1 ] || { echo "accepted: $content"; return 1; }
    [ "$(value state)" = gave-up ] && [ "$(value attempt)" = 0 ]
    [ "$(value reason)" = "$reason" ] || { echo "for $content: $(value reason)"; return 1; }
    [ ! -e "$tmp/runs" ] && [ ! -e "$tmp/esp/appliance" ]
    [ "$(cat "$tmp/opt/ironflock/license.env")" = "LICENSE_KEY=$key" ]
  done <<'EOF'
arg=--tls\n--no-tls|install.conf: line 2 is not arg=, a comment or blank
  # indented\narg=--tls|install.conf: line 1 is not arg=, a comment or blank
arg=--yes|install.conf: line 1: --yes is not for a staged install
arg=--json|install.conf: line 1: --json is not for a staged install
arg=--license\narg=x|install.conf: line 1: --license is not for a staged install
arg=--license-file=/tmp/x|install.conf: line 1: --license-file is not for a staged install
arg=--host\narg=machine|install.conf: line 1: --host is not for a staged install
arg=--hosts=list|install.conf: line 1: --hosts is not for a staged install
arg=--parallel=2|install.conf: line 1: --parallel is not for a staged install
arg=--interactive|install.conf: line 1: --interactive is not for a staged install
arg=--help|install.conf: line 1: --help is not for a staged install
arg=-h|install.conf: line 1: -h is not for a staged install
EOF
  rm -rf "$tmp/data/appliance-setup"
  mkdir -p "$tmp/esp/appliance"
  for i in $(seq 201); do echo "arg=--extra-host=h$i"; done >"$tmp/esp/appliance/install.conf"
  run bash "$script"
  [ "$status" -eq 1 ] && [ "$(value reason)" = "install.conf has more than 200 arguments" ]
  rm -rf "$tmp/data/appliance-setup"
  mkdir -p "$tmp/esp/appliance"
  for i in $(seq 200); do echo "arg=--extra-host=h$i"; done >"$tmp/esp/appliance/install.conf"
  run bash "$script"
  [ "$status" -eq 0 ] && [ "$(value state)" = done ]
}

@test "a factory reset that holds the partition's files, or no /data: nothing is done, the staging waits" {
  for hold in wait copy gave-up; do
    echo "$hold" >"$tmp/run/factory-reset-hold"
    run bash "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"a factory reset holds the IRONFLOCKOS partition's files ($hold)"* ]]
  done
  rm "$tmp/run/factory-reset-hold"
  : >"$tmp/run/data-missing"
  run bash "$script"
  [ "$status" -eq 0 ] && [[ "$output" == *"no /data"* ]]
  [ ! -e "$tmp/runs" ] && [ ! -e "$tmp/data/appliance-setup" ] && [ -e "$tmp/esp/appliance/install.conf" ]
  [ "$(cat "$tmp/notify.log")" = "$(printf -- '--ready\n--ready\n--ready\n--ready')" ]
}

@test "nothing staged and nothing done: no message, ready" {
  rm -rf "$tmp/esp/appliance"
  run bash "$script"
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [ ! -e "$tmp/screen.log" ] && [ "$(cat "$tmp/notify.log")" = --ready ]
}

@test "an attempt that takes too long is stopped and counts as failed" {
  printf '#!/bin/sh\necho 1 >>"%s/runs"\nsleep 30\n' "$tmp" >"$tmp/ironflock"
  printf 'arg=--tls\n' >"$tmp/esp/appliance/install.conf"
  IRONFLOCKOS_APPLIANCE_SETUP_TIMEOUT=1s run bash "$script"
  [ "$status" -eq 1 ]
  [ "$(wc -l <"$tmp/runs")" -eq 3 ]
  [ "$(value reason)" = "attempt 3 of 3 took longer than 1s" ]
}

@test "the unit: ready after the decision, after enroll, the SSH access and the host part; Plymouth waits for it" {
  u=$units/ironflockos-appliance-setup.service
  grep -qx 'Type=notify' "$u" && grep -qx 'NotifyAccess=all' "$u" && grep -qx 'TimeoutStartSec=2min' "$u"
  grep -qx 'ExecStart=/usr/lib/ironflockos/appliance-setup' "$u"
  grep -qx 'ConditionPathExists=|/boot/efi/appliance/install.conf' "$u"
  grep -qx 'ConditionPathExists=|/data/ironflockos/appliance-setup/state' "$u"
  joined=$(awk '{ if (sub(/\\$/, "")) printf "%s", $0; else print }' "$u")
  for after in docker.service ironflockos-enroll.service ironflockos-ssh-access.service \
    ironflockos-appliance-host.service ironflockos-data-missing.service; do
    grep -q "^After=.*$after" <<<"$joined" || { echo "not after $after"; return 1; }
  done
  grep -qx 'After=ironflockos-enroll.service ironflockos-appliance-setup.service' \
    "$units/plymouth-quit.service.d/ironflockos.conf"
}

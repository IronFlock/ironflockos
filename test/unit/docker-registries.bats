#!/usr/bin/env bats
# The plain-HTTP registry of the device's appliance in Docker's daemon.json
# (docs/build.md, "The registry of an appliance").

repo="$BATS_TEST_DIRNAME/../.."
registries="$repo/overlay/usr/lib/ironflockos/docker-registries"
units="$repo/overlay/usr/lib/systemd/system"

setup() {
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/esp" "$tmp/run" "$tmp/agent" "$tmp/docker"
  # Docker runs (is-active) unless $tmp/stopped is there.
  printf '#!/bin/sh\ncase "$1" in is-active) [ ! -e "%s/stopped" ]; exit ;; esac\necho "$*" >>"%s/systemctl.log"\n' "$tmp" "$tmp" >"$tmp/bin/systemctl"
  chmod +x "$tmp/bin/systemctl"
  daemon=$tmp/docker/daemon.json flock=$tmp/agent/device-config.flock record=$tmp/state/docker-registries
  export PATH="$tmp/bin:$PATH" IRONFLOCKOS_DAEMON_JSON=$daemon IRONFLOCKOS_ESP=$tmp/esp IRONFLOCKOS_RUN=$tmp/run \
    IRONFLOCKOS_STATE=$tmp/state IRONFLOCKOS_AGENT_FLOCK=$flock IRONFLOCKOS_APPLIANCE_CONF=$tmp/appliance.conf
  image='{"data-root": "/opt/x", "features": {"buildkit": true}, "log-opts": {"max-size": "10m"}}'
  echo "$image" >"$daemon"
}

teardown() { rm -rf "$tmp"; }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
# device REGISTRY [LISTED]: a .flock on standard output.
device() { jq -n --arg r "$1" --arg l "${2:-}" '{device_key: 7, secret: "s", docker_registry_url: $r, "insecure-registries": $l}'; }
listed() { jq -r '."insecure-registries" // [] | join(",")' "$daemon"; }
rest() { jq -cS 'del(."insecure-registries")' "$daemon"; }

@test "a device of an appliance without TLS: its registry and the listed ones, the rest of daemon.json kept" {
  # As the appliance's backend writes a device's .flock.
  device 10.132.0.4:15001/ '["localhost:15001", "app-registry:5000"]' >"$flock"
  run bash "$registries"
  [ "$status" -eq 0 ]
  [ "$(listed)" = "localhost:15001,app-registry:5000,10.132.0.4:15001" ]
  [ "$(rest)" = "$(jq -cS . <<<"$image")" ]
  [ "$(mode "$daemon")" = 644 ]
  # At boot Docker starts after it: nothing is reloaded.
  [ ! -e "$tmp/systemctl.log" ]
  # Again: nothing changes.
  before=$(cat "$daemon")
  run bash "$registries" apply
  [[ "$output" == *"nothing to change"* ]] && [ "$(cat "$daemon")" = "$before" ] && [ ! -e "$tmp/systemctl.log" ]
}

@test "the cloud's registry and an appliance's with TLS name no port and need no entry" {
  for r in registry.ironflock.com/ registry.plant.example/ europe-docker.pkg.dev/ironflock/ ""; do
    device "$r" >"$flock"
    bash "$registries"
    [ "$(cat "$daemon")" = "$image" ] && [ ! -e "$record" ]
  done
}

@test "another .flock: what was added goes, an entry of someone else's stays, a running Docker reloads" {
  echo '{"insecure-registries": ["mine.lan:5000", "10.0.0.9:15001"]}' >"$daemon"
  device 10.132.0.4:15001/ '["10.0.0.9:15001"]' >"$flock"
  bash "$registries" apply
  [ "$(listed)" = "mine.lan:5000,10.0.0.9:15001,10.132.0.4:15001" ]
  [ "$(cat "$record")" = 10.132.0.4:15001 ]
  [ "$(cat "$tmp/systemctl.log")" = "reload docker.service" ]
  device registry.ironflock.com/ >"$flock"
  touch "$tmp/stopped"
  bash "$registries" apply
  [ "$(listed)" = "mine.lan:5000,10.0.0.9:15001" ] && [ ! -e "$record" ]
  # Docker did not run: no second reload.
  [ "$(wc -l <"$tmp/systemctl.log" | tr -d ' ')" = 1 ]
}

@test "the last entry leaves an empty list to a running Docker, and the next boot removes it" {
  device 10.132.0.4:15001/ >"$flock"
  bash "$registries"
  device registry.ironflock.com/ >"$flock"
  # A reload without the key leaves dockerd the registries it had.
  bash "$registries" apply
  jq -e '."insecure-registries" == []' "$daemon"
  [ "$(cat "$tmp/systemctl.log")" = "reload docker.service" ]
  # Written again meanwhile: nothing changes, no second reload.
  bash "$registries" apply
  jq -e '."insecure-registries" == []' "$daemon"
  [ "$(wc -l <"$tmp/systemctl.log" | tr -d ' ')" = 1 ]
  bash "$registries"
  [ "$(jq -cS . "$daemon")" = "$(jq -cS . <<<"$image")" ] && [ ! -e "$record" ]
  # An empty list of someone else's is theirs.
  echo '{"insecure-registries": []}' >"$daemon"
  bash "$registries"
  [ "$(cat "$daemon")" = '{"insecure-registries": []}' ]
}

@test "without any .flock (after a factory reset) the entry goes with the key" {
  device 10.132.0.4:15001/ >"$flock"
  bash "$registries"
  [ "$(listed)" = 10.132.0.4:15001 ]
  rm "$flock"
  bash "$registries"
  jq -e 'has("insecure-registries") | not' "$daemon"
  [ "$(rest)" = "$(jq -cS . <<<"$image")" ] && [ ! -e "$record" ]
}

@test "on a first boot the newest .flock on the IRONFLOCKOS partition that enroll takes decides; a factory reset's hold leaves it" {
  device 10.0.0.1:15001/ >"$flock"
  device 10.0.0.2:15001/ >"$tmp/esp/old.flock"
  touch -t 202001010000 "$tmp/esp/old.flock"
  device 10.0.0.3:15001/ >"$tmp/esp/Device.FLOCK"
  touch -t 202101010000 "$tmp/esp/Device.FLOCK"
  echo 'not a .flock' >"$tmp/esp/broken.flock"
  bash "$registries"
  [ "$(listed)" = 10.0.0.3:15001 ]
  # A changed copy of the agent's: that one alone.
  bash "$registries" apply
  [ "$(listed)" = 10.0.0.1:15001 ]
  for hold in wait gave-up; do
    echo "$hold" >"$tmp/run/factory-reset-hold"
    bash "$registries"
    [ "$(listed)" = 10.0.0.1:15001 ]
  done
  echo copy >"$tmp/run/factory-reset-hold"
  bash "$registries"
  [ "$(listed)" = 10.0.0.3:15001 ]
}

@test "a .flock that cannot be read takes nothing out" {
  device 10.132.0.4:15001/ >"$flock"
  bash "$registries"
  echo '{"half' >"$flock"
  run bash "$registries" apply
  [ "$status" -eq 0 ] && [ "$(listed)" = 10.132.0.4:15001 ] && [ "$(cat "$record")" = 10.132.0.4:15001 ]
}

@test "an entry Docker would not start with is left out" {
  device 'http://Reg.Lan:8080/v2' '["bad host:5000", "x:99999", "-x:1", "[fd00::5]:5000", "a:b", "", "ok.lan"]' >"$flock"
  run bash "$registries"
  [ "$status" -eq 0 ]
  [ "$(listed)" = "[fd00::5]:5000,ok.lan,reg.lan:8080" ]
  [[ "$output" == *"left out: bad host:5000, x:99999, -x:1, a:b"* ]]
}

@test "the registries as a list, as one entry, and with none" {
  echo '{"device_key": "7", "secret": "s", "insecure-registries": ["a.lan:5000", "A.lan:5000/"]}' >"$flock"
  bash "$registries"
  [ "$(listed)" = a.lan:5000 ]
  device "" 192.0.2.10:15001/ >"$flock"
  bash "$registries"
  [ "$(listed)" = 192.0.2.10:15001 ]
}

@test "an appliance's own machine is left to ironflock appliance" {
  device localhost:15001/ localhost:15001/ >"$flock"
  bash "$registries" apply
  [ "$(cat "$daemon")" = "$image" ] && [ ! -e "$record" ]
  touch "$tmp/appliance.conf"
  device 10.132.0.4:15001/ >"$flock"
  bash "$registries"
  [ "$(cat "$daemon")" = "$image" ] && [ ! -e "$record" ]
}

@test "a daemon.json that is no JSON object, or whose list is none, stays; a missing one is made" {
  device 10.132.0.4:15001/ >"$flock"
  for bad in '{"half' '[]' '{"insecure-registries": "x"}'; do
    echo "$bad" >"$daemon"
    run bash "$registries"
    [ "$status" -eq 1 ] && [ "$(cat "$daemon")" = "$bad" ] && [ ! -e "$record" ]
  done
  rm "$daemon"
  bash "$registries"
  [ "$(listed)" = 10.132.0.4:15001 ]
}

@test "the units: before Docker, not after enroll, and a watch on the agent's copy" {
  s=$units/ironflockos-docker-registries
  grep -qx 'Before=docker.service' "$s.service"
  # Not after enroll, which runs after Docker: that would be a cycle.
  [ -z "$(grep -E '^After=.*ironflockos-enroll' "$s.service")" ]
  grep -qx 'RequiresMountsFor=/opt/ironflock' "$s.service"
  grep -qx 'PathChanged=/opt/ironflock/device-agent/device-config.flock' "$s.path"
  grep -qx 'ExecStart=/usr/lib/ironflockos/docker-registries apply' "$s-reload.service"
}

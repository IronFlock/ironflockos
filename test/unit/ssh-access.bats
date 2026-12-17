#!/usr/bin/env bats
# SSH access without a .flock (ADR-0023): ssh-access.conf from the IRONFLOCKOS
# partition onto /data, and at every boot the account, its keys in /run and
# its sudo rule; refusals; factory reset holds; no /data.

repo="$BATS_TEST_DIRNAME/../.."
script="$repo/overlay/usr/lib/ironflockos/ssh-access"
units="$repo/overlay/usr/lib/systemd/system"

setup() {
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/esp" "$tmp/data" "$tmp/run" "$tmp/sudoers.d" "$tmp/home"
  printf 'root:x:0:0:root:/root:/bin/bash\ndaemon:x:1:1::/usr/sbin:/usr/sbin/nologin\nnobody:x:65534:65534::/nonexistent:/usr/sbin/nologin\n' >"$tmp/passwd"
  printf 'root:x:0:\nadm:x:4:\n' >"$tmp/group"
  # getent passwd|group NAME|ID, from the files above.
  cat >"$tmp/bin/getent" <<EOF
#!/bin/sh
case "\$2" in
  *[!0-9]*) awk -F: -v k="\$2" '\$1 == k' "$tmp/\$1" | grep . ;;
  *) awk -F: -v k="\$2" '\$3 == k' "$tmp/\$1" | grep . ;;
esac
EOF
  # useradd [--uid N] ... NAME: an account in the passwd file, uid 1000 on.
  cat >"$tmp/bin/useradd" <<EOF
#!/bin/sh
echo "\$*" >>"$tmp/useradd.log"
uid=""
while [ "\$#" -gt 1 ]; do
  if [ "\$1" = --uid ]; then uid=\$2; shift; fi
  shift
done
[ -n "\$uid" ] || uid=\$((1000 + \$(awk -F: '\$3 >= 1000 && \$3 < 60000' "$tmp/passwd" | wc -l)))
echo "\$1:x:\$uid:\$uid::/home/\$1:/bin/bash" >>"$tmp/passwd"
EOF
  printf '#!/bin/sh\necho "$*" >>"%s/passwd.log"\n' "$tmp" >"$tmp/bin/passwd"
  printf '#!/bin/sh\necho "$*" >>"%s/visudo.log"\n[ ! -e "%s/visudo-refuses" ]\n' "$tmp" "$tmp" >"$tmp/bin/visudo"
  printf '#!/bin/sh\necho "$1" >>"%s/screen.log"\n' "$tmp" >"$tmp/screen-message"
  chmod +x "$tmp/bin/"* "$tmp/screen-message"
  export PATH="$tmp/bin:$PATH" IRONFLOCKOS_ESP=$tmp/esp IRONFLOCKOS_RUN=$tmp/run \
    IRONFLOCKOS_SSH_ACCESS_CONF=$tmp/data/ssh-access.conf IRONFLOCKOS_SSH_ACCESS_KEYS=$tmp/run/ssh-access \
    IRONFLOCKOS_SUDOERS=$tmp/sudoers.d/ironflockos-ssh-access IRONFLOCKOS_HOME=$tmp/home \
    IRONFLOCKOS_SCREEN_MESSAGE=$tmp/screen-message
  ssh-keygen -q -t ed25519 -N '' -C one@laptop -f "$tmp/k1"
  ssh-keygen -q -t ed25519 -N '' -C two@laptop -f "$tmp/k2"
  k1=$(cat "$tmp/k1.pub") k2=$(cat "$tmp/k2.pub")
  rule=$tmp/sudoers.d/ironflockos-ssh-access
}

teardown() { rm -rf "$tmp"; }

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

@test "the partition's file becomes the device's: user, keys, sudo rule; it leaves the partition" {
  printf '# the operator\nuser=operator\nkey=%s\nkey=%s\n' "$k1" "$k2" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ssh-access: took ssh-access.conf from the IRONFLOCKOS partition: user operator, 2 keys"* ]]
  [[ "$output" == *"ssh-access: created the account operator"* ]]
  [[ "$output" == *"ssh-access: user operator: 2 keys, sudo without a password"* ]]
  [ ! -e "$tmp/esp/ssh-access.conf" ]
  # The device's copy: root only, the user and keys alone.
  [ "$(mode "$tmp/data/ssh-access.conf")" = 600 ]
  [ "$(grep -v '^#' "$tmp/data/ssh-access.conf")" = "$(printf 'user=operator\nkey=%s\nkey=%s' "$k1" "$k2")" ]
  # The account as ironflock creates a .flock's user: home, bash, own group, no password.
  [ "$(cat "$tmp/useradd.log")" = "--create-home --shell /bin/bash --user-group operator" ]
  [ "$(cat "$tmp/passwd.log")" = "--lock operator" ]
  [ "$(cat "$tmp/run/ssh-access/operator")" = "$(printf '%s\n%s' "$k1" "$k2")" ]
  [ "$(mode "$tmp/run/ssh-access/operator")" = 644 ] && [ "$(mode "$tmp/run/ssh-access")" = 755 ]
  [ "$(grep -v '^#' "$rule")" = "operator ALL=(ALL) NOPASSWD:ALL" ]
  [ "$(mode "$rule")" = 440 ]
  grep -q -- "-cqf $rule.new-rule" "$tmp/visudo.log"
  [ ! -e "$rule.new-rule" ]
}

@test "every boot: a new root slot gets the account again, an existing one is left as it is" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  grep -q '^operator:x:1000:' "$tmp/passwd"
  rm "$tmp/useradd.log" "$tmp/passwd.log"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/useradd.log" ] && [ ! -e "$tmp/passwd.log" ]
  [[ "$output" == *"ssh-access: user operator: 1 keys, sudo without a password"* ]]
  [ "$(cat "$tmp/run/ssh-access/operator")" = "$k1" ]
}

@test "the home on /data keeps its owner; a group of the name is used as it is" {
  printf 'user=admin\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  printf 'admin:x:116:\n' >>"$tmp/group"
  mkdir "$tmp/home/admin"
  if [ "$(id -u)" -eq 0 ]; then chown 1007 "$tmp/home/admin"; fi
  run bash "$script"
  [ "$status" -eq 0 ]
  if [ "$(id -u)" -eq 0 ]; then
    [ "$(cat "$tmp/useradd.log")" = "--create-home --shell /bin/bash --no-user-group --uid 1007 admin" ]
  else
    # Owned by the test's own user, outside 1000 to 59999 or not free: no --uid.
    grep -q -- "--no-user-group" "$tmp/useradd.log"
  fi
}

@test "a home owned by a uid another account has is not taken over" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  mkdir "$tmp/home/operator"
  owner=$(stat -c %u "$tmp/home/operator" 2>/dev/null || stat -f %u "$tmp/home/operator")
  printf 'other:x:%s:%s::/home/other:/bin/bash\n' "$owner" "$owner" >>"$tmp/passwd"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$(cat "$tmp/useradd.log")" != *--uid* ]]
}

@test "CRLF, a byte order mark, comments, spaces at the ends, options, the same key twice" {
  printf '\xef\xbb\xbf# keys\r\n  user=operator  \r\n\r\nkey=from="10.0.0.0/8",no-port-forwarding %s\r\nkey=%s\r\n\tkey=%s\r\n' \
    "$k1" "$k2" "$k2" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$tmp/run/ssh-access/operator")" = "from=\"10.0.0.0/8\",no-port-forwarding $k1" ]
  [ "$(wc -l <"$tmp/run/ssh-access/operator")" -eq 2 ]
}

@test "a refused file: renamed, the reason said, the device keeps what it had" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  while IFS='|' read -r content reason; do
    rm -f "$tmp/esp/"* "$tmp/screen.log"
    printf '%b' "$content" >"$tmp/esp/ssh-access.conf"
    run bash "$script"
    [ "$status" -eq 1 ] || { echo "accepted: $content"; return 1; }
    [[ "$output" == *"ssh-access: refused ssh-access.conf: $reason; renamed to ssh-access.conf.refused"* ]] ||
      { echo "for $content: $output"; return 1; }
    [ ! -e "$tmp/esp/ssh-access.conf" ] && [ -e "$tmp/esp/ssh-access.conf.refused" ]
    grep -q "was refused: $reason" "$tmp/screen.log"
    # What the device had stays.
    grep -qx 'user=operator' "$tmp/data/ssh-access.conf"
    [ "$(cat "$tmp/run/ssh-access/operator")" = "$k1" ]
  done <<EOF
user=operator\nkey=$k1\nhost=x|line 3 is not user=, key=, a comment or blank
user=operator\nuser=other\nkey=$k1|line 2: user= is given twice
key=$k1|key= without user=
user=operator|user= without key=
user=root\nkey=$k1|the user is root
user=daemon\nkey=$k1|the user daemon is an account of the system
user=nobody\nkey=$k1|the user nobody is an account of the system
user=Operator\nkey=$k1|the user is not 1 to 32 of a-z 0-9 _ - beginning with a-z
user=1abc\nkey=$k1|the user is not 1 to 32 of a-z 0-9 _ - beginning with a-z
user=abcdefghijabcdefghijabcdefghijabc\nkey=$k1|the user is not 1 to 32 of a-z 0-9 _ - beginning with a-z
user=operator\nkey=ssh-ed25519 not-a-key|line 2: the key is not one ssh-keygen reads
USER=operator\nkey=$k1|line 1 is not user=, key=, a comment or blank
EOF
  # 101 entries: the same key with another comment is another entry.
  { echo user=operator; for i in $(seq 101); do echo "key=$k1-$i"; done; } >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 1 ] && [[ "$output" == *"refused ssh-access.conf: more than 100 keys"* ]]
  { echo user=operator; for i in $(seq 100); do echo "key=$k1-$i"; done; } >"$tmp/many"
  run bash "$script" check "$tmp/many"
  [ "$status" -eq 0 ]
  printf 'user=operator\nkey=%s\n\0' "$k1" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 1 ] && [[ "$output" == *"it holds a NUL byte"* ]]
  head -c 70000 /dev/zero | tr '\0' '#' >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 1 ] && [[ "$output" == *"it is larger than 64 KiB"* ]]
}

@test "a file without user= and key= removes the access; the account stays" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ] && [ -e "$rule" ]
  printf '# no access any more\n' >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"took ssh-access.conf from the IRONFLOCKOS partition: no access"* ]]
  [[ "$output" == *"ssh-access: none"* ]]
  [ ! -e "$tmp/data/ssh-access.conf" ] && [ ! -e "$rule" ] && [ ! -e "$tmp/run/ssh-access/operator" ]
  grep -q '^operator:' "$tmp/passwd"
}

@test "without any file: no keys and no sudo rule of it, nothing created" {
  mkdir -p "$tmp/run/ssh-access"
  echo stale >"$tmp/run/ssh-access/old"
  echo 'old ALL=(ALL) NOPASSWD:ALL' >"$rule"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ssh-access: none"* ]]
  [ ! -e "$rule" ] && [ ! -e "$tmp/run/ssh-access/old" ] && [ ! -e "$tmp/useradd.log" ]
}

@test "another user moves the keys and the rule; the keys of the one before go" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  printf 'user=ops\nkey=%s\n' "$k2" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [ ! -e "$tmp/run/ssh-access/operator" ] && [ "$(cat "$tmp/run/ssh-access/ops")" = "$k2" ]
  grep -qx 'ops ALL=(ALL) NOPASSWD:ALL' "$rule"
}

@test "a device file edited into one that is refused gives no access, and the unit fails" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  run bash "$script"
  printf 'user=operator\n' >"$tmp/data/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not taken: user= without key=; no SSH access of it"* ]]
  [ ! -e "$rule" ] && [ ! -e "$tmp/run/ssh-access/operator" ]
}

@test "a sudo rule visudo refuses is not put in place; the unit fails" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  touch "$tmp/visudo-refuses"
  run bash "$script"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not write the sudo rule of operator"* ]]
  [ ! -e "$rule" ] && [ ! -e "$rule.new-rule" ]
  # The keys are there all the same.
  [ "$(cat "$tmp/run/ssh-access/operator")" = "$k1" ]
}

@test "a factory reset that waits or gave up leaves the partition's file; copy takes it and leaves it" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/data/ssh-access.conf"
  printf 'user=ops\nkey=%s\n' "$k2" >"$tmp/esp/ssh-access.conf"
  for hold in wait gave-up; do
    echo "$hold" >"$tmp/run/factory-reset-hold"
    run bash "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"a factory reset waits"* ]]
    [ -e "$tmp/esp/ssh-access.conf" ] && grep -qx 'user=operator' "$tmp/data/ssh-access.conf"
  done
  echo copy >"$tmp/run/factory-reset-hold"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"left it there for the factory reset still to come"* ]]
  [ -e "$tmp/esp/ssh-access.conf" ] && grep -qx 'user=ops' "$tmp/data/ssh-access.conf"
  [ -e "$tmp/run/ssh-access/ops" ]
}

@test "without /data the partition's file is applied as it is and left there" {
  : >"$tmp/run/data-missing"
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/esp/ssh-access.conf"
  run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no /data"* ]]
  [ -e "$tmp/esp/ssh-access.conf" ] && [ ! -e "$tmp/data/ssh-access.conf" ]
  [ "$(cat "$tmp/run/ssh-access/operator")" = "$k1" ] && [ -e "$rule" ]
}

@test "check FILE changes nothing and names no file; usage" {
  printf 'user=operator\nkey=%s\n' "$k1" >"$tmp/good"
  run bash "$script" check "$tmp/good"
  [ "$status" -eq 0 ] && [ -z "$output" ]
  printf 'user=operator\n' >"$tmp/bad"
  run bash "$script" check "$tmp/bad"
  [ "$status" -eq 1 ] && [ "$output" = "ssh-access: user= without key=" ]
  run bash "$script" check "$tmp/missing"
  [ "$status" -eq 1 ] && [ "$output" = "ssh-access: it is not a file" ]
  run bash "$script" check
  [ "$status" -eq 2 ]
  run bash "$script" other
  [ "$status" -eq 2 ]
  [ ! -e "$tmp/useradd.log" ] && [ ! -e "$rule" ]
}

@test "the unit: every boot before enroll and the appliance's install, a minute at most, /data not required" {
  u=$units/ironflockos-ssh-access.service
  grep -qx 'ExecStart=/usr/lib/ironflockos/ssh-access' "$u"
  grep -qx 'Before=ironflockos-enroll.service ironflockos-appliance-setup.service' "$u"
  grep -q '^After=.*ironflockos-data-layout.service ironflockos-data-missing.service boot-efi.mount' "$u"
  grep -qx 'TimeoutStartSec=1min' "$u"
  ! grep -q '^RequiresMountsFor=\|^Requires=\|^Condition' "$u"
  grep -qx 'WantedBy=multi-user.target' "$u"
}

@test "sshd reads the keys in /run besides the user's own; the image links the device's file" {
  grep -qx 'AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2 /run/ironflockos/ssh-access/%u' \
    "$repo/overlay/etc/ssh/sshd_config.d/10-ironflockos.conf"
  grep -q 'ln -sfn /data/ironflockos/ssh-access.conf "$ROOT/etc/ironflockos/ssh-access.conf"' "$repo/build/customize.sh"
  # A factory reset removes the rule in both slots.
  grep -q '"$r/etc/sudoers.d/ironflockos-ssh-access"' "$repo/overlay/usr/lib/ironflockos/factory-reset"
}

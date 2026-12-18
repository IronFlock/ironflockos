# ADR-0023: SSH access without a `.flock` comes with the boot medium

Status: accepted, 2026-12-17. First in IronFlockOS 0.20.0.

## Context

IronFlockOS gets its SSH user from the `.flock` only: `ironflock enroll` creates the swarm
owner's account with the device key in its `authorized_keys` and a sudo rule. Root cannot
log in over SSH (`PermitRootLogin no`) and no account has a password. A machine that is
not a device yet, or the IronFlock appliance's own device (whose `.flock` has no device
key), is therefore reachable on its console only.

`ironflock os install --no-flock` and `ironflock appliance install --replace-os` of
IronFlock/ironflock-cli replace a machine's Debian or Ubuntu with IronFlockOS without a
`.flock` of the cloud. The operator needs SSH to reach the new system: to wait for it, to
enroll it later with `ironflock agent configure -c`, or to install the appliance on it.
The access has to outlive an OS update, which brings a root slot with the image's
`/etc/passwd`, and an enrolment with a `.flock`, which removes the SSH user of the `.flock`
before it.

The IRONFLOCKOS partition is the one place of the new system that exists before its first
boot and that another system writes (ADR-0016, section 1). It is FAT, mounted for root
only (`umask=0077`); whoever holds the disk can read it.

## Decision

### 1. The file: `ssh-access.conf` on the IRONFLOCKOS partition

`ssh-access.conf` in the root folder of the IRONFLOCKOS partition (`/boot/efi/ssh-access.conf`
on a device; on Jetson NVIDIA's ESP) names one user and the public keys that log in as it:

```ini
# SSH access of the operator who installed this machine
user=operator
key=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLE operator@laptop
key=from="10.0.0.0/8" ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQEXAMPLE... ops
```

- **Text.** UTF-8, at most 64 KiB, no NUL byte. LF or CRLF line ends; a byte order mark at
  the start is passed over.
- **Lines.** Each line, without the spaces and tabs at its ends, is blank, a comment (`#`
  first), `user=<name>` or `key=<entry>`. `user` and `key` are written in lower case,
  without spaces before the `=`. Any other line refuses the file.
- **`user=`** exactly once when there are `key=` lines. `<name>` is 1 to 32 characters:
  `a-z` first, then `a-z`, `0-9`, `_` and `-` (the rule `ironflock` uses for the user of a
  `.flock`). Not `root`, and not an account the image has with a uid below 1000 or above
  59999 (`daemon`, `sshd`, `nobody`, ...). An account of the name with a uid from 1000 to
  59999 is used as it is (section 3).
- **`key=`** 1 to 100 times. `<entry>` is everything after `key=` (the spaces at the line's
  end left out): one line of `authorized_keys` as sshd reads it, options first if any
  (`from="..."`, `no-port-forwarding`, ...), then the key type, the key and an optional
  comment. The image's `ssh-keygen -l -f` must accept each entry on its own. The same entry
  twice counts once.
- **No `user=` and no `key=` line** (an empty file, or comments only): the device's access
  goes (section 4).

### 2. What the device keeps

The accepted file becomes `/data/ironflockos/ssh-access.conf` (the image links
`/etc/ironflockos/ssh-access.conf` to it), owned by root, mode 0600: a comment line, the
`user=` line and the `key=` lines, LF line ends, nothing else. Then the file is overwritten
(`shred`) and removed from the partition. The device's file can also be edited on the
device; it is read again at every boot, with the same rules: a device file that breaks one
gives no access (as in section 4) and fails the unit until it is mended. `ironflock` reads
the user's name there (section 7).

### 3. Every boot: the user, its keys and its sudo rule

`ironflockos-ssh-access.service` runs `/usr/lib/ironflockos/ssh-access` at every boot,
after `/data` and `/home` are mounted and before `ironflockos-enroll`, which may create
the account of a `.flock`'s swarm owner, and before `ironflockos-appliance-setup`
(ADR-0024). It takes a file from the partition (section 5), then applies the device's
file:

- **The account**, when the slot has none of the name: `useradd --create-home --shell
  /bin/bash --user-group <name>`, then `passwd --lock <name>`. When a group of the name
  exists already (`admin` on Ubuntu) `--no-user-group`, as `ironflock` does. When
  `/home/<name>` exists (on `/data`, from the slot before) and belongs to a uid from 1000 to
  59999 that no account of the slot has, the account gets that uid (`--uid`), so the home
  and its files stay its own. An account that exists is left as it is: its password, shell
  and groups are not touched.
- **The keys** go to `/run/ironflockos/ssh-access/<name>`, owned by root, mode 0644 (the
  folder 0755), one entry per line. sshd reads them besides the user's own: the image's
  `/etc/ssh/sshd_config.d/10-ironflockos.conf` has
  `AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2 /run/ironflockos/ssh-access/%u`.
  The user's `~/.ssh/authorized_keys` is never written: the device key of a `.flock` goes
  there, and `ironflock` removes it from there when the device changes hands.
- **The sudo rule** `/etc/sudoers.d/ironflockos-ssh-access`, owned by root, mode 0440:
  `<name> ALL=(ALL) NOPASSWD:ALL`, checked with `visudo -cf` before it replaces the one
  there.

The user logs in with any of the keys and has sudo without a password, as the user of a
`.flock` has. The account, its rule and its keys are made anew on every new root slot, so
the access outlives OS updates and rollbacks. It does not depend on a `.flock`: an
enrolment with any `.flock`, the appliance's own included, leaves it alone, and so does a
change of hands with `ironflock agent configure -c`.

### 4. Removing the access

Without a device file (none was ever taken, or it was removed with
`sudo rm /data/ironflockos/ssh-access.conf`), and after a file without `user=` and `key=`
lines, the next boot removes `/etc/sudoers.d/ironflockos-ssh-access` and every file in
`/run/ironflockos/ssh-access/`. The account and its home stay, without a password and
without those keys; a key the user put into its own `~/.ssh/authorized_keys` still logs in
then, without sudo. A file that names another user moves the rule and the keys to that
user; the account before stays the same way. A factory reset (ADR-0015) clears `/data`, and
with it the device's file, removes the accounts with a uid from 1000 to 59999 and the rule
in both slots; `keep-network=yes` does not keep the access.

### 5. A refused file; a factory reset; no `/data`

- **Refused.** A file that breaks a rule of section 1 is renamed to
  `ssh-access.conf.refused` (replacing an older one), its reason goes to the journal, the
  console and the splash ("The SSH access file ssh-access.conf was refused: <reason>."),
  and the unit fails. The device keeps the access it had. Renamed and not left there for the reason
  of ADR-0016, section 3.
- **A factory reset** (ADR-0015, `/run/ironflockos/factory-reset-hold`): with `wait` and
  `gave-up` the partition's file is not taken and stays there, and the device's file is
  applied as at any boot; with `copy` it is taken and left on the partition, for the
  attempt still to come.
- **Without `/data`** (`/run/ironflockos/data-missing`): the partition's file is applied as
  it is and left there; nothing is written to `/data`. The account's home is then the
  slot's own `/home`.
- **Never in the way of the boot.** The unit is limited to one minute
  (`TimeoutStartSec=1min`). Only enroll and the appliance's install wait for it, and nothing
  depends on its result: a failed or hung run still lets sshd, enroll and the agent start.
  A step that fails (the account, the keys, the rule) is reported, the others are done, and
  the unit fails.

### 6. `check`

`/usr/lib/ironflockos/ssh-access check FILE` changes nothing: exit 0 and no output when FILE
would be taken; exit 1 and one line `ssh-access: <reason>` on stderr when not, without the
file's name; exit 2 for wrong arguments. The reasons:

`it is not a file`, `it is larger than 64 KiB`, `it holds a NUL byte`, `it is not UTF-8
text`, `line <n> is not user=, key=, a comment or blank`, `line <n>: user= is given twice`,
`the user is not 1 to 32 of a-z 0-9 _ - beginning with a-z`, `the user is root`, `the user
<name> is an account of the system`, `key= without user=`, `user= without key=`, `more
than 100 keys`, `line <n>: the key is not one ssh-keygen reads`.

### 7. The contract for the CLI

`ironflock os install --no-flock` and `ironflock appliance install --replace-os` write the
file by these rules:

- **Support.** An image takes the file from IronFlockOS 0.20.0 on: in the release catalog,
  a release of version 0.20.0 or later; on a running system,
  `/usr/lib/ironflockos/ssh-access` exists. An older image leaves the file on the partition
  unread, and its machine would be reachable on the console only: the CLI refuses it.
- **The place.** `ssh-access.conf` in the root folder of the IRONFLOCKOS partition. On a
  mounted partition write it under another name (`.ssh-access.conf.part`) and rename it;
  into an image before its first boot it is complete anyway.
- **The content.** One `user=` line with the name of the login used (`admin` for a login as
  root, which cannot log in to IronFlockOS), and one `key=` line per key of that login's
  `authorized_keys` or of `--ssh-key`, as the CLI chose them, each a single line. Mode and
  owner on the partition do not matter.
- **The result.** After the first boot the file is gone from the partition, the line
  `ssh-access: took ssh-access.conf from the IRONFLOCKOS partition: user <name>, <n> keys`
  and `ssh-access: user <name>: <n> keys, sudo without a password` are in
  `journalctl -u ironflockos-ssh-access`, and `ssh <name>@<machine>` logs in with one of
  the keys. A refused file is `ssh-access.conf.refused`, with
  `ssh-access: refused ssh-access.conf: <reason>; renamed to ssh-access.conf.refused`.
- **What the CLI leaves alone.** The account named by `user=` in
  `/etc/ironflockos/ssh-access.conf` is IronFlockOS's. `ironflock enroll` and
  `ironflock agent configure -c` never delete it (`userdel`) and never change
  `/etc/sudoers.d/ironflockos-ssh-access` or `/run/ironflockos/ssh-access/`, also when a
  `.flock`'s swarm owner has the same name. On every root slot the access is in place
  before enroll runs, so `ironflock` finds the account there and records it as one it did
  not create; on a device where an access of that name came after `ironflock` created the
  account, `ironflock` must not delete it either. It may still add and remove the device
  key's line in that user's `~/.ssh/authorized_keys` and its own
  `/etc/sudoers.d/ironflock-<name>`.

## Consequences

- A machine installed without a `.flock` is reachable over SSH from its first boot, by the
  keys of the person who installed it, and stays so through OS updates and enrolments.
- The keys lie on the FAT partition from the install to the first boot. They are public
  keys: whoever reads them learns who may log in, nothing that logs in.
- Whoever can write the IRONFLOCKOS partition (with the disk in another computer) can give
  themselves SSH access with sudo. That holds today for a `.flock` already.
- The access stays after the machine got another owner until somebody removes it
  (section 4); the plan `ironflock` shows before the install says so.
- The installer stick does not carry `ssh-access.conf` to the disk it installs: the file is
  for `ironflock os install`. A later release can add it as for `proxy.conf`.

## Alternatives considered

- **The operator's keys in the `.flock`.** The `.flock` is the platform's, made for every
  OS, and a machine converted with `--no-flock` has none.
- **The keys in the user's `~/.ssh/authorized_keys`.** That file is the `.flock`'s: enroll
  writes the device key there and removes it when the device changes hands. Two writers on
  one file would remove each other's lines.
- **A password.** IronFlockOS has no account with a password unless one is set at the
  device (ADR-0020); SSH takes keys only.
- **Two files, the user and `authorized_keys`.** One file is taken or refused as a whole.

# ADR-0024: An appliance on IronFlockOS: its host part on every slot, its trial, its first-boot install

Status: accepted, 2026-12-17. First in IronFlockOS 0.20.0.

## Context

`ironflock appliance install` of IronFlock/ironflock-cli installs the IronFlock appliance on a
machine: its files under the install directory (`/opt/ironflock` by default, on `/data` on
IronFlockOS) and a host part in the root slot: units in `/etc/systemd/system`, `/etc/ironflock`,
Docker's settings and drop-ins, a journald drop-in, masked sleep targets, the registry login of
`/root/.docker/config.json`. An OS update brings a root slot without that host part, so the
appliance does not start after it. ADR-0020 (section 9) leaves the appliance to that
repository and gives the image no folder of host files to copy.

A slot that the device-agent never marks good falls back at its next boot (ADR-0007), but
nothing restarts the machine for that. On an appliance the agent's platform is the appliance
on the same machine: a slot on which the appliance does not start stays in use, the appliance
down, until somebody restarts it.

`ironflock appliance install --replace-os` replaces a machine's Debian or Ubuntu with
IronFlockOS and installs the appliance on its first boot, from options it stages on the
IRONFLOCKOS partition, beside the files of ADR-0016 and ADR-0023.

## Decision

### 1. Who does what

The CLI knows the appliance's host part and how to make it; the image knows the slots and the
boot. So the host part is made by a command of the slot's own `/usr/bin/ironflock`, which the
image runs at the right moment; the image decides when, how often and how long, and what
happens when it fails. The image never writes a file of the appliance's host part itself.
Every file of this ADR on `/data` or on the IRONFLOCKOS partition is written by the side this
ADR names and read by the other.

### 2. `appliance.conf`: the machine has an appliance

`/data/ironflockos/appliance.conf`, which the image links as `/etc/ironflockos/appliance.conf`,
says that the machine has an installed appliance:

```ini
install-dir=/opt/ironflock
```

- **Written by the CLI** when `appliance install` has finished, and by any later appliance
  command that finds the appliance installed and the file missing. Written under another
  name in the same folder, synced, renamed; owned by root, mode 0644.
- **Removed by the CLI** with `appliance remove` (and `--purge`), before it removes the host
  part.
- **Format.** At most 4 KiB of text, `key=value` lines, `#` comments and blank lines.
  `install-dir=` exactly once: an absolute path of `A-Za-z0-9._/-` that is not `/` and has
  no `..` part. The image reads only `install-dir`; the CLI may add keys of its own, which
  the image passes over. A file the image cannot read by these rules restores nothing: the
  journal says why and the unit fails.

### 3. The host part on every new root slot

`ironflockos-appliance-host.service` runs `/usr/lib/ironflockos/appliance-host restore` at
every boot while `/etc/ironflockos/appliance.conf` exists and the slot has no
`/var/lib/ironflockos/appliance-host` (a file in the root slot, which an update replaces).

- It runs `/usr/bin/ironflock appliance restore-host --install-dir <install-dir>` as root,
  stdin `/dev/null`, `HOME=/root`, stopped after 150 seconds (`timeout`).
- **Exit 0**: the image writes `/var/lib/ironflockos/appliance-host` (the time, UTC) and the
  slot is done. **Anything else**: the unit fails, the journal and the console say so, and
  the next boot of the slot runs it again. A slot without the command (its CLI is older) is
  the same: exit 2.
- **Order.** After `/data` and `/opt/ironflock` are mounted; before `docker.service`,
  `ironflockos-enroll.service` and `ironflock-device-agent.service`, which then start with
  the host part in place. Limited to three minutes: Docker and the agent wait for it no
  longer.

`ironflock appliance restore-host --install-dir DIR` (a command of the CLI's units, hidden
from the help) must:

- make the whole host part of the appliance installed in DIR as `appliance install` makes it
  on IronFlockOS: units with `/usr/bin/ironflock`, `/etc/ironflock` with its record, Docker's
  `daemon.json` keys and drop-ins, the proxy drop-ins, the journald drop-in, the masked sleep
  targets, the registry login in `/root/.docker/config.json` from DIR's `license.env`;
- read what it needs from `/data` only (DIR and its own files there), as the slot holds
  nothing of it;
- need no network, and not need Docker or the agent running: they start after it. It must
  not wait for a unit to start: `systemctl daemon-reload`, then `systemctl enable` and
  `systemctl start --no-block` for the units it makes (a unit enabled during the boot is not
  started by it);
- be idempotent: run again on a slot that has everything, it changes nothing and ends with 0;
- end with 0 when everything is in place, else with the CLI's exit codes (1 failed, 2 usage,
  3 precondition), within two minutes;
- write nothing on the IRONFLOCKOS partition and nothing of this ADR's image files.

### 4. The trial of a new slot under an appliance

- **The mark.** When RAUC installs a root slot on a machine with
  `/etc/ironflockos/appliance.conf`, `rauc-post-install` writes `/var/lib/ironflockos/appliance-trial`
  into the new slot (`from=<the booted slot's boot name>` and `written=<UTC time>`, mode 0644).
  A mark that cannot be written is said in the journal and never fails the install.
- **The watch.** `ironflockos-appliance-trial.service` runs while the slot has the mark and
  looks once a minute:
  - The trial ends, the mark goes, when `/run/ironflock-device-agent/connected` exists (the
    agent has reached its platform, which on an appliance is the appliance) or the slot is
    proven (`/var/lib/ironflockos/slot-proven`, ADR-0022).
  - After 30 minutes of uptime without that, the mark goes first (the trial is once only:
    a crash after it does not bring it back) and then, if the machine still has
    `appliance.conf`, the agent is enrolled (`/opt/ironflock/device-agent/enrolled`) and
    RAUC names another root slot whose boot status is `good`: `rauc status mark-bad booted`,
    and the machine restarts (`systemctl reboot`), also when the mark failed, as no boot
    loader keeps a slot that nobody marked good. It comes back on that slot, whose host part
    is still there. Without one of the three the slot stays and the journal says why.
- The restart happens at most once per installed slot: the mark is in the slot, the old slot
  has none, and a slot marked bad is not booted again until an update writes it anew.
- The trial needs this release on both sides: the mark is written by the post-install of the
  system that installs the update. The first update from a release before 0.20.0 has no
  trial; its new slot restores the host part (section 3) all the same.
- Network profiles on trial (ADR-0016) are judged by the same mark of the agent and are not
  touched by this.

### 5. The staged first-boot install: the files

The CLI stages the install in the folder `appliance` in the root of the IRONFLOCKOS partition
(`/boot/efi/appliance/` on the device):

- **`install.conf`** (required: without it nothing is done). UTF-8 text, at most 64 KiB, no
  NUL byte, LF or CRLF. Each line is blank, a comment (`#` first) or `arg=<value>`: `<value>`
  is everything after `arg=` up to the line end, as it is (an empty value is an empty
  argument). At most 200 `arg=` lines. They are the arguments of `ironflock appliance
  install`, in their order, after those of the image (section 6), for example:

  ```ini
  # staged 2026-12-17T10:00:00Z by ironflock 2.8.0
  arg=--version
  arg=1.6.60
  arg=--tls
  arg=--tls-cert
  arg=/boot/efi/appliance/tls.crt
  arg=--tls-key
  arg=/boot/efi/appliance/tls.key
  ```

  Refused, and the install gives up at once (section 6): another line, more than 200
  arguments, and an argument that is or begins with one the image gives or that would make
  it wait or leave the machine: `--yes`, `--json`, `--license`, `--license-file`, `--host`,
  `--hosts`, `--parallel`, `--interactive`, `--help`, `-h` (each also as `<flag>=...`).
- **`license.env`** (optional): the license key in the CLI's form, one line
  `LICENSE_KEY=<key>`, the key a UUID. The image gives it to the install as
  `--license-file /boot/efi/appliance/license.env`.
- **Other files** the arguments name, as `/boot/efi/appliance/<name>`: regular files directly
  in the folder, names of `A-Za-z0-9._-` beginning with a letter or digit.
- The CLI writes the folder before the machine boots IronFlockOS (into the image, or onto a
  partition it has mounted: `install.conf` last, under another name and renamed). Each
  staging should differ from the one before in `install.conf` (a comment with the time is
  enough): the image tells stagings apart by the SHA-256 of `install.conf`.

### 6. The staged first-boot install: the run

`ironflockos-appliance-setup.service` runs `/usr/lib/ironflockos/appliance-setup` when
`/boot/efi/appliance/install.conf` or `/data/ironflockos/appliance-setup/state` exists.

- **When.** After `docker.service`, `ironflockos-enroll.service`, `ironflockos-ssh-access.service`
  (ADR-0023) and `ironflockos-appliance-host.service`. It tells systemd it is ready (`Type=notify`)
  once it has decided what to do and put that on the splash ("The IronFlock appliance is
  being installed (attempt N of 3). This takes a while."), at most two minutes after its
  start; the attempts then run beside the rest of the system, which waits for none of them.
  Plymouth quits after that decision, so its message stays below the picture.
- **Not now.** While a factory reset holds the IRONFLOCKOS partition's files
  (`/run/ironflockos/factory-reset-hold`, ADR-0015) or the machine has no `/data`
  (`/run/ironflockos/data-missing`), nothing is done and the folder stays for a later boot.
- **The command**, as root, stdin `/dev/null`, `HOME=/root`, after waiting up to two minutes
  for NetworkManager to be connected:

  ```sh
  /usr/bin/ironflock appliance install --yes --json [--license-file /boot/efi/appliance/license.env] <args>
  ```

  stopped after 3 hours (`timeout --kill-after=2min 3h`, exit 124 or 137). Its stdout becomes
  `/data/ironflockos/appliance-setup/result.json`; its stderr goes to the journal. The
  arguments' values are not logged.
- **Attempts.** Three. Before an attempt its number is written (`state=installing`), so an
  attempt that a power loss or a restart cuts short counts. Exit 0: done. Exit 2, 3 or 4
  (usage, precondition, declined): the install gives up at once, as another attempt ends the
  same. Any other end: the next attempt after 2 minutes, then after 10 minutes; a boot in
  between starts the next one at once. After the third: the install gives up.
- **A boot that finds an attempt cut short** (`state=installing` of the staging on the
  partition): done if `/etc/ironflockos/appliance.conf` exists (the install had finished),
  else the next attempt, or giving up when it was the third.
- **Done.** `state=done` is written and synced, then every file of the folder is overwritten
  (`shred`) and removed, and the folder too: the license key is then only in the install
  directory's `license.env`, where the CLI put it.
- **Giving up.** In this order, each step synced: the folder's files are copied to
  `/data/ironflockos/appliance-setup/staged/` (folder 0700, files 0600, owned by root); a
  `license.env` with a UUID key becomes `<install-dir>/license.env` (`LICENSE_KEY=<key>`,
  owned by root, mode 0600) unless that file holds a UUID key already; `state=gave-up` with
  the reason is written; the folder on the partition is shredded and removed. The reason goes
  to the journal, the console and, while Plymouth runs, the splash; and at every later boot
  while no appliance is installed (no `appliance.conf`) to the splash again: "The appliance's
  install gave up: <reason>. Log in over SSH and run: sudo ironflock appliance install".
  `<install-dir>` is `/opt/ironflock`, or the value of `--install-dir` among the arguments.
  SSH, the agent and everything else of the machine run on; nothing is tried again by
  itself. `sudo ironflock appliance install` over SSH goes on with the same license and,
  from `ironflock` 2.9.0, with the options of `staged/install.conf`: one given on the command
  line goes before the staged one. Before 2.9.0 the options had to be given again.
- **A boot that finds `done` or `gave-up`** with the same staging still on the partition (a
  power loss before it was removed, or a copy to `/data` that failed) finishes: for `gave-up`
  the steps of giving up again, each of them idempotent, then the removal. A different staging starts anew:
  attempt counter, `result.json` and `staged/` of the one before go.
- Every way through ends without a loop: at most three attempts per staging, and never a
  restart of the machine.

### 7. The state, also over SSH

`/data/ironflockos/appliance-setup/` (owned by root, mode 0755) holds:

- **`state`** (mode 0644, written under another name and renamed), `key=value` lines:

  | key | value |
  |---|---|
  | `state` | `waiting` (taken, an attempt comes, see `next`), `installing` (attempt `attempt` runs), `done`, `gave-up` |
  | `attempt` | the number of the attempt that runs or ran last (0 before the first) |
  | `attempts` | how many there are: 3 |
  | `staged` | the SHA-256 of the staging's `install.conf` |
  | `updated` | when this was written (UTC, `YYYY-MM-DDTHH:MM:SSZ`) |
  | `next` | with `waiting`: when the next attempt starts (UTC) |
  | `exit` | the exit code of the last attempt's command, once one ended |
  | `reason` | with `gave-up`, and after a failed attempt: why, one line |

  Readable by any user: `cat /data/ironflockos/appliance-setup/state` needs no `sudo`.
- **`result.json`** (mode 0600): what the last attempt's `ironflock appliance install --json`
  printed, the appliance's URL and admin login after a good one, or the CLI's
  `{"error":{"kind":...,"message":...}}`. `sudo cat` it.
- **`staged/`** after giving up (section 6).

How the CLI's `--host` waits: before the machine's first boot has got that far, there is no
`state`, and `sudo -n test -e /boot/efi/appliance/install.conf` succeeds; the install runs
while `state` is `waiting` or `installing`; it has ended with `done` (then `result.json`) or
`gave-up` (then `reason`). `journalctl -u ironflockos-appliance-setup` (with `sudo`) has the
whole run.

### 8. Factory reset, the installer stick

- A factory reset (ADR-0015) clears `/data`, with `appliance.conf`, the install state and
  the appliance's files. It does not remove a host part from the slots; with no
  `appliance.conf` nothing restores it on a new slot, and the units find no appliance.
- The installer stick masks the three units and does not carry `appliance/` to the disk it
  installs.

### 9. The contract for the CLI

- **Support.** IronFlockOS 0.20.0 and later: in the release catalog, a release of version
  0.20.0 or later; on a running system, `/usr/lib/ironflockos/appliance-setup` (the staged
  install) and `/usr/lib/ironflockos/appliance-host` (the restore and the trial) exist. An
  older image ignores the folder and never restores the host part.
- **The image's own `ironflock`** (`IRONFLOCK_VERSION` in `profiles/base/versions`) is 2.8.0
  or later: an older one does not know `restore-host` and ends with 2, and refuses the
  arguments of a staged install. The QEMU test checks that the image's `ironflock` has the
  command.
- **`appliance install` on IronFlockOS** writes `appliance.conf` (section 2), gives its units
  `/usr/bin/ironflock`, and keeps everything `restore-host` needs on `/data`. As the
  first-boot service runs it: it reads no terminal (`--yes --json`), takes the key from
  `--license-file`, ends with 3 when the cloud refuses the key (so no attempt is wasted),
  prints its result as one JSON object on stdout, and can run again after an attempt that
  was cut short. Without `--license-file` it takes a UUID key it finds in the install
  directory's `license.env`.
- **`appliance remove`** removes `appliance.conf` first.
- **`restore-host`** as in section 3.
- **`--replace-os`** stages `appliance/` as in section 5, `ssh-access.conf` as in ADR-0023,
  and waits over SSH as in section 7.

## Consequences

- An appliance on IronFlockOS survives an OS update without help: its new slot gets the host
  part before Docker and the agent start.
- A slot on which the appliance does not come up costs 30 minutes and one restart, and the
  machine is back on the slot it came from, with the appliance as it was.
- A machine converted with `--replace-os` installs its appliance on its first boot,
  unattended, and is reachable over SSH whatever the install does.
- The license key lies on the IRONFLOCKOS partition from the staging to the first boot's end
  of the install; then it is only on `/data`.
- An appliance that runs on IronFlockOS without the agent enrolled has no trial: nothing tells
  the image whether it runs.

## Alternatives considered

- **The image copies the host part from the old slot.** `rauc-post-install` could copy
  `/etc/systemd/system` and `/etc/ironflock` into the new slot. It would carry files the new
  system may not want (an older unit, a key Docker of the new system does not read) and
  repeat the CLI's knowledge in the image; ADR-0020 rejected a generic folder of host files
  for that reason.
- **The image restarts the machine through the agent.** The agent marks the slot good, but
  it knows nothing of the appliance's units; the trial is the image's, like the boot's other
  timers.
- **Attempts across restarts.** A restart per failed attempt would hold the machine in a
  loop of boots for an install that cannot work, against the rule that the device always
  comes online.

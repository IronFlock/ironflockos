# Testing IronFlockOS

Three layers, from fast to slow. The first two run on every pull request and
are required by `ci-ok`; the third is a written checklist per target, because
CI has no GPU, no Raspberry Pi and no Jetson.

| Layer | Command | Where |
|-------|---------|-------|
| unit | `just test` (bats, `test/unit/`) | `gate` job |
| image in QEMU | `just qemu-test TARGET VARIANT` (`test/qemu/run.py`) | `test-<image>` jobs (`qemu-test.yml`), each after its own image, under KVM |
| hardware | the checklist below | a person with the device, evidence attached to the work-package issue |

Next to these, `security.yml` scans the packages of every image, through the
harness's `rootfs-recipe` input, on pull requests and every Monday. The harness
runs `just rootfs TARGET VARIANT KERNEL` once per image; it builds the root tree
in `ROOTFS_WORK`, without a disk image. Then `trivy rootfs` writes:

- the vulnerabilities with a fix, as SARIF, which `security / report` counts
  and code scanning shows (category `rootfs-<image>`);
- the CycloneDX SBOM of all packages, as the artifact
  `security-rootfs-sbom-<image>`.

Accepted findings go into `security/vex.openvex.json` or `.trivyignore.yaml`
with a reason and an expiry date.

## Unit tests

`test/unit/*.bats` cover the build library (`build/lib.sh`: configuration
parsing that never runs code, templates without holes, sizes, the matrix axes),
the os-release contract, the distribution's names (`branding.bats`:
`build/branding.sh` against trees shaped as Ubuntu's and Debian's `base-files` leave
them, and the overlay's `/etc/issue`), the target templates (GRUB A/B contract, RAUC
`system.conf`, slot sizes), `build/bake.sh` against a fake download base (the
pinned `ironflock`, its signature, what `ironflock bake` must leave), and the
image's own scripts in `overlay/usr/lib/ironflockos` run against a temporary
directory, the enrolment with a fake `ironflock` that ends with each of its
exit codes. The factory reset
(`factory-reset.bats`) runs against folders that stand for the data partition
and the root slots, with fakes for `mount`, `mkfs.ext4`, `lsblk`, `blkid`,
`findmnt`, `grub-editenv`, `sync` and `timeout`: a power loss at each call of
them, a command that does not end, failed steps through folders that take no
new files, and, where `mawk` is installed, Debian's awk. Each failure path
shows that the boot goes on, that the attempt is counted (three, then the
reset gives up), and what the record says.
The network profiles (`network-profiles.bats`) run against folders that stand
for the IRONFLOCKOS partition and `/data/network/connections`, with every rule a
profile has to meet. The SSH access without a `.flock` (`ssh-access.bats`,
[ADR-0023](adr/0023-ssh-access-without-a-flock.md)) runs against folders that
stand for the IRONFLOCKOS partition, `/data`, `/run` and `/etc/sudoers.d`, with
fakes for `getent`, `useradd`, `passwd` and `visudo` and keys that `ssh-keygen`
makes: every rule of `ssh-access.conf`, the factory reset's holds, a device
without `/data`. The appliance on IronFlockOS
([ADR-0024](adr/0024-an-appliance-on-ironflockos.md)) runs against a fake
`ironflock`: its host part on a new slot (`appliance-host.bats`, with fakes for
`rauc` and `systemctl` for the trial of an updated slot), and its install staged on
the IRONFLOCKOS partition (`appliance-setup.bats`): a good run, a run cut short by a
power loss at each point the state can be in, no network, a key the cloud
refuses, the refused stagings, the state the CLI reads over SSH. The trusted CAs (`ca.bats`) run against folders that
stand for the IRONFLOCKOS partition, `/data` and the trust store, with a fake
`update-ca-certificates` and certificates that `openssl` makes. The RAUC
backends of the Raspberry Pi (`rpi-tryboot.bats`) and of Jetson
(`tegra-rootfs-ab.bats`, with its health gate; `tegra-capsule.bats`, its boot
firmware lane) run against fakes of the firmware's interfaces ("Raspberry Pi image checks", "Jetson root tree
checks"). The boot script's service (`boot-script.bats`) runs against folders that
stand for the IRONFLOCKOS partition and the slot's `/usr/lib/ironflockos/boot`, with
fakes for `grub-editenv`, `grub-script-check` and `sync`: the change-over from
0.17.0's partition and the order of its renames, each state a cut leaves, staging and
its refusals, the trial's confirmation and failure, the retry (a first unconfirmed trial stages the
version again, the second fails it for good, a higher version or a confirmation
resets the count, a cancel does not count), an update that cancels it. The
loader and the script are checked as files: their versions and last lines, only
modules built into Debian's signed GRUB, what the loader writes to `grubenv` and its
choices; where `grub-script-check` is installed (CI's unit job installs `grub-common`),
both and 0.17.0's script pass it. GRUB's behaviour itself is the QEMU test's. They need bash, bats and openssl only:

```sh
just test
```

## Image tests in QEMU

`test/qemu/run.py` takes the artefacts of `just build` from `out/`, copies the
disk image, grows the copy to 20 GiB (32 GiB for `nvidia`) and boots it with UEFI firmware (OVMF). The
image is the shipped one; the only change to the copy is one value in its
`grubenv`, `IRONFLOCKOS_CMDLINE=systemd.debug_shell=ttyS1 ironflockos.boot=text`,
which gives a root shell on the second serial port (on arm64 `hvc0`, a virtio
console: QEMU's `virt` machine has one UART) and boots on text, so that the
kernel's messages are on the serial console; the steps of the screen take
`ironflockos.boot=text` out for their boots and put it back. The script drives
that shell; the first serial port (kernel and systemd console) is written to
`console.log`. Because `grubenv` is on the IRONFLOCKOS partition, the shell is
there on both slots, also after an update.

With `--secure-boot` the firmware is the build with Microsoft's keys enrolled
and Secure Boot on (`OVMF_CODE_4M.secboot.fd` with `OVMF_VARS_4M.ms.fd` on q35
with SMM; `AAVMF_CODE.ms.fd` with `AAVMF_VARS.ms.fd`), as PCs ship (ADR-0011).
CI boots that way in every image test except the `-rt` ones, which keep the path
with Secure Boot off tested, in both install tests and in `release.yml`'s
`e2e` (below).

Sequence:

1. **First boot.** System state `running`; os-release carries the image id; the
   IRONFLOCKOS partition boots the image's own shim, MokManager and Debian's signed
   GRUB (byte for byte the packaged files), without shim's fallback; shim's MOK
   table reached the kernel (`MOKvar=` in its EFI boot line), and Secure Boot
   is what the test asked for, by the kernel's boot log and `mokutil --sb-state`
   (not on `-rt` kernels, which turn EFI runtime services off); with it on, the
   kernel is locked down in integrity mode;
   `systemd-repart` created `rootfs-b` (same size as `rootfs-a`) and `data` (grown
   to the disk); `/data` and its bind mounts are in place, `/apps` the bind mount
   of `/data/apps` with Docker and the agent ordered after it and
   `ironflockos-apps-check` content, and an app's file is written there; machine-id
   initialised; SSH host keys on `/data` and none in `/etc/ssh`; `sshd` refuses
   root and passwords; no account has a password; RAUC reports slot A booted with
   the right compatible, tried and not marked good by anything at boot (the
   test then marks it, as the device-agent does once it reaches the platform;
   the test `.flock`'s agent never does); Docker's data-root is on `/data` and, with
   `--docker-image-tar`, `hello-world` runs; `fwupdmgr` answers. With the test
   `.flock` the harness puts on the IRONFLOCKOS partition (a throwaway key, useless to
   the platform; `--no-flock` leaves it out) the slot is enrolled: SSH user, sudo
   rule and agent unit exist, the hostname is the `.flock`'s name, the `.flock` has
   left the IRONFLOCKOS partition and the agent's copy is 0600.
   The harness puts an `ssh-access.conf` on the IRONFLOCKOS partition as well
   ([ADR-0023](adr/0023-ssh-access-without-a-flock.md)), for a user of its
   own and a key it makes: the file has left the partition for a 0600 copy on
   `/data`, the user's password is locked, `sshd` reads the keys in `/run`
   besides the user's own, and the user logs in over SSH (to 127.0.0.1, in the
   VM) with the key and runs `sudo -n`. A file for `root` is refused: `check`
   says why, the unit fails, the file is renamed `.refused`, and the access
   stays. The same login works through the change of hands below (enrolled
   with another device's `.flock`, and back), after the reboot (step 2) and
   on slot B after the update (step 3), whose first boot created the account
   again with the uid of its home on `/data`; the factory reset (step 5)
   removes it.
   Then `ironflock` (IronFlock/ironflock-cli) in the image: it is
   `/usr/bin/ironflock`, nothing named `ironflock-init` is left, and
   `ironflock version` is the `ironflock_version` of `image.json`;
   `ironflock status --json` names the image, its version and the booted slot
   and, enrolled, the agent with the `.flock`'s device; `agent install`,
   `agent remove` and `self-update` (the OS update brings `ironflock`) refuse
   (exit code 3), as root and not; `ironflock enroll` does
   not accept a `.flock` that is not JSON (exit code 4) and leaves it where it
   is; none of them changes anything. Enrolled, the same file as the newest
   `.flock` on the IRONFLOCKOS partition is kept as `.rejected` and the
   enrolment takes the agent's copy; `agent configure -c` refuses while a
   factory reset is requested and with a proxy flag.
   Then `ironflock os` on the device as it was written (WP-5.2 and WP-5.3 of
   the CLI's plan; slot A runs and is good, slot B holds nothing):
   `ironflock os rollback --yes` refuses with exit code 3 and says that slot B
   holds no system yet, and with `--json` the error object on stdout is of
   the kind `precondition`; grubenv and RAUC's slots are as they were, and
   GRUB would start slot A. `ironflock os update --yes --download-base
   <the test host>` reads the test catalog (below, "What `os update`
   needs") and refuses it with exit code 1, the catalog refused for its
   signature (with `--json` an error of the kind `failed`); the host was
   asked for the catalog once per run and for nothing else,
   `/var/cache/ironflockos` keeps no bundle and no copy of the catalog, and
   the slots are as they were. `ironflock os reset --yes` (WP-5.5) refuses
   with exit code 3, text and `--json`, run as `nobody` ("must run as root")
   and, as root, while another device's `.flock` waits on the IRONFLOCKOS
   partition (the device would enroll with it after the reset instead of
   waiting for one; the message names the file). A refused `os reset`
   requests nothing: the request, its part files and the `.flock` files on
   the partition are as they were, and so are grubenv and RAUC's slots.
   Without that `.flock` the device as written would reset; the reset runs in
   step 5. Then the device changes
   hands: its owner, logged in over SSH, runs `sudo ironflock agent configure -c`
   with the `.flock` of another owner; the command outlives the owner's session,
   which it ends, and the device is the other device (the agent's copy, the
   hostname, the other owner's account and sudo rule; the first owner's are
   gone). Configured back as root, it goes on as the first device.
   For `nvidia`, on a VM without a GPU: the `nvidia` module and the driver
   packages are at the pinned versions and the module is built for the running
   kernel; no compiler, DKMS or kernel headers are left; nouveau is blacklisted
   in the initramfs; neither nouveau nor nvidia is loaded and
   `nvidia-persistenced` is not enabled; Docker lists the `nvidia` runtime;
   `nvidia-ctk` and `nvidia-container-cli` run.
   Then the appliance's install staged on the IRONFLOCKOS partition
   ([ADR-0024](adr/0024-an-appliance-on-ironflockos.md), sections 5 to 7), run by
   `ironflockos-appliance-setup` with a stand-in for `ironflock` that logs its
   arguments and ends as the test says (a drop-in points the unit at it; a real
   install needs a license and the CLI's side): a good run (the staged
   arguments after `--yes --json --license-file`, `state=done`, nothing of the
   staging and no key left on the partition, the state 0644, the result 0600);
   a key the cloud refuses (exit code 3: given up after one attempt, the key in
   `/opt/ironflock/license.env`, 0600, the staging kept in `staged/`); no
   network (three attempts, then given up); and under KVM a power loss in the
   middle of an attempt (`sysrq b`): the boot after it counts the attempt and
   the next one finishes. SSH works after each; nothing of it stays.
   Then the time: chrony runs and systemd-timesyncd is gone; a `ptp.conf` that
   names the VM's interface gives chrony a PTP source and starts `ptp4l` and
   `phc2sys`; `role=server` gives `ptp4l` the master's settings and takes the
   source away; removing the file stops them. QEMU's interface has no hardware
   time stamps, so this checks the wiring; PTP itself is on the hardware
   checklist.
   Then the proxy: a `proxy.conf` reaches Docker (`docker info` names the proxy,
   and `NO_PROXY` holds `localhost` and the file's `no_proxy`), the agent's
   environment while it runs, and chrony (`ntp=`); `proxy.env` is readable by
   root only. Nothing listens on the proxy address: a real proxy is on the
   hardware checklist.
   Then the trusted CAs ([ADR-0021](adr/0021-trusted-cas-come-with-the-boot-medium.md)):
   `ironflockos-ca` and its path unit run and the device has no extra CA. The
   test makes a corporate chain in the VM with `openssl`: a root CA, a sub CA,
   and a server certificate for `localhost` from the sub CA. curl refuses
   `openssl s_server` with that certificate (exit code 60), and the two CAs go
   to the IRONFLOCKOS partition as `ca.crt`.
   Then a network profile ([ADR-0016](adr/0016-network-profiles-from-the-ironflockos-partition.md)):
   a profile for a static address, the address, gateway and DNS server the VM
   has from DHCP on its card matched by MAC address, as `ironflock os install`
   writes one, goes to the IRONFLOCKOS partition's `network/` folder, and
   `network-profiles check` accepts it.
2. **Reboot.** machine-id, SSH host key, the persistent journal and the app's
   file in `/apps` survive. On
   an `-rt` image (`--kernel rt`) the kernel reports `PREEMPT_RT` first, a new
   `rt.conf` reaches grubenv through `ironflockos-rt-tuning`, and after the reboot
   `isolcpus`, `nohz_full` and `irqaffinity` are on the kernel command line.
   The `proxy.conf` put on the IRONFLOCKOS partition before the reboot has replaced
   the device's (mode 0600) and left the partition, and Docker uses it; the test
   then removes the proxy. The `ca.crt` has left the partition for
   `/data/ironflockos/ca.crt` (mode 0644, the two certificates), the trust store
   holds both, one file each in `/usr/local/share/ca-certificates/ironflockos`,
   the journal names the root CA, and curl accepts the test's server. The CAs
   stay until slot B has shown it trusts them. The network profile has left the
   partition for `/data/network/connections` (mode 0600, root's), and
   NetworkManager runs the card on it: the address without DHCP's `dynamic` flag, the default route
   through the gateway, and the host still answers. The profile is on trial
   (`ironflockos-network-profiles-trial` runs); the test writes the agent's mark of
   a connection, which its own agent never earns, and the trial ends with the
   profile kept. It stays for the rest of the test (QEMU's DHCP would hand out
   the same address).
   **The screen** ([build.md](build.md#the-screen)). Every boot so far was on
   text (`ironflockos.boot=text` in `IRONFLOCKOS_CMDLINE`, as the checks read the
   serial console): no Plymouth, a login prompt on tty1. The VM has a screen
   (`VGA` on amd64, `virtio-gpu-pci` on arm64), a virtio keyboard and tablet,
   and a QMP socket; the test reads the screen with `screendump` about once a
   second while it restarts and compares each frame with the splash it should
   show: the picture centred on its background colour, faded in by some
   amount, and nothing else. The rule for a boot: once the picture shows
   after the kernel started, nothing else is on the screen, and from the
   first answer of the root filesystem's shell to the end of the boot (and
   five seconds after) it is the splash only, never fading back; empty
   screens and dips before that answer, after the picture showed, are
   counted in the log, not failed: QEMU's graphics drivers start with an
   empty framebuffer when they take the screen from the firmware's.
   *Splash:* the initramfs carries Plymouth, the
   theme and IronFlock's logo; with random bytes as `splash.cpio` the device
   boots with the splash, the kernel says `Initramfs unpacking failed`, and
   from before the root filesystem's system answered to the end of the boot
   the screen shows IronFlock's logo on black, faded in and never back;
   Plymouth started in the initramfs (its start, which keep-splash writes to
   the journal when it ends Plymouth, before systemd's
   `UserspaceTimestampMonotonic`) and is gone at the end;
   `ironflockos-splash` removes the damaged archive; tty1 is in front, in
   graphics mode, without a login prompt; an error written to the kernel's log
   reaches the serial console and leaves the screen as it is, and so do 30
   seconds; every input device has `ID_INPUT=1`, one is a keyboard. *Own
   splash:* a temporary file in `/data/ironflockos/screen` changes nothing; a
   picture and `splash.conf` (`#204060`, `animation=none`), written as an app
   writes them, become `splash.cpio`; a file that is no PNG, one larger than 4
   MiB, one with a `tEXt` chunk and a `splash.conf` with an unknown key are
   refused, the journal says why, and the archive stays; the running system's
   theme has the picture for the shutdown; the next boot shows the picture on
   `#204060` from before the root filesystem on, and Plymouth's shutdown splash
   ran at the restart. The update keeps the archive; the factory reset removes
   it. *Keys* (QMP `send-key`): Esc to a Plymouth started by hand shows the
   messages and Esc again the splash; Ctrl+Alt+F2 switches to tty2, which gets
   a login prompt, and Ctrl+Alt+F1 back to tty1. Enrolled, a SHA-512 hash in
   `/data/ironflockos/console-password` becomes the enrolled user's password
   and no other account's (root stays `*`), `sshd -T` still says no to
   passwords for that user and root, the user logs in on tty2 with it (the
   user's shell on tty2 after PAM's session in the journal), and without the
   file the password is locked again. The boot
   menu and its "Firmware setup" are checked in the rendered `boot.cfg`
   (`test/unit/screen.bats`), not in QEMU. *GRUB's colour* (WP-8.7): after
   the own splash step `splash.env` names its colour, and the next boot
   shows the whole screen in that colour before the kernel starts (by the
   kernel's uptime at the shell's first answer, after the firmware's last
   picture); from there to the end only that colour, empty screens of it or
   black, and the splash, and the rule above. An empty screen of another
   colour fails, and so does anything else; the one frame QEMU's standard VGA
   shows while the kernel's `bochs` driver sets its mode, the screen before
   read with 24 bits a pixel, counts as an empty one only when its bytes are
   exactly that screen's; and QEMU's own "Display output is not active." on
   arm64, which it draws while virtio-gpu has no mode, is no picture of the
   guest's, allowed only before the root filesystem's system answers and
   never taken for the firmware's. GRUB draws no picture (a later work package). The
   kernel command line keeps the console off the screen
   (`fbcon=map:9`), and after the boot the framebuffer console is bound
   again. Not tested in QEMU: whether the colour survives the moment a real
   graphics driver (Intel's) takes the screen from the firmware, the frames
   before the root filesystem's system (the initramfs's are not read one by
   one: the check there is that Plymouth started in it), and the shutdown
   splash's frames (the journal says it started). Each new kind of frame is
   saved as `screen-*.png` with the logs. *The screen report:* on that boot
   `/usr/lib/ironflockos/screen-report` (the hardware checklist's tool) exits
   0; Plymouth's start is before the initramfs's end and keep-splash's
   takeover after it; the framebuffer device has the screen's size and is
   what the screen shows; `#204060` covers at least 90 % of it and, enrolled,
   the rest is inside the picture's place; its `--screenshot` is the screen,
   pixel for pixel. The report is saved as `screen-report.txt` with the logs.
3. **Update into slot B** with the bundle of the same build, downloaded over
   HTTP from the host as the agent will: RAUC makes B primary, B boots, keeps
   machine-id, host key, `/data` and the app's file of slot A in `/apps`, and is
   enrolled again from the agent's copy
   (SSH user and agent unit back in the new slot); the test marks B good, in
   the agent's place. Slot B's first boot has put the device's CAs into its
   own trust store, and curl accepts the test's server there too. Then the
   test removes `/data/ironflockos/ca.crt`: the CAs leave the store at once and
   curl refuses the server again.
   `rauc install` runs in the background. As soon as RAUC reports on D-Bus
   that it installs (its property `Operation` is `installing`), `rauc status`,
   `ironflock os rollback --yes`, `ironflock os update --yes` and `ironflock
   os reset --yes` (each also with `--json`) run back to back, and RAUC is
   asked again. When it was installing before and after them, the three
   `ironflock` commands must refuse with exit code 3 and say that RAUC is
   installing an update right now (with `--json` an error of the kind
   `precondition`). An installation that ended during them leaves them kept
   but not judged, which the log says. Meanwhile another device's `.flock`
   waits on the IRONFLOCKOS partition, so that `os reset` refuses even when
   RAUC was not busy after all; no request is there afterwards.
   Once installed, before the restart, `ironflock os rollback` and `ironflock
   os reset` refuse the update that waits for its restart (exit code 3,
   "chosen to start with the next restart", text and `--json`), change
   nothing, and GRUB would start slot B. On slot B, before the test marks it
   good, `ironflock os reset` refuses the system on trial (exit code 3, "was
   not marked good yet"): the reset runs only in a system marked good.
4. **Rollback** (`ironflock os rollback`, WP-5.3 of the CLI's plan), under
   KVM only: under emulation, on the arm64 runners, its two restarts would
   take many minutes, and only the refusals run there. On slot B, good, with
   slot A holding the system the image was written with (nothing installed
   into it, so the command takes it even when it was tried since it was
   last marked good, as it usually is here), `ironflock os rollback --yes`
   restarts the device into slot A. Its output and exit code go to files on `/data`,
   synced before the restart, and are read once the device runs again (the
   test's shell answers early in the boot, before `/data` is mounted). The
   command runs under a delay lock on the shutdown (`systemd-inhibit
   --mode=delay`): logind holds the restart it asks for back until those
   files are on the disk, for at most five seconds (`InhibitDelayMaxSec`).
   The command ends with exit code 0 (from the file, else as the shell
   printed it before the restart; when neither got out, the log says so and
   the result decides) and prints
   "Rolled back to IronFlockOS <version> in slot A". The device is up on slot
   A and answers the test host; machine-id, host key, `/data`, the app's file
   in `/apps` and the enrolment are those of before; RAUC's record of the
   update in slot B is unchanged; grubenv has A first in `ORDER` and B still
   good behind it; `ironflock status --json` reports slot A and the image's
   version. The test marks A good in the agent's place
   (`ironflockos-slot-keep` may have been first), and A's `slot-proven`
   mark is there exactly when it was before the rollback (read with
   `debugfs` from slot B). Then `ironflock os rollback --yes --json` takes the
   device forward to slot B the same way: its result is `action`
   `rolled_back`, `slot` B, `from_slot` A and the build's version as
   `version` and `from_version`; the same checks hold with the slots
   swapped, and after B is marked good, `ironflock status --json` reports B
   as booted and primary slot. Both slots hold this build, so the versions
   are the same: the slot tells the systems apart. Whether the agent reaches
   IronFlock again after a rollback (the plan's acceptance) cannot be seen
   in QEMU, where no platform answers: that is left to the hardware test
   (WP-5.7 of the CLI's plan).
5. **Factory reset** ([ADR-0015](adr/0015-factory-reset-requested-on-the-ironflockos-partition.md)),
   through `ironflock os reset` (WP-5.5 of the CLI's plan, whose acceptance
   is this step driven through the command).
   On slot B, good, with slot A holding the system it was updated from: a container
   runs with a restart policy (its image is made in the VM from `sleep` and the
   libraries it links, as the harness has no registry), an app's file is in
   `/apps`, and the site has a network profile and a `proxy.conf`. A request
   with `keep-network=no` waits on the IRONFLOCKOS partition already, and so
   does the `.flock` of a third device. Then `ironflock os reset -c
   /root/ironflockos-ci-reset.flock --keep-network --yes --json` runs, with a
   new `.flock` (another owner and name). Its output and exit code go to files
   on the IRONFLOCKOS partition, as in step 4 under a delay lock on the
   shutdown: the reset erases `/data`, and leaves the partition's other files
   alone. The command ends with exit code 0, and its result is `action`
   `reset`, `device` the old device's name, `keep_network` true, `new_device`
   and `device_file` the new device and its file, `removed` the third
   device's `.flock` and `replaced` true. On stderr it said what runs (the
   image's version in slot B, the device's name), that it replaces the
   request, which `.flock` goes, that it keeps the systems in both slots and
   the network settings, and as whom the device enrolls. The command
   restarts the device; the boot after that resets it and restarts it by
   itself. It comes up on slot B (the reset's restart counted as no failed try),
   with `factory-reset.log` saying `result=done` and `keep-network=yes` (the
   command's request, not the one it replaced), the request, the temporary
   files and the third device's `.flock` gone, a new machine-id and host key,
   neither the container nor its image nor `hello-world`, no app file or old journal, the old SSH user gone
   and the device enrolled as the new one, the agent's copy of the `.flock` the
   new one; the network profile, `proxy.conf` and RAUC's
   record of slot B are kept; slot A, read with `debugfs`, has the image's
   hostname, `uninitialized` as machine-id and no `enrolled` mark; slot B,
   proven before, is marked good again by `ironflockos-slot-keep`, and
   `ironflock status --json` reports slot B, no failed reset and the new
   device's agent. Then the same
   request is put back as it was (content and time, as when the IRONFLOCKOS
   partition could not remove it) and the device restarts once: the reset is
   not done again, the journal says so, and the device keeps its machine-id
   and new identity. This last part writes the file directly, not through
   the command: every request the command writes is a new one, with a time
   of its own. The test takes the request's checksum, size and time from
   the record (`request=`), writes the command's content again with that
   time, and checks that the file is the same request. With `--no-flock` the
   command runs without `-c` and without the third device's `.flock` (it
   would refuse that), its result has no `device` (the device was not
   enrolled), and the device stays unenrolled, with the
   hostname `ironflockos`. A failure of the step prints the units the reset touches
   (`systemctl status`, their journal), the reset's record and state, the
   IRONFLOCKOS partition and the reset's lines from the serial console. A
   reset boot that does not restart by itself adds its own journal of the
   reset.
6. **Fallback.** A second update makes A primary; A boots once with `A_TRY=1`
   and nobody marks it good (as when the agent cannot reach the platform after
   an update); the next boot falls back to B. `ironflock os rollback` then
   refuses slot A, which was tried and not marked good (exit code 3, "which
   did not start successfully", text and `--json`), changes nothing, and GRUB
   would start slot B.
   Then, under KVM with the test `.flock`, an appliance whose device does not
   come up on a new slot ([ADR-0024](adr/0024-an-appliance-on-ironflockos.md),
   sections 3 and 4): with `appliance.conf` on `/data`, a third update into
   slot A gets the trial mark from slot B's post-install (`from=B`); slot A's
   first boot restores the appliance's host part through the stand-in for
   `ironflock appliance restore-host` before Docker starts; the trial's window
   is three minutes (a drop-in; 30 on a device), the agent never connects, so
   the trial marks slot A bad and restarts the machine, which comes up on slot
   B and stays there. What the real host part and a real appliance do is a VM
   test of `ironflock` (IronFlock/ironflock-cli).
7. **Crash without a connection.** With a proven system in slot B and a good one
   in slot A, slot B stays up until it has marked itself good, and the kernel
   is crashed on purpose (`/proc/sysrq-trigger`). The device restarts by itself
   on slot B and the kernel's record of the crash is under `/data/pstore`,
   except on an `-rt` image, which has no EFI runtime services to record it in.
   A second crash right after that boot, before the slot has stayed up for two
   minutes, counts as a failed try: the device comes up on slot A.
8. **Boot script** ([ADR-0022](adr/0022-the-os-update-renews-the-boot-script.md)),
   between step 2 and step 3. The first boot already checks that the loader at
   both of GRUB's paths and `boot.cfg` are the slot's own files and that this
   script booted (`ironflockos.boot_script=` on the command line). Then the
   IRONFLOCKOS partition becomes that of a device installed with 0.17.0: its
   whole `grub.cfg` (`test/qemu/fixtures/grub-0.17.0.cfg`, the release's own,
   rendered as the build renders it) and the `EFI/debian/grub.cfg` that sourced
   it. This build's slot boots with it; started by hand (rather than waited
   for), `ironflockos-slot-keep` changes the partition over (0.17.0's file byte
   for byte as `boot.cfg`, the loader at both paths) and stages the slot's
   script; the next boot is its trial, and `ironflockos-slot-keep` confirms it.
   Under KVM only, as each costs a boot: three scripts fail their trial, each
   ending on slot A with the script in use and the unconfirmed trial counted
   (`trials=1 of 2`): one with a syntax error (`grub-script-check` refuses to
   stage it, so the test stages it by hand, and refuses its retry; GRUB falls
   back to `boot.cfg` in the same boot); one whose entry loads no kernel (the
   same), which is staged again, fails its second trial too, and is then
   failed for good and not staged a third time; and one whose kernel does not
   find its root (the initramfs restarts after 40 seconds; the next boot finds
   the trial unconfirmed), which is staged again and its retry not run. A
   second trial whose kernel restarts by itself is in the unit tests only
   (`boot-script.bats`). And what a power cut leaves boots: a
   confirmed script not yet in place with `grub.cfg` gone (GRUB reads the
   loader at `EFI/debian/grub.cfg`, which runs it; the system puts `grub.cfg`
   back and finishes), and the change-over cut after its first step (0.17.0's
   `grub.cfg` and the loader at the second path: GRUB reads `grub.cfg`). In step
   3 a script staged before the install is cancelled by it. That is two boots
   more on arm64 and nine more under KVM (one of them a restart by itself).
9. **The released 0.17.0 slot** (amd64-efi base under KVM, last): the published
   image of 0.17.0 is downloaded on the host, checked against its checksum,
   and its slot written into slot B, which then boots through the loader and
   this build's `boot.cfg`: a release's script boots the slots of the releases
   before it. A `boot-next.cfg` without a trial lies next to it, as a power cut
   between the file and `grubenv` leaves it, and is not run. The other rule, a
   release's slot boots with the scripts before it, is step 8's first boot.

**Install test** (`--variant installer`, the `install-test-<target>` jobs, for amd64-efi
under KVM and arm64-efi emulated): the installer image is attached as a USB stick with `installer.conf` set to
`payload=ironflockos-<target>-base` (the stick carries every image of its target)
and `confirm=no`, and the test `.flock`, next to a blank 20 GiB NVMe. The stick
must install that image to `/dev/nvme0n1` on its own, copy the `.flock` to the
new disk and power off; its log must say all three. The NVMe then boots alone, with the UEFI variables the
installer wrote, passes the first-boot checks above and enrolls with that
`.flock` (`--no-flock` leaves it out).

Locally (Linux with KVM, or slowly under emulation elsewhere) after a build:

```sh
just qemu-test amd64-efi base --keep
```

It needs `qemu-system-x86_64` and OVMF (or `qemu-system-aarch64` and AAVMF for
`arm64-efi`), `mtools` and OpenSSL 3 (the test catalog's Ed25519 key and
signature). The VM runs under KVM where the host has it and the
architectures match, under Hypervisor.framework for `arm64-efi` on an Apple
silicon Mac, and emulated otherwise (much slower; CI's arm64 runners have no
KVM). `--only boot` stops after the
reboot, `--only update` after the update. On failure the work directory with
`console.log`, `shell.log` and `captured/` is kept; in CI they are uploaded as
the `qemu-logs-*` artifact.

**What `ironflock` reads and prints.** The `ironflock os` steps keep the real
output of what the CLI parses and prints in `captured/` of the work
directory, so that the CLI's fixtures (`cli/ironflockos/testdata/` and the
tests of `os update`, `os rollback` and `os reset` in
IronFlock/ironflock-cli), made up from RAUC's sources so far, can be replaced by it. One file per command:
`<NN>-<state>--<name>.json`, numbered in the order they ran, with `command`
(the command line as the CLI's `commands.json` keys it, its words joined by
spaces), `exit` (`null` when a command restarted the device before the shell
could write it), `stdout` and `stderr` (a command run as another user than
root has `-as-<user>` in its name); and the files the CLI reads as they
are (`--grubenv`, `--system.conf`, `--os-release`). The states:

| State | The device |
| --- | --- |
| `fresh` | as written: slot A runs and is good, slot B holds nothing |
| `busy` | RAUC installs into slot B: `rauc status`, `os rollback`, `os update` and `os reset` asked meanwhile |
| `install` | the output of `rauc install` that ended well |
| `pending` | the update is installed in slot B and waits for the restart |
| `on-trial` | slot B runs the update and is not marked good yet |
| `updated` | slot B runs the update and is good; slot A holds the image's system |
| `rolled-back` | after `os rollback`, slot A runs again, before the test marks it good |
| `rolled-forward` | after the second `os rollback`, slot B runs again and is good |
| `to-reset` | slot B runs and is good, a request with `keep-network=no` and (enrolled) another device's `.flock` wait on the IRONFLOCKOS partition; `os reset` runs here |
| `reset` | after the factory reset: slot B runs and is good again, the device is the new one |
| `fell-back` | slot A was tried and not marked good; slot B runs |

`rauc status --detailed --output-format=json`, `grubenv` and `ironflock
status --json` are kept in every state; `debugfs -c -R cat /usr/lib/os-release
/dev/disk/by-partlabel/rootfs-a` (the version of the image in slot A, as the
CLI reads it) when slot B runs. They hold no secret: the test `.flock` is a
throwaway, and the test catalog's key stays in the work directory, which is
not uploaded. The `rolled-back` and `rolled-forward` states are missing under
emulation.

**What `os update` needs.** WP-5.2 of the CLI's plan asks for an update with
`ironflock os update --reboot --yes` that boots the new slot. That needs a
catalog the image's `ironflock` accepts and a bundle the image's keyring
accepts. A pull request's images trust a throwaway CA of their own build
(`build/signing.sh`), so only their own bundle installs; the `ironflock` they
carry is a release (`profiles/base/versions`, checked against the bootstrap
key by `build/bake.sh`), and a release trusts IronFlock's catalog key alone,
compiled in, with no flag or variable to add another. So the test serves a
catalog of its own (`put_test_catalog` in `run.py`): made after
`docs/manifest.schema.json`, naming the next patch release above `VERSION`
in both channels, with this build's image and bundle (their sizes and
SHA-256) for the image under test, signed with an Ed25519 key made for the
run, and the bundle below it at `ironflockos/<release>/`, as a download base
serves them. Today the image's `ironflock` refuses that catalog (step 1). The
update itself, its restart into slot B and what `ironflock` reports after it
wait for an `ironflock` that also trusts a key the test gives it, which
releases never do (the open point of WP-0.5 in the CLI's plan); with one, the
test would put it on `/data` and run it there against the same catalog.
Until then the update into slot B is RAUC's own, as before.

**When an update, a rollback or a reset fails.** A device must still boot
and come online (the lifeline rule). The test checks what it can see of that:
every refused `ironflock os` command leaves grubenv and RAUC's slots as they
were, and GRUB's next slot (by `boot.cfg`'s rule) is the one that runs, or the
installed update that waits; a refused update has downloaded and kept
nothing; a refused reset has requested nothing and removed no `.flock`;
after each rollback the device is up and answers the test host. A reset
that fails or gives up is tested by `test/unit/factory-reset.bats`, not in
QEMU.

**The release images.** The tests above run on development builds, which
trust a throwaway CA of their own build. A release pull request also runs
`release.yml` as a dry run, which builds the release images (they trust the
IronFlockOS root CA) and boots the one of `amd64-efi base` in its `e2e` job
with `--only boot`: its bundle carries the dry run's stand-in signature,
which a release image refuses, so the update and every step after it cannot
run. The other release images are not booted at all. Every test runs before
the merge ([ADR-0019](adr/0019-every-test-runs-before-the-merge.md)): the
release run that reuses those images does not test them again; its `sign`
job checks each bundle with `rauc info` against the keyring and RAUC
settings in slot A of its image, without a VM and without an install. Only a
release run that has to build its images runs `e2e` in full on its image of
`amd64-efi base`, with its own KMS-signed bundle, before it publishes.

## Raspberry Pi image checks

QEMU cannot boot the Pi firmware, so `rpi-arm64` has no image test. CI runs
`sudo test/image/rpi-check.sh <image>.img.gz` on the arm64 runner instead: GPT
layout, `autoboot.txt`, the boot files and `cmdline.txt` of boot-a, slot A's
tree (os-release, units, the RAUC tryboot backend and its slot groups, the
baked agent, no passwords) and the image's own binaries in a chroot. The
backend's logic is covered by `test/unit/rpi-tryboot.bats` against fixture
`autoboot.txt` files and a fake firmware device tree; the update and fallback
on a real Pi is the hardware checklist. It needs root and an arm64 host. The boot itself is
the hardware checklist below (WP-5.4).

## Jetson root tree checks

`jetson-orin` has no disk image of IronFlockOS's own: NVIDIA's flash tools write
its disk (WP-6.2). CI builds slot A's filesystem image and the bundle with
`just build jetson-orin base` on the arm64 runner and runs
`sudo test/image/jetson-rootfs-check.sh <tree>`. The script checks the L4T
packages at the pinned versions, the Ubuntu, Docker and NVIDIA sources with
the pins, kernel, initrd and `nvgpu`, the RAUC slots, the RAUC backend over
`nvbootctrl` and the health gate's timer, units and masks (NVIDIA's
`nv-l4t-bootloader-config`, which verifies every boot, among them), the baked
agent and Docker's `nvidia` runtime, and the boot firmware lane: NVIDIA's
capsules in `/opt/ota_package/t23x` unchanged against the package's
checksums, the FreeRTOS statement with the source mirror's URL and the
contact of `release/contact`, NVIDIA's licence texts and the Agreement in
`nvidia-l4t-core`'s documentation byte for byte as `bsp.conf` pins it, `tegra-capsule`,
its report unit and the maintenance window's link. It checks that every installed
`nvidia-l4t-*` package has its `copyright` file (following a doc directory that links
to another package's), and the names at login: os-release without `UBUNTU_*` fields
or Ubuntu URLs, the overlay's `/etc/issue` and `/etc/issue.net`, `lsb-release` with
`DISTRIB_ID=IronFlockOS` and Ubuntu's release and codename, no `/etc/legal`, no Ubuntu
logo, no `update-motd.d` script that names Ubuntu or Canonical, nothing that fetches
`motd.ubuntu.com`, `motd-news.timer` masked, no `ubuntu-pro-client` and
`/etc/dpkg/origins/ubuntu` kept. It also runs the tree's
binaries in a chroot, the backend, `tegra-capsule` and `tegra-board-conf`
among them
(`docs/targets/jetson-orin.md`). Given the bundle as a second argument, as CI
does, it mounts the bundle and checks with `debugfs` that its `rootfs.ext4`
carries the capsules, the statement and `tegra-capsule`. It needs root and an
arm64 host. The `jetson-flash` job then packs the flash kit
(`build/jetson-flash-kit.sh`, the artifact `jetson-flash-kit`) and runs it
from its archive on an x86_64 runner, with `--no-flash`, as far as it goes
without a module: NVIDIA's Agreement downloaded from NVIDIA and checked
against its pin, accepted with `--accept-nvidia-license`; the slot image just
built, against its SHA-256; the BSP from the cache, checked before it is
unpacked; NVIDIA's host prerequisites; the flash package made with NVIDIA's
tools offline for an Orin Nano 8GB (`build/tegra-flash-package.sh`: the QSPI
images and the NVMe's, both with rootfs A/B, the layout and the slot images
through the BSP's checks); a test `.flock` put on the package's ESP and read
back; and, in a step of its own, the package without the `.flock` at the end.
Only `l4t_initrd_flash.sh --flash-only`, the flash itself, is left for a
module ("Flashing a module" in `docs/targets/jetson-orin.md` lists what only
a module proves).

The kit's own logic is covered by `test/unit/jetson-flash-kit.bats`, with
NVIDIA's BSP and Agreement as fakes served from `file://` URLs: an unknown
board is refused with the list of the known ones; without acceptance nothing
of NVIDIA's is downloaded or unpacked; an Agreement, a BSP or a slot image
that is not the pinned one stops it before anything is unpacked; the release
catalog's signature is checked with a throwaway Ed25519 key, and another
signature or a missing release is refused; a file that is not a device's
`.flock` is refused before anything is fetched; the `.flock` goes onto a fake
ESP image with the flash index's SHA-1 updated, comes off again byte for
byte, and an ESP the script does not know is left alone (with the real
mtools, where installed, on a FAT image too); `flash.sh`'s
`nv_boot_control.conf` goes onto the ESP beside it and comes off with it, and
a file that is not of its shape is refused before the ESP is touched; and the
archive holds exactly
IronFlockOS's files, the same bytes each time, and runs unpacked.
`fetch-bsp.bats` covers the Agreement's download on its own pins.

The backend's logic is covered by `test/unit/tegra-rootfs-ab.bats`: every
command against a fake `nvbootctrl` that prints r39.2.1's format (fixtures in
`test/unit/fixtures/nvbootctrl`, written from the tool's format strings, as
nobody has recorded them on a module yet) and fake efivarfs files, and the
update cases (marked good, never marked good and restarted, a cold restart
during the trial, does not boot, no slot known good, no `/data`) against a
model of NVIDIA's firmware that counts boots as its source does.
`test/unit/tegra-capsule.bats` covers the boot firmware lane: `tegra-capsule
stage` in every case (the chain already right, an older chain of the same
generation without a window or without a capsule to stage, which switches
without it, each reason it refuses, the
window file's parsing, the bytes of `OsIndications` and the platform spec
variables, the capsule's name and place on a fake ESP, the board's capsule by
the firmware's spec rule), `withdraw` and `pending`, the backend with a
staged capsule, an update through a model of the firmware that applies the
capsule (and switches chain and slot) or rejects it, `report`, and
`build/tegra-capsules.sh` against trees with fake FMP capsules (lock-step,
missing capsules, a file that is no capsule, the package's version), the
report's `firmware-behind`, and
`tegra-board-conf`, which copies the module's `nv_boot_control.conf` from a
fake ESP to `/etc` (none there, another one, one that is not NVIDIA's, none
on the ESP, `/etc` not writable: never a failure). The fake
capsules carry only NVIDIA's board spec strings and an FMP header; nothing of
NVIDIA's is in the repository. The A/B switch, the forced fallback and a
capsule update on a module are the hardware checklist (WP-6.6).

The release path of a Jetson image is proven on every pull request without
the switch `JETSON_RELEASE` and without publishing anything (WP-6.8,
`docs/release.md`, "Jetson"). `jetson-rootfs` puts NVIDIA's Agreement and the
flash kit next to the image, as a release build does
(`build/jetson-release.sh files`), and the `jetson-release` job runs
`test/image/jetson-release-check.sh` on that artifact on an x86_64 runner:
`build/publish.sh stage` with `DRY_RUN=1` must refuse the release without
notes, and with notes that link the Agreement and say the image is not yet
proven on hardware must list exactly the slot image, the bundle, the flash
kit, `NVIDIA-LICENSE.txt`, the os-release, the package list, the SBOM (a
stand-in: a development build makes none) and `SHA256SUMS`; the Agreement
must be the pin; `tools/catalog` must build a catalog, signed with a
throwaway key and verified, that names the slot image and the bundle with
their hashes, and no board, kit or Agreement; `build/sources.sh plan` must
place every source package of the image (Ubuntu's with apt in the build
container), mirror `public_sources.tbz2` and the `libnvidia-container`
source to `ironflockos/sources/l4t-<L4T version>/`, and report an `open`
decision instead of refusing it; `build/publish.sh sources` must accept the
plan with `DRY_RUN=1`; and the FreeRTOS statement in the slot image must
offer the source at that mirror and name the contact, and the slot image
must carry the Agreement byte for byte (`debugfs`). The job takes a few
minutes and runs beside `jetson-flash`, which takes longer.
The build fails when NVIDIA's `/boot/initrd` is not the one
`targets/jetson-orin/initrd.sources` was made from (its SHA-256), and so
does the root tree check; `tools/initrd-sources.py` makes the list anew
from NVIDIA's package (it reads public URLs and downloads every candidate
Ubuntu package, so it runs by hand, not in CI).
`test/unit/jetson-release.bats` covers it without a build: the switch off
(today's build matrix, image list, attestation subjects, published files
and source lists, each compared with what they were), the switch on (the
Jetson files, `SHA256SUMS`, the source list apart), the release notes rule,
the Agreement's pin at `stage`, every NVIDIA source package's decision
(`release/sources`), Ubuntu's archive and Launchpad with stand-ins for
`docker` and `curl`, the initrd's list (its form, its version, the plan
taking its source packages, a list of another initrd refused), the
decisions of today's images with `libnvidia-container`'s tag source, the
pool paths, the contact and an emptied copy of it,
and `build/jetson-release.sh check` and `files`. `tegra-capsule.bats` checks
the statement's mirror and contact at build time, and `verify-bundles.bats`
the check of a Jetson bundle against the keyring in its slot image.

The three jobs run on every pull request when the repository variable
`JETSON_CI` is `true` (switched off by #201, on again with WP-6.3), and
`ci-ok` needs them: without the variable no pull request gets `ci-ok`.

## Hardware checklist

Per target, recorded in `docs/targets/<target>.md` with the board model and its
firmware version, and attached to the hardware work package (WP-1.9, WP-4.2,
WP-4b.2, WP-5.4, WP-6.6):

1. Flash the CI-built image (or the release image) with FlockFlasher onto the
   boot medium, with a `.flock` file once Phase 2 enrollment is in.
2. First boot reaches a login prompt on the serial console where the board
   has one. On the screen, the EFI targets show the splash, with the login
   prompt on the second virtual terminal (Ctrl+Alt+F2); with `boot=text`, and
   on the other targets, the prompt is on the screen. `lsblk` shows
   `IRONFLOCKOS`, `rootfs-a`, `rootfs-b`, `data`, the last grown to the medium.
3. Wired network comes up with DHCP; WiFi with a NetworkManager profile where
   the board has WiFi.
4. `docker run --rm hello-world` works.
5. `rauc status` shows the booted slot good once the device-agent has reached
   the platform (enrolled with a real `.flock`).
6. Update to the next build's bundle, reboot, slot switched and marked good by
   the agent; update again, keep the device off the network, reboot twice,
   confirm the fallback.
7. `fwupdmgr get-devices` lists the board's devices; note which have firmware on
   LVFS.
8. Where the site uses PTP (`docs/build.md`, "Time"). As a client, `ptp.conf`
   with the interface toward the master: `chronyc sources` shows `#* PTP` within
   a few minutes; with the master's cable unplugged, chrony selects an NTP source
   again. As a server, `role=server` on the interface toward the clients: `pmc`
   shows the device's own `clockIdentity` as `grandmasterIdentity`, and a client
   (a camera, or a second device with `ptp.conf` as a client) reports an offset
   to it of well under a microsecond.
9. Behind a proxy (`docs/build.md`, "Proxy"), on a network that blocks direct
   internet access: flash with a `proxy.conf` next to the `.flock`; the device
   enrolls and the agent reaches the platform; an app's image pulls; an OS
   update downloads and installs; remote access works; `chronyc sources` uses
   the `ntp=` servers.
10. Factory reset (`docs/build.md`, "Factory reset"), on a device on WiFi
    with apps running: `factory-reset.conf` with `keep-network=yes` and a new
    `.flock` on the IRONFLOCKOS partition, restart. The screen shows the reset's
    steps, the device restarts by itself, comes back on the same slot and WiFi,
    enrolls as the new device and runs no app of the old one;
    `factory-reset.log` says `result=done`. Then with an empty
    `factory-reset.conf` and no `.flock`: the device comes up unenrolled.
11. Network profiles (`docs/build.md`, "Network profiles"), where the board has
    WiFi: flash with a `.flock` without WiFi and a WPA-PSK profile in `network/`
    on the IRONFLOCKOS partition, with the wired network unplugged. The device
    joins that WiFi on its first boot and enrolls; the profile has left the
    partition.
12. Trusted CAs (`docs/build.md`, "Trusted CAs"), behind an appliance whose
    certificate a corporate CA issued: install with `ironflock os install`
    (or flash with `--ca-cert`) and the appliance's `.flock`; the device
    enrolls, the agent reaches the appliance, an app's image pulls from its
    registry, and an OS update downloads from its mirror. After the update the
    device still reaches the appliance.
13. The screen (`docs/build.md`, "The screen"), on a board with a screen, a
    USB keyboard plugged in, and the kiosk app or another screen app
    installed where there is one. Two people: one at the machine with a
    phone that records video, one at a root shell on the device (the
    agent's terminal in Studio, or SSH). The shell runs
    `/usr/lib/ironflockos/screen-report`, which reads this boot and changes
    nothing; with the screen app, `--app NAME` adds when its container
    started (NAME: a part of its container's name). Without a person at the
    machine only the reports are done. In this order, about 20 minutes:
    1. Cold start. Shut down, cut the power for ten seconds, start
       recording with the screen and the power switch in the picture, and
       switch on. Record until the screen app's UI shows, or 30 seconds
       past the splash without one. The recording must show the
       firmware's picture, then the splash's colour (black by default),
       then the splash (IronFlock's logo or the device's picture, faded
       in), then the UI: no text line and no picture that goes and comes
       back. Note any black between the colour and the picture, and how
       long it lasts (Intel's driver should keep the colour). Then the
       shell runs the report (`--app NAME` with a screen app). Its power-on
       times need this cold start.
    2. Esc in GRUB. Restart (`systemctl reboot`). When the firmware's
       picture gives way to the splash's colour, press Esc once (GRUB waits
       two seconds): its menu shows the slot, its fallback once the other
       slot is good, "Start with messages" and "Firmware setup". If the
       firmware's own menu opens instead, note it and leave it. Choose
       "Start with messages": this boot shows its messages and ends at a
       login prompt on tty1.
    3. Esc during the boot. Restart. A few seconds after the picture
       shows, press Esc: the boot messages; Esc again: the splash. In the
       initramfs, the first seconds, Esc shows nothing (Known limits of
       `docs/kiosk-plan.md`).
    4. The terminals. After the boot, Ctrl+Alt+F2: a login prompt; with a
       console password set, log in with it and log out. Ctrl+Alt+F1: back
       to the UI, or without a screen app to what tty2 left there.
    5. The firmware's setup. Restart and press the PC's own setup key (its
       manual names it, often Del or F2) during the firmware's picture: the
       setup opens. Leave it without saving. Restart, Esc in GRUB, choose
       "Firmware setup": the setup opens again. Note the key, and whether
       the menu entry was there.
    6. Touch. With the UI on the screen, tap a control near each corner and
       one in the middle, and swipe a list: each reacts where the finger
       is, not offset or mirrored. The report's "Input" lists the touch
       screen and the keyboard with `ID_INPUT_TOUCHSCREEN` and
       `ID_INPUT_KEYBOARD`.
    7. A new splash picture. The screen app hands one over (or the shell
       writes a PNG under another name in `/data/ironflockos/screen`,
       syncs it and renames it to `splash.png`, with a `splash.conf` that
       sets another `background=`). `journalctl -u ironflockos-splash` says
       "the splash from the next boot on". Restart and record: GRUB's new
       colour, then the new picture centred on it, no IronFlock logo in
       between. Then the report.
    8. An OS update (item 6 above). Record the restart into the new slot:
       as in step 1, the device's own picture. Then the report: the other
       slot, the same splash.
    9. Shutdown. With the UI on the screen, `systemctl poweroff`. Record
       until the screen is dark, and note what it showed meanwhile: the
       app's last frame, black, or the splash.

    Send back the recordings, or the times read from them (power-on to the
    firmware's picture, to the colour, to the picture, to the UI); each
    report as text; and per step a line: as described, or what differed.
    `--screenshot FILE` adds the framebuffer device's picture as a PPM
    (`gzip` it, 6 MB at 1920x1080); a photo of the screen does as well.
14. Target-specific items in `docs/targets/<target>.md`.

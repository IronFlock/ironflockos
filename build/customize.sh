#!/usr/bin/env bash
# Stage 2: turn the Debian tree in $ROOT into IronFlockOS (master plan, sections
# 3.1, 3.2, 3.5, 3.9). Works on the tree from outside, without a chroot.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/.." && pwd)
# shellcheck source=build/lib.sh
. "$here/lib.sh"
: "${ROOT:?}" "${WORK:?}" "${OUT:?}" "${TARGET:?}" "${VARIANT:?}" "${KERNEL:?}" "${BOOTLOADER:?}"
: "${IMAGE_ID:?}" "${SLOT_SIZE:?}" "${NAME:?}" "${IRONFLOCKOS_VERSION:?}" "${IRONFLOCKOS_COMMIT:?}" "${SOURCE_DATE_EPOCH:?}"
target_dir=$src/targets/$TARGET
[ -d "$ROOT/usr" ] || die "$ROOT is not a root filesystem"

# copy_tree DIR: DIR's files into $ROOT, owned by root, modes as in git,
# existing directories untouched.
copy_tree() {
  tar -C "$1" --owner=0 --group=0 --numeric-owner -cf - . |
    tar -C "$ROOT" --no-overwrite-dir -xf -
}

# --- overlay ---------------------------------------------------------------
copy_tree "$src/overlay"
[ -d "$target_dir/overlay" ] && copy_tree "$target_dir/overlay"
[ "$VARIANT" != base ] && [ -d "$src/profiles/$VARIANT/overlay" ] && copy_tree "$src/profiles/$VARIANT/overlay"
[ "$KERNEL" = rt ] && copy_tree "$src/profiles/kernel-rt/overlay"

if [ "$VARIANT" != installer ]; then
  # --- RAUC ----------------------------------------------------------------
  # shellcheck disable=SC1091 # written by build/signing.sh
  . "$WORK/pki/signing.env"
  mkdir -p "$ROOT/etc/rauc"
  COMPATIBLE=$IMAGE_ID render "$target_dir/system.conf" >"$ROOT/etc/rauc/system.conf"
  install -m 0644 "$KEYRING" "$ROOT/etc/rauc/keyring.pem"

  # --- partitions created on the first boot (systemd-repart) ----------------
  # Not on Jetson: NVIDIA's flash tools write the whole layout.
  if [ -d "$target_dir/repart.d" ]; then
    mkdir -p "$ROOT/usr/lib/repart.d"
    for f in "$target_dir"/repart.d/*.conf; do
      render "$f" >"$ROOT/usr/lib/repart.d/$(basename "$f")"
    done
  fi
else
  # --- the installer: the images it writes, nothing of a device -------------
  # Each payload with its size (the installer checks the target disk by it).
  payload_dir=$ROOT/usr/share/ironflockos/payload
  mkdir -p "$payload_dir"
  for p in $IRONFLOCKOS_INSTALLER_PAYLOADS; do
    base=ironflockos-$TARGET-$p-$IRONFLOCKOS_VERSION
    pigz -dc "/out/ironflockos-$TARGET-$p/$base.img.gz" >"$WORK/payload.img"
    stat -c %s "$WORK/payload.img" >"$payload_dir/$base.img.zst.size"
    zstd -q -T0 -12 -o "$payload_dir/$base.img.zst" "$WORK/payload.img"
    rm -f "$WORK/payload.img"
    log "installer payload: $base ($(du -h "$payload_dir/$base.img.zst" | cut -f1))"
  done
  # The image ids the stick carries, for the release catalog (tools/catalog:
  # the installer image's payloads; FlockFlasher writes the chosen one into
  # installer.conf).
  for p in $IRONFLOCKOS_INSTALLER_PAYLOADS; do printf 'ironflockos-%s-%s\n' "$TARGET" "$p"; done >"$OUT/$NAME.payloads"
fi

# --- identity --------------------------------------------------------------
commit=${IRONFLOCKOS_COMMIT}
bash "$here/osrelease.sh" "$IRONFLOCKOS_VERSION" "$TARGET" "$VARIANT" "$KERNEL" "${commit:0:12}" "$SOURCE_DATE_EPOCH" >"$ROOT/usr/lib/os-release"
if [ -n "${IRONFLOCKOS_DIRTY:-}" ]; then
  sed -i 's/^BUILD_ID=\(.*\)$/BUILD_ID=\1-dirty/' "$ROOT/usr/lib/os-release"
fi
ln -sf ../usr/lib/os-release "$ROOT/etc/os-release"
# The login prompt, lsb-release and the login banner name IronFlockOS, not the
# distribution (docs/build.md, "Identity"; WP-6.8).
bash "$here/branding.sh" "$ROOT" "$IRONFLOCKOS_VERSION"
# The written offer of the GPL and LGPL source, by the contact of the source
# offers (release/contact), after the directions to SOURCES in the image's
# copyright file (docs/release.md, "Source code").
load_contact "$src/release/contact"
IRONFLOCKOS_VERSION=$IRONFLOCKOS_VERSION render "$src/release/source-offer.txt" >>"$ROOT/usr/share/doc/ironflockos/copyright"
grep -qF "$CONTACT_EMAIL" "$ROOT/usr/share/doc/ironflockos/copyright" ||
  die "the image's copyright file does not carry the written source offer (release/source-offer.txt)"
# Every device generates its own machine-id on its first boot; RAUC's
# post-install handler carries it into the other slot.
printf 'uninitialized\n' >"$ROOT/etc/machine-id"
rm -f "$ROOT/var/lib/dbus/machine-id"
# SSH host keys are made per device, on /data (ironflockos-ssh-hostkeys.service).
rm -f "$ROOT"/etc/ssh/ssh_host_*

# --- accounts: no default user, root locked (section 3.9) ------------------
# Debian's base gives root no usable password ("*"); keep it that way.
sed -i 's/^root:[^:]*:/root:*:/' "$ROOT/etc/shadow"
if awk -F: '$1 != "root" && $3 >= 1000 && $3 < 60000 { found=1 } END { exit !found }' "$ROOT/etc/passwd"; then
  die "the image has a login account besides root"
fi

mapfile -t kernels < <(cd "$ROOT/boot" && ls vmlinuz-* 2>/dev/null)
case "$BOOTLOADER" in
  grub-efi)
    # --- kernel at a fixed path inside the slot (GRUB loads /vmlinuz) ------
    [ "${#kernels[@]}" -eq 1 ] || die "expected one kernel in /boot, found ${#kernels[@]}"
    kver=${kernels[0]#vmlinuz-}
    [ -f "$ROOT/boot/initrd.img-$kver" ] || die "no initramfs for kernel $kver"
    ln -sfn "boot/vmlinuz-$kver" "$ROOT/vmlinuz"
    ln -sfn "boot/initrd.img-$kver" "$ROOT/initrd.img"
    rm -f "$ROOT/vmlinuz.old" "$ROOT/initrd.img.old"
    # The splash's theme went in before the initramfs was made
    # (build/mkrootfs.sh); its size is in the log, as Plymouth and the
    # kernel's graphics drivers make it larger (docs/build.md, "The screen").
    [ -s "$ROOT/usr/share/plymouth/themes/ironflockos/ironflock.png" ] || die "the splash's theme is not in the tree"
    log "initramfs: $(du -h --apparent-size "$ROOT/boot/initrd.img-$kver" | cut -f1)"
    # --- the boot script and its loader, in the slot (ADR-0022) -----------
    # build/mkimage.sh puts them on the IRONFLOCKOS partition of a new
    # installation; ironflockos-boot-script brings a newer one there from a
    # slot an update wrote.
    mkdir -p "$ROOT/usr/lib/ironflockos/boot"
    for f in loader.cfg boot.cfg; do
      render "$target_dir/grub/$f" >"$ROOT/usr/lib/ironflockos/boot/$f"
    done
    ;;
  rpi)
    # --- the Pi firmware's boot files (build/mkimage-rpi.sh makes boot-a) --
    # What raspi-firmware's kernel and initramfs hooks put into
    # /boot/firmware, made here from the packages' files, so it does not
    # depend on the order dpkg configured them in: the firmware, both
    # kernels with their initramfs (kernel8.img for rpi-v8, kernel_2712.img
    # for rpi-2712), the device trees and the overlays.
    [ "${#kernels[@]}" -eq 2 ] || die "expected the rpi-v8 and rpi-2712 kernels in /boot, found ${#kernels[@]}"
    kver="${kernels[*]#vmlinuz-}"
    fw=$ROOT/boot/firmware
    rm -rf "$fw"
    mkdir -p "$fw/overlays"
    cp -r "$ROOT/usr/lib/raspi-firmware/." "$fw/"
    for k in "${kernels[@]}"; do
      v=${k#vmlinuz-}
      case "$v" in
        *-rpi-v8) suffix=8 ;;
        *-rpi-2712) suffix=_2712 ;;
        *) die "unexpected Pi kernel $v" ;;
      esac
      [ -f "$ROOT/boot/initrd.img-$v" ] || die "no initramfs for kernel $v"
      cp "$ROOT/boot/vmlinuz-$v" "$fw/kernel$suffix.img"
      cp "$ROOT/boot/initrd.img-$v" "$fw/initramfs$suffix"
      dtb=$ROOT/usr/lib/linux-image-$v
      cp "$dtb/broadcom/"bcm27*.dtb "$fw/"
      cp "$dtb/overlays/"*.dtb* "$dtb/overlays/README" "$fw/overlays/"
    done
    for f in start4.elf fixup4.dat kernel8.img kernel_2712.img initramfs8 initramfs_2712 \
      bcm2711-rpi-4-b.dtb bcm2711-rpi-400.dtb bcm2711-rpi-cm4.dtb bcm2712-rpi-5-b.dtb bcm2712-rpi-cm5-cm5io.dtb \
      overlays/vc4-kms-v3d.dtbo; do
      [ -s "$fw/$f" ] || die "the Pi boot files lack $f (/boot/firmware)"
    done
    ;;
  tegra)
    # --- NVIDIA's kernel and initrd, where L4TLauncher loads them ----------
    # nvidia-l4t-kernel installs /boot/Image, nvidia-l4t-initrd /boot/initrd;
    # extlinux.conf boots slot A (APP, whose PARTUUID the flash package
    # gives it); rauc-post-install points a slot it writes at that slot.
    [ -s "$ROOT/boot/Image" ] || die "no /boot/Image (nvidia-l4t-kernel)"
    [ -s "$ROOT/boot/initrd" ] || die "no /boot/initrd (nvidia-l4t-initrd)"
    # NVIDIA's initrd carries Ubuntu programs; targets/jetson-orin/initrd.sources
    # lists their packages for this initrd only, and the release publishes
    # their sources. Another initrd needs the list made anew
    # (tools/initrd-sources.py).
    initrd_sha=$(sed -n 's/^INITRD_SHA256=//p' "$target_dir/initrd.sources")
    [ "$(sha256sum <"$ROOT/boot/initrd" | cut -d' ' -f1)" = "$initrd_sha" ] ||
      die "/boot/initrd is not the initrd targets/jetson-orin/initrd.sources lists the programs of (INITRD_SHA256): make the list anew with tools/initrd-sources.py"
    mkdir -p "$ROOT/boot/extlinux"
    SLOT=A ROOT_PARTUUID=$(uuid_for rootfs-a) render "$target_dir/boot/extlinux.conf" >"$ROOT/boot/extlinux/extlinux.conf"
    mapfile -t kvers < <(cd "$ROOT/usr/lib/modules" && ls)
    [ "${#kvers[@]}" -eq 1 ] || die "expected one kernel's modules, found: ${kvers[*]}"
    kver=${kvers[0]}
    [[ "$kver" == *-tegra ]] || die "unexpected kernel $kver: not NVIDIA's"
    compgen -G "$ROOT/usr/lib/modules/$kver/updates/nvgpu.ko*" >/dev/null ||
      die "no nvgpu module for $kver (nvidia-l4t-kernel-nvgpu)"
    [ ! -e "$ROOT/opt/nvidia/l4t-packages/.nv-l4t-disable-boot-fw-update-in-preinstall" ] ||
      die "the L4T preinstall marker is still in the tree"
    # --- /boot/efi is NVIDIA's ESP --------------------------------------------
    # flash.sh makes the ESP's image only for a partition named "esp", so the
    # layout keeps that name; it is the device's /boot/efi, as IRONFLOCKOS is on
    # the other targets (the .flock to enroll with goes there).
    grep -q '^PARTLABEL=IRONFLOCKOS  /boot/efi ' "$ROOT/etc/fstab" || die "/etc/fstab has no IRONFLOCKOS line to point at the ESP"
    sed -i 's|^PARTLABEL=IRONFLOCKOS  /boot/efi |PARTLABEL=esp          /boot/efi |' "$ROOT/etc/fstab"
    ;;
  *) die "unknown BOOTLOADER $BOOTLOADER in target.conf" ;;
esac

# --- mount points of /etc/fstab --------------------------------------------
mkdir -p "$ROOT/boot/efi" "$ROOT/data" "$ROOT/opt/ironflock" "$ROOT/var/cache/ironflockos" \
  "$ROOT/var/lib/fwupd" "$ROOT/var/lib/systemd/pstore" "$ROOT/var/log/journal" \
  "$ROOT/etc/NetworkManager/system-connections" "$ROOT/apps"
chmod 0700 "$ROOT/etc/NetworkManager/system-connections"

# --- units -----------------------------------------------------------------
if [ "$VARIANT" = installer ]; then
  # The installer runs on the console and nothing else: no device services,
  # no /data, no slots, no SSH. ironflockos-proxy and ironflockos-ca would take
  # the stick's proxy.conf and ca.crt, which the installer copies to the
  # installed disk.
  systemctl --root="$ROOT" enable ironflockos-installer.service NetworkManager.service
  systemctl --root="$ROOT" disable ironflockos-ssh-hostkeys.service \
    ironflockos-enroll.service ssh.service docker.service containerd.service 2>/dev/null || true
  systemctl --root="$ROOT" mask ironflockos-enroll.service \
    ironflockos-ssh-hostkeys.service docker.service docker.socket containerd.service ssh.service \
    systemd-repart.service ironflockos-proxy.service ironflockos-proxy.path ironflockos-proxy-reload.service \
    ironflockos-ca.service ironflockos-ca.path ironflockos-ca-reload.service \
    ironflockos-docker-registries.service ironflockos-docker-registries.path ironflockos-docker-registries-reload.service
  # The installer has no /data to put the stick's network profiles on.
  systemctl --root="$ROOT" mask ironflockos-network-profiles.service ironflockos-network-profiles-trial.service
  # SSH access and an appliance (ADR-0023, ADR-0024) are an installed
  # device's: the stick has no SSH, and carries neither to the disk.
  systemctl --root="$ROOT" mask ironflockos-ssh-access.service ironflockos-appliance-host.service \
    ironflockos-appliance-trial.service ironflockos-appliance-setup.service
  # Its own fstab has no /apps on /data either: the check would only fail.
  systemctl --root="$ROOT" mask ironflockos-apps-check.service
  # A factory reset (ADR-0015) is an installed device's: a request on the
  # stick's IRONFLOCKOS partition must not run on the stick, and the installer
  # carries none to the disk it writes. Nothing wants these units on a stick
  # (its fstab has no /data); the mask makes sure.
  systemctl --root="$ROOT" mask ironflockos-factory-reset.service ironflockos-data-missing.service
  # The stick boots on text (its grubenv); a device's screen settings live on
  # its /data, which the stick has not.
  systemctl --root="$ROOT" mask ironflockos-splash.service ironflockos-splash.path \
    ironflockos-display.service ironflockos-display.path \
    ironflockos-console-password.service ironflockos-console-password.path
else
  # ironflockos-gce-flock: the .flock of a Compute Engine VM from its metadata
  # (ADR-0010); its firmware condition skips it on every other machine.
  # chrony keeps the time; the PTP units run only when ptp.conf names an
  # interface (docs/build.md, "Time"). ironflockos-proxy hands the site's proxy
  # to the agent and Docker (docs/build.md, "Proxy"); ironflockos-ca puts the
  # site's CAs into the trust store (docs/build.md, "Trusted CAs");
  # ironflockos-docker-registries lists an appliance's plain-HTTP registry in
  # Docker's settings (docs/build.md, "The registry of an appliance").
  systemctl --root="$ROOT" enable ironflockos-ssh-hostkeys.service \
    ironflockos-enroll.service ironflockos-gce-flock.service ssh.service ironflockos-fwupd-shim.service docker.service \
    NetworkManager.service chrony.service ironflockos-ptp.service ironflockos-ptp4l.service ironflockos-phc2sys.service \
    ironflockos-proxy.service ironflockos-ca.service ironflockos-docker-registries.service
  # NetworkManager profiles from the IRONFLOCKOS partition (docs/build.md,
  # "Network profiles"), on trial until the agent has connected with them.
  systemctl --root="$ROOT" enable ironflockos-network-profiles.service ironflockos-network-profiles-trial.service
  # /apps is /data/apps (/etc/fstab); the check says when it is not.
  systemctl --root="$ROOT" enable ironflockos-apps-check.service
  # SSH access without a .flock (ADR-0023); an IronFlock appliance: its host
  # part on every root slot, the trial of an updated slot, the install staged
  # on the IRONFLOCKOS partition (ADR-0024).
  systemctl --root="$ROOT" enable ironflockos-ssh-access.service ironflockos-appliance-host.service \
    ironflockos-appliance-trial.service ironflockos-appliance-setup.service
  # The console password of the enrolled user, when the device has one
  # (docs/build.md, "The screen").
  systemctl --root="$ROOT" enable ironflockos-console-password.service
  # GRUB counts every boot as a try; the Pi's tryboot counts only the first
  # boot of an update. NVIDIA's firmware counts every warm boot nobody
  # verified: on Jetson a slot not on trial is kept, and a slot on trial gets
  # one boot, as on the EFI targets (tegra-slot-trial).
  if [ "$BOOTLOADER" = tegra ]; then
    systemctl --root="$ROOT" enable ironflockos-tegra-keep.timer
    # Lane 2 (WP-6.5): the boot firmware capsule's result at every boot, and
    # the platform's maintenance window, which lets an OS update write it.
    systemctl --root="$ROOT" enable ironflockos-tegra-capsule.service
    # The module's nv_boot_control.conf, from the ESP where the flash kit
    # put it, for nvbootctrl and the capsule lane.
    systemctl --root="$ROOT" enable ironflockos-tegra-board-conf.service
    mkdir -p "$ROOT/etc/ironflockos"
    ln -sfn /data/ironflockos/maintenance.conf "$ROOT/etc/ironflockos/maintenance.conf"
  fi
  if [ "$BOOTLOADER" = grub-efi ]; then
    systemctl --root="$ROOT" enable ironflockos-slot-proven.path ironflockos-slot-keep.timer
    # The boot script on the IRONFLOCKOS partition (ADR-0022): checked at
    # every boot, renewed through the two units above once the slot is
    # proven.
    systemctl --root="$ROOT" enable ironflockos-boot-script.service
    # The screen (docs/build.md): the device's own splash picture and its
    # display setting, both for GRUB next to grubenv. The EFI targets only
    # (docs/kiosk-plan.md, P5).
    systemctl --root="$ROOT" enable ironflockos-splash.service ironflockos-display.service
    mkdir -p "$ROOT/etc/ironflockos"
    ln -sfn /data/ironflockos/display.conf "$ROOT/etc/ironflockos/display.conf"
  fi
  # The device's own enroll, PTP, proxy, CA and SSH access settings, and the
  # appliance's mark, live on /data, so they outlive updates.
  mkdir -p "$ROOT/etc/ironflockos"
  ln -sfn /data/ironflockos/enroll.conf "$ROOT/etc/ironflockos/enroll.conf"
  ln -sfn /data/ironflockos/ptp.conf "$ROOT/etc/ironflockos/ptp.conf"
  ln -sfn /data/ironflockos/proxy.conf "$ROOT/etc/ironflockos/proxy.conf"
  ln -sfn /data/ironflockos/ca.crt "$ROOT/etc/ironflockos/ca.crt"
  ln -sfn /data/ironflockos/ssh-access.conf "$ROOT/etc/ironflockos/ssh-access.conf"
  ln -sfn /data/ironflockos/appliance.conf "$ROOT/etc/ironflockos/appliance.conf"
fi
if [ "$KERNEL" = rt ]; then
  systemctl --root="$ROOT" enable ironflockos-rt-tuning.service
  mkdir -p "$ROOT/etc/ironflockos"
  ln -sfn /data/ironflockos/rt.conf "$ROOT/etc/ironflockos/rt.conf"
fi
# Nothing changes the OS behind RAUC's back, nothing asks questions on the
# console, nothing fetches firmware metadata on its own (sections 3.9, 3.10).
# rauc-mark-good would mark every slot good at boot: the health gate is the
# device-agent, which marks the slot good once it has reached the platform
# (device-agent 1.6.0, #202); a slot it never marks falls back. sshd-keygen
# would make host keys in /etc/ssh on every slot; they live on /data.
# NetworkManager owns the network: systemd-networkd and its wait unit would
# hold network-online.target for two minutes and fail.
systemctl --root="$ROOT" mask apt-daily.timer apt-daily-upgrade.timer fwupd-refresh.timer \
  systemd-firstboot.service rauc-mark-good.service sshd-keygen.service \
  systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service
# Ubuntu's motd-news would fetch news from motd.ubuntu.com twice a day for the
# login banner; build/branding.sh removes its script. Masked, as a slot's first
# boot enables what no preset names.
if [ -e "$ROOT/usr/lib/systemd/system/motd-news.timer" ]; then
  systemctl --root="$ROOT" disable motd-news.timer 2>/dev/null || true
  systemctl --root="$ROOT" mask motd-news.timer motd-news.service
fi
# sshd listens on the network only; systemd's SSH generator (vsock, AF_UNIX)
# fails on machines without vsock.
mkdir -p "$ROOT/etc/systemd/system-generators"
ln -sfn /dev/null "$ROOT/etc/systemd/system-generators/systemd-ssh-generator"
if [ "$VARIANT" = installer ]; then
  systemctl --root="$ROOT" is-enabled ironflockos-installer.service >/dev/null || die "ironflockos-installer.service is not enabled"
else
  for unit in ironflockos-ssh-hostkeys.service ironflockos-enroll.service ironflockos-gce-flock.service ironflockos-fwupd-shim.service \
    ironflockos-apps-check.service ironflockos-network-profiles.service ironflockos-network-profiles-trial.service \
    ironflockos-ssh-access.service ironflockos-appliance-host.service ironflockos-appliance-trial.service \
    ironflockos-appliance-setup.service; do
    systemctl --root="$ROOT" is-enabled "$unit" >/dev/null || die "$unit is not enabled"
  done
  [ -f "$ROOT/usr/share/dbus-1/system-services/de.pengutronix.rauc.service" ] ||
    die "RAUC's D-Bus service is missing (package rauc-service)"
fi
if [ "$VARIANT" = nvidia ]; then
  # nvidia-persistenced fails without a GPU: udev starts it where the nvidia
  # module loads (71-ironflockos-nvidia.rules). nvidia-powerd is for notebooks.
  # 10-ironflockos-nvidia.preset keeps both off on each slot's first boot.
  systemctl --root="$ROOT" disable nvidia-persistenced.service nvidia-powerd.service
  compgen -G "$ROOT/usr/lib/modules/$kver/updates/nvidia/nvidia.ko*" >/dev/null ||
    die "no NVIDIA kernel module for $kver in the image"
  [ -x "$ROOT/usr/bin/nvidia-container-runtime" ] || die "nvidia-container-runtime is missing"
fi
if [ "$BOOTLOADER" = tegra ]; then
  # NVIDIA's boot-time services stay off. nv-l4t-bootloader-config updates
  # the QSPI firmware on its own (IronFlockOS's lane 2 does, WP-6.5:
  # tegra-capsule) and runs `nvbootctrl verify` at every boot, which would end
  # every trial of an updated slot before the device-agent has spoken
  # (IronFlockOS's health gate verifies the boot instead, WP-6.3:
  # tegra-rootfs-ab, tegra-slot-trial).
  # nv-rootfs-validation-config, ordered before it, reboots for as long as
  # a validation script of the user fails, without a bound. NVIDIA puts the
  # units into /etc/systemd/system, where the mask goes: the files make way
  # (/opt/nvidia keeps NVIDIA's copies).
  for u in nv-l4t-bootloader-config.service nv-rootfs-validation-config.service; do
    rm -f "$ROOT/etc/systemd/system/$u" "$ROOT/etc/systemd/system/multi-user.target.wants/$u"
  done
  systemctl --root="$ROOT" mask nv-l4t-bootloader-config.service nv-rootfs-validation-config.service
  [ -x "$ROOT/usr/bin/nvidia-container-runtime" ] || die "nvidia-container-runtime is missing"
  # The RAUC backend's tool (nvidia-l4t-bootloader-utils).
  [ -x "$ROOT/usr/sbin/nvbootctrl" ] || die "nvbootctrl is missing (nvidia-l4t-bootloader-utils)"
  systemctl --root="$ROOT" is-enabled ironflockos-tegra-keep.timer >/dev/null ||
    die "ironflockos-tegra-keep.timer is not enabled"
  # NVIDIA's boot firmware capsules (nvidia-l4t-bootloader): in lock-step with
  # the BSP pin, with the FreeRTOS statement and source offer (WP-6.5).
  bash "$here/tegra-capsules.sh" "$ROOT"
  for unit in ironflockos-tegra-capsule.service ironflockos-tegra-board-conf.service; do
    systemctl --root="$ROOT" is-enabled "$unit" >/dev/null || die "$unit is not enabled"
  done
fi

# --- IronFlock: the agent and the host defaults, by ironflock bake -------
# The installer writes devices; it is not one.
if [ "$VARIANT" != installer ]; then
  bash "$here/bake.sh"
fi
if [ "$VARIANT" = nvidia ]; then
  # bake adds the nvidia runtime where nvidia-container-runtime exists.
  jq -e '.runtimes.nvidia.path == "/usr/bin/nvidia-container-runtime"' "$ROOT/etc/docker/daemon.json" >/dev/null ||
    die "daemon.json has no nvidia runtime"
fi

# --- record what is in the image, then clean ------------------------------
dpkg-query --admindir="$ROOT/var/lib/dpkg" -W -f '${Package}\t${Version}\t${Architecture}\n' |
  sort >"$OUT/$NAME.packages.tsv"
# The source packages, which the release publishes (its SOURCES).
dpkg-query --admindir="$ROOT/var/lib/dpkg" -W -f '${source:Package}\t${source:Version}\t${Built-Using}\n' |
  bash "$here/sources.sh" image >"$OUT/$NAME.sources.tsv"
cp "$ROOT/usr/lib/os-release" "$OUT/$NAME.os-release"
# The hardware the image's kernels have drivers for, published with the image:
# `ironflock os install` matches the machine's disk controller and network
# card against it (docs/release.md, "What ironflock os install reads"). Not
# on Jetson, which has no disk image to install: NVIDIA's tools flash it.
if [ "$BOOTLOADER" != tegra ]; then
  read -r -a kernel_versions <<<"$kver"
  hardware_list "$ROOT" "${kernel_versions[@]}" | gzip -9n >"$OUT/$NAME.modules.alias.gz"
fi
rm -rf "$ROOT"/var/lib/apt/lists/* "$ROOT"/var/cache/apt/*.bin "$ROOT"/var/cache/apt/archives/*.deb
rm -rf "$ROOT"/tmp/* "$ROOT"/var/tmp/* "$ROOT"/var/log/*.log "$ROOT"/var/log/apt/*
rm -f "$ROOT/etc/resolv.conf"
# NetworkManager writes resolv.conf on the device.
ln -sfn ../run/NetworkManager/resolv.conf "$ROOT/etc/resolv.conf"

# Reproducible timestamps: nothing newer than the commit.
find "$ROOT" -xdev -newermt "@$SOURCE_DATE_EPOCH" -print0 |
  xargs -0r touch --no-dereference --date="@$SOURCE_DATE_EPOCH"

log "customised: kernel $kver, $(wc -l <"$OUT/$NAME.packages.tsv") packages, $(du -sh --apparent-size "$ROOT" | cut -f1)"

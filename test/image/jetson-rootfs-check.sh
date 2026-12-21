#!/usr/bin/env bash
# Checks of jetson-orin's root tree without a Jetson (WP-6.2, WP-6.3): Ubuntu
# 24.04 with NVIDIA's L4T packages at the pinned versions, IronFlockOS on top
# with the RAUC backend over nvbootctrl and its health gate, and the tree's own
# binaries run in a chroot (native on an arm64 host). The tree is what `just
# rootfs jetson-orin base` leaves in IRONFLOCKOS_WORK; the boot and the A/B
# switch are hardware checks once the flash package exists (WP-6.4, WP-6.6).
# With BUNDLE, the RAUC bundle made from the tree is checked to carry the
# boot firmware lane's files too (WP-6.5).
#   sudo test/image/jetson-rootfs-check.sh ROOT [BUNDLE]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/../.." && pwd)
# shellcheck source=build/lib.sh
. "$src/build/lib.sh"
[ "$#" -eq 1 ] || [ "$#" -eq 2 ] || {
  echo "usage: jetson-rootfs-check.sh ROOT [BUNDLE]" >&2
  exit 2
}
[ "$(id -u)" = 0 ] || {
  echo "jetson-rootfs-check: needs root (chroot)" >&2
  exit 2
}
[ "$(uname -m)" = aarch64 ] || {
  echo "jetson-rootfs-check: runs the tree's binaries in a chroot, so it needs an arm64 host" >&2
  exit 2
}
root=$(cd "$1" && pwd)
[ -d "$root/usr" ] || {
  echo "jetson-rootfs-check: $root is not a root tree" >&2
  exit 2
}
bundle=""
if [ "$#" -eq 2 ]; then
  bundle=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$bundle" ] || {
    echo "jetson-rootfs-check: no bundle $2" >&2
    exit 2
  }
fi
load_conf "$src/targets/jetson-orin/target.conf"
load_conf "$src/targets/jetson-orin/bsp.conf"
bundle_mnt=""
cleanup() {
  for m in "$root/dev" "$root/proc" $bundle_mnt; do
    ! mountpoint -q "$m" || umount "$m"
  done
  [ -z "$bundle_mnt" ] || rmdir "$bundle_mnt"
}
trap cleanup EXIT
fails=0
ok() { printf 'ok   %s\n' "$*"; }
bad() {
  printf 'FAIL %s\n' "$*"
  fails=$((fails + 1))
}
check() { # check DESCRIPTION COMMAND...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi
}
version_of() { dpkg-query --admindir="$root/var/lib/dpkg" -W -f '${Version}' "$1" 2>/dev/null; }

# --- identity --------------------------------------------------------------
osr=$root/usr/lib/os-release
check "os-release names ironflockos-jetson-orin-base" grep -qx 'IMAGE_ID=ironflockos-jetson-orin-base' "$osr"
check "os-release: ID_LIKE is Ubuntu's" grep -qx 'ID_LIKE="ubuntu debian"' "$osr"
check "the distribution is Ubuntu 24.04" grep -qx 'DISTRIB_CODENAME=noble' "$root/etc/lsb-release"

# --- L4T at the pinned versions ---------------------------------------------
for p in nvidia-l4t-core nvidia-l4t-init nvidia-l4t-cuda nvidia-l4t-firmware nvidia-l4t-tools nvidia-l4t-bootloader-utils nvidia-l4t-bootloader; do
  check "$p is $L4T_PACKAGE_VERSION" test "$(version_of "$p")" = "$L4T_PACKAGE_VERSION"
done
for p in nvidia-l4t-kernel nvidia-l4t-kernel-nvgpu nvidia-l4t-kernel-oot-modules nvidia-l4t-display-kernel; do
  check "$p is $L4T_KERNEL_VERSION" test "$(version_of "$p")" = "$L4T_KERNEL_VERSION"
done
check "nvidia-container-toolkit is $L4T_CONTAINER_TOOLKIT_VERSION" \
  test "$(version_of nvidia-container-toolkit)" = "$L4T_CONTAINER_TOOLKIT_VERSION"
installed() { dpkg-query --admindir="$root/var/lib/dpkg" -W -f '${db:Status-Abbrev} ${Package}\n' "$@" 2>/dev/null | awk '$1 == "ii" { print $2 }'; }
check "none of the L4T packages kept out (extlinux, desktop configs, apt source)" \
  test -z "$(installed nvidia-l4t-extlinux nvidia-l4t-configs nvidia-l4t-apt-source)"
check "no Ubuntu kernel next to NVIDIA's" test -z "$(installed 'linux-image-*')"
check "the preinstall marker is gone" test ! -e "$root/opt/nvidia/l4t-packages/.nv-l4t-disable-boot-fw-update-in-preinstall"
# NVIDIA's Agreement and notices stay with its packages (WP-6.8;
# docs/jetson-licence-review.md, point 1). A doc directory may be a link to
# another package's; it is followed inside the tree.
doc_copyright() { # doc_copyright PACKAGE: its copyright file is in the tree
  local d=$root/usr/share/doc/$1 to
  if [ -L "$d" ]; then
    to=$(readlink "$d")
    case "$to" in
      /*) d=$root$to ;;
      *) d=$root/usr/share/doc/$to ;;
    esac
  fi
  [ -s "$d/copyright" ]
}
mapfile -t l4t_installed < <(installed 'nvidia-l4t-*')
l4t_no_copyright=()
for p in "${l4t_installed[@]}"; do
  doc_copyright "$p" || l4t_no_copyright+=("$p")
done
check "every installed nvidia-l4t-* package (${#l4t_installed[@]}) has its copyright file${l4t_no_copyright[*]:+; missing: ${l4t_no_copyright[*]}}" \
  bash -c "[ ${#l4t_installed[@]} -gt 0 ] && [ ${#l4t_no_copyright[@]} -eq 0 ]"

# --- kernel ----------------------------------------------------------------
check "/boot/Image and /boot/initrd" bash -c "[ -s '$root/boot/Image' ] && [ -s '$root/boot/initrd' ]"
mapfile -t kvers < <(ls "$root/usr/lib/modules")
kver=${kvers[0]:-}
check "one kernel's modules: $kver" test "${#kvers[@]}" -eq 1
check "the GPU driver (nvgpu) for $kver" bash -c "compgen -G '$root/usr/lib/modules/$kver/updates/nvgpu.ko*'"
check "modules.dep is current" test -s "$root/usr/lib/modules/$kver/modules.dep"
ext=$root/boot/extlinux/extlinux.conf
check "extlinux.conf boots /boot/Image with /boot/initrd" \
  bash -c "grep -qE '^[[:space:]]+LINUX /boot/Image\$' '$ext' && grep -qE '^[[:space:]]+INITRD /boot/initrd\$' '$ext'"
check "extlinux.conf mounts slot A by PARTUUID and names it for RAUC" \
  bash -c "grep -E '^[[:space:]]+APPEND ' '$ext' | grep -E ' root=PARTUUID=[0-9a-f-]{36} ' | grep -q ' rauc.slot=A'"
check "tegra-extlinux is executable (rauc-post-install points written slots at themselves)" \
  test -x "$root/usr/lib/ironflockos/tegra-extlinux"

# --- apt -------------------------------------------------------------------
sl=$root/etc/apt/sources.list.d
check "sources: Ubuntu, Docker, NVIDIA's L4T" \
  bash -c "[ -f '$sl/ubuntu.sources' ] && [ -f '$sl/docker.sources' ] && [ -f '$sl/nvidia-l4t.sources' ] && [ ! -e '$sl/debian.sources' ]"
check "Ubuntu's sources are signed by ubuntu-archive-keyring" \
  grep -qx 'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg' "$sl/ubuntu.sources"
check "the keyring is in the tree" test -s "$root/usr/share/keyrings/ubuntu-archive-keyring.gpg"
check "the L4T pins are kept" grep -q "Pin: version $L4T_PACKAGE_VERSION" "$root/etc/apt/preferences.d/ironflockos-l4t.pref"

# --- names: IronFlockOS's where a person sees them, Ubuntu's technical
# references kept (build/branding.sh; WP-6.8) ---------------------------------
check "os-release: no UBUNTU_* field, no Ubuntu URL" bash -c "! grep -qE '^UBUNTU_|ubuntu\.com|launchpad' '$osr'"
check "the login prompt and issue.net are the overlay's, IronFlockOS's" \
  bash -c "cmp -s '$src/overlay/etc/issue' '$root/etc/issue' && cmp -s '$src/overlay/etc/issue.net' '$root/etc/issue.net'"
lsb=$root/etc/lsb-release
check "lsb-release: IronFlockOS, based on Ubuntu 24.04; release and codename Ubuntu's" \
  bash -c "grep -qx DISTRIB_ID=IronFlockOS '$lsb' && grep -qx DISTRIB_RELEASE=24.04 '$lsb' && grep -qE '^DISTRIB_DESCRIPTION=\"IronFlockOS [^\"]+, based on Ubuntu 24.04\"\$' '$lsb'"
check "no Ubuntu legal notice at the first login (/etc/legal)" test ! -e "$root/etc/legal"
check "no Ubuntu logo (base-files' /usr/share/pixmaps/ubuntu-logo*)" bash -c "! compgen -G '$root/usr/share/pixmaps/ubuntu-logo*'"
check "no login banner script names Ubuntu or Canonical (/etc/update-motd.d)" \
  bash -c "! grep -rqiE 'ubuntu|canonical' '$root/etc/update-motd.d'"
check "nothing fetches motd.ubuntu.com, and motd-news is masked" \
  bash -c "! grep -rIq 'motd\.ubuntu\.com' '$root/etc' '$root/usr/lib/systemd' && [ \"\$(systemctl --root='$root' is-enabled motd-news.timer)\" = masked ]"
# Nothing the image installs depends on these; Recommends are not installed.
check "no Ubuntu Pro client, nothing else that advertises Canonical's services at login or in apt" \
  test -z "$(installed ubuntu-pro-client ubuntu-advantage-tools ubuntu-pro-client-l10n motd-news-config \
    update-notifier-common ubuntu-release-upgrader-core landscape-common)"
check "no apt hook of Ubuntu Pro (ESM notices in apt's output)" test ! -e "$root/etc/apt/apt.conf.d/20apt-esm-hook.conf"
check "Ubuntu's origin file stays (dpkg's vendor)" test -s "$root/etc/dpkg/origins/ubuntu"

# --- IronFlockOS ---------------------------------------------------------------
check "RAUC: compatible, the custom backend, APP and APP_b" \
  bash -c "c='$root/etc/rauc/system.conf'; grep -qx compatible=ironflockos-jetson-orin-base \$c && grep -qx bootloader=custom \$c && grep -qx device=/dev/disk/by-partlabel/APP \$c && grep -qx device=/dev/disk/by-partlabel/APP_b \$c"
check "no repart.d (NVIDIA's flash writes the layout)" test ! -e "$root/usr/lib/repart.d"
check "fstab: /boot/efi is NVIDIA's ESP, /data the layout's data partition" \
  bash -c "grep -q '^PARTLABEL=esp  *[/]boot[/]efi  *vfat ' '$root/etc/fstab' && grep -q '^PARTLABEL=data  *[/]data ' '$root/etc/fstab' && ! grep -q '^PARTLABEL=IRONFLOCKOS' '$root/etc/fstab'"
check "the apps' data is /data/apps, the mount point in the tree" \
  bash -c "grep -q '^/data/apps  *[/]apps  *none  *bind,.*nofail' '$root/etc/fstab' && test -d '$root/apps'"
for unit in ironflockos-ssh-hostkeys.service ironflockos-enroll.service ssh.service \
  docker.service NetworkManager.service chrony.service ironflockos-ptp.service ironflockos-ptp.path \
  ironflockos-ptp4l.service ironflockos-phc2sys.service ironflockos-proxy.service ironflockos-proxy.path \
  ironflockos-ca.service ironflockos-ca.path ironflockos-docker-registries.service ironflockos-docker-registries.path ironflockos-apps-check.service ironflockos-network-profiles.service ironflockos-network-profiles-trial.service; do
  check "$unit is enabled" systemctl --root="$root" -q is-enabled "$unit"
done
check "chrony keeps the time, not systemd-timesyncd" test ! -e "$root/usr/lib/systemd/system/systemd-timesyncd.service"
check "a factory reset runs before /data is mounted, and no mount stops the boot (ADR-0015)" \
  bash -c "test -x '$root/usr/lib/ironflockos/factory-reset' && test -e '$root/usr/lib/systemd/system/data.mount.wants/ironflockos-factory-reset.service' && test -e '$root/usr/lib/systemd/system/data.mount.wants/ironflockos-data-missing.service' && ! grep -v '^#' '$root/etc/fstab' | grep . | grep -v nofail"
for setting in ptp.conf proxy.conf ca.crt; do
  check "$setting is the device's, on /data" bash -c "[ \"\$(readlink '$root/etc/ironflockos/$setting')\" = /data/ironflockos/$setting ]"
done
check "no unit marks the slot good at boot (the device-agent does, once online)" \
  test ! -e "$root/usr/lib/systemd/system/ironflockos-mark-good.service"
# nv-l4t-bootloader-config runs `nvbootctrl verify` at every boot, which would
# end the trial of an updated slot before the device-agent has spoken.
for unit in rauc-mark-good.service nv-l4t-bootloader-config.service nv-rootfs-validation-config.service; do
  check "$unit is masked" bash -c "[ \"\$(systemctl --root='$root' is-enabled $unit)\" = masked ]"
done
# --- A/B over nvbootctrl and the health gate (WP-6.3) ----------------------
check "RAUC's custom backend is tegra-rootfs-ab, executable" \
  bash -c "grep -qx bootloader-custom-backend=/usr/lib/ironflockos/tegra-rootfs-ab '$root/etc/rauc/system.conf' && test -x '$root/usr/lib/ironflockos/tegra-rootfs-ab'"
check "tegra-slot-trial is executable" test -x "$root/usr/lib/ironflockos/tegra-slot-trial"
check "ironflockos-tegra-keep.timer is enabled, and named in a preset for each slot's first boot" \
  bash -c "systemctl --root='$root' -q is-enabled ironflockos-tegra-keep.timer && grep -qx 'enable ironflockos-tegra-keep.timer' '$root/usr/lib/systemd/system-preset/10-ironflockos-tegra.preset'"

# --- the boot firmware lane (WP-6.5) ----------------------------------------
cap=$root/opt/ota_package/t23x
check "NVIDIA's capsules for the Orin NX and Nano (TEGRA_BL_3767*) and the AGX Orin (TEGRA_BL_3701*), and L4TLauncher" \
  bash -c "compgen -G '$cap/TEGRA_BL_3767*.Cap' && compgen -G '$cap/TEGRA_BL_3701*.Cap' && test -s '$cap/BOOTAA64.efi'"
check "the capsules match the package's own checksums (unchanged)" \
  bash -c "cd '$root' && grep ' opt/ota_package/t23x/' var/lib/dpkg/info/nvidia-l4t-bootloader.md5sums | md5sum -c --quiet"
offer=$root/usr/share/doc/ironflockos/FreeRTOS-source-offer.txt
load_conf "$src/build/release.conf"
load_contact "$src/release/contact"
mirror=$DL_BASE/ironflockos/sources/$(l4t_sources_dir)/
initrd_sha=$(sed -n 's/^INITRD_SHA256=//p' "$src/targets/jetson-orin/initrd.sources")
check "NVIDIA's initrd is the one targets/jetson-orin/initrd.sources lists the Ubuntu programs of ($initrd_sha)" \
  bash -c "[ \"\$(sha256sum <'$root/boot/initrd' | cut -d' ' -f1)\" = '$initrd_sha' ]"
check "the FreeRTOS statement and source offer, for L4T $L4T_VERSION, at the mirror $mirror" \
  bash -c "grep -q 'FreeRTOS V8.1.2' '$offer' && grep -qxF '  $mirror' '$offer'"
check "the source offer names $CONTACT_NAME, its postal address and $CONTACT_EMAIL (release/contact)" \
  bash -c "grep -qxF '  $CONTACT_NAME' '$offer' && grep -qxF '  $CONTACT_STREET' '$offer' && grep -qxF '  $CONTACT_CITY' '$offer' && grep -qF '$CONTACT_EMAIL' '$offer'"
# NVIDIA's Agreement as NVIDIA's packages carry it: nvidia-l4t-core's copy
# is the BSP's text byte for byte (bsp.conf BSP_LICENSE_SHA256), so every
# image and bundle carries the Agreement the release publishes as
# NVIDIA-LICENSE.txt.
agreement=$root/usr/share/doc/nvidia-l4t-core/Tegra_Software_License_Agreement-Tegra-Linux.txt.gz
check "NVIDIA's Agreement in the image is the BSP's, byte for byte ($(basename "$agreement"))" \
  bash -c "[ \"\$(gzip -dc '$agreement' | sha256sum | cut -d' ' -f1)\" = '$BSP_LICENSE_SHA256' ]"
check "NVIDIA's Agreement and FreeRTOS licence come with the package" \
  bash -c "test -s '$root/usr/share/doc/nvidia-l4t-bootloader/copyright' && test -s '$root/usr/share/doc/nvidia-l4t-bootloader/LICENSE.bl_update_payload.gz'"
check "tegra-capsule is executable, rauc-post-install stages with it and keeps nv_boot_control.conf" \
  bash -c "test -x '$root/usr/lib/ironflockos/tegra-capsule' && grep -q 'capsule_tool\" stage' '$root/usr/lib/ironflockos/rauc-post-install' && grep -q '/etc/nv_boot_control.conf' '$root/usr/lib/ironflockos/rauc-post-install'"
check "ironflockos-tegra-capsule.service is enabled, and named in the preset" \
  bash -c "systemctl --root='$root' -q is-enabled ironflockos-tegra-capsule.service && grep -qx 'enable ironflockos-tegra-capsule.service' '$root/usr/lib/systemd/system-preset/10-ironflockos-tegra.preset'"
check "tegra-board-conf takes the module's nv_boot_control.conf from the ESP at boot, and the image carries none of its own" \
  bash -c "test -x '$root/usr/lib/ironflockos/tegra-board-conf' && systemctl --root='$root' -q is-enabled ironflockos-tegra-board-conf.service && grep -qx 'enable ironflockos-tegra-board-conf.service' '$root/usr/lib/systemd/system-preset/10-ironflockos-tegra.preset' && test ! -e '$root/etc/nv_boot_control.conf'"
check "the maintenance window is the device's, on /data" \
  bash -c "[ \"\$(readlink '$root/etc/ironflockos/maintenance.conf')\" = /data/ironflockos/maintenance.conf ]"

check "the agent is baked in" test -x "$root/usr/lib/ironflock/device-agent"
check "ironflock is baked in as /usr/bin/ironflock" test -x "$root/usr/bin/ironflock"
check "image.json names ironflock_version, not the init_version of ironflock-init" \
  jq -e '(.ironflock_version | type == "string" and length > 0) and (has("init_version") | not)' "$root/usr/lib/ironflock/image.json"
check "nothing named ironflock-init in the tree" bash -c "! find '$root' -xdev -name '*ironflock-init*' | grep -q ."
check "Docker has the nvidia runtime" \
  jq -e '.runtimes.nvidia.path == "/usr/bin/nvidia-container-runtime"' "$root/etc/docker/daemon.json"
check "NVIDIA's container CSVs (the host files a GPU container gets)" \
  test -s "$root/etc/nvidia-container-runtime/host-files-for-container.d/drivers.csv"
# shellcheck disable=SC2016 # an awk program
check "no account has a password" awk -F: '$2 !~ /^[!*]/ { bad = 1 } END { exit bad }' "$root/etc/shadow"

# --- the tree's binaries, in a chroot ----------------------------------------
mount -t proc proc "$root/proc"
mount --bind /dev "$root/dev"
in_root() { chroot "$root" "$@"; }
check "chroot: dpkg reports nothing half-installed" bash -c "[ -z \"\$(chroot '$root' dpkg --audit)\" ]"
check "chroot: apt's dependencies hold" in_root apt-get check -qq
check "chroot: systemd runs" in_root /usr/bin/systemctl --version
check "chroot: openssl and update-ca-certificates, for the trusted CAs" \
  bash -c "chroot '$root' /usr/bin/openssl version && test -x '$root/usr/sbin/update-ca-certificates'"
check "chroot: Docker's CLI runs" in_root /usr/bin/docker --version
check "chroot: containerd runs" in_root /usr/bin/containerd --version
check "chroot: RAUC runs" in_root /usr/bin/rauc --version
check "chroot: ironflock runs" in_root /usr/bin/ironflock version
check "chroot: nvidia-ctk runs" in_root /usr/bin/nvidia-ctk --version
check "chroot: nvidia-container-cli runs" in_root /usr/bin/nvidia-container-cli --version
check "nvbootctrl is there (the RAUC backend's tool, WP-6.3)" test -x "$root/usr/sbin/nvbootctrl"
check "chroot: the RAUC backend runs (and refuses an unknown command)" \
  bash -c "chroot '$root' /usr/lib/ironflockos/tegra-rootfs-ab frobnicate 2>&1 | grep -q 'unknown command'"
check "chroot: tegra-capsule runs (and refuses an unknown command)" \
  bash -c "chroot '$root' /usr/lib/ironflockos/tegra-capsule frobnicate 2>&1 | grep -q 'unknown command'"
check "chroot: tegra-board-conf runs, and without the ESP's file changes nothing" \
  bash -c "chroot '$root' /usr/lib/ironflockos/tegra-board-conf | grep -q 'no nv_boot_control.conf on the ESP' && test ! -e '$root/etc/nv_boot_control.conf'"
check "chroot: the linker finds libnvidia-ml" bash -c "chroot '$root' ldconfig -p | grep -q 'libnvidia-ml.so.1 '"
# libcuda of both GPU flavours is under /opt/nvidia/l4t-gpu-libs; NVIDIA's
# nv-load-gpu-libs links the board's (nvgpu on Orin) into the linker's path
# and the container CSVs on each boot.
check "Orin's libcuda (nvgpu flavour)" test -f "$root/opt/nvidia/l4t-gpu-libs/nvgpu/libcuda.so.1.1"
check "nv-load-gpu-libs links it on boot" systemctl --root="$root" -q is-enabled nv-load-gpu-libs.service

# --- the bundle carries the same (WP-6.5) --------------------------------------
if [ -n "$bundle" ]; then
  bundle_mnt=$(mktemp -d)
  if mount -t squashfs -o loop,ro "$bundle" "$bundle_mnt"; then
    img=$bundle_mnt/rootfs.ext4
    check "the bundle's rootfs.ext4 carries NVIDIA's capsules and L4TLauncher" \
      bash -c "debugfs -R 'ls /opt/ota_package/t23x' '$img' 2>/dev/null | tr -s ' ' '\n' | grep -qE '^TEGRA_BL_3767.*\.Cap\$' && debugfs -R 'ls /opt/ota_package/t23x' '$img' 2>/dev/null | grep -q TEGRA_BL_3701 && debugfs -R 'ls /opt/ota_package/t23x' '$img' 2>/dev/null | grep -q BOOTAA64.efi"
    check "the bundle's rootfs.ext4 carries the FreeRTOS statement and NVIDIA's licence texts" \
      bash -c "debugfs -R 'cat /usr/share/doc/ironflockos/FreeRTOS-source-offer.txt' '$img' 2>/dev/null | grep -q 'FreeRTOS V8.1.2' && debugfs -R 'ls /usr/share/doc/nvidia-l4t-bootloader' '$img' 2>/dev/null | grep -q LICENSE.bl_update_payload.gz"
    check "the bundle's rootfs.ext4 carries tegra-capsule, and its capsule is the tree's" \
      bash -c "debugfs -R 'stat /usr/lib/ironflockos/tegra-capsule' '$img' >/dev/null 2>&1 && cmp <(debugfs -R 'cat /opt/ota_package/t23x/TEGRA_BL_3767.Cap' '$img' 2>/dev/null) '$root/opt/ota_package/t23x/TEGRA_BL_3767.Cap'"
  else
    bad "the bundle's squashfs mounts"
  fi
fi

echo
if [ "$fails" -eq 0 ]; then
  echo "jetson-rootfs-check: all checks passed"
else
  echo "jetson-rootfs-check: $fails checks failed"
  exit 1
fi

#!/bin/sh
# pi-image.sh: build the ETA Receiver OS image for Raspberry Pi 4 and 5: Debian trixie (arm64) built
# from scratch, with Raspberry Pi's real-time kernel and boot firmware (from their archive, pinned
# to those packages only: their kernel has the HAT drivers and overlays), cloud-init (so Raspberry
# Pi Imager's user, SSH and Wi-Fi settings apply) and ETA's receiver package.
#
#   sudo TAG=vX.Y.Z[-N] sh pi-image.sh <eta-receiver_X.Y.Z_arm64.deb> <outdir>
#
# Run as root on an arm64 Linux host with debootstrap (GitHub's ubuntu-24.04-arm). Works in
# ./work. TAG defaults to vX.Y.Z from the package. Writes the .img.xz, the GPL source of every
# package in it (.tar.part-*), the package list and Imager's os_list_eta.json.
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2016  # dpkg-query's ${...} formats and chroot sh -c scripts are single-quoted on purpose
set -eu
SUITE=trixie
MIRROR=http://deb.debian.org/debian
PI_ARCHIVE=http://archive.raspberrypi.com/debian
PI_KEY_FPR=CF8A1AF502A2AA2D763BAE7E82B129927FA3303E   # Raspberry Pi Archive Signing Key
# Their keyring package: its copy of the key is re-signed with SHA-512 (the raspberrypi.gpg.key
# on their site is SHA-1 bound, which trixie's apt refuses). A newer keyring: update both lines.
PI_KEYRING_DEB=pool/main/r/raspberrypi-archive-keyring/raspberrypi-archive-keyring_2025.1+rpt1_all.deb
PI_KEYRING_SHA256=2e727149d7acb8cc7f604e66d0049161039c8aa1eaf1175e54f9e69d963d60e4
REPO=https://github.com/etaaudio/eta-pi-image
# ODE's control panel, installed by panel/install.sh. The commit's hash is also its checksum.
ODE_REPO=https://github.com/etaaudio/open-design-endpoint-gentoo.git
ODE_COMMIT=120c1f4958f4ac098f56b7a779280e0e5af73341
BOOT_ARGS='isolcpus=3 nohz_full=3 rcu_nocbs=3'
HOSTNAME_DEFAULT=eta-receiver   # Imager's hostname setting replaces it

die() { echo "pi-image.sh: $*" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
DEB=${1:?usage: pi-image.sh <deb> <outdir>}
OUT=${2:?usage: pi-image.sh <deb> <outdir>}
[ -f "$DEB" ] || die "no such package: $DEB"
[ "$(id -u)" = 0 ] || die "run as root"
VER=$(dpkg-deb -f "$DEB" Version)
TAG=${TAG:-v$VER}
mkdir -p "$OUT" work
OUT=$(cd "$OUT" && pwd)
W=$(cd work && pwd)
R=$W/root
IMG=$W/eta.img
LOOP=""
cleanup() {
    umount -R "$R" 2>/dev/null || true
    [ -z "$LOOP" ] || losetup -d "$LOOP" 2>/dev/null || true
}
trap cleanup EXIT
in_root() { chroot "$R" "$@"; }
apt_root() { in_root env DEBIAN_FRONTEND=noninteractive apt-get -y -q --no-install-recommends -o Dpkg::Options::=--force-confold "$@"; }   # keep our /etc files

# 1. Disk: a 512 MiB FAT boot partition (the Pi firmware reads it; so does Imager) and an ext4
#    root that cloud-init grows to fill the card on first boot.
rm -f "$IMG"
truncate -s 3G "$IMG"
parted -s "$IMG" mklabel msdos mkpart primary fat32 4MiB 516MiB mkpart primary ext4 516MiB 100%
LOOP=$(losetup -P --show -f "$IMG")
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "${LOOP}p2" ] && break; sleep 1; done
[ -b "${LOOP}p2" ] || die "no partitions on $LOOP"
mkfs.vfat -F 32 -n RASPIFIRM "${LOOP}p1" >/dev/null
mkfs.ext4 -q -L RASPIROOT "${LOOP}p2"
mkdir -p "$R"
mount "${LOOP}p2" "$R"
mkdir -p "$R/boot/firmware"
mount "${LOOP}p1" "$R/boot/firmware"

# 2. Debian base system
debootstrap --arch=arm64 --components=main,non-free-firmware \
    --keyring=/usr/share/keyrings/debian-archive-keyring.gpg "$SUITE" "$R" "$MIRROR"
rm -f "$R/etc/apt/sources.list"
cat > "$R/etc/apt/sources.list.d/debian.sources" <<EOF
Types: deb
URIs: $MIRROR
Suites: $SUITE $SUITE-updates
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://deb.debian.org/debian-security
Suites: $SUITE-security
Components: main non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
# Raspberry Pi's archive: only the kernel, linux-base and boot firmware come from it.
curl -fsSL -o "$W/pi-keyring.deb" "https://archive.raspberrypi.com/debian/$PI_KEYRING_DEB"
echo "$PI_KEYRING_SHA256  $W/pi-keyring.deb" | sha256sum -c --quiet || die "Raspberry Pi keyring package checksum differs"
dpkg-deb --fsys-tarfile "$W/pi-keyring.deb" | tar -xO ./usr/share/keyrings/raspberrypi-archive-keyring.pgp > "$R/usr/share/keyrings/eta-raspberrypi.gpg"
rm -f "$W/pi-keyring.deb"
gpg --show-keys --with-colons "$R/usr/share/keyrings/eta-raspberrypi.gpg" | grep -q "^fpr:::::::::$PI_KEY_FPR:" ||
    die "Raspberry Pi archive key is not $PI_KEY_FPR"
cat > "$R/etc/apt/sources.list.d/raspberrypi.sources" <<EOF
Types: deb
URIs: $PI_ARCHIVE
Suites: $SUITE
Components: main
Signed-By: /usr/share/keyrings/eta-raspberrypi.gpg
EOF
cat > "$R/etc/apt/preferences.d/eta-raspberrypi" <<'EOF'
# Everything comes from Debian except Raspberry Pi's kernel and boot firmware.
Package: *
Pin: origin archive.raspberrypi.com
Pin-Priority: 1

Package: raspi-firmware /^linux-.*rpi/
Pin: origin archive.raspberrypi.com
Pin-Priority: 990
EOF
mount -t proc proc "$R/proc"
for m in sys dev; do mount --rbind "/$m" "$R/$m"; mount --make-rslave "$R/$m"; done
rm -f "$R/etc/resolv.conf"
cp -L /etc/resolv.conf "$R/etc/resolv.conf"
printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"   # no service starts in the chroot
chmod 755 "$R/usr/sbin/policy-rc.d"

# 3. Settings the packages read when they install
cat > "$R/etc/fstab" <<'EOF'
LABEL=RASPIROOT  /              ext4  rw,noatime  0 1
LABEL=RASPIFIRM  /boot/firmware vfat  rw,noatime  0 2
EOF
echo "$HOSTNAME_DEFAULT" > "$R/etc/hostname"
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n::1\t\tlocalhost ip6-localhost ip6-loopback\n' "$HOSTNAME_DEFAULT" > "$R/etc/hosts"
# Raspberry Pi's raspi-firmware copies the kernel, initramfs, device trees and overlays to
# /boot/firmware on every kernel update, and never touches these two files.
cat > "$R/boot/firmware/config.txt" <<'EOF'
# ETA Receiver, Raspberry Pi 4 and 5 (one kernel: Raspberry Pi's v8-rt). eta-setup adds a HAT's dtoverlay= line at the end.
[all]
arm_64bit=1
kernel=kernel8_rt.img
initramfs initramfs8_rt followkernel
dtparam=audio=on
dtoverlay=vc4-kms-v3d
max_framebuffers=2
disable_overscan=1
EOF
echo "console=serial0,115200 console=tty1 root=LABEL=RASPIROOT rootfstype=ext4 fsck.repair=yes rootwait net.ifnames=0 $BOOT_ARGS" > "$R/boot/firmware/cmdline.txt"
mkdir -p "$R/etc/cloud/cloud.cfg.d" "$R/etc/netplan"
cat > "$R/etc/cloud/cloud.cfg.d/99-eta.cfg" <<'EOF'
# Raspberry Pi Imager writes user-data, meta-data and network-config to the boot partition.
datasource_list: [NoCloud, None]
datasource:
  NoCloud:
    seedfrom: file:///boot/firmware/
system_info:
  network:
    renderers: [netplan]
EOF
cat > "$R/etc/netplan/01-network-manager.yaml" <<'EOF'
# Every interface to NetworkManager, including cloud-init's (Imager's Wi-Fi).
network:
  version: 2
  renderer: NetworkManager
EOF
chmod 600 "$R/etc/netplan/01-network-manager.yaml"

# 4. Boot firmware first (its kernel hook writes /boot/firmware), then the RT kernel and the rest
apt_root update
apt_root install raspi-firmware
cp "$DEB" "$R/tmp/eta-receiver_${VER}_arm64.deb"
apt_root install linux-image-rpi-v8-rt initramfs-tools firmware-brcm80211 wireless-regdb \
    network-manager wpasupplicant netplan.io cloud-init cloud-guest-utils openssh-server \
    sudo ca-certificates curl tzdata keyboard-configuration console-setup fake-hwclock \
    systemd-timesyncd ethtool \
    python3 openssl avahi-daemon iw htop libnss-myhostname \
    "/tmp/eta-receiver_${VER}_arm64.deb"

# Nothing but the kernel and boot firmware may come from Raspberry Pi's archive.
from_pi=$(in_root sh -c 'dpkg-query -W -f "\${Package}\n" | xargs apt-cache policy' |
    awk '/^[^ ]/ {p=$1} /^ \*\*\* / {getline; if ($0 ~ /raspberrypi/) print p}' |
    grep -Ev '^(raspi-firmware|linux-[^:]*rpi[^:]*):$' || true)
[ -z "$from_pi" ] || die "from Raspberry Pi's archive instead of Debian: $from_pi"

# 5. First-boot setup, and what this image is. The Pi has no clock battery: fake-hwclock starts
#    the first boot at the build time, not 2026-04 or 1970 (apt refuses lists "not yet valid").
date -u '+%Y-%m-%d %H:%M:%S' > "$R/etc/fake-hwclock.data"
rm -rf "$W/ode"
git init -q "$W/ode"
git -C "$W/ode" fetch -q --depth 1 "$ODE_REPO" "$ODE_COMMIT"
git -C "$W/ode" checkout -q FETCH_HEAD
sh "$HERE/panel/install.sh" "$R" "$W/ode"   # the control panel, and ETA's setup at each boot
added=$(in_root dpkg-query -W -f '${Package} ${Version}\n' 'linux-image-*-rpi-v8-rt' raspi-firmware eta-receiver 2>/dev/null |
    awk '$2 != ""' | paste -sd, - | sed 's/,/, /g') || true
cat > "$R/etc/eta-image" <<EOF
product=ETA Receiver
version=$VER
base=Debian $SUITE (arm64), built $(date -u +%F)
packages=$added
boot_changes=cmdline.txt $BOOT_ARGS
panel=$ODE_REPO at $ODE_COMMIT
source=$REPO/releases/tag/$TAG (join .part- files with cat); ETA itself: https://github.com/etaaudio/ETA/releases/tag/v$VER
notice=Raspberry Pi is a trademark of Raspberry Pi Ltd. Debian is a registered trademark of Software in the Public Interest, Inc. This image is made by neither.
EOF

# 6. GPL source: every source package in the image, from the same archive state it was built
#    from (eta-receiver's is its ETA release). 1900 MiB parts: release assets must be < 2 GiB.
in_root dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u | grep -v '^eta-receiver=' > "$W/sources.txt"
{ cat "$R/etc/apt/sources.list.d/debian.sources"; echo; cat "$R/etc/apt/sources.list.d/raspberrypi.sources"; } |
    sed 's/^Types: deb$/Types: deb-src/' > "$R/etc/apt/sources.list.d/eta-src.sources"
apt_root update
mkdir -p "$W/src" "$R/srv/eta-src"
mount --bind "$W/src" "$R/srv/eta-src"
in_root sh -c 'cd /srv/eta-src && bad=""; while read -r p; do apt-get -q source --download-only "$p" </dev/null >/dev/null 2>&1 || bad="$bad $p"; done
    [ -z "$bad" ] || { echo "pi-image.sh: no source found for:$bad" >&2; exit 1; }' < "$W/sources.txt"
umount "$R/srv/eta-src"
rmdir "$R/srv/eta-src"
rm -f "$R/etc/apt/sources.list.d/eta-src.sources"
tar -cf - -C "$W" src | split -b 1900m - "$OUT/eta-receiver-$VER-arm64-sources.tar.part-"
rm -rf "$W/src"
in_root dpkg-query -W -f '${Package} ${Version} ${source:Package}\n' > "$OUT/eta-receiver-$VER-arm64.packages.txt"

# 7. Clean: nothing one card shares with another (SSH host keys, machine-id), no build leftovers.
#    Never /usr/share/doc: it holds the licences.
apt_root clean
rm -rf "$R"/var/lib/apt/lists/*
rm -f "$R/usr/sbin/policy-rc.d" "$R"/tmp/eta-receiver_*.deb "$R"/etc/ssh/ssh_host_*
: > "$R/etc/machine-id"
rm -f "$R/var/lib/dbus/machine-id"
rm -f "$R/etc/resolv.conf"
ln -s ../run/NetworkManager/resolv.conf "$R/etc/resolv.conf"

# 8. Self-check
bad=0
check() { d=$1; shift; if "$@"; then echo "check ok: $d"; else echo "check FAILED: $d" >&2; bad=1; fi; }
B=$R/boot/firmware
kernel=$(sed -n 's/^kernel=//p' "$B/config.txt" 2>/dev/null | tail -1)
check "config.txt boots the RT kernel ($kernel)" sh -c "[ '$kernel' = kernel8_rt.img ] && [ -s '$B/$kernel' ]"
check "the RT kernel is Raspberry Pi's" sh -c "ls '$R'/boot/vmlinuz-*-rpi-v8-rt >/dev/null 2>&1"
check "an initramfs" test -s "$B/initramfs8_rt"
check "HAT overlays" test -s "$B/overlays/hifiberry-dacplus.dtbo"

check "Pi 4 device tree" test -s "$B/bcm2711-rpi-4-b.dtb"
check "Pi 5 device trees" sh -c "test -s '$B/bcm2712-rpi-5-b.dtb' && test -s '$B/bcm2712d0-rpi-5-b.dtb'"
check "Pi boot firmware" test -s "$B/start4.elf"
check "cmdline.txt is one line" test "$(wc -l < "$B/cmdline.txt")" -le 1
check "cmdline.txt has $BOOT_ARGS" grep -q "$BOOT_ARGS" "$B/cmdline.txt"
check "cmdline.txt root by label" grep -q 'root=LABEL=RASPIROOT' "$B/cmdline.txt"
check "poll_cpu = 3" grep -Eq '^poll_cpu *= *3$' "$R/usr/share/eta/eta-rx.conf"
check "no /etc/eta-rx.conf" test ! -e "$R/etc/eta-rx.conf"
for u in eta-rx eta-autoconfig rpi-audio-web rpi-tune ssh NetworkManager cloud-init-main cloud-config cloud-final; do
    check "$u enabled" systemctl --root="$R" is-enabled -q "$u.service"
done
check "control panel loads" in_root /usr/bin/python3 -I -c 'import sys; sys.dont_write_bytecode = True; sys.path.insert(0, "/usr/lib/rpi-audio-web"); import host, server; assert host.BOOT == "boot/firmware" and len(server.load_endpoints()) == 1'
check "control panel helper" in_root /usr/lib/rpi-audio-web/svcctl help
check "control panel sudo rule" in_root visudo -cq
check "no control panel certificate yet" test ! -e "$R/etc/rpi-audio-web/tls"
check "no SSH host keys" sh -c "! ls '$R'/etc/ssh/ssh_host_* >/dev/null 2>&1"
check "empty machine-id" test ! -s "$R/etc/machine-id"
check "Wi-Fi firmware licence" test -e "$R/usr/share/doc/firmware-brcm80211/copyright"
check "boot firmware licence" test -e "$R/usr/share/doc/raspi-firmware/copyright"
check "fake-hwclock has the build time" test -s "$R/etc/fake-hwclock.data"
[ "$bad" = 0 ] || die "self-check failed"

# 9. Compress
sync
umount -R "$R"
losetup -d "$LOOP"
LOOP=""
img_size=$(stat -c %s "$IMG")
img_sha=$(sha256sum "$IMG" | cut -d' ' -f1)
name=eta-receiver-$VER-arm64.img.xz
xz -T0 -9 -c "$IMG" > "$OUT/$name"
xz_size=$(stat -c %s "$OUT/$name")
xz_sha=$(sha256sum "$OUT/$name" | cut -d' ' -f1)

# 10. Raspberry Pi Imager's list (Content repository URL: releases/latest/download/os_list_eta.json)
printf '%s\n' '{' \
'  "imager": {' \
'    "devices": [' \
'      {"name": "Raspberry Pi 5", "tags": ["pi5-64bit"], "description": "Raspberry Pi 5, 500 and CM5"},' \
'      {"name": "Raspberry Pi 4", "tags": ["pi4-64bit"], "description": "Raspberry Pi 4 Model B, 400 and CM4"}' \
'    ]' \
'  },' \
'  "os_list": [' \
'    {' \
"      \"name\": \"ETA Receiver $VER\"," \
'      "description": "ETA network audio receiver for Raspberry Pi 4 and 5: USB DACs and audio HATs, with Raspberry Pi'"'"'s real-time kernel. Based on Debian. Not made or endorsed by Raspberry Pi Ltd.",' \
'      "icon": "https://raw.githubusercontent.com/etaaudio/ETA/main/docs/images/logo/eta-icon.png",' \
"      \"url\": \"$REPO/releases/download/$TAG/$name\"," \
"      \"extract_size\": $img_size," \
"      \"extract_sha256\": \"$img_sha\"," \
"      \"image_download_size\": $xz_size," \
"      \"image_download_sha256\": \"$xz_sha\"," \
"      \"release_date\": \"$(date -u +%F)\"," \
'      "init_format": "cloudinit-rpi",' \
'      "capabilities": ["user_required"],' \
'      "devices": ["pi5-64bit", "pi4-64bit"]' \
'    }' \
'  ]' \
'}' > "$OUT/os_list_eta.json"
python3 -m json.tool "$OUT/os_list_eta.json" > /dev/null || die "os_list_eta.json is not valid JSON"
echo "pi-image.sh: wrote $OUT/$name ($TAG)"

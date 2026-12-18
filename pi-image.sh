#!/bin/sh
# pi-image.sh: build the ETA Receiver OS image for Raspberry Pi 4: Debian trixie (arm64) built
# from scratch, with Debian's real-time kernel, the Pi boot firmware, cloud-init (so Raspberry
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
REPO=https://github.com/etaaudio/eta-pi-image
BOOT_ARGS='isolcpus=3 nohz_full=3 rcu_nocbs=3'
HOSTNAME_DEFAULT=eta-receiver   # Imager's hostname setting replaces it

die() { echo "pi-image.sh: $*" >&2; exit 1; }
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
echo 'ROOTPART=LABEL=RASPIROOT' > "$R/etc/default/raspi-firmware"
echo "$BOOT_ARGS" > "$R/etc/default/raspi-extra-cmdline"   # raspi-firmware puts it in cmdline.txt, on every kernel update too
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
apt_root install linux-image-rt-arm64 firmware-brcm80211 wireless-regdb \
    network-manager wpasupplicant netplan.io cloud-init cloud-guest-utils openssh-server \
    sudo ca-certificates curl tzdata keyboard-configuration systemd-timesyncd ethtool \
    "/tmp/eta-receiver_${VER}_arm64.deb"

# 5. First-boot setup, and what this image is
systemctl --root="$R" enable eta-firstboot.service
added=$(in_root dpkg-query -W -f '${Package} ${Version}\n' 'linux-image-*-rt-arm64' raspi-firmware eta-receiver 2>/dev/null |
    awk '$2 != ""' | paste -sd, - | sed 's/,/, /g') || true
cat > "$R/etc/eta-image" <<EOF
product=ETA Receiver
version=$VER
base=Debian $SUITE (arm64), built $(date -u +%F)
packages=$added
boot_changes=cmdline.txt $BOOT_ARGS (from /etc/default/raspi-extra-cmdline)
source=$REPO/releases/tag/$TAG (join .part- files with cat); ETA itself: https://github.com/etaaudio/ETA/releases/tag/v$VER
notice=Raspberry Pi is a trademark of Raspberry Pi Ltd. Debian is a registered trademark of Software in the Public Interest, Inc. This image is made by neither.
EOF

# 6. GPL source: every source package in the image, from the same archive state it was built
#    from (eta-receiver's is its ETA release). 1900 MiB parts: release assets must be < 2 GiB.
in_root dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u | grep -v '^eta-receiver=' > "$W/sources.txt"
sed 's/^Types: deb$/Types: deb-src/' "$R/etc/apt/sources.list.d/debian.sources" > "$R/etc/apt/sources.list.d/eta-src.sources"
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
check "config.txt boots the RT kernel ($kernel)" sh -c "case '$kernel' in *-rt-arm64) [ -s '$B/$kernel' ] ;; *) false ;; esac"
check "an initramfs" sh -c "ls '$B'/initrd.img-*-rt-arm64 >/dev/null 2>&1"
check "Pi 4 device tree" test -s "$B/bcm2711-rpi-4-b.dtb"
check "Pi boot firmware" test -s "$B/start4.elf"
check "cmdline.txt is one line" test "$(wc -l < "$B/cmdline.txt")" -le 1
check "cmdline.txt has $BOOT_ARGS" grep -q "$BOOT_ARGS" "$B/cmdline.txt"
check "cmdline.txt root by label" grep -q 'root=LABEL=RASPIROOT' "$B/cmdline.txt"
check "poll_cpu = 3" grep -Eq '^poll_cpu *= *3$' "$R/usr/share/eta/eta-rx.conf"
check "no /etc/eta-rx.conf" test ! -e "$R/etc/eta-rx.conf"
for u in eta-rx eta-firstboot ssh NetworkManager cloud-init-main cloud-config cloud-final; do
    check "$u enabled" systemctl --root="$R" is-enabled -q "$u.service"
done
check "no SSH host keys" sh -c "! ls '$R'/etc/ssh/ssh_host_* >/dev/null 2>&1"
check "empty machine-id" test ! -s "$R/etc/machine-id"
check "Wi-Fi firmware licence" test -e "$R/usr/share/doc/firmware-brcm80211/copyright"
check "boot firmware licence" test -e "$R/usr/share/doc/raspi-firmware/copyright"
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
'      {"name": "Raspberry Pi 4", "tags": ["pi4-64bit"], "description": "Raspberry Pi 4 Model B"}' \
'    ]' \
'  },' \
'  "os_list": [' \
'    {' \
"      \"name\": \"ETA Receiver $VER\"," \
'      "description": "ETA network audio receiver for Raspberry Pi 4, with a real-time kernel. Based on Debian. Not made or endorsed by Raspberry Pi Ltd.",' \
'      "icon": "https://raw.githubusercontent.com/etaaudio/ETA/main/docs/images/logo/eta-icon.png",' \
"      \"url\": \"$REPO/releases/download/$TAG/$name\"," \
"      \"extract_size\": $img_size," \
"      \"extract_sha256\": \"$img_sha\"," \
"      \"image_download_size\": $xz_size," \
"      \"image_download_sha256\": \"$xz_sha\"," \
"      \"release_date\": \"$(date -u +%F)\"," \
'      "init_format": "cloudinit-rpi",' \
'      "capabilities": ["user_required"],' \
'      "devices": ["pi4-64bit"]' \
'    }' \
'  ]' \
'}' > "$OUT/os_list_eta.json"
python3 -m json.tool "$OUT/os_list_eta.json" > /dev/null || die "os_list_eta.json is not valid JSON"
echo "pi-image.sh: wrote $OUT/$name ($TAG)"

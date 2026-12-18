#!/bin/sh
# pi-image.sh: build the ETA Receiver image for Raspberry Pi 4 from Raspberry Pi OS Lite
# (base.env): the real-time kernel, ETA's receiver package and first-boot setup.
#
#   sudo TAG=vX.Y.Z[-N] sh pi-image.sh <eta-receiver_X.Y.Z_arm64.deb> <outdir>
#   sudo sh pi-image.sh --base-sources <outdir>     source for every package in the base image
#
# Run as root on an arm64 Linux host (GitHub's ubuntu-24.04-arm). Works in ./work.
# TAG defaults to vX.Y.Z from the package. Design: etaaudio/ETA docs/designs/pi_receiver_release.md,
# item 16. SPDX-License-Identifier: MIT
# shellcheck disable=SC2016  # dpkg-query's ${...} formats and chroot sh -c scripts are single-quoted on purpose
set -eu
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=base.env
. "$here/base.env"
REPO=https://github.com/etaaudio/eta-pi-image
BOOT_ARGS='isolcpus=3 nohz_full=3 rcu_nocbs=3'

die() { echo "pi-image.sh: $*" >&2; exit 1; }
if [ "${1:-}" = --base-sources ]; then
    MODE=base OUT=${2:?usage: pi-image.sh --base-sources <outdir>}
else
    MODE=image DEB=${1:?usage: pi-image.sh <deb> <outdir>} OUT=${2:?usage: pi-image.sh <deb> <outdir>}
    [ -f "$DEB" ] || die "no such package: $DEB"
fi
[ "$(id -u)" = 0 ] || die "run as root"
mkdir -p "$OUT" work
OUT=$(cd "$OUT" && pwd)
W=$(cd work && pwd)
R=$W/root
LOOP=""
cleanup() {
    umount -R "$R" 2>/dev/null || true
    [ -z "$LOOP" ] || losetup -d "$LOOP" 2>/dev/null || true
}
trap cleanup EXIT
in_root() { chroot "$R" "$@"; }
resolv_sig() {   # how etc/resolv.conf looks: a symlink's target, or a file's checksum
    f=$R/etc/resolv.conf
    if [ -L "$f" ]; then echo "link $(readlink "$f")"; elif [ -e "$f" ]; then cksum < "$f"; fi
}

# Fetch the source of each name=version line in $1 into $2.part-* (1900 MiB parts: GitHub
# release assets must be under 2 GiB). Stops on any package apt can't find.
fetch_sources() {
    d=$R/etc/apt/sources.list.d
    for f in "$d"/*.sources; do
        [ -e "$f" ] || continue
        # every "Types: deb" stanza again as deb-src (same URIs, Suites, Components, Signed-By)
        awk 'BEGIN { RS = ""; ORS = "\n\n" }
             $0 ~ /(^|\n)Types:[ \t]*deb[ \t]*(\n|$)/ { sub(/Types:[ \t]*deb[ \t]*/, "Types: deb-src"); print }' "$f"
    done > "$W/eta-src.sources"
    mv "$W/eta-src.sources" "$d/eta-src.sources"
    for f in "$R/etc/apt/sources.list" "$d"/*.list; do   # one-line format, e.g. raspi.list
        [ -f "$f" ] && sed -n 's/^deb\([[:space:]]\)/deb-src\1/p' "$f"
    done > "$W/eta-src.list"
    mv "$W/eta-src.list" "$d/eta-src.list"
    if ! cat "$d"/eta-src.* | grep -q trixie-security; then
        kr=/usr/share/keyrings/debian-archive-keyring.pgp   # trixie's name; .gpg before it
        [ -e "$R$kr" ] || kr=${kr%.pgp}.gpg
        printf '%s\n' '' 'Types: deb-src' 'URIs: http://deb.debian.org/debian-security' 'Suites: trixie-security' \
            'Components: main contrib non-free non-free-firmware' "Signed-By: $kr" >> "$d/eta-src.sources"
    fi
    in_root apt-get update
    mkdir -p "$W/src" "$R/srv/eta-src"
    mount --bind "$W/src" "$R/srv/eta-src"
    # one package at a time, so a failed build names every package apt can't find
    in_root sh -c 'cd /srv/eta-src && bad=""; while read -r p; do apt-get -q source --download-only "$p" </dev/null >/dev/null || bad="$bad $p"; done
        [ -z "$bad" ] || { echo "pi-image.sh: no source found for:$bad" >&2; exit 1; }' < "$1"
    rm -f "$d/eta-src.sources" "$d/eta-src.list"
    umount "$R/srv/eta-src"
    rmdir "$R/srv/eta-src"
    tar -cf - -C "$W" src | split -b 1900m - "$2.part-"
    rm -rf "$W/src"
}

# 1. Base image
xz=$W/$(basename "$BASE_URL")
[ -s "$xz" ] || curl -fL --retry 3 -o "$xz" "$BASE_URL"
echo "$BASE_SHA256  $xz" | sha256sum -c -
xz -dc "$xz" > "$W/base.img"

# 2. Grow the root partition (room for the RT kernel), resizing the file before attaching it
if [ "$MODE" = image ]; then
    truncate -s +1G "$W/base.img"
    parted -s "$W/base.img" resizepart 2 100%
fi
LOOP=$(losetup -P --show -f "$W/base.img")
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -b "${LOOP}p2" ] && break; sleep 1; done
[ -b "${LOOP}p2" ] || die "no partitions on $LOOP"
if [ "$MODE" = image ]; then
    e2fsck -fy "${LOOP}p2" || [ $? -le 1 ]   # 1: errors fixed
    resize2fs "${LOOP}p2"
fi

# 3. Mount, the host's DNS for apt, and no service starts in the chroot
mkdir -p "$R"
mount "${LOOP}p2" "$R"
mount "${LOOP}p1" "$R/boot/firmware"
mount -t proc proc "$R/proc"
for m in sys dev; do mount --rbind "/$m" "$R/$m"; mount --make-rslave "$R/$m"; done
orig_resolv=$(resolv_sig)
if [ -e "$R/etc/resolv.conf" ] || [ -L "$R/etc/resolv.conf" ]; then mv "$R/etc/resolv.conf" "$R/etc/resolv.conf.eta-orig"; fi
cp -L /etc/resolv.conf "$R/etc/resolv.conf"
printf '#!/bin/sh\nexit 101\n' > "$R/usr/sbin/policy-rc.d"
chmod 755 "$R/usr/sbin/policy-rc.d"

if [ "$MODE" = base ]; then
    list=$OUT/sources-$BASE_DATE.txt
    in_root dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u > "$list"
    fetch_sources "$list" "$OUT/sources-$BASE_DATE.tar"
    echo "pi-image.sh: wrote $list and sources-$BASE_DATE.tar.part-* to $OUT"
    exit 0
fi

# 4. Install the RT kernel and ETA (its postinst, seeing a chroot, only enables eta-rx)
VER=$(dpkg-deb -f "$DEB" Version)
TAG=${TAG:-v$VER}
cp "$DEB" "$R/tmp/eta-receiver_${VER}_arm64.deb"
in_root sh -c 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends linux-image-rpi-v8-rt ethtool /tmp/eta-receiver_*.deb'

# 5. Boot settings: the RT kernel, core 3 kept for eta-rx
printf '\n# ETA Receiver: real-time kernel\n[all]\nkernel=kernel8_rt.img\n' >> "$R/boot/firmware/config.txt"
sed -i "1s/\$/ $BOOT_ARGS/" "$R/boot/firmware/cmdline.txt"

# 6. First-boot setup, and what this image is
systemctl --root="$R" enable eta-firstboot.service
added=$(in_root dpkg-query -W -f '${Package} ${Version}\n' 'linux-image-*-rpi-v8-rt' ethtool eta-receiver 2>/dev/null |
    awk '$2 != ""' | paste -sd, - | sed 's/,/, /g') || true
cat > "$R/etc/eta-image" <<EOF
product=ETA Receiver
version=$VER
base_url=$BASE_URL
base_date=$BASE_DATE
base_sha256=$BASE_SHA256
added=$added
boot_changes=config.txt kernel=kernel8_rt.img; cmdline.txt $BOOT_ARGS
source=$REPO/releases/tag/sources-$BASE_DATE and $REPO/releases/tag/$TAG (join .part- files with cat); ETA itself: https://github.com/etaaudio/ETA/releases/tag/v$VER
notice=Raspberry Pi is a trademark of Raspberry Pi Ltd.
EOF

# 7. Source for every package not already in the base set (ETA's own: its release's source)
curl -fsSL "$REPO/releases/download/sources-$BASE_DATE/sources-$BASE_DATE.txt" -o "$W/base-sources.txt" ||
    die "no sources-$BASE_DATE release: run build.yml with base_sources first"
in_root dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u |
    grep -vxF -f "$W/base-sources.txt" | grep -v '^eta-receiver=' > "$W/new-sources.txt" || true
fetch_sources "$W/new-sources.txt" "$OUT/eta-receiver-$VER-arm64-sources.tar"

# 8. Package list
in_root dpkg-query -W -f '${Package} ${Version} ${source:Package}\n' > "$OUT/eta-receiver-$VER-arm64.packages.txt"

# 9. Clean (never /usr/share/doc: it holds the licences)
in_root apt-get clean
rm -rf "$R"/var/lib/apt/lists/*
rm -f "$R/usr/sbin/policy-rc.d" "$R"/tmp/eta-receiver_*.deb "$R/etc/resolv.conf"
if [ -e "$R/etc/resolv.conf.eta-orig" ] || [ -L "$R/etc/resolv.conf.eta-orig" ]; then
    mv "$R/etc/resolv.conf.eta-orig" "$R/etc/resolv.conf"
fi

# 10. Self-check
bad=0
check() { d=$1; shift; if "$@"; then echo "check ok: $d"; else echo "check FAILED: $d" >&2; bad=1; fi; }
B=$R/boot/firmware
check "kernel8_rt.img" test -s "$B/kernel8_rt.img"
check "initramfs8_rt" test -s "$B/initramfs8_rt"
check "cmdline.txt is one line" test "$(wc -l < "$B/cmdline.txt")" -le 1
check "cmdline.txt has $BOOT_ARGS" grep -q "$BOOT_ARGS" "$B/cmdline.txt"
check "config.txt has kernel=kernel8_rt.img" grep -qx 'kernel=kernel8_rt.img' "$B/config.txt"
check "poll_cpu = 3" grep -Eq '^poll_cpu *= *3$' "$R/usr/share/eta/eta-rx.conf"
check "no /etc/eta-rx.conf" test ! -e "$R/etc/eta-rx.conf"
check "eta-rx enabled" systemctl --root="$R" is-enabled -q eta-rx.service
check "eta-firstboot enabled" systemctl --root="$R" is-enabled -q eta-firstboot.service
check "raspi-firmware copyright" test -e "$R/usr/share/doc/raspi-firmware/copyright"
check "resolv.conf is the image's own" test "$(resolv_sig)" = "$orig_resolv"
[ "$bad" = 0 ] || die "self-check failed"

# 11. Compress
sync
umount -R "$R"
losetup -d "$LOOP"
LOOP=""
img_size=$(stat -c %s "$W/base.img")
img_sha=$(sha256sum "$W/base.img" | cut -d' ' -f1)
name=eta-receiver-$VER-arm64.img.xz
xz -T0 -9 -c "$W/base.img" > "$OUT/$name"
xz_size=$(stat -c %s "$OUT/$name")
xz_sha=$(sha256sum "$OUT/$name" | cut -d' ' -f1)

# 12. Raspberry Pi Imager's list (Content repository URL: releases/latest/download/os_list_eta.json)
printf '%s\n' '{' \
'  "imager": {' \
'    "devices": [' \
'      {"name": "Raspberry Pi 4", "tags": ["pi4-64bit"], "description": "Raspberry Pi 4 Model B"}' \
'    ]' \
'  },' \
'  "os_list": [' \
'    {' \
"      \"name\": \"ETA Receiver $VER\"," \
'      "description": "ETA network audio receiver for Raspberry Pi 4, based on Raspberry Pi OS Lite. Raspberry Pi is a trademark of Raspberry Pi Ltd.",' \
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

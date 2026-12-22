#!/bin/sh
# Make the image run from RAM. pi-image.sh runs it after the packages and the panel:
#   sh ram/install.sh <image root>
# SPDX-License-Identifier: MIT
set -eu
R=${1:?usage: install.sh <root>}
HERE=$(cd "$(dirname "$0")" && pwd)
install -m 0755 "$HERE/initramfs-hook" "$R/etc/initramfs-tools/hooks/ode-ram"
install -m 0644 "$HERE/initramfs-script" "$R/etc/initramfs-tools/scripts/ode-ram"
install -m 0755 "$HERE/rpi-persist" "$R/usr/sbin/rpi-persist"
install -m 0644 "$HERE"/systemd/* "$R/usr/lib/systemd/system/"
systemctl --root="$R" enable rpi-persist.service rpi-persist-save.timer rpi-persist-save.path

# Nothing that would fill the RAM, or write the card by itself. rpi-persist saves the clock.
systemctl --root="$R" mask apt-daily.timer apt-daily-upgrade.timer fake-hwclock-save.timer
install -d -m 0755 "$R/etc/systemd/journald.conf.d" "$R/etc/systemd/system/cloud-init-local.service.d"
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=16M\n' > "$R/etc/systemd/journald.conf.d/ode-ram.conf"
# Imager's settings are on the boot partition, which is mounted only while something uses it
# (Wants, not Requires: unmounting it must not stop cloud-init)
printf '[Unit]\nWantsMountsFor=/boot/firmware\n' > "$R/etc/systemd/system/cloud-init-local.service.d/ode-ram.conf"
cat > "$R/etc/cloud/cloud.cfg.d/98-ode-ram.cfg" <<'EOF'
# The root is in RAM: nothing to grow.
growpart: {mode: "off"}
resize_rootfs: false
EOF
cat > "$R/etc/motd" <<'EOF'

This system runs from RAM. Settings (/etc, /var/lib, /home, /root, /usr/local) are saved to the
card: rpi-persist status shows when, sudo rpi-persist save does it now. Packages installed with
apt are gone after a restart; updates come as a new image.

EOF

#!/bin/sh
# Start the finished image twice on an emulated Raspberry Pi 4 (QEMU 9 or later, no network) and
# check that it runs from RAM, that Imager's first-boot settings apply, and that settings
# survive a restart.
#   sh tests/boot-test.sh <image.img> <work dir>
# Needs qemu-system-aarch64, mtools and fdtoverlay (device-tree-compiler). Boots a copy.
# SPDX-License-Identifier: MIT
set -eu
IMG=${1:?usage: boot-test.sh <image.img> <work dir>}
W=${2:?usage: boot-test.sh <image.img> <work dir>}
mkdir -p "$W"
SD=$W/sd.img
cp --sparse=always "$IMG" "$SD"
truncate -s 4G "$SD"   # an SD card's size is a power of two in QEMU
P1="$SD@@4M"
for f in kernel8_rt.img initramfs8_rt bcm2711-rpi-4-b.dtb cmdline.txt overlays/disable-bt.dtbo; do
    mcopy -o -i "$P1" "::$f" "$W/$(basename "$f")"
done
fdtoverlay -i "$W/bcm2711-rpi-4-b.dtb" -o "$W/pi4.dtb" "$W/disable-bt.dtbo"   # frees the serial port

# What Imager writes. The first boot installs a check that also runs on the second one, if
# /etc and /usr/local are kept.
cat > "$W/user-data" <<'EOF'
#cloud-config
hostname: boottest
users:
  - name: tester
    shell: /bin/bash
    lock_passwd: true
write_files:
  - path: /usr/local/sbin/boottest
    permissions: "0755"
    content: |
      #!/bin/sh
      n=$(($(cat /etc/boottest 2>/dev/null || echo 0) + 1))
      echo $n > /etc/boottest
      sleep 5
      {
        echo "BT$n root=$(findmnt -no FSTYPE /) mode=$(cat /mnt/rpi-ram/mode)"
        echo "BT$n card=$(grep -c '^/dev/mmcblk[0-9]*p[23] ' /proc/mounts)"
        echo "BT$n host=$(hostname) user=$(id -un tester)"
        echo "BT$n panel=$(curl -s -m 20 http://127.0.0.1/ | grep -c 'Open Design Endpoint')"
        echo "BT$n https=$(curl -sk -m 20 https://127.0.0.1/ | grep -c 'Open Design Endpoint')"
        echo "BT$n sshkey=$(cut -d' ' -f2 /etc/ssh/ssh_host_ed25519_key.pub | sha256sum | cut -c1-16)"
        echo "BT$n machine=$(cut -c1-16 /etc/machine-id)"
        rpi-persist save | sed "s/^/BT$n save: /"
        echo again > /etc/boottest-2
        rpi-persist save | sed "s/^/BT$n changed: /"
        rpi-persist save | sed "s/^/BT$n unchanged: /"
        rpi-persist status | sed "s/^/BT$n /"
        free -m | sed "s/^/BT$n /"
        systemctl --failed --no-legend --plain | sed "s/^/BT$n failed: /"
        echo "BT$n end"
      } > /dev/console 2>&1
      systemctl --no-block reboot
  - path: /etc/systemd/system/boottest.service
    content: |
      [Unit]
      After=cloud-final.service rpi-audio-web.service
      [Service]
      Type=oneshot
      ExecStart=/usr/local/sbin/boottest
      [Install]
      WantedBy=cloud-init.target
runcmd:
  - systemctl daemon-reload
  - systemctl enable boottest.service
  - systemctl --no-block start boottest.service
EOF
echo 'instance-id: boottest-1' > "$W/meta-data"
mcopy -o -i "$P1" "$W/user-data" "$W/meta-data" ::
args="$(sed 's/console=serial0,115200/console=ttyAMA0,115200/; s/console=tty1//' "$W/cmdline.txt") systemd.show_status=1 panic=5"   # a failed start ends QEMU

for n in 1 2; do
    echo "boot-test: start $n"
    timeout 600 qemu-system-aarch64 -M raspi4b -kernel "$W/kernel8_rt.img" -initrd "$W/initramfs8_rt" \
        -dtb "$W/pi4.dtb" -append "$args" -drive "file=$SD,if=sd,format=raw" \
        -display none -serial "file:$W/boot$n.log" -no-reboot < /dev/null || echo "boot-test: QEMU stopped with $?"
    tr -d '\r' < "$W/boot$n.log" | grep -aE "ode-ram:|BT$n |Kernel panic|FAILED" || true
done

bad=0
log() { tr -d '\r' < "$W/boot$1.log"; }
want() { if log "$1" | grep -aqE "$2"; then echo "check ok: start $1: $2"; else echo "check FAILED: start $1: $2" >&2; bad=1; fi; }
for n in 1 2; do
    for c in 'root=overlay mode=ram' 'card=0' 'host=boottest user=tester' 'panel=[1-9]' 'https=[1-9]' 'changed: settings saved' 'end'; do want $n "BT$n $c"; done
    if log $n | grep -aE "BT$n (unchanged|failed):"; then echo "check FAILED: start $n: a save with nothing changed, or a failed service" >&2; bad=1; fi
done
if cat "$W"/boot?.log | grep -aq "Ordering cycle found"; then echo "check FAILED: systemd skipped a service to break an ordering cycle" >&2; bad=1; fi
want 2 'ode-ram: restored settings from persist.tar'
for k in sshkey machine; do
    a=$(log 1 | sed -n "s/.*BT1 $k=//p") b=$(log 2 | sed -n "s/.*BT2 $k=//p")
    if [ -n "$a" ] && [ "$a" = "$b" ]; then echo "check ok: the same $k after a restart"; else echo "check FAILED: $k: '$a', then '$b'" >&2; bad=1; fi
done
rm -f "$SD"
[ $bad = 0 ] || { echo "boot-test: the end of the last log:"; log "$n" | grep -av "^\[ .*bcm2835" | tail -n 150; }
exit $bad

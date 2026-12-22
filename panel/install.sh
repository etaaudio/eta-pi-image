#!/bin/sh
# Install ODE's control panel into the image. pi-image.sh runs it, after the packages:
#   sh panel/install.sh <image root> <checkout of open-design-endpoint-gentoo>
# The panel is ODE's own, unchanged, except host.py (this folder's: systemd and
# NetworkManager) and the endpoint list (ETA only, for now).
# SPDX-License-Identifier: MIT
set -eu
R=${1:?usage: install.sh <root> <ode>}
ODE=${2:?usage: install.sh <root> <ode>}
HERE=$(cd "$(dirname "$0")" && pwd)
WEB=$ODE/web
LIB=$R/usr/lib/rpi-audio-web
SHARE=$R/usr/share/rpi-audio-web

chroot "$R" adduser --system --group --home /var/lib/rpi-audio-web --no-create-home rpi-audio-web
install -d -m 0755 "$LIB/features" "$SHARE/vendor" "$R/usr/lib/rpi-audio" "$R/etc/rpi-audio"
chroot "$R" install -d -m 0700 -o rpi-audio-web -g rpi-audio-web /var/lib/rpi-audio-web

install -m 0644 "$WEB"/*.py "$LIB/"
install -m 0755 "$WEB/server.py" "$WEB/svcctl" "$LIB/"
install -m 0644 "$HERE/host.py" "$LIB/host.py"
# ODE's features/ holds add-ons and kernels, which this image doesn't have yet
install -m 0644 "$WEB/features/__init__.py" "$HERE"/features/* "$LIB/features/"
install -m 0644 "$WEB"/*.html "$WEB"/*.js "$WEB"/*.css "$WEB"/*.svg "$SHARE/"
install -m 0644 "$WEB"/vendor/* "$SHARE/vendor/"
install -m 0755 "$WEB/rpi-audio-web-passwd" "$R/usr/sbin/rpi-audio-web-passwd"
install -m 0440 "$WEB/rpi-audio-web.sudoers" "$R/etc/sudoers.d/rpi-audio-web"
install -D -m 0644 "$WEB/rpi-audio-web.service.avahi" "$R/etc/avahi/services/rpi-audio-web.service"
install -m 0755 "$ODE/rootfs/usr/lib/rpi-audio/eta-config" "$R/usr/lib/rpi-audio/eta-config"

python3 - "$WEB/endpoints.json" "$SHARE/endpoints.json" <<'PY'
import json, sys
eta = [e for e in json.load(open(sys.argv[1], encoding="utf-8")) if e["id"] == "eta"]
assert len(eta) == 1, "no ETA in endpoints.json"
mode = next(s for s in eta[0]["settings"] if s["key"] == "mode")
# ODE's text says its kernel isn't real-time yet; this image's is, with core 3 reserved
mode["help"] = ("Busy polls the network on its own core for the lowest jitter; it needs that core reserved "
                "(Performance → Reserved cores; this image reserves core 3).")
json.dump(eta, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
# What cmdline.txt already has (BOOT_ARGS in pi-image.sh), so the panel shows it and keeps it
echo '{"governor": "", "cores": 4, "isolated": "3", "irq_core": "", "affinity": {}}' > "$R/etc/rpi-audio/performance.json"
echo '{"check": false}' > "$R/etc/rpi-audio/updates.json"   # no ODE updates for this image yet

# ODE's default password; the panel asks for a new one until it's changed
echo audio | chroot "$R" env STATE_DIRECTORY=/var/lib/rpi-audio-web \
    /usr/lib/rpi-audio-web/server.py --set-password --default

install -m 0644 "$HERE"/systemd/*.service "$R/usr/lib/systemd/system/"
systemctl --root="$R" enable rpi-audio-web.service rpi-tune.service eta-autoconfig.service

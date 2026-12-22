"""ODE's control panel on Debian: services through systemd, network through NetworkManager.

pi-image.sh installs this in place of the panel's own host.py (Gentoo: OpenRC, dhcpcd),
which describes what each function is for. Reading needs no privileges; anything that
changes the system is called by the panel's root helper, svcctl. Paths are overridable
for tests.
"""
import os
import re
import subprocess
from pathlib import Path

ROOT = Path(os.environ.get("AUDIO_WEB_NETROOT", "/"))
CGROUP = Path(os.environ.get("AUDIO_WEB_SYS", "/sys")) / "fs/cgroup"
SYSTEMCTL = os.environ.get("AUDIO_WEB_SYSTEMCTL", "systemctl").split()
NMCLI = os.environ.get("AUDIO_WEB_NMCLI", "nmcli").split()
PROFILES = ROOT / "etc/NetworkManager/system-connections"
REGDOM = ROOT / "etc/modprobe.d/ode-wifi-country.conf"

BOOT = "boot/firmware"
CMDLINE_MARK = "root="


def _run(*cmd) -> int:
    return subprocess.run(cmd).returncode


def _out(*cmd) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return ""
    return r.stdout if r.returncode == 0 else ""


# ------------------------------------------------------------------ services
def _show(svc: str) -> dict:
    out = _out(*SYSTEMCTL, "show", "-p", "LoadState,UnitFileState,ActiveState,SubState", f"{svc}.service")
    return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)


def installed(svc: str) -> bool:
    return _show(svc).get("LoadState") == "loaded"


def service_state(svc: str) -> dict:
    s = _show(svc)
    if s.get("LoadState") != "loaded":
        return {"installed": False, "enabled": False, "state": "missing"}
    active = s.get("ActiveState", "")
    if s.get("SubState") == "auto-restart":   # it exited, and systemd will try again
        state = "failed"
    elif active in ("active", "activating", "deactivating", "failed"):
        state = active
    else:
        state = "active" if active == "reloading" else "inactive"
    return {"installed": True, "enabled": s.get("UnitFileState") == "enabled", "state": state}


def started(svc: str) -> bool:
    return _show(svc).get("ActiveState") in ("active", "activating", "reloading")


def _up(verb: str, svc: str) -> int:
    # an unmet Condition (no /etc/eta-rx.conf) skips the start, and systemctl still says 0
    return _run(*SYSTEMCTL, verb, f"{svc}.service") or (0 if started(svc) else 1)


def start(svc: str) -> int:
    return _up("start", svc)


def stop(svc: str) -> int:
    return _run(*SYSTEMCTL, "stop", f"{svc}.service")


def restart(svc: str) -> int:
    return _up("restart", svc)


def enable(svc: str) -> int:
    return _run(*SYSTEMCTL, "enable", f"{svc}.service")


def disable(svc: str) -> int:
    return _run(*SYSTEMCTL, "disable", f"{svc}.service")


def service_pids(svc: str) -> set[int]:
    pids = set()
    top = CGROUP / "system.slice" / f"{svc}.service"
    for f in [top / "cgroup.procs", *top.glob("**/cgroup.procs")]:
        try:
            pids.update(int(n) for n in f.read_text().split() if n.isdigit())
        except OSError:
            pass
    return pids


def service_of(cgroup: str) -> str:
    m = re.search(r"/system\.slice/(?:[^\n]*/)?([\w.@-]+)\.service", cgroup)
    return m.group(1) if m else ""


# ------------------------------------------------------------------ network
def network_now() -> dict:
    """The Wi-Fi set up before the panel was used: Raspberry Pi Imager's, through cloud-init."""
    for line in _out(*NMCLI, "-t", "-f", "UUID,TYPE", "connection", "show", "--active").splitlines():
        uuid, _, kind = line.partition(":")
        if kind == "802-11-wireless":
            ssid = _out(*NMCLI, "-g", "802-11-wireless.ssid", "connection", "show", uuid).rstrip("\n")
            if ssid:
                return {"wifi": True, "ssid": re.sub(r"\\(.)", r"\1", ssid), "wifi_key": True}
    return {}


def _profile(name: str, text: str | None) -> None:
    """Write a NetworkManager keyfile (root only, as it requires), or remove it."""
    path = PROFILES / f"{name}.nmconnection"
    if text is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{name}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, path)


def _keyfile(name: str, kind: str, interface: str, rest: str) -> str:
    # priority: chosen over the image's own profiles and Imager's
    return (f"# written by the control panel\n[connection]\nid={name}\ntype={kind}\n"
            f"interface-name={interface}\nautoconnect-priority=100\n\n{rest}")


def write_network(clean: dict, password: str | None, changed: dict) -> None:
    if changed["ethernet"]:
        text = None                      # DHCP: the image's own profile takes over again
        if clean["eth_mode"] == "static":
            dns = "".join(f"{d};" for d in (clean["dns"] or clean["gateway"]).split())
            text = _keyfile("ode-eth0", "ethernet", "eth0",
                            f"[ipv4]\nmethod=manual\naddress1={clean['address']}/{clean['prefix']},{clean['gateway']}\n"
                            f"dns={dns}\n\n[ipv6]\nmethod=auto\n")
        _profile("ode-eth0", text)
    if not changed["wifi"]:
        return
    if clean["country"]:
        REGDOM.parent.mkdir(parents=True, exist_ok=True)
        REGDOM.write_text(f"options cfg80211 ieee80211_regdom={clean['country']}\n", encoding="utf-8")
    # A new password, or an open network. Otherwise the network and its key are as they
    # were (perhaps Imager's, whose profile stays in charge).
    if clean["wifi"] and (password or not clean["wifi_key"]):
        ssid = "".join(f"{b};" for b in clean["ssid"].encode())
        text = f"[wifi]\nmode=infrastructure\nhidden=true\nssid={ssid}\n\n"
        if password:
            text += f"[wifi-security]\nkey-mgmt=wpa-psk\npsk={_psk(password, clean['ssid'])}\n\n"
        _profile("ode-wifi", _keyfile("ode-wifi", "wifi", "wlan0", text + "[ipv4]\nmethod=auto\n\n[ipv6]\nmethod=auto\n"))


def _psk(password: str, ssid: str) -> str:
    """The key as WPA uses it, so the password itself isn't stored."""
    import hashlib
    if re.fullmatch(r"[0-9a-fA-F]{64}", password):
        return password.lower()
    return hashlib.pbkdf2_hmac("sha1", password.encode(), ssid.encode(), 4096, 32).hex()


def apply_hostname(name: str) -> None:
    _run("hostnamectl", "set-hostname", name)


def apply_network(parts, settings: dict) -> None:
    if not {"ethernet", "wifi"} & set(parts):
        return
    _run(*NMCLI, "connection", "reload")
    if "ethernet" in parts:
        if settings["eth_mode"] == "static":
            _run(*NMCLI, "connection", "up", "ode-eth0")
        else:
            _run(*NMCLI, "device", "connect", "eth0")
    if "wifi" in parts:
        if settings["country"]:
            _run("iw", "reg", "set", settings["country"])
        _run(*NMCLI, "radio", "wifi", "on" if settings["wifi"] else "off")
        if settings["wifi"] and (PROFILES / "ode-wifi.nmconnection").exists():
            _run(*NMCLI, "device", "wifi", "rescan")
            _run(*NMCLI, "--wait", "30", "connection", "up", "ode-wifi")

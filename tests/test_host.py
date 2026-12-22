"""panel/host.py against ODE's panel:  python3 tests/test_host.py <checkout of open-design-endpoint-gentoo>"""
import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ODE = Path(sys.argv.pop(1)).resolve()
HERE = Path(__file__).resolve().parent.parent
TMP = Path(tempfile.mkdtemp())
LIB = TMP / "lib"
LIB.mkdir()
for f in (ODE / "web").glob("*.py"):
    shutil.copy(f, LIB)
shutil.copy(HERE / "panel/host.py", LIB)          # as panel/install.sh does
os.environ["AUDIO_WEB_NETROOT"] = str(TMP / "root")
os.environ["AUDIO_WEB_SYS"] = str(TMP / "sys")
sys.path.insert(0, str(LIB))
sys.dont_write_bytecode = True
import host         # noqa: E402
import netsettings  # noqa: E402
import perfsettings  # noqa: E402

ETC = TMP / "root/etc"
ETH, WIFI = host.PROFILES / "ode-eth0.nmconnection", host.PROFILES / "ode-wifi.nmconnection"


def show(**kw):
    text = "\n".join(f"{k}={v}" for k, v in kw.items())
    return mock.patch.object(host, "_out", return_value=text)


class Services(unittest.TestCase):
    def test_states(self):
        for kw, want in [
            (dict(LoadState="not-found", ActiveState="inactive"), (False, False, "missing")),
            (dict(LoadState="loaded", UnitFileState="enabled", ActiveState="active", SubState="running"), (True, True, "active")),
            (dict(LoadState="loaded", UnitFileState="enabled", ActiveState="activating", SubState="auto-restart"), (True, True, "failed")),
            (dict(LoadState="loaded", UnitFileState="disabled", ActiveState="inactive", SubState="dead"), (True, False, "inactive")),
        ]:
            with show(**kw):
                s = host.service_state("eta-rx")
                self.assertEqual((s["installed"], s["enabled"], s["state"]), want)

    def test_skipped_start_is_a_failure(self):
        with mock.patch.object(host, "_run", return_value=0), show(ActiveState="inactive"):
            self.assertEqual(host.start("eta-rx"), 1)

    def test_same_names_as_odes_host(self):
        ns = {"__name__": "ode_host"}
        exec((ODE / "web/host.py").read_text(encoding="utf-8"), ns)   # noqa: S102
        need = {k for k, v in ns.items() if not k.startswith("_") and callable(v) and k != "Path"} | {"BOOT", "CMDLINE_MARK"}
        self.assertEqual({n for n in need if not hasattr(host, n)}, set())

    def test_processes(self):
        d = host.CGROUP / "system.slice/eta-rx.service"
        d.mkdir(parents=True)
        (d / "cgroup.procs").write_text("12\n34\n")
        self.assertEqual(perfsettings.host.service_pids("eta-rx"), {12, 34})
        self.assertEqual(host.service_of("0::/system.slice/eta-rx.service\n"), "eta-rx")
        self.assertEqual(host.service_of("0::/user.slice/user-1000.slice/session-1.scope\n"), "")

    def test_boot_line_keeps_the_image_defaults(self):
        line = "console=tty1 root=LABEL=RASPIROOT rootwait isolcpus=3 nohz_full=3 rcu_nocbs=3"
        same = {**perfsettings.DEFAULTS, "isolated": "3"}
        self.assertEqual(sorted(perfsettings.new_cmdline(line, same).split()), sorted(line.split()))
        self.assertEqual(perfsettings.cmdline_path(), TMP / "root/boot/firmware/cmdline.txt")


class Network(unittest.TestCase):
    def setUp(self):
        shutil.rmtree(ETC, ignore_errors=True)
        ETC.mkdir(parents=True)
        (ETC / "hostname").write_text("eta-receiver\n")

    def save(self, out="", **data):
        with mock.patch.object(host, "_out", side_effect=out if callable(out) else None, return_value=out):
            clean, pw = netsettings.validate(data)
            return netsettings.write(clean, pw)

    @staticmethod
    def imager(*cmd):
        if "--active" in cmd:
            return "u-1:802-3-ethernet\nu-2:802-11-wireless\n"
        return "Home\\: net\n" if "u-2" in cmd else ""

    def test_imagers_wifi_shows_and_survives_a_rename(self):
        with mock.patch.object(host, "_out", side_effect=self.imager):
            s = netsettings.read_settings()
        self.assertEqual((s["wifi"], s["ssid"], s["wifi_key"]), (True, "Home: net", True))
        changed = self.save(self.imager, hostname="livingroom")
        self.assertEqual(changed, {"hostname": True, "ethernet": False, "wifi": False})
        self.assertFalse(WIFI.exists() or ETH.exists())
        self.assertEqual((ETC / "hostname").read_text(), "livingroom\n")

    def test_fixed_address_and_back(self):
        self.save(eth_mode="static", address="192.168.1.50", prefix=24, gateway="192.168.1.1", dns="1.1.1.1 9.9.9.9")
        text = ETH.read_text()
        self.assertIn("address1=192.168.1.50/24,192.168.1.1\n", text)
        self.assertIn("dns=1.1.1.1;9.9.9.9;\n", text)
        if os.name == "posix":
            self.assertEqual(ETH.stat().st_mode & 0o777, 0o600)
        self.save(eth_mode="dhcp")
        self.assertFalse(ETH.exists())

    def test_wifi(self):
        self.save(wifi=True, ssid="Häm", password="correct horse", country="DE")
        text = WIFI.read_text()
        self.assertIn("ssid=72;195;164;109;\n", text)
        self.assertNotIn("correct horse", text)
        self.assertNotIn("correct horse", json.dumps(json.loads(netsettings.SETTINGS.read_text())))
        self.assertIn("ieee80211_regdom=DE", host.REGDOM.read_text())
        before = text
        self.save(country="FR")                  # same network: its key stays
        self.assertEqual(WIFI.read_text(), before)
        self.save(ssid="Cafe", password="")      # a new network without one is open
        self.assertNotIn("wifi-security", WIFI.read_text())


if __name__ == "__main__":
    try:
        unittest.main()
    finally:
        shutil.rmtree(TMP, ignore_errors=True)

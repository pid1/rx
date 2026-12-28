"""The fallback Wi-Fi in setup.sh, without a radio: python3 tests/test_wifi.py

rx-wifi and radio-wifi are taken out of setup.sh as they would be installed.
rx-wifi then runs against a pretend NetworkManager, driver and clock.
"""
import contextlib
import importlib.util
import io
import json
import math
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SETUP = open(os.path.join(os.path.dirname(__file__), "..", "setup.sh"), encoding="utf-8").read()


def embedded(tag):
    return re.search(r"<<'%s'\n(.*?\n)%s\n" % (tag, tag), SETUP, re.S).group(1)


def load(name, tag):
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, None))
    exec(compile(embedded(tag), name, "exec"), module.__dict__)
    return module


radio = load("radio_wifi", "RADIOWIFI")


class World:
    """One radio. Scans take scan_time; a saved network in range is joined a
    few seconds after a scan has seen it, as NetworkManager would."""

    def __init__(self, rx):
        self.rx = rx
        self.now = 10.0
        self.saved = {"home": {}}
        self.air = set()
        self.seen = set()
        self.state, self.con = "disconnected", ""
        self.scanning = None
        self.last = -1
        self.scan_time = 4
        self.joins = True
        self.join_at = None
        self.phones = 0
        self.ap_scan = True
        self.nm = True
        self.radio_on = True
        self.calls = []
        self.door = set()
        self.dhcp = False
        self.broken_ap = False

    @property
    def ap(self):
        return self.con == self.rx.PROFILE

    def lose(self, ssid):
        self.air.discard(ssid)
        if self.con == ssid:
            self.state, self.con, self.join_at = "disconnected", "", None

    def advance(self, secs):
        for _ in range(secs):
            self.now += 1
            if self.ap or not self.nm or not self.radio_on:
                self.scanning = self.join_at = None
                continue
            if self.scanning is not None and self.now >= self.scanning:
                self.scanning, self.last, self.seen = None, int(self.now * 1000), set(self.air)
                if self.state == "disconnected" and self.seen & set(self.saved):
                    self.state = "connecting (configuring)"
                    self.join_at = self.now + 3
            if self.join_at is not None and self.now >= self.join_at and self.joins:
                self.state, self.con, self.join_at = "connected", min(self.air & set(self.saved)), None

    def run(self, *argv, timeout=60):
        self.calls.append(argv)
        cmd = " ".join(argv)
        if argv[0] == "nmcli" and self.nm is None:
            return 127, ""
        if argv[0] == "nmcli" and not self.nm:
            return 8, "Error: NetworkManager is not running.\n"
        if cmd.endswith("device status"):
            return 0, "lo:loopback:unmanaged:\nwlan0:wifi:%s:%s\np2p-dev-wlan0:wifi-p2p:disconnected:\n" % (
                self.state if self.radio_on else "unavailable", self.con.replace(":", "\\:"))
        if cmd.endswith(" radio"):
            return 0, "enabled:%s\n" % ("enabled" if self.radio_on else "disabled")
        if cmd.endswith("connection show"):
            rows = ["%s:802-11-wireless:%s" % (n.encode().hex(), "no" if c.get("manual") else "yes")
                    for n, c in self.saved.items()]
            return 0, "\n".join(rows + [self.rx.PROFILE_UUID + ":802-11-wireless:no", "x:loopback:no"]) + "\n"
        if "connection show" in cmd:
            name = bytes.fromhex(argv[-1]).decode()
            return 0, "802-11-wireless.ssid:%s\n802-11-wireless.mode:infrastructure\n802-11-wireless.hidden:%s\n" % (
                name, "yes" if self.saved[name].get("hidden") else "no")
        if "wifi list" in cmd:
            return 0, "".join(s.replace("\\", "\\\\").replace(":", "\\:") + "\n" for s in self.seen) + "\n"
        if "wifi rescan" in cmd:
            if self.scanning is None:
                self.scanning = self.now + self.scan_time
            return 0, ""
        if "GENERAL.DBUS-PATH" in cmd:
            return 0, "/org/freedesktop/NetworkManager/Devices/3\n"
        if argv[0] == "busctl":
            return 0, "x %d\n" % self.last
        if "connection load" in cmd:
            return 0, ""
        if "connection up" in cmd:
            if self.broken_ap:
                return 4, "Error: Connection activation failed: Supplicant failed\n"
            self.state, self.con = "connected", self.rx.PROFILE
            return 0, ""
        if "connection down" in cmd:
            self.state, self.con, self.phones = "disconnected", "", 0
            return 0, ""
        if "station dump" in cmd:
            return 0, "Station 02:00:00:00:00:01 (on wlan0)\n\tinactive time:\t40 ms\n" * self.phones
        if "scan ap-force" in cmd:
            if not self.ap_scan:
                return 161, "command failed: Operation not supported (-95)\n"
            return 0, "".join("BSS 02:00:00:00:00:02(on wlan0)\n\tSSID: %s\n" % s for s in self.air)
        if cmd == "iw reg get":
            return 0, "global\ncountry 00: DFS-UNSET\n"
        if argv[0] == "nft":
            if "add" in argv:
                self.door.add(argv[-1])
            elif "flush" in argv:
                self.door.clear()
            return 0, ""
        if argv[0] == "systemctl":
            if "is-active" in argv:
                return (0 if self.dhcp else 3), ""
            if argv[1] in ("start", "stop"):
                self.dhcp = argv[1] == "start"
            return 0, ""
        raise AssertionError("unexpected command: " + cmd)

    def ups(self):
        return sum("up" in c and c[0] == "nmcli" for c in self.calls)


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.rx = rx = load("rx_wifi", "RXWIFI")
        rx.CONF = tmp.name + "/etc/wifi.conf"
        rx.WORDS = tmp.name + "/words"
        rx.RUN = tmp.name + "/run"
        rx.PROFILE_FILE = tmp.name + "/nm/ap.nmconnection"
        with open(rx.WORDS, "w", encoding="utf-8") as fh:
            fh.write(embedded("WIFIWORDS"))
        self.out = io.StringIO()
        stack = contextlib.redirect_stdout(self.out)
        stack.__enter__()
        self.addCleanup(stack.__exit__, None, None, None)


class Decisions(Base):
    def setUp(self):
        super().setUp()
        self.rx.init()
        self.w = World(self.rx)
        self.rx.run = self.w.run
        self.rx.clock = lambda: self.w.now
        self.service = self.rx.Service()

    def go(self, secs):
        """Run for secs; the states passed through."""
        states = []
        for _ in range(secs // 5):
            self.service.tick()
            if not states or states[-1] != self.status()["state"]:
                states.append(self.status()["state"])
            self.w.advance(5)
        return states

    def status(self):
        return json.loads(self.rx.read(self.rx.RUN + "/status.json"))

    def hand(self, mode):
        self.rx.write(self.rx.RUN + "/mode", mode + "\n", 0o644)

    def test_known_network_present(self):
        self.w.air = {"home", "other"}
        self.assertEqual(self.go(600), ["looking", "online"])
        self.assertEqual(self.w.ups(), 0)
        self.assertEqual(self.status()["network"], "home")

    def test_no_known_network(self):
        self.w.air = {"other"}
        self.go(25)
        self.assertEqual(self.status()["state"], "looking")
        self.go(25)
        self.assertEqual(self.status()["state"], "ap")
        self.assertTrue(self.w.door and self.w.dhcp)

    def test_nothing_saved(self):
        self.w.saved = {}
        self.go(1800)
        self.assertEqual(self.status()["state"], "ap")
        self.assertEqual(self.w.ups(), 1)

    def test_saved_without_autoconnect_does_not_count(self):
        self.w.saved, self.w.air = {"cafe": {"manual": True}}, {"cafe"}
        self.w.joins = False
        with mock.patch.object(self.w, "advance", self.scan_only):
            self.go(60)
        self.assertEqual(self.status()["state"], "ap")

    def scan_only(self, secs):
        """advance, for a network NetworkManager sees but does not join."""
        self.w.now += secs
        if self.w.scanning is not None and not self.w.ap:
            self.w.scanning, self.w.last, self.w.seen = None, int(self.w.now * 1000), set(self.w.air)

    def test_first_scan_slow(self):
        self.w.air, self.w.scan_time = {"home"}, 90
        self.assertEqual(self.go(85), ["looking"])
        self.assertEqual(self.go(60), ["looking", "online"])
        self.assertEqual(self.w.ups(), 0)

    def test_scan_never_finishes(self):
        self.w.scan_time = 10 ** 9
        self.assertEqual(self.go(1200), ["looking"])
        self.assertEqual(self.w.ups(), 0)

    def test_scans_from_before_the_search_do_not_count(self):
        self.w.last, self.w.scan_time = 9000, 10 ** 9
        self.go(300)
        self.assertEqual(self.w.ups(), 0)

    def test_network_lost(self):
        self.w.air = {"home"}
        self.go(60)
        self.w.lose("home")
        self.assertEqual(self.go(25), ["looking"])
        self.go(30)
        self.assertEqual(self.status()["state"], "ap")

    def test_brief_loss(self):
        self.w.air = {"home"}
        self.go(60)
        self.w.lose("home")
        self.go(15)
        self.w.air = {"home"}
        self.assertEqual(self.go(60)[-1], "online")
        self.assertEqual(self.w.ups(), 0)

    def test_phone_connected_while_known_network_returns(self):
        self.go(60)
        self.w.phones, self.w.air = 1, {"home"}
        self.go(7200)
        self.assertEqual((self.status()["state"], self.status()["clients"]), ("ap", 1))
        self.assertFalse(any("down" in c for c in self.w.calls))
        self.w.phones = 0
        self.go(290)
        self.assertEqual(self.status()["state"], "ap")
        self.go(330)
        self.assertEqual(self.status()["state"], "online")
        self.assertFalse(self.w.door or self.w.dhcp)

    def test_unknown_client_count_is_somebody(self):
        self.go(60)
        self.w.air = {"home"}
        real = self.w.run
        self.rx.run = lambda *a, **k: (1, "") if "station" in a else real(*a, **k)
        self.go(3600)
        self.assertEqual(self.status()["state"], "ap")

    def test_phone_joins_during_the_look(self):
        self.go(60)
        self.w.air = {"home"}
        real = self.w.run

        def run(*argv, **kw):
            if "ap-force" in argv:
                self.w.phones = 1
            return real(*argv, **kw)
        self.rx.run = run
        self.go(1200)
        self.assertEqual(self.status()["state"], "ap")
        self.assertFalse(any("down" in c for c in self.w.calls))

    def test_stays_up_while_looking_when_the_driver_can(self):
        self.go(7200)
        self.assertEqual(self.w.ups(), 1)
        self.assertTrue(any("ap-force" in c for c in self.w.calls))

    def test_driver_cannot_scan_as_an_access_point(self):
        self.w.ap_scan = False
        self.go(60)
        session = self.status()["session"]
        down = self.w.now
        self.go(3600)
        looks = sum("down" in c for c in self.w.calls)
        self.assertTrue(2 <= looks <= 4, looks)
        self.assertEqual(self.status()["state"], "ap")
        self.assertEqual(self.status()["session"], session)   # the screen stays shut
        self.w.air = {"home"}
        self.go(1200)
        self.assertEqual(self.status()["state"], "online")
        self.assertGreater(self.w.now, down)

    def test_hidden_saved_network(self):
        self.w.saved = {"home": {"hidden": True}}
        self.go(60)
        self.w.air = {"home"}
        self.go(1200)
        self.assertEqual(self.status()["state"], "online")

    def test_in_range_but_will_not_connect(self):
        self.w.air, self.w.joins = {"home"}, False
        self.go(100)
        self.assertEqual(self.status()["state"], "looking")
        self.go(60)
        self.assertEqual(self.status()["state"], "ap")
        self.go(850)
        self.assertEqual(self.w.ups(), 1)

    def test_on_by_hand(self):
        self.w.air = {"home"}
        self.go(60)
        self.hand("on")
        self.go(7200)
        self.assertEqual((self.status()["state"], self.w.ups()), ("ap", 1))
        self.hand("auto")
        self.go(60)
        self.assertEqual(self.status()["state"], "online")

    def test_auto_keeps_a_connected_phone(self):
        self.w.air = {"home"}
        self.hand("on")
        self.go(60)
        self.w.phones = 1
        self.go(30)
        self.hand("auto")
        self.go(3600)
        self.assertEqual(self.status()["state"], "ap")

    def test_off_by_hand(self):
        self.go(60)
        self.hand("off")
        self.go(3600)
        self.assertEqual((self.status()["state"], self.w.ups()), ("off", 1))
        self.assertFalse(self.w.door or self.w.dhcp)
        self.w.air = {"home"}
        self.w.run("nmcli", "device", "wifi", "rescan")
        self.go(60)
        self.assertEqual(self.status()["state"], "online")

    def test_service_restart_keeps_the_access_point(self):
        self.go(60)
        session, self.w.phones = self.status()["session"], 1
        self.service = self.rx.Service()
        self.go(600)
        self.assertEqual((self.w.ups(), self.status()["session"]), (1, session))
        self.assertFalse(any("down" in c for c in self.w.calls))

    def test_firewall_reload_is_repaired(self):
        self.go(60)
        self.w.door.clear()
        self.go(5)
        self.assertEqual(self.w.door, {'{ "wlan0" }'})

    def test_new_password_restarts_the_access_point(self):
        self.go(60)
        session = self.status()["session"]
        self.rx.save("backpack", "correct horse")
        self.go(10)
        self.assertEqual((self.w.ups(), self.status()["session"]), (2, session + 1))
        self.assertIn("psk=correct horse\n", self.rx.read(self.rx.PROFILE_FILE))

    def test_radio_off_is_left_off(self):
        self.w.radio_on = False
        self.hand("on")
        self.assertEqual(self.go(300), ["blocked"])
        self.assertFalse(any("radio" in c and "on" in c for c in self.w.calls))

    def test_access_point_fails(self):
        self.w.broken_ap = True
        self.go(3600)
        self.assertEqual(self.status()["state"], "failed")
        self.assertLess(self.w.ups(), 25)
        self.w.broken_ap = False
        self.go(400)
        self.assertEqual(self.status()["state"], "ap")

    def test_networkmanager_stopped(self):
        self.w.nm = False
        self.assertEqual(self.go(600), ["waiting"])
        self.w.nm, self.w.air = True, {"home"}
        self.assertEqual(self.go(60)[-1], "online")

    def test_networkmanager_missing(self):
        self.w.nm = None
        self.rx.serve()      # returns, rather than failing or looping
        self.assertEqual(self.status()["state"], "unsupported")

    def test_odd_names(self):
        self.w.saved = self.w.air = {r"it:s\me": {}}
        self.w.joins = False
        self.go(60)
        self.assertEqual(self.status()["state"], "looking")

    def test_password_is_never_logged(self):
        password = self.rx.credentials()[1]
        self.w.broken_ap = True
        self.go(60)
        self.w.broken_ap = False
        self.go(600)
        self.assertNotIn(password, self.out.getvalue())
        self.assertNotIn(password, self.rx.read(self.rx.RUN + "/status.json"))
        self.assertFalse(any(password in arg for c in self.w.calls for arg in c))


class Credentials(Base):
    def test_made_once_and_kept(self):
        self.rx.init()
        first = self.rx.credentials()
        self.rx.init()
        self.assertEqual(self.rx.credentials(), first)
        self.assertEqual(first[0], "uconsole")
        self.assertRegex(first[1], r"^[a-z]{12,14}$")
        self.assertEqual(stat.S_IMODE(os.stat(self.rx.CONF).st_mode), 0o600)
        self.assertNotIn(first[1], self.out.getvalue())

    def test_an_edited_file_is_kept(self):
        self.rx.save("backpack", "a=b#c \\d;e")
        self.rx.init()
        self.assertEqual(self.rx.credentials(), ("backpack", "a=b#c \\d;e"))
        self.assertIn("psk=a=b#c \\\\d;e\n", self.rx.keyfile(*self.rx.credentials()))

    def test_an_unusable_file_is_kept(self):
        self.rx.save("uconsole", "short")
        with self.assertRaises(SystemExit):
            self.rx.init()
        self.assertEqual(self.rx.credentials()[1], "short")

    def test_strength(self):
        words = embedded("WIFIWORDS").split()
        self.assertEqual(len(words), len(set(words)))
        self.assertTrue(all(re.fullmatch("[a-z]{4,5}", w) for w in words))
        self.assertFalse([w for w in words if re.fullmatch("[a-f]+", w)])
        four = sum(len(w) == 4 for w in words)
        five = len(words) - four
        self.assertGreater(math.log2(four ** 3 + 3 * four ** 2 * five + 3 * four * five ** 2), 30)

    def test_limits(self):
        self.assertIsNone(self.rx.problem("a" * 32, "b" * 63))
        for name, password in (("", "b" * 8), ("a" * 33, "b" * 8), ("a", "b" * 7), ("a", "b" * 64),
                               ("a\nb", "b" * 8), ("a", "b" * 8 + "\n"), ("a", " " + "b" * 8)):
            self.assertIsNotNone(self.rx.problem(name, password), (name, password))


class Screen(unittest.TestCase):
    def test_wifi_uri(self):
        self.assertEqual(radio.wifi_uri("uconsole", "maplerivertent"), "WIFI:T:WPA;S:uconsole;P:maplerivertent;;")
        self.assertEqual(radio.wifi_uri('a;b', 'c\\d,e:f"g;h'), 'WIFI:T:WPA;S:a\\;b;P:c\\\\d\\,e\\:f\\"g\\;h;;')
        self.assertEqual(radio.wifi_uri("cafe", "maplerivertent"), 'WIFI:T:WPA;S:"cafe";P:maplerivertent;;')

    def test_fits_the_panel(self):
        code = [[True] * 37] * 37
        for rows in (72, 80):
            for password in ("maplerivertent", "mmmmmmmmmmmmmm", "W" * 63):
                for n in (0, 1, 12):
                    foot = radio.connected({"state": "ap", "clients": n})
                    self.assertIsNotNone(radio.draw(256, rows * 2, "uconsole", password, code, foot))
        self.assertIsNone(radio.draw(80, 48, "uconsole", "maplerivertent", code, "x"))

    def test_font(self):
        self.assertEqual(len(radio.FONT), 95 * 5)
        self.assertEqual(len({radio.glyph(chr(c)) for c in range(33, 127)}), 94)

    def test_watch_opens_the_screen_once_per_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            ap = {"state": "ap", "session": 1}
            seen = iter([{}, ap, ap, {"state": "looking", "session": 1}, ap, {"state": "online", "session": 1},
                         dict(ap, session=2), dict(ap, session=2)])
            opened = []

            with mock.patch.dict(os.environ, XDG_RUNTIME_DIR=tmp), \
                    mock.patch.object(radio, "status", lambda: next(seen)), \
                    mock.patch.object(radio, "open_window", lambda: opened.append(1)), \
                    mock.patch.object(radio, "i3_alive", lambda: True), \
                    mock.patch.object(radio.time, "sleep", lambda _: None):
                with self.assertRaises(StopIteration):
                    radio.watch()
            self.assertEqual(len(opened), 2)

    def test_watch_ends_with_i3(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, XDG_RUNTIME_DIR=tmp, I3SOCK=tmp + "/gone"), \
                mock.patch.object(radio.time, "sleep", lambda _: None), \
                mock.patch.object(radio, "status", dict):
            radio.watch()

    def test_the_short_address(self):
        for said in (radio.plain("uconsole", "maplerivertent", [], ""), embedded("RADIOWIFI")):
            self.assertIn("http://cp.local", said)
            self.assertNotIn(":8073", said)
        self.assertIn("avahi-publish -a -R cp.local 10.0.0.1\n", embedded("WIFINAMEUNIT"))
        self.assertIn("\nUser=avahi\n", embedded("WIFINAMEUNIT"))
        self.assertIn("Wants=rx-wifi-name@%i.service\n", embedded("WIFIDHCPUNIT"))
        rules = embedded("NFT")
        # nothing new is open except on the access point
        for rule in ("udp dport 5353 accept", "tcp dport 443 reject", "tcp dport 80 redirect to :8073"):
            line = next(x for x in rules.splitlines() if rule in x)
            self.assertTrue(line.strip().startswith("iifname @ap_ifs "), line)

    def test_help(self):
        out = subprocess.run([sys.executable, "-c", embedded("RADIOWIFI"), "help"], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0)
        for cmd in ("status", "on", "off", "auto", "set"):
            self.assertIn("radio wifi " + cmd, out.stdout)


if __name__ == "__main__":
    unittest.main()

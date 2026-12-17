"""Regression checks for the generated Serve address reconciler.

Run with JQ_BIN pointing to jq and SH_BIN pointing to a POSIX shell.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SH = os.environ.get("SH_BIN") or shutil.which("sh")
JQ = os.environ.get("JQ_BIN") or shutil.which("jq")


@unittest.skipUnless(SH and JQ, "requires POSIX sh and jq")
class LanRefreshTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)
        source = (ROOT / "install.sh").read_text(encoding="utf-8")
        script = source.split("<<'LAN_HELPER_EOF'\n", 1)[1].split("\nLAN_HELPER_EOF", 1)[0]
        script = script.replace("PATH=/opt/sbin:/opt/bin:/usr/bin:/usr/sbin:/bin:/sbin", "PATH=.:/usr/bin:/bin")
        script = script.replace("/opt/etc/keenetic-tailscale/lan-serve-rules", "./rules")
        script = script.replace("/opt/var/log/keenetic-tailscale-lan-refresh.log", "./log")
        script = script.replace("/tmp/keenetic-tailscale-lan-refresh.lock", "./lock")
        script = script.replace("/opt/bin/jq", "./jq")
        self.write("refresh", script)
        shutil.copy(JQ, self.d / ("jq.exe" if os.name == "nt" else "jq"))
        self.write("ip", "#!/bin/sh\necho 'inet 192.168.57.1/24'\n")
        self.write("tailscale", """#!/bin/sh
if [ "$2" = status ]; then cat config.json; exit 0; fi
echo "$*" >> calls
case "$*" in *--http=8082*) [ ! -f fail8082 ] || exit 1;; esac
exit 0
""")
        self.rules = "http 8081 80 192.168.1.1\nhttp 8082 1000 192.168.1.1\ntcp 2222 222 192.168.1.1\n"
        self.write("rules", self.rules)
        self.config = {
            "TCP": {"2222": {"TCPForward": "192.168.1.1:222"}},
            "Web": {
                "router.example:8081": {"Handlers": {"/": {"Proxy": "http://192.168.1.1:80"}}},
                "router.example:8082": {"Handlers": {"/": {"Proxy": "http://192.168.1.1:1000"}}},
            },
        }
        self.write("config.json", json.dumps(self.config))

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, value):
        path = self.d / name
        path.write_text(value, encoding="utf-8", newline="\n")
        path.chmod(0o755)

    def run_helper(self):
        env = dict(os.environ)
        env["PATH"] = str(Path(SH).parent) + os.pathsep + env.get("PATH", "")
        return subprocess.run([SH, "refresh"], cwd=self.d, env=env, capture_output=True, text=True)

    def test_change_updates_only_tracked_rules_and_is_idempotent(self):
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual((self.d / "rules").read_text().count("192.168.57.1"), 3)
        calls = (self.d / "calls").read_text().splitlines()
        self.assertEqual(len(calls), 3)
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual((self.d / "calls").read_text().splitlines(), calls)

    def test_conflicting_rule_is_not_replaced(self):
        self.config["Web"]["router.example:8082"]["Handlers"]["/"]["Proxy"] = "http://192.168.4.1:1000"
        self.write("config.json", json.dumps(self.config))
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertNotIn("--http=8082", (self.d / "calls").read_text())
        self.assertIn("http 8082 1000 192.168.1.1", (self.d / "rules").read_text())

    def test_partial_failure_retries_only_failed_rule(self):
        (self.d / "fail8082").touch()
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertIn("http 8082 1000 192.168.1.1", (self.d / "rules").read_text())
        (self.d / "fail8082").unlink()
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual((self.d / "rules").read_text().count("192.168.57.1"), 3)
        self.assertEqual((self.d / "calls").read_text().count("--http=8082"), 2)

    def test_ssh_port_22_and_custom_http_port(self):
        self.write("rules", "tcp 2222 22 192.168.1.1\nhttp 8087 3000 192.168.1.1\n")
        self.config["TCP"]["2222"]["TCPForward"] = "192.168.1.1:22"
        self.config["Web"]["router.example:8087"] = {
            "Handlers": {"/": {"Proxy": "http://192.168.1.1:3000"}}
        }
        self.write("config.json", json.dumps(self.config))
        self.assertEqual(self.run_helper().returncode, 0)
        calls = (self.d / "calls").read_text()
        self.assertIn("--tcp=2222 tcp://192.168.57.1:22", calls)
        self.assertIn("--http=8087 http://192.168.57.1:3000", calls)

    def test_missing_lan_address_leaves_rules_unchanged(self):
        self.write("ip", "#!/bin/sh\nexit 0\n")
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual((self.d / "rules").read_text(), self.rules)
        self.assertFalse((self.d / "calls").exists())

    def test_ambiguous_http_target_is_not_replaced(self):
        self.config["Web"]["other.example:8081"] = self.config["Web"]["router.example:8081"]
        self.write("config.json", json.dumps(self.config))
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertNotIn("--http=8081", (self.d / "calls").read_text())
        self.assertIn("http 8081 80 192.168.1.1", (self.d / "rules").read_text())

    def test_repeated_conflict_is_logged_once(self):
        self.config["Web"]["router.example:8082"]["Handlers"]["/"]["Proxy"] = "http://192.168.4.1:1000"
        self.write("config.json", json.dumps(self.config))
        for _ in range(3):
            self.assertEqual(self.run_helper().returncode, 0)
        log = (self.d / "log").read_text()
        self.assertEqual(log.count("conflict http :8082"), 2)  # первый прогон + прогон без остальных изменений
        size = len(log)
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual(len((self.d / "log").read_text()), size)

    def test_stale_lock_without_pid_is_recovered(self):
        (self.d / "lock").mkdir()
        self.assertEqual(self.run_helper().returncode, 0)
        self.assertEqual((self.d / "rules").read_text().count("192.168.57.1"), 3)
        self.assertFalse((self.d / "lock").exists())

    def test_missing_rules_is_reported(self):
        (self.d / "rules").unlink()
        self.assertNotEqual(self.run_helper().returncode, 0)
        self.assertIn("missing or empty rules", (self.d / "log").read_text())

    def test_selected_existing_rule_recovers_missing_tracking_file(self):
        source = (ROOT / "install.sh").read_text(encoding="utf-8")
        function = source.split("configure_lan_refresh() (", 1)[1].split("\n# ------------------------------ Прочее", 1)[0]
        function = function.replace("/opt/bin/jq", "./jq.exe" if os.name == "nt" else "./jq")
        function = function.replace("/tmp/keenetic-tailscale-lan-refresh.lock", "./configure-lock")
        function = function.replace("/opt/bin/serve-lan-refresh.sh", "./legacy-helper")
        function = function.replace("/opt/var/lib/serve-lan-refresh/last-ip", "./legacy-ip")
        script = """#!/bin/sh
WORK=./work
LAN_RULES=./rules
LAN_HELPER=./helper
LAN_CRON_MARK='# keenetic-tailscale-lan-refresh'
LAN_IP=192.168.1.1
GREP=grep
SERVICES='http 8081 http://192.168.1.1:80 Keenetic'
SERVE_DONE=
mkdir -p "$WORK"
detect_lan_cron() { LAN_CRON=busybox; }
serve_json() { cat config.json; }
write_lan_helper() { :; }
lan_crontab() { [ "$1" != -l ] || echo '# existing'; }
warn() { echo "$*"; }
ok() { echo "$*"; }
configure_lan_refresh() (
""" + function + """
configure_lan_refresh
"""
        (self.d / "rules").unlink()
        self.write("configure", script)
        env = dict(os.environ)
        env["PATH"] = str(Path(SH).parent) + os.pathsep + env.get("PATH", "")
        result = subprocess.run([SH, "configure"], cwd=self.d, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.d / "rules").exists(), result.stdout + result.stderr)
        self.assertEqual((self.d / "rules").read_text().strip(), "http 8081 80 192.168.1.1")


@unittest.skipUnless(SH, "requires POSIX sh")
class ServiceSelectionTests(unittest.TestCase):
    def test_simple_mode_includes_services_that_are_not_running(self):
        source = (ROOT / "install.sh").read_text(encoding="utf-8")
        function = source.split("choose_services() {", 1)[1].split("\napply_services() {", 1)[0]
        script = """#!/bin/sh
step() { :; }
scan_ports() { LISTEN_TABLE=; }
port_listening() { [ "$1" = 22 ]; }
port_prog() { :; }
port_target_host() { echo 192.168.1.1; }
say() { :; }
warn() { :; }
valid_port() { return 0; }
ask_choice() { eval "$1=1"; }
ask() { eval "$1=\\$3"; }
ASSUME_YES=1
HAVE_TTY=0
C_G=
C_0=
choose_services() {
""" + function + """
choose_services
printf '%s\n' "$SERVICES"
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.sh"
            path.write_text(script, encoding="utf-8", newline="\n")
            env = dict(os.environ)
            env["PATH"] = str(Path(SH).parent) + os.pathsep + env.get("PATH", "")
            result = subprocess.run([SH, str(path)], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        for expected in ("http 8081", "http 8082", "tcp 2222", "http 8083"):
            self.assertIn(expected, result.stdout)
        self.assertIn("tcp://192.168.1.1:22", result.stdout)

    def test_target_host_uses_loopback_only_for_wildcard_listeners(self):
        # Вывод netstat с реального Keenetic (moy-router-1011): веб-интерфейс слушает
        # отдельные адреса и отвечает 403 на 127.0.0.1, остальные сервисы — все адреса.
        netstat = """tcp        0      0 100.100.216.7:80        0.0.0.0:*               LISTEN      653/null
tcp        0      0 10.1.30.1:80            0.0.0.0:*               LISTEN      653/null
tcp        0      0 127.0.0.1:80            0.0.0.0:*               LISTEN      653/null
tcp        0      0 192.168.3.1:80          0.0.0.0:*               LISTEN      653/null
tcp        0      0 0.0.0.0:22              0.0.0.0:*               LISTEN      585/dropbear
tcp        0      0 0.0.0.0:222             0.0.0.0:*               LISTEN      672/dropbear
tcp        0      0 0.0.0.0:1000            0.0.0.0:*               LISTEN      14844/xkeen-ui
tcp        0      0 2001:2::c633:640b:80    :::*                    LISTEN      653/null
tcp        0      0 :::222                  :::*                    LISTEN      672/dropbear
tcp        0      0 :::9090                 :::*                    LISTEN      30547/mihomo
tcp        0      0 127.0.0.1:7000          0.0.0.0:*               LISTEN      1/x
"""
        source = (ROOT / "install.sh").read_text(encoding="utf-8")
        funcs = ""
        for name in ("scan_ports() {", "port_target_host() {"):
            funcs += name + source.split("\n" + name, 1)[1].split("\n}\n", 1)[0] + "\n}\n"
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "ns.txt").write_text(netstat, encoding="utf-8")
            funcs = funcs.replace("(netstat -lntp 2>/dev/null || netstat -lnt 2>/dev/null)", "cat ns.txt")
            script = funcs + "LAN_IP=192.168.3.1\nscan_ports\nfor p in 80 1000 222 22 9090 7000 3000; do echo \"$p $(port_target_host $p)\"; done\n"
            (d / "t.sh").write_text(script, encoding="utf-8", newline="\n")
            result = subprocess.run([SH, "t.sh"], cwd=d, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        got = dict(line.split() for line in result.stdout.splitlines())
        self.assertEqual(got, {"80": "192.168.3.1", "1000": "127.0.0.1", "222": "127.0.0.1",
                               "22": "127.0.0.1", "9090": "127.0.0.1", "7000": "127.0.0.1",
                               "3000": "192.168.3.1"})

    def test_menu_returns_after_status_and_explicit_status_runs_once(self):
        source = (ROOT / "install.sh").read_text(encoding="utf-8")
        main = source.split("\nmain() {", 1)[1].rsplit('\nmain "$@"', 1)[0]
        main = main.replace("/opt/bin/opkg", "./opkg").replace("/opt/bin/tailscale", "./tailscale")
        main = main.replace("/opt/sbin/tailscaled", "./tailscaled").replace("/opt/bin/tailscaled", "./tailscaled")
        main = main.replace("/opt/var/log", "./logdir")
        script = """#!/bin/sh
pick_grep() { :; }
id() { echo 0; }
log() { :; }
say() { :; }
warn() { :; }
check_session() { OVER_TS=0; }
cleanup() { :; }
cmd_status() { echo STATUS; }
ask_choice() {
  COUNT=$((COUNT + 1))
  if [ "$COUNT" = 1 ]; then eval "$1=3"; else eval "$1=0"; fi
}
HAVE_TTY=1
ASSUME_YES=0
COUNT=0
C_W=
C_0=
WORK=./work
CONF_DIR=./conf
SCRIPT_VERSION=test
main() {
""" + main + """
main "$@"
"""
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for name in ("opkg", "tailscale"):
                (d / name).write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                (d / name).chmod(0o755)
            (d / "test.sh").write_text(script, encoding="utf-8", newline="\n")
            env = dict(os.environ)
            env["PATH"] = str(Path(SH).parent) + os.pathsep + env.get("PATH", "")
            menu = subprocess.run([SH, "test.sh"], cwd=d, env=env, capture_output=True, text=True)
            explicit = subprocess.run([SH, "test.sh", "status"], cwd=d, env=env, capture_output=True, text=True)
        self.assertEqual(menu.returncode, 0, menu.stderr)
        self.assertEqual(menu.stdout.count("STATUS"), 1)
        self.assertEqual(explicit.returncode, 0, explicit.stderr)
        self.assertEqual(explicit.stdout.count("STATUS"), 1)


if __name__ == "__main__":
    unittest.main()

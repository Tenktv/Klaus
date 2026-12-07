"""server/mc-crossplay.sh gegen gespielte Systemwerkzeuge (curl, systemctl, ss, ufw): Erfolgsweg, falsche Pruefsumme, Rollback, Spieler online, Wiederholung."""
import hashlib
import json
import os
import stat
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

SKRIPT = Path(__file__).resolve().parent.parent / "server" / "mc-crossplay.sh"

STUB_CURL = r'''#!/usr/bin/env python3
import json, os, shutil, sys
a = sys.argv[1:]
log = open(os.environ["STUB_LOG"], "a")
url = [x for x in a if x.startswith("http")][-1]
log.write("curl " + url + "\n")
if "api.telegram.org" in url:
    text = [x for x in a if x.startswith("text=")]
    log.write("TELEGRAM " + (text[0][5:] if text else "") + "\n")
    sys.exit(0)
proj = "geyser" if "/geyser/" in url else "floodgate"
if url.endswith("/downloads/spigot"):
    out = a[a.index("-o") + 1]
    shutil.copy(os.path.join(os.environ["STUB_FIXTURES"], proj + ".jar"), out)
elif url.endswith("/builds/latest"):
    print(open(os.path.join(os.environ["STUB_FIXTURES"], proj + ".json")).read())
else:
    sys.exit(22)
'''
STUB_SYSTEMCTL = r'''#!/usr/bin/env python3
import os, sys
a = sys.argv[1:]
log = open(os.environ["STUB_LOG"], "a"); log.write("systemctl " + " ".join(a) + "\n")
if a[0] == "restart":
    n = int(open(os.environ["STUB_STATE"] + "/neustarts").read() or 0) + 1 if os.path.exists(os.environ["STUB_STATE"] + "/neustarts") else 1
    open(os.environ["STUB_STATE"] + "/neustarts", "w").write(str(n))
    cfg = os.path.join(os.environ["MC_DIR"], "plugins", "Geyser-Spigot", "config.yml")
    if n == 1 and not os.environ.get("STUB_KEINE_CONFIG"):
        os.makedirs(os.path.dirname(cfg), exist_ok=True)
        open(cfg, "w").write("bedrock:\n  port: 19132\nremote:\n  auth-type: online\n")
    if n >= 2 and not os.environ.get("STUB_KEIN_UDP"):
        open(os.environ["STUB_STATE"] + "/udp", "w").write("1")
'''
STUB_SS = r'''#!/usr/bin/env python3
import os, sys
a = " ".join(sys.argv[1:])
if "-Htn" in a:
    p = os.environ["STUB_STATE"] + "/spieler"
    n = int(open(p).read()) if os.path.exists(p) else 0
    if n:
        print("\n".join(["ESTAB 0 0 10.0.0.1:25565 1.2.3.4:5555"] * n))
elif "-Huln" in a:
    if os.path.exists(os.environ["STUB_STATE"] + "/udp"):
        print("UNCONN 0 0 *:19132 *:*")
'''
STUB_UFW = r'''#!/usr/bin/env python3
import os, sys
log = open(os.environ["STUB_LOG"], "a"); log.write("ufw " + " ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "status":
    print("Status: active")
'''


class TestMcCrossplay(unittest.TestCase):
    def setUp(self):
        if os.getuid() != 0:
            self.skipTest("Skript verlangt root")
        self.t = Path(tempfile.mkdtemp())
        self.mc, self.bin, self.fix, self.state = (self.t / n for n in ("mc", "bin", "fix", "state"))
        for d in (self.mc / "plugins", self.bin, self.fix, self.state):
            d.mkdir(parents=True)
        self.log = self.t / "log.txt"
        self.log.write_text("")
        for name, code in (("curl", STUB_CURL), ("systemctl", STUB_SYSTEMCTL), ("ss", STUB_SS), ("ufw", STUB_UFW)):
            p = self.bin / name
            p.write_text(code)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)
        self.env_datei = self.t / "klaus.env"
        self.env_datei.write_text("TELEGRAM_TOKEN=geheim123\nTELEGRAM_NUTZER=42\nANDERES=x\n")
        self.sha = {}
        for proj, name in (("geyser", "Geyser-Spigot.jar"), ("floodgate", "floodgate-spigot.jar")):
            jar = self.fix / f"{proj}.jar"
            with zipfile.ZipFile(jar, "w") as z:
                z.writestr("plugin.yml", f"name: {proj}\n")
                z.writestr("data.bin", os.urandom(150_000))      # > 100 KB, nicht komprimierbar
            self.sha[proj] = hashlib.sha256(jar.read_bytes()).hexdigest()
            self.json(proj, name, self.sha[proj])

    def json(self, proj, name, sha):
        (self.fix / f"{proj}.json").write_text(json.dumps({"downloads": {"spigot": {"name": name, "sha256": sha}}}))

    def lauf(self, **extra):
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "MC_DIR": str(self.mc), "KLAUS_ENV": str(self.env_datei),
               "STUB_LOG": str(self.log), "STUB_FIXTURES": str(self.fix), "STUB_STATE": str(self.state), "MC_WARTE_MAX": "0", "MC_START_MAX": "6",
               "GEYSER_API": "https://download.example/v2/projects", "TG_API": "https://api.telegram.org", **extra}
        return subprocess.run(["bash", str(SKRIPT)], env=env, capture_output=True, text=True, timeout=120)

    def protokoll(self):
        return self.log.read_text()

    def test_syntax(self):
        self.assertEqual(subprocess.run(["bash", "-n", str(SKRIPT)]).returncode, 0)

    def test_erfolgsweg_installiert_prueft_konfiguriert_und_meldet(self):
        r = self.lauf()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(hashlib.sha256((self.mc / "plugins/Geyser-Spigot.jar").read_bytes()).hexdigest(), self.sha["geyser"])
        self.assertTrue((self.mc / "plugins/floodgate-spigot.jar").exists())
        cfg = (self.mc / "plugins/Geyser-Spigot/config.yml").read_text()
        self.assertIn("auth-type: floodgate", cfg)
        self.assertIn("port: 19132", cfg)                                  # Rest der Config unveraendert
        log = self.protokoll()
        self.assertIn("ufw allow 19132/udp", log)
        self.assertEqual(log.count("systemctl restart minecraft"), 2)
        self.assertIn("TELEGRAM ✅ Minecraft-Crossplay ist an.", log)
        self.assertNotIn("geheim123", r.stdout + r.stderr)   # Token wird vom Skript nie ausgegeben (das Stub-Protokoll zeigt nur die Aufruf-URL)

    def test_falsche_pruefsumme_bricht_ab_ohne_aenderung(self):
        self.json("geyser", "Geyser-Spigot.jar", "0" * 64)
        r = self.lauf()
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(list((self.mc / "plugins").iterdir()), [])
        self.assertNotIn("systemctl restart", self.protokoll())
        self.assertIn("❌", self.protokoll())

    def test_spieler_online_wartet_nicht_endlos_und_aendert_nichts(self):
        (self.state / "spieler").write_text("2")
        r = self.lauf()
        self.assertEqual(r.returncode, 0)
        self.assertEqual(list((self.mc / "plugins").iterdir()), [])
        self.assertNotIn("systemctl restart", self.protokoll())
        self.assertIn("Spieler online", self.protokoll())

    def test_rollback_wenn_der_port_nicht_aufgeht_alte_dateien_kommen_zurueck(self):
        (self.mc / "plugins/Geyser-Spigot.jar").write_bytes(b"ALT-GEYSER")
        (self.mc / "plugins/Geyser-Old.jar").write_bytes(b"ALT-ANDERER-NAME")
        r = self.lauf(STUB_KEIN_UDP="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual((self.mc / "plugins/Geyser-Spigot.jar").read_bytes(), b"ALT-GEYSER")
        self.assertEqual((self.mc / "plugins/Geyser-Old.jar").read_bytes(), b"ALT-ANDERER-NAME")
        self.assertFalse((self.mc / "plugins/floodgate-spigot.jar").exists())      # frisch installiert -> wieder entfernt
        self.assertIn("❌", self.protokoll())
        self.assertGreaterEqual(self.protokoll().count("systemctl restart minecraft"), 3)   # inkl. Neustart beim Rollback

    def test_keine_config_nach_start_fuehrt_zum_rollback(self):
        r = self.lauf(STUB_KEINE_CONFIG="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse((self.mc / "plugins/Geyser-Spigot.jar").exists())

    def test_wiederholung_aktualisiert_und_bleibt_funktionsfaehig(self):
        self.assertEqual(self.lauf().returncode, 0)
        (self.state / "neustarts").write_text("0")
        (self.state / "udp").unlink()
        cfg = self.mc / "plugins/Geyser-Spigot/config.yml"
        cfg.write_text("remote:\n  auth-type: online\n")                     # existiert schon -> wird direkt angepasst
        r = self.lauf()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("auth-type: floodgate", cfg.read_text())

    def test_ohne_minecraft_ordner_klare_meldung(self):
        r = self.lauf(MC_DIR=str(self.t / "gibtsnicht"))
        self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()

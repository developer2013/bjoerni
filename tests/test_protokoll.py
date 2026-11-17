"""Tests für protokoll.sh – Protokolle einsammeln, ohne Proxmox, Scanner und NAS.

Alle Programme, die es auf dem Mac nicht gibt (pct, journalctl, systemctl,
scan2nas, scanimage, timeout …), werden durch kleine Attrappen ersetzt.
`pct exec` führt den Container-Teil dabei einfach lokal aus – so wird auch
die Übertragung der Funktionen per `declare -f` mitgetestet.

Aufruf im Projektordner:
    python3 -m unittest discover -s tests -v
"""
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

PROJEKT = Path(__file__).resolve().parents[1]
SKRIPT = PROJEKT / "protokoll.sh"

GEHEIM_NAS = "Ge$heim!123"
GEHEIM_CT = "Root pw"

ATTRAPPEN = {
    # Auf dem Mac gibt es kein timeout – die Attrappe lässt das Zeitlimit weg.
    "timeout": 'shift\nexec "$@"',
    "scan2nas": """case "$*" in
  --version) echo "scan2nas 1.0.0" ;;
  *scannen*) echo "TESTSCAN: $*" ;;
  test)      echo "FEHLER: Scanner antwortet nicht"; exit 1 ;;
  status)    echo "Zustand: Idle" ;;
esac""",
    "journalctl": 'echo "JOURNAL $*"\necho "password=imjournal"',
    "systemctl": 'echo "SYSTEMCTL $*"',
    "scanimage": "echo \"device \\`airscan:e0:Canon TR8550' is a eSCL scanner\"",
    "curl": 'echo "<pwg:State>Idle</pwg:State> $*"',
    "findmnt": 'echo "FINDMNT $*"',
    "pveversion": 'echo "pve-manager/9.2.2"',
    "dmesg": 'echo "CIFS: VFS: Send error in SessSetup = -13"',
    "mountpoint": "exit 1",
}

PCT = """case "$1" in
  list)   printf 'VMID       Status     Lock         Name\\n107        running                 scanner\\n' ;;
  status) echo "status: ${FAKE_CT_STATUS:-running}" ;;
  config) printf 'hostname: scanner\\nmp0: /mnt/scan2nas,mp=/mnt/nas\\n' ;;
  exec)   echo "pct exec $2" >> "$FAKE_LOG"; shift 3; exec "$@" ;;
esac"""


def attrappe(ordner: Path, name: str, inhalt: str) -> None:
    datei = ordner / name
    datei.write_text("#!/bin/sh\n" + inhalt + "\n")
    datei.chmod(0o755)


def bash(befehle: str, eingabe: str = "") -> subprocess.CompletedProcess:
    """Lädt protokoll.sh (ohne main auszuführen) und führt danach `befehle` aus.
    Nur die timeout-Attrappe kommt in den PATH (den Befehl gibt es auf dem Mac nicht)."""
    with tempfile.TemporaryDirectory() as tmp:
        attrappe(Path(tmp), "timeout", ATTRAPPEN["timeout"])
        env = dict(os.environ, SCAN2NAS_NUR_LADEN="1", PATH=tmp + os.pathsep + os.environ["PATH"])
        return subprocess.run(["bash", "-c", f'source "{SKRIPT}"; {befehle}'], input=eingabe,
                              capture_output=True, text=True, env=env)


class BausteineTest(unittest.TestCase):
    def test_laden_startet_nichts(self):
        erg = bash("echo geladen")
        self.assertEqual(erg.returncode, 0, erg.stderr)
        self.assertEqual(erg.stdout.strip(), "geladen")

    def test_schwaerzen(self):
        eingabe = "\n".join([
            "NAS_PASSWORT=Ge\\$heim\\!123",
            "  export GITHUB_TOKEN=ghp_abc",
            "password=smbgeheim",
            "CT_PASSWORT='Root pw'",
            'SCANNER_IP="192.168.100.30"',
            "NAS_BENUTZER=scanner",
            "Nov 17 sshd[1]: Accepted publickey for root",
        ])
        erg = bash("schwaerzen", eingabe)
        self.assertEqual(erg.returncode, 0, erg.stderr)
        for geheim in ("heim", "ghp_abc", "smbgeheim", "Root pw"):
            self.assertNotIn(geheim, erg.stdout)
        self.assertEqual(erg.stdout.count("***geschwärzt***"), 4)
        self.assertIn('SCANNER_IP="192.168.100.30"', erg.stdout)
        self.assertIn("NAS_BENUTZER=scanner", erg.stdout)
        self.assertIn("Accepted publickey", erg.stdout)

    def test_einstellung(self):
        with tempfile.TemporaryDirectory() as tmp:
            datei = Path(tmp) / "scan2nas.conf"
            datei.write_text('# Kommentar\nSCANNER_IP="1.2.3.4"\nexport NAS_ORDNER=\'/mnt/nas/A B\'\n'
                             "MODUS=grau   # Kommentar\nSCANNER_IP=\"5.6.7.8\"\n")
            erg = bash(f'einstellung SCANNER_IP x "{datei}"; echo; einstellung NAS_ORDNER x "{datei}"; echo; '
                       f'einstellung MODUS x "{datei}"; echo; einstellung FEHLT std "{datei}"; echo; '
                       f'einstellung SCANNER_IP std /gibt/es/nicht')
            self.assertEqual(erg.returncode, 0, erg.stderr)
            self.assertEqual(erg.stdout.splitlines(), ["5.6.7.8", "/mnt/nas/A B", "grau", "std", "std"])

    def test_abschnitt_meldet_fehler_und_zeitlimit(self):
        erg = bash("abschnitt Gut 5 echo hallo; abschnitt Kaputt 5 sh -c 'exit 3'; "
                   "abschnitt Haengt 7 sh -c 'exit 124'; echo weiter")
        self.assertEqual(erg.returncode, 0, erg.stderr)
        self.assertIn("━━━ Gut ━━━", erg.stdout)
        self.assertNotIn("⚠ Gut", erg.stdout)
        self.assertIn("⚠ Kaputt: Exit-Code 3", erg.stdout)
        self.assertIn("⚠ Haengt: nach 7 Sekunden abgebrochen", erg.stdout)
        self.assertTrue(erg.stdout.rstrip().endswith("weiter"))

    def test_abschnitt_ohne_pipefail(self):
        """Im Container läuft alles per `bash -c` – dort gilt kein pipefail."""
        erg = bash("set +o pipefail; abschnitt Kaputt 5 sh -c 'exit 3'")
        self.assertIn("⚠ Kaputt: Exit-Code 3", erg.stdout)


class DurchlaufTest(unittest.TestCase):
    """Kompletter Lauf von protokoll.sh mit Attrappen."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.bin = self.tmp / "bin"
        self.pct_bin = self.tmp / "pct-bin"
        self.bin.mkdir()
        self.pct_bin.mkdir()
        for name, inhalt in ATTRAPPEN.items():
            attrappe(self.bin, name, inhalt)
        attrappe(self.pct_bin, "pct", PCT)

        (self.tmp / "mnt").mkdir()
        (self.tmp / "nas" / "Scans").mkdir(parents=True)
        (self.tmp / "ws").mkdir()
        (self.tmp / "ws" / "Scan_wartet.pdf").write_text("pdf")
        self.ausgabe = self.tmp / "ausgabe"
        self.log = self.tmp / "pct.log"

        self.host_konfig = self.tmp / "proxmox.conf"
        self.host_konfig.write_text(
            "CT_ID=''\nCT_NAME=scanner\nSCANNER_IP=192.168.100.30\n"
            "NAS_PASSWORT=Ge\\$heim\\!123\nCT_PASSWORT=Root\\ pw\n"
            f"HOST_MOUNTPUNKT={self.tmp / 'mnt'}\n")
        self.ct_konfig = self.tmp / "scan2nas.conf"
        self.ct_konfig.write_text(
            f'SCANNER_IP="192.168.100.30"\nNAS_ORDNER="{self.tmp / "nas" / "Scans"}"\n'
            f'WARTESCHLANGE="{self.tmp / "ws"}"\n')

    def tearDown(self):
        self._tmp.cleanup()

    def starten(self, mit_pct: bool = True, **umgebung: str) -> subprocess.CompletedProcess:
        pfad = [str(self.bin), os.environ["PATH"]]
        if mit_pct:
            pfad.insert(0, str(self.pct_bin))
        env = dict(os.environ, PATH=os.pathsep.join(pfad), FAKE_LOG=str(self.log),
                   SCAN2NAS_HOST_KONFIG=str(self.host_konfig),
                   SCAN2NAS_CT_KONFIG=str(self.ct_konfig),
                   SCAN2NAS_PROTOKOLL_ORDNER=str(self.ausgabe),
                   SCAN2NAS_TESTSCAN="nein")
        env.pop("SCAN2NAS_CT", None)
        env.update(umgebung)
        erg = subprocess.run(["bash", str(SKRIPT)], capture_output=True, text=True, env=env,
                             stdin=subprocess.DEVNULL, timeout=60)
        self.assertEqual(erg.returncode, 0, erg.stderr)
        return erg

    def protokoll(self) -> str:
        dateien = list(self.ausgabe.glob("scan2nas-protokoll-*.txt"))
        self.assertEqual(len(dateien), 1, dateien)
        self.assertEqual(stat.S_IMODE(dateien[0].stat().st_mode), 0o600, "nur für root lesbar")
        return dateien[0].read_text()

    def test_auf_dem_host(self):
        erg = self.starten()
        text = self.protokoll()
        # Host-Teil
        self.assertIn("pve-manager/9.2.2", text)
        self.assertIn("SessSetup = -13", text)
        self.assertIn("Container 107", text, "per Name 'scanner' gefunden, weil CT_ID leer ist")
        self.assertEqual(self.log.read_text().strip(), "pct exec 107")
        # Container-Teil (lief über pct exec)
        self.assertIn("Im Container", text)
        self.assertIn("FEHLER: Scanner antwortet nicht", text)
        self.assertIn("⚠ Selbsttest (scan2nas test): Exit-Code 1", text)
        self.assertIn("Zustand: Idle", text)
        self.assertIn("JOURNAL --no-pager -o short-iso -n 80 -u scanservjs", text)
        self.assertIn("http://192.168.100.30/eSCL/ScannerStatus", text)
        self.assertIn("airscan:e0:Canon TR8550", text)
        self.assertIn("1 Datei(en) warten", text)
        self.assertNotIn("TESTSCAN", text)
        # Bildschirm = Datei, dazu die Zusammenfassung
        self.assertIn("FEHLER: Scanner antwortet nicht", erg.stdout)
        self.assertIn("Auffällig", erg.stderr)
        self.assertIn("Selbsttest", erg.stderr)
        self.assertIn("scp root@", erg.stdout, "NAS ist nicht eingehängt, also kein cp-Hinweis")

    def test_keine_geheimnisse(self):
        erg = self.starten()
        alles = self.protokoll() + erg.stdout + erg.stderr
        for geheim in ("heim!", "Root", "imjournal"):
            self.assertNotIn(geheim, alles)
        self.assertIn("NAS_PASSWORT= ***geschwärzt***", alles)
        self.assertIn("SCANNER_IP=192.168.100.30", alles, "harmlose Einstellungen bleiben lesbar")

    def test_testscan_auf_wunsch(self):
        self.starten(SCAN2NAS_TESTSCAN="ja")
        self.assertIn("TESTSCAN: -v scannen -q glas --ohne-ocr", self.protokoll())

    def test_container_id_vorgeben(self):
        self.starten(SCAN2NAS_CT="123")
        self.assertIn("Container 123", self.protokoll())
        self.assertEqual(self.log.read_text().strip(), "pct exec 123")

    def test_container_laeuft_nicht(self):
        erg = self.starten(FAKE_CT_STATUS="stopped")
        text = self.protokoll()
        self.assertIn("läuft nicht", text)
        self.assertIn("pct start 107", text)
        self.assertNotIn("Im Container", text)
        self.assertFalse(self.log.exists(), "kein pct exec")
        self.assertIn("läuft nicht", erg.stderr)

    def test_direkt_im_container(self):
        self.starten(mit_pct=False)
        text = self.protokoll()
        self.assertIn("Im Container", text)
        self.assertIn("Zustand: Idle", text)
        self.assertNotIn("Proxmox-Version", text)


if __name__ == "__main__":
    unittest.main()

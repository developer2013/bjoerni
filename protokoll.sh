#!/usr/bin/env bash
# =====================================================================
#  scan2nas – Protokolle einsammeln, wenn etwas nicht klappt
#
#  In der Shell des Proxmox-Hosts als root:
#
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/developer2013/bjoerni/main/protokoll.sh)"
#
#  Das Skript …
#    1. prüft auf dem Host das NAS, den NAS-Wächter und den Container,
#    2. holt aus dem Container Selbsttest, Dienste und die Protokolle
#       von scan2nas, scanservjs (Weboberfläche) und SSH (iPhone),
#    3. macht auf Wunsch einen Testscan mit allen Details,
#    4. speichert alles in /root/scan2nas-protokoll-<Datum>.txt.
#
#  Es verändert nichts (nur der Testscan legt ein PDF aufs NAS).
#  Passwörter und Tokens werden geschwärzt. Läuft auch direkt im Container.
#
#  Optionale Umgebungsvariablen:
#    SCAN2NAS_CT=107          Container-ID (sonst automatisch gesucht)
#    SCAN2NAS_TESTSCAN=ja     Testscan ohne Rückfrage (nein = keiner)
#    SCAN2NAS_ZEILEN=80       so viele Zeilen je Protokoll
# =====================================================================
set -euo pipefail

HOST_KONFIG="${SCAN2NAS_HOST_KONFIG:-/root/.scan2nas/proxmox.conf}"
CT_KONFIG="${SCAN2NAS_CT_KONFIG:-/etc/scan2nas/scan2nas.conf}"
AUSGABE_ORDNER="${SCAN2NAS_PROTOKOLL_ORDNER:-/root}"
ZEILEN="${SCAN2NAS_ZEILEN:-80}"

info()   { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()     { printf '\033[1;32m ✔ \033[0m %s\n' "$*"; }
warn()   { printf '\033[1;33m ! \033[0m %s\n' "$*" >&2; }
fehler() { printf '\033[1;31m ✘ \033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------
#  Bausteine, die auf dem Host UND im Container laufen.
#  Sie werden per `declare -f` in den Container übertragen, dürfen also
#  nur einander und normale Programme benutzen.
# ---------------------------------------------------------------------

# Schwärzt die Werte von Einstellungen, die nach Geheimnis klingen
# (NAS_PASSWORT='…', password=…, GITHUB_TOKEN=…). Liest stdin, schreibt stdout.
schwaerzen() {
  awk '{
    klein = tolower($0)
    if (match(klein, /^[ \t]*(export[ \t]+)?[a-z0-9_]*(pass|token|secret|geheim|api_?key)[a-z0-9_]*[ \t]*[=:]/)) {
      print substr($0, 1, RLENGTH) " ***geschwärzt***"
      next
    }
    print
  }'
}

# Liest eine Einstellung im Format NAME="wert" aus einer Datei, ohne sie auszuführen.
#   einstellung NAME STANDARDWERT DATEI
einstellung() {
  local wert
  wert="$(awk -v n="$1" '
    { sub(/^[ \t]*(export[ \t]+)?/, "") }
    index($0, n "=") == 1 {
      w = substr($0, length(n) + 2)
      q = substr(w, 1, 1)
      if (q == "\"" || q == "\047") {
        w = substr(w, 2); e = index(w, q); if (e) w = substr(w, 1, e - 1)
      } else {
        sub(/[ \t]*#.*/, "", w); sub(/[ \t]+$/, "", w)
      }
      wert = w
    }
    END { printf "%s", wert }' "$3" 2>/dev/null)" || wert=""
  printf '%s' "${wert:-$2}"
}

# Überschrift ausgeben und den Befehl mit Zeitlimit ausführen. Geht er schief,
# landet eine Zeile mit „⚠“ im Protokoll. Das Skript macht trotzdem weiter.
#   abschnitt TITEL SEKUNDEN BEFEHL [ARGUMENTE …]
abschnitt() {
  local titel="$1" sekunden="$2" code
  shift 2
  printf '\n━━━ %s ━━━\n$ %s\n' "${titel}" "$*"
  # PIPESTATUS statt $?: im Container (bash -c) gilt kein pipefail, dort wäre
  # $? immer der Exit-Code von schwaerzen.
  if timeout "$sekunden" "$@" </dev/null 2>&1 | schwaerzen; then
    code="${PIPESTATUS[0]}"
  else
    code="${PIPESTATUS[0]}"
  fi
  if [[ $code -eq 0 ]]; then
    return 0
  elif [[ $code -eq 124 ]]; then
    printf '⚠ %s: nach %s Sekunden abgebrochen – hängt hier etwas?\n' "${titel}" "$sekunden"
  else
    printf '⚠ %s: Exit-Code %s\n' "${titel}" "$code"
  fi
}

# Alles, was im Container nachgesehen wird.
#   container_teil ZEILEN KONFIGDATEI TESTSCAN(ja|nein)
container_teil() {
  local zeilen="$1" konfig="$2" testscan="$3" ip escl nas warteschlange
  # `pct exec` bringt /usr/local/bin nicht im PATH mit (dort liegt scan2nas)
  PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin"
  export PATH LANG=C.UTF-8 LC_ALL=C.UTF-8

  ip="$(einstellung SCANNER_IP "" "$konfig")"
  escl="$(einstellung ESCL_URL "" "$konfig")"
  if [[ -z $escl && -n $ip ]]; then escl="http://$ip/eSCL"; fi
  nas="$(einstellung NAS_ORDNER /mnt/nas/Scans "$konfig")"
  warteschlange="$(einstellung WARTESCHLANGE /var/lib/scan2nas/warteschlange "$konfig")"

  printf '\n\n══════ Im Container (%s) ══════\n' "$(hostname 2>/dev/null || echo '?')"
  abschnitt "scan2nas-Version" 10 scan2nas --version
  abschnitt "Selbsttest (scan2nas test)" 90 scan2nas test
  abschnitt "Scannerstatus (scan2nas status)" 30 scan2nas status
  abschnitt "Dienste" 15 systemctl --no-pager -n 0 status scan2nas scanservjs ssh
  abschnitt "Protokoll scan2nas (Hintergrunddienst)" 20 \
    journalctl --no-pager -o short-iso -n "$zeilen" -u scan2nas
  abschnitt "Protokoll scanservjs (Weboberfläche)" 20 \
    journalctl --no-pager -o short-iso -n "$zeilen" -u scanservjs
  abschnitt "Protokoll SSH (iPhone-Kurzbefehl)" 20 \
    journalctl --no-pager -o short-iso -n 20 -u ssh
  abschnitt "Warnungen und Fehler seit dem Start" 20 \
    journalctl --no-pager -o short-iso -b -p warning -n 40
  if [[ -n $escl ]]; then
    abschnitt "Scanner direkt fragen (eSCL)" 20 curl -sS -m 15 "$escl/ScannerStatus"
  else
    printf '\n⚠ Scanner direkt fragen (eSCL): SCANNER_IP fehlt in %s\n' "${konfig}"
  fi
  abschnitt "SANE-Geräte (scanimage -L)" 60 scanimage -L
  abschnitt "NAS im Container ($nas)" 20 bash -c 'ls -ld "$1" && df -h "$1"' _ "$nas"
  abschnitt "Warteschlange ($warteschlange)" 20 bash -c \
    'echo "$(find "$1" -type f | wc -l) Datei(en) warten"; ls -laR "$1" | head -n 30' _ "$warteschlange"
  abschnitt "Speicherplatz im Container" 10 df -h /
  abschnitt "Einstellungen ($konfig)" 5 grep -vE '^[[:space:]]*(#|$)' "$konfig"
  abschnitt "SANE-Einstellungen (airscan.conf)" 5 grep -vE '^[[:space:]]*(#|$)' /etc/sane.d/airscan.conf
  abschnitt "Anbindung der Weboberfläche" 5 grep -c scan2nas /etc/scanservjs/config.local.js
  if [[ $testscan == ja ]]; then
    abschnitt "Testscan vom Vorlagenglas (ausführlich, ohne Texterkennung)" 240 \
      scan2nas -v scannen -q glas --ohne-ocr
  fi
}

# ---------------------------------------------------------------------
#  Nur auf dem Proxmox-Host
# ---------------------------------------------------------------------

# Liest eine Einstellung aus der gespeicherten proxmox.conf von einrichten.sh.
# Die Datei wird mit `source` gelesen (sie ist per printf %q gespeichert).
#   host_einstellung NAME STANDARDWERT
host_einstellung() {
  local wert=""
  if [[ -r $HOST_KONFIG ]]; then
    wert="$(_name="$1"; set +eu; source "$HOST_KONFIG" >/dev/null 2>&1; printf '%s' "${!_name:-}")" || wert=""
  fi
  printf '%s' "${wert:-$2}"
}

# Container-ID: SCAN2NAS_CT, sonst CT_ID aus proxmox.conf, sonst per Name (CT_NAME).
container_finden() {
  local id name
  id="${SCAN2NAS_CT:-$(host_einstellung CT_ID "")}"
  if [[ -z $id ]]; then
    name="$(host_einstellung CT_NAME scanner)"
    id="$(pct list 2>/dev/null | awk -v n="$name" 'NR > 1 && $NF == n {print $1; exit}')" || id=""
  fi
  printf '%s' "$id"
}

#   host_teil CONTAINER-ID TESTSCAN(ja|nein)
host_teil() {
  local ct="$1" testscan="$2" mp code
  mp="$(host_einstellung HOST_MOUNTPUNKT /mnt/scan2nas)"

  abschnitt "Proxmox-Version" 10 pveversion
  abschnitt "NAS auf dem Host ($mp)" 15 findmnt "$mp"
  abschnitt "NAS-Inhalt auf dem Host" 20 bash -c 'df -h "$1" && ls -la "$1"' _ "$mp"
  abschnitt "NAS-Wächter" 15 systemctl --no-pager -n 0 status scan2nas-nas-waechter.timer
  abschnitt "Meldungen des NAS-Wächters" 15 journalctl --no-pager -o short-iso -n 30 -t scan2nas
  abschnitt "Kernel-Meldungen zu SMB/NFS" 15 bash -c \
    "dmesg -T 2>&1 | grep -iE 'cifs|smb|nfs' | tail -n 30 || echo '(keine)'"
  abschnitt "Host-Einstellungen ($HOST_KONFIG)" 5 cat "$HOST_KONFIG"

  if [[ -z $ct ]]; then
    printf '\n⚠ Container: keinen scan2nas-Container gefunden – mit SCAN2NAS_CT=<ID> vorgeben\n'
    abschnitt "Alle Container" 15 pct list
    return 0
  fi
  abschnitt "Container $ct" 15 pct status "$ct"
  abschnitt "Container-Einstellungen" 15 pct config "$ct"
  if ! pct status "$ct" 2>/dev/null | grep -q running; then
    printf '\n⚠ Container %s läuft nicht – starten mit: pct start %s\n' "$ct" "$ct"
    return 0
  fi

  # Die Bausteine von oben werden als Text in den Container geschickt.
  # </dev/null: sonst richtet pct exec ein Terminal ein und bleibt unter timeout hängen.
  if timeout 900 pct exec "$ct" -- bash -c \
      "$(declare -f schwaerzen einstellung abschnitt container_teil); container_teil $(printf '%q ' "$ZEILEN" "$CT_KONFIG" "$testscan")" \
      </dev/null; then
    return 0
  else
    code=$?
  fi
  printf '\n⚠ Container %s: pct exec ist gescheitert (Exit-Code %s)\n' "$ct" "$code"
}

# ---------------------------------------------------------------------
#  Ablauf
# ---------------------------------------------------------------------
testscan_fragen() {
  local antwort=""
  {
    echo
    echo "Auf Wunsch mache ich zusätzlich einen Testscan vom Vorlagenglas."
    echo "Der zeigt die genaue Fehlermeldung. Klappt er, liegt danach ein PDF auf dem NAS."
  } >&2
  read -r -t 120 -p "Testscan machen? [j/N] " antwort || true
  case $antwort in
    j|J|ja|Ja|JA|y|Y) printf 'ja' ;;
    *)                printf 'nein' ;;
  esac
}

zusammenfassung() {
  local datei="$1" ort="$2" auffaellig mp
  echo
  auffaellig="$(grep '^⚠' "$datei" || true)"
  if [[ -n $auffaellig ]]; then
    warn "Auffällig (Details im Protokoll):"
    sed 's/^/   /' <<<"$auffaellig" >&2
  else
    ok "Nichts Auffälliges gefunden. Die Details stehen trotzdem im Protokoll."
  fi
  echo
  ok "Gespeichert in: $datei"
  if [[ $ort == host ]]; then
    mp="$(host_einstellung HOST_MOUNTPUNKT /mnt/scan2nas)"
    if mountpoint -q "$mp" 2>/dev/null; then
      echo "   Zum Weitergeben aufs NAS kopieren:  cp $datei $mp/"
      return 0
    fi
  fi
  echo "   Zum Weitergeben vom PC aus holen:   scp root@<IP>:$datei ."
}

main() {
  local ort ct="" testscan="${SCAN2NAS_TESTSCAN:-}" datei
  if [[ $EUID -ne 0 ]]; then warn "Nicht als root gestartet – manche Protokolle fehlen dann."; fi

  if command -v pct >/dev/null 2>&1; then
    ort=host
    ct="$(container_finden)"
  elif command -v scan2nas >/dev/null 2>&1 || [[ -x /usr/local/bin/scan2nas ]]; then
    ort=container
  else
    fehler "Hier gibt es weder Proxmox noch scan2nas. Bitte in der Shell des Proxmox-Hosts starten."
  fi

  if [[ -z $testscan && -t 0 && -t 1 ]]; then testscan="$(testscan_fragen)"; fi
  if [[ $testscan != ja ]]; then testscan=nein; fi

  mkdir -p "$AUSGABE_ORDNER"
  datei="$AUSGABE_ORDNER/scan2nas-protokoll-$(date +%Y%m%d-%H%M%S).txt"
  ( umask 077; : > "$datei" )   # nur für root lesbar: enthält IPs und Dateinamen

  info "Sammle Protokolle, das dauert 1–2 Minuten. Fenster offen lassen …"
  {
    printf 'scan2nas-Protokoll vom %s, erstellt auf %s\n' \
      "$(date '+%d.%m.%Y %H:%M:%S')" "$(hostname 2>/dev/null || echo '?')"
    if [[ $ort == host ]]; then
      host_teil "$ct" "$testscan"
    else
      container_teil "$ZEILEN" "$CT_KONFIG" "$testscan"
    fi
  } 2>&1 | tee -a "$datei"
  zusammenfassung "$datei" "$ort"
}

# Mit SCAN2NAS_NUR_LADEN=1 werden nur die Funktionen geladen (für die Tests).
if [[ ${SCAN2NAS_NUR_LADEN:-} != 1 ]]; then
  main "$@"
fi

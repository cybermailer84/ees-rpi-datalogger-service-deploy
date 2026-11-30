#!/usr/bin/env bash
#
#* @author     Christopher HAAS,MSc <christopher@itc-haas.at>
#* @copyright  2026 ITC-HAAS.at
#* @license    copyright by Christopher Haas,MSc
#* @version    1.0
#
# ees-backup.sh — sichert Geraetekonfiguration und Zaehlerskripte auf den
# FTP-Server.
#
# Exportiert die Konfiguration ueber den laufenden Dienst (dasselbe, was die
# app-tui als data_logger.config exportiert), sammelt die Skripte aller
# aktivierten Sensoren ein und laedt alles in das Verzeichnis des Geraetes:
#
#   <FTP_BASE_DIR>/rpi_<hostname>/
#       data_logger.config
#       adapter-pfade.txt        Originalpfad -> abgelegter Name
#       adapter/<skripte>
#       stand.txt                Softwarestand, Zeitpunkt, Anlass
#
# Fehlt das Verzeichnis, wird es angelegt. Lokal liegt dasselbe unter
# /var/lib/ees/geraetesicherung/ - auch dann, wenn der Upload scheitert.
#
# AUSFUEHRUNG: automatisch durch ees-update.sh
#   - nach jedem Update, vollstaendig
#   - bei jedem Timer-Lauf (alle 15 Minuten) mit --falls-geaendert: hochgeladen
#     wird nur, wenn sich Konfiguration, ein Zaehlerskript oder der
#     Softwarestand seit dem letzten erfolgreichen Upload geaendert hat - oder
#     wenn der letzte Upload gescheitert ist.
#
# Von Hand:
#
#   sudo ~/WORK/datalogger/ees-backup.sh            # jetzt sichern
#   sudo ~/WORK/datalogger/ees-backup.sh -n         # nur zeigen, was gesichert wuerde
#
# Optionen:
#   --falls-geaendert   nur bei Aenderung oder ausstehendem Upload, sonst still
#   --grund TEXT        Anlass, steht in stand.txt (z.B. "Update auf 2026.11.07+...")
#   -n                  Probelauf: lokal zusammenstellen und anzeigen, nicht hochladen
#
# Zugangsdaten: /etc/ees/backup.env (Mode 600, root) mit FTP_HOST, FTP_USER,
# FTP_PASS, optional FTP_BASE_DIR und USE_FTPS (Vorgabe 1). Siehe
# DOKUMENTATION.md 9.14.
#
# Exit-Codes:
#   0  gesichert, oder nichts zu tun
#   1  Upload gescheitert - wird beim naechsten Timer-Lauf erneut versucht
#   2  Konfiguration nicht verwendbar (Dienst aus, Werksvorgabe, unlesbar) -
#      es wurde nichts ueberschrieben
#   3  Zugangsdaten fehlen oder sind unvollstaendig
#   4  falscher Aufruf
#
set -uo pipefail

SERVICE_PORT="${EES_SERVICE_PORT:-8000}"
BACKUP_ENV="${EES_BACKUP_ENV:-/etc/ees/backup.env}"
STATE_DIR="${EES_STATE_DIR:-/var/lib/ees}"
WORKDIR="${EES_WORKDIR:-}"

LOKAL="$STATE_DIR/geraetesicherung"
# Fingerabdruck des lokal abgelegten und des zuletzt hochgeladenen Standes.
# Getrennt, damit ein Geraet ohne Zugangsdaten nicht alle 15 Minuten die
# lokale Sicherung neu auf die SD-Karte schreibt.
FP_LOKAL="$STATE_DIR/geraetesicherung.lokal"
FP_HOCHGELADEN="$STATE_DIR/geraetesicherung.hochgeladen"

# Werksvorgabe aus dtos::AppServiceConfigDto::default(). Eine Konfiguration mit
# dieser Kennung ist verloren gegangen - sie zu sichern hiesse, die letzte
# brauchbare Sicherung zu ueberschreiben.
WERKSVORGABE="rpi_bi_gs27_schule"

# Je Datei. Zusammen mit --retry ergibt das eine Obergrenze, auch wenn der
# Server Verbindungen annimmt und dann nichts mehr tut.
FTP_CONNECT_TIMEOUT="${EES_BACKUP_CONNECT_TIMEOUT:-20}"
FTP_MAX_TIME="${EES_BACKUP_MAX_TIME:-60}"
FTP_RETRY="${EES_BACKUP_RETRY:-2}"

FALLS_GEAENDERT=false
GRUND="von Hand"
PROBELAUF=false
while (( $# > 0 )); do
    case "$1" in
        --falls-geaendert) FALLS_GEAENDERT=true; GRUND="Aenderung erkannt" ;;
        --grund) shift; GRUND="${1:-}" ;;
        -n) PROBELAUF=true ;;
        -h|--help) sed -n '2,51p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unbekannte Option: $1" >&2; exit 4 ;;
    esac
    shift
done

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] Sicherung: $*"; }

# Im Modus --falls-geaendert laeuft das Skript alle 15 Minuten. Dann nur
# sprechen, wenn etwas passiert - sonst steht das Journal voll mit
# "unveraendert".
leise() { $FALLS_GEAENDERT || log "$@"; }

for tool in curl python3 sha256sum flock; do
    command -v "$tool" >/dev/null || { log "FEHLER: $tool ist nicht installiert."; exit 2; }
done

if [[ -z "$WORKDIR" ]]; then
    fallback_user="${SUDO_USER:-$(id -un)}"
    fallback_home="$(getent passwd "$fallback_user" | cut -d: -f6)"
    WORKDIR="${fallback_home:-/home/datalogger}/WORK/datalogger"
fi

# --- Nur eine Instanz -------------------------------------------------------
#
# Der Timer und ein Aufruf von Hand koennen sich ueberschneiden. Zwei Laeufe,
# die gleichzeitig dasselbe Verzeichnis neu aufbauen, wuerden sich gegenseitig
# die Dateien wegziehen.
mkdir -p "$STATE_DIR" 2>/dev/null
LOCK_FILE=/run/ees-backup.lock
[[ -w /run ]] || LOCK_FILE="$STATE_DIR/.backup.lock"
exec 8>"$LOCK_FILE" || { log "FEHLER: Sperrdatei $LOCK_FILE nicht anlegbar."; exit 2; }
if $FALLS_GEAENDERT; then
    flock -n 8 || exit 0                      # laeuft gerade - der naechste Lauf holt es nach
else
    flock -w 300 8 || { log "FEHLER: Eine andere Sicherung laeuft seit ueber 5 Minuten."; exit 1; }
fi

# --- Konfiguration holen ----------------------------------------------------

ROH="$(curl -fsS --max-time 15 "http://127.0.0.1:$SERVICE_PORT/config" 2>/dev/null)"
if [[ -z "$ROH" ]]; then
    leise "Dienst nicht erreichbar (Port $SERVICE_PORT) - nichts gesichert."
    exit 2
fi

VERSION="$(grep -ao '20[0-9][0-9]\.[0-9][0-9]\.[0-9][0-9]+[0-9a-f]\{7\}\(-dirty\)\?' \
    "$WORKDIR/app-service" 2>/dev/null | head -1)"
VERSION="${VERSION:-unbekannt}"

GERAET="${EES_HOSTNAME:-$(hostname -s)}"
GERAET="${GERAET//-/_}"          # rpi-ato6eak5 -> rpi_ato6eak5, wie bei OpenVPN

# --- Zusammenstellen --------------------------------------------------------
#
# In einem Python-Lauf: pruefen, Skripte finden, Fingerabdruck bilden und nur
# bei Abweichung neu in ein Arbeitsverzeichnis schreiben. Ausgabe auf stdout:
# Zeile 1 der Fingerabdruck, Zeile 2 "neu" oder "unveraendert".
NEU="$STATE_DIR/geraetesicherung.neu"
rm -rf "$NEU"

# Ohne --falls-geaendert wird immer neu zusammengestellt, damit stand.txt den
# Zeitpunkt und Anlass dieses Laufs traegt.
PY_ERR="$(mktemp "$STATE_DIR/.py-err.XXXXXX")"
ERGEBNIS="$(python3 - "$NEU" "$FP_LOKAL" "$VERSION" "$WERKSVORGABE" "$GERAET" "$GRUND" \
    "$($FALLS_GEAENDERT && echo pruefen || echo erzwingen)" <<'PYEOF' 3<<<"$ROH" 2>"$PY_ERR"
import hashlib, json, os, shlex, sys, time

neu, fp_lokal_datei, version, werksvorgabe, geraet, grund, modus = sys.argv[1:8]

try:
    cfg = json.load(os.fdopen(3))
except Exception as e:
    print("Konfiguration nicht lesbar: {}".format(e), file=sys.stderr)
    sys.exit(2)

if not isinstance(cfg, dict) or not cfg:
    print("Konfiguration leer", file=sys.stderr)
    sys.exit(2)
kennung = cfg.get("piDataLoggerId") or ""
if not kennung or kennung == werksvorgabe:
    print("Dienst meldet keine gueltige Geraetekennung ({!r}) - die Konfiguration "
          "ist vermutlich verloren gegangen".format(kennung), file=sys.stderr)
    sys.exit(2)

config_text = json.dumps(cfg, indent=2, ensure_ascii=False) + "\n"

# Nur aktivierte Sensoren. isEnabled gibt es auch je Adapter-Eintrag - gemeint
# ist der Sensor: adapter[] beschreibt, wohin gemeldet wird, nicht womit
# gemessen wird. Der Skriptpfad steht mal in valueCommand, mal in
# valueCommandArgs (dort ggf. mit Argumenten) - deshalb beide zerlegen und
# alles behalten, was als absoluter Pfad wirklich existiert.
#
# Systemverzeichnisse auslassen: In valueCommand steht oft der Interpreter
# (/bin/sh, /usr/bin/python3), und der kommt mit dem System.
SYSTEMPFADE = ("/bin/", "/sbin/", "/usr/", "/lib/", "/lib64/",
               "/etc/", "/proc/", "/sys/", "/dev/", "/run/")
pfade = []
for sensor in cfg.get("sensors") or []:
    if not isinstance(sensor, dict) or not sensor.get("isEnabled"):
        continue
    for feld in ("valueCommand", "valueCommandArgs"):
        wert = sensor.get(feld) or ""
        try:
            teile = shlex.split(wert)
        except ValueError:
            teile = wert.split()
        for teil in teile:
            if not teil.startswith("/") or teil.startswith(SYSTEMPFADE):
                continue
            if teil not in pfade:
                pfade.append(teil)

inhalte = []
fehlend = []
for pfad in pfade:
    # Ein Pfad, der nicht existiert, kann auch ein Argument sein (eine
    # Ausgabedatei etwa) - vermerken, aber nicht als Fehler werten.
    if not os.path.exists(pfad):
        fehlend.append("{} (existiert nicht)".format(pfad))
        continue
    if not os.path.isfile(pfad):
        continue
    try:
        with open(pfad, "rb") as f:
            inhalte.append((pfad, f.read()))
    except OSError as e:
        fehlend.append("{} ({})".format(pfad, e.strerror))

# Eindeutige Namen: gleiche Dateinamen aus verschiedenen Verzeichnissen
# wuerden sich sonst ueberschreiben.
namen = []
for pfad, _ in inhalte:
    basis = os.path.basename(pfad)
    name, n = basis, 1
    while name in namen:
        name = "{}_{}".format(basis, n)
        n += 1
    namen.append(name)

h = hashlib.sha256()
h.update(version.encode() + b"\0" + config_text.encode() + b"\0")
for (pfad, inhalt), name in zip(inhalte, namen):
    h.update(pfad.encode() + b"\0" + name.encode() + b"\0" + hashlib.sha256(inhalt).digest())
for f in fehlend:
    h.update(b"fehlt\0" + f.encode() + b"\0")
fp = h.hexdigest()

try:
    with open(fp_lokal_datei) as f:
        bisher = f.read().strip()
except OSError:
    bisher = ""

print(fp)
if modus == "pruefen" and fp == bisher and os.path.isfile(os.path.join(os.path.dirname(fp_lokal_datei),
                                                 "geraetesicherung", "data_logger.config")):
    print("unveraendert")
    sys.exit(0)

os.makedirs(os.path.join(neu, "adapter"), mode=0o700)
os.chmod(neu, 0o700)

def schreibe(pfad, daten, modus=0o600):
    with open(pfad, "wb") as f:
        f.write(daten)
    os.chmod(pfad, modus)

schreibe(os.path.join(neu, "data_logger.config"), config_text.encode())
for (pfad, inhalt), name in zip(inhalte, namen):
    schreibe(os.path.join(neu, "adapter", name), inhalt, 0o700)
schreibe(os.path.join(neu, "adapter-pfade.txt"),
         "".join("{} -> {}\n".format(p, n) for (p, _), n in zip(inhalte, namen)).encode())
stand = [
    "geraet:     {}".format(geraet),
    "kennung:    {}".format(kennung),
    "software:   {}".format(version),
    "gesichert:  {}".format(time.strftime("%Y-%m-%d %H:%M:%S %Z")),
    "anlass:     {}".format(grund),
    "skripte:    {}".format(len(inhalte)),
]
stand += ["fehlt:      {}".format(f) for f in fehlend]
schreibe(os.path.join(neu, "stand.txt"), ("\n".join(stand) + "\n").encode())

for f in fehlend:
    print("Skript nicht lesbar: " + f, file=sys.stderr)
print("neu")
PYEOF
)"
rc=$?
PY_MELDUNG="$(cat "$PY_ERR")"
rm -f "$PY_ERR"
if (( rc != 0 )); then
    rm -rf "$NEU"
    leise "${PY_MELDUNG:-Konfiguration nicht verwendbar}"
    leise "  nichts gesichert, vorhandene Sicherungen bleiben unveraendert."
    exit 2
fi
# Hinweise zu nicht lesbaren Skripten - nur, wenn neu zusammengestellt wurde.
[[ -n "$PY_MELDUNG" && "$(sed -n 2p <<<"$ERGEBNIS")" == "neu" ]] && log "$PY_MELDUNG"

FINGERABDRUCK="$(sed -n 1p <<<"$ERGEBNIS")"
ZUSTAND="$(sed -n 2p <<<"$ERGEBNIS")"

if [[ "$ZUSTAND" == "neu" ]]; then
    if $PROBELAUF; then
        log "Probelauf - zusammengestellt unter $NEU:"
        ( cd "$NEU" && find . -type f | sort | sed 's|^\./|    |' )
        sed 's/^/    /' "$NEU/stand.txt"
        exit 0
    fi
    # Erst vollstaendig zusammenstellen, dann austauschen: Eine halb
    # geschriebene lokale Sicherung waere schlimmer als die vorherige.
    rm -rf "$LOKAL.alt"
    [[ -d "$LOKAL" ]] && mv "$LOKAL" "$LOKAL.alt"
    mv "$NEU" "$LOKAL" && rm -rf "$LOKAL.alt"
    printf '%s\n' "$FINGERABDRUCK" > "$FP_LOKAL"
    log "lokal abgelegt: $LOKAL ($(find "$LOKAL/adapter" -type f | wc -l) Skript(e))"
elif $PROBELAUF; then
    log "Probelauf - unveraendert gegenueber $LOKAL"
    exit 0
fi

# --- Muss hochgeladen werden? -----------------------------------------------

HOCHGELADEN="$(cat "$FP_HOCHGELADEN" 2>/dev/null)"
if $FALLS_GEAENDERT && [[ "$FINGERABDRUCK" == "$HOCHGELADEN" ]]; then
    exit 0
fi

# --- Zugangsdaten -----------------------------------------------------------

if [[ ! -r "$BACKUP_ENV" ]]; then
    # Bei --falls-geaendert nur melden, wenn sich lokal etwas geaendert hat -
    # sonst alle 15 Minuten dieselbe Zeile.
    if ! $FALLS_GEAENDERT || [[ "$ZUSTAND" == "neu" ]]; then
        log "FEHLER: $BACKUP_ENV fehlt - nur lokal gesichert, nicht hochgeladen."
        log "  Anlegen mit FTP_HOST, FTP_USER, FTP_PASS (Mode 600, root), z.B. ueber"
        log "  sudo $WORKDIR/ees-doctor.sh -e zugang.env"
    fi
    exit 3
fi

FTP_HOST="" FTP_USER="" FTP_PASS="" FTP_BASE_DIR="" USE_FTPS=1
# shellcheck disable=SC1090
. "$BACKUP_ENV"

if [[ -z "$FTP_HOST" || -z "$FTP_USER" || -z "$FTP_PASS" ]]; then
    if ! $FALLS_GEAENDERT || [[ "$ZUSTAND" == "neu" ]]; then
        log "FEHLER: $BACKUP_ENV unvollstaendig (FTP_HOST, FTP_USER, FTP_PASS)."
    fi
    exit 3
fi

# --- Hochladen --------------------------------------------------------------

FERN="${FTP_BASE_DIR:-}"
FERN="${FERN#/}"
FERN="${FERN%/}"
FERN="${FERN:+$FERN/}$GERAET"

url_teil() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1"; }
FERN_URL="ftp://$FTP_HOST/$(url_teil "$FERN" | sed 's|%2F|/|g')"

# Zugangsdaten ueber eine Konfigurationsdatei statt auf der Kommandozeile: Die
# Argumente eines laufenden Prozesses kann jeder Benutzer des Geraetes lesen.
CURL_CONF="$(mktemp "$STATE_DIR/.curl.XXXXXX")"
ERR="$(mktemp "$STATE_DIR/.curl-err.XXXXXX")"
trap 'rm -f "$CURL_CONF" "$ERR"' EXIT
chmod 600 "$CURL_CONF"
esc() { local s="${1//\\/\\\\}"; printf '%s' "${s//\"/\\\"}"; }
{
    printf 'user = "%s:%s"\n' "$(esc "$FTP_USER")" "$(esc "$FTP_PASS")"
    printf 'silent\nshow-error\nfail\n'
    printf 'connect-timeout = %s\nmax-time = %s\n' "$FTP_CONNECT_TIMEOUT" "$FTP_MAX_TIME"
    printf 'retry = %s\nretry-delay = 5\n' "$FTP_RETRY"
    [[ "${USE_FTPS:-1}" == "1" ]] && printf 'ssl-reqd\n'
    [[ -n "${EES_BACKUP_CURL_CACERT:-}" ]] && printf 'cacert = "%s"\n' "$(esc "$EES_BACKUP_CURL_CACERT")"
} > "$CURL_CONF"

ftp() { curl -K "$CURL_CONF" "$@"; }

hochladen() { # $1 lokale Datei, $2 Pfad unterhalb des Geraeteverzeichnisses
    ftp --ftp-create-dirs --upload-file "$1" "$FERN_URL/$(url_teil "$2" | sed 's|%2F|/|g')"
}

log "lade hoch nach ftp://$FTP_HOST/$FERN/ (Anlass: $GRUND)"

fehler=""
# Reihenfolge: Skripte zuerst, stand.txt zuletzt. Ein abgebrochener Upload ist
# daran zu erkennen, dass stand.txt nicht zum Rest passt.
while IFS= read -r -d '' datei; do
    name="${datei#"$LOKAL/"}"
    hochladen "$datei" "$name" 2>"$ERR" \
        || { fehler="$name: $(tail -1 "$ERR")"; break; }
done < <(find "$LOKAL/adapter" -type f -print0 | sort -z)

if [[ -z "$fehler" ]]; then
    for name in adapter-pfade.txt data_logger.config stand.txt; do
        hochladen "$LOKAL/$name" "$name" 2>"$ERR" \
            || { fehler="$name: $(tail -1 "$ERR")"; break; }
    done
fi

if [[ -n "$fehler" ]]; then
    log "FEHLER: Upload gescheitert ($fehler) - naechster Versuch beim naechsten Timer-Lauf."
    exit 1
fi

# --- Veraltete Skripte entfernen --------------------------------------------
#
# Ein Skript, das in der Konfiguration nicht mehr vorkommt, soll nicht als
# vermeintlich aktuell im Sicherungsverzeichnis liegen bleiben. Massgeblich ist
# adapter-pfade.txt; entfernt wird nur in adapter/ dieses Geraetes. Scheitert
# das, ist die Sicherung trotzdem vollstaendig - deshalb nur ein Hinweis.
aktuell="$(find "$LOKAL/adapter" -type f -printf '%f\n' | sort)"
if fern_liste="$(ftp --list-only "$FERN_URL/adapter/" 2>/dev/null)"; then
    while IFS= read -r alt; do
        alt="${alt%$'\r'}"
        [[ -n "$alt" && "$alt" != "." && "$alt" != ".." ]] || continue
        grep -qxF -- "$alt" <<<"$aktuell" && continue
        if ftp -Q "DELE $FERN/adapter/$alt" "$FERN_URL/" -o /dev/null 2>/dev/null; then
            log "  veraltetes Skript entfernt: adapter/$alt"
        else
            log "  Hinweis: veraltetes Skript adapter/$alt nicht entfernbar"
        fi
    done <<<"$fern_liste"
fi

printf '%s\n' "$FINGERABDRUCK" > "$FP_HOCHGELADEN"
log "hochgeladen: data_logger.config, $(find "$LOKAL/adapter" -type f | wc -l) Skript(e), stand.txt"
exit 0

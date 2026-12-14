#!/usr/bin/env bash
# install_iomanager.sh
# Main functions:
# - api/get_release_json/pick_deb_from_release: Select correct GitHub release asset (.deb arm64) and download URL
# - need_root/need_tools: Ensure prerequisites (root, curl, jq)
# - installed_version/get_port/wait_port/wait_health: Post-install checks and health verification
# - cgroup_escape: If started from within iomanager.service, re-run inside a separate systemd scope so stopping iomanager won't kill the updater

set -euo pipefail
umask 022

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery


APP_NAME="iomanager"
REPO="${REPO:-ehive-dev/iomanager-releases}"  # per --repo überschreibbar
CHANNEL="stable"    # stable | pre
TAG="${TAG:-}"      # vX.Y.Z (mit v)
ARCH_REQ="arm64"

# ---------- CLI-Args ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --pre) CHANNEL="pre"; shift ;;
    --stable) CHANNEL="stable"; shift ;;
    --tag) TAG="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: sudo $0 [--pre|--stable] [--tag vX.Y.Z] [--repo owner/repo]"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

# ---------- Helpers ----------
info(){ printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok(){   printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
warn(){ printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err(){  printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; }

need_root(){
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    err "Bitte als root ausführen (sudo)."
    exit 1
  fi
}

need_tools(){
  command -v curl >/dev/null || { ehive_apt_get update -y; ehive_apt_get install -y curl; }
  command -v jq   >/dev/null || { ehive_apt_get update -y; ehive_apt_get install -y jq; }
  command -v ss   >/dev/null || true
  command -v systemd-run >/dev/null || true
}

# Escape, falls aus iomanager.service gestartet (sonst killt stop/restart die Update-Unit inkl. Updater-Prozess)
cgroup_escape(){
  # Nur einmal escapen
  if [[ -n "${IOMANAGER_UPD_ESCAPED:-}" ]]; then
    return 0
  fi
  # Wenn wir in der iomanager.service-CGroup laufen -> in eigenen scope umziehen
  if grep -q 'iomanager\.service' /proc/$$/cgroup 2>/dev/null; then
    if command -v systemd-run >/dev/null 2>&1; then
      export IOMANAGER_UPD_ESCAPED=1
      local unit="iomanager-update-$$"
      info "Updater läuft innerhalb iomanager.service → starte in eigener systemd-scope (${unit}) ..."
      # --wait + --pipe: synchron + Ausgabe durchreichen (so wirkt es wie normaler Aufruf)
      exec systemd-run --unit="$unit" --scope --wait --pipe \
        /usr/bin/env -i \
          PATH="$PATH" \
          HOME="${HOME:-/root}" \
          TERM="${TERM:-dumb}" \
          LANG="${LANG:-C}" \
          GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
          REPO="$REPO" \
          TAG="$TAG" \
          IOMANAGER_UPD_ESCAPED=1 \
          bash "$0" "${@:-}"
    else
      warn "systemd-run nicht gefunden; Update läuft evtl. im iomanager.service-Kontext weiter."
    fi
  fi
}

api(){
  local url="$1"
  if command -v gh >/dev/null 2>&1 && gh auth status -h github.com >/dev/null 2>&1; then
    gh api "${url#https://api.github.com/}"
    return
  fi
  local hdr=(-H "Accept: application/vnd.github+json")
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    hdr+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  curl -fsSL "${hdr[@]}" "$url"
}

trim_one_line(){
  tr -d '\r' | tr -d '\n' | sed 's/[[:space:]]\+$//'
}

get_release_json(){
  if [[ -n "$TAG" ]]; then
    api "https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
  else
    api "https://api.github.com/repos/${REPO}/releases?per_page=25" \
    | jq -c "
        if \"${CHANNEL}\" == \"pre\" then
          ([ .[] | select(.draft==false and .prerelease==true) ] | .[0])
        else
          ([ .[] | select(.draft==false and .prerelease==false) ] | .[0])
        end
      "
  fi
}

pick_deb_from_release(){
  jq -r --arg arch "$ARCH_REQ" '
    .assets // []
    | map(select(.name | test("^iomanager_.*_" + $arch + "\\.deb$")))
    | .[0].browser_download_url // empty
  '
}

# confask includes locally edited files even when the packaged defaults are unchanged.
install_iomanager() {
  dpkg --no-force-confdef,confold --force-confask,confnew,confmiss --install "$1"
}

installed_version(){
  dpkg-query -W -f='${Version}\n' "$APP_NAME" 2>/dev/null || true
}

get_port(){
  local p="3000"
  if [[ -r "/etc/default/${APP_NAME}" ]]; then
    # shellcheck disable=SC1091
    . "/etc/default/${APP_NAME}" || true
    p="${PORT:-3000}"
  fi
  echo "$p"
}

wait_port(){
  local port="$1"
  command -v ss >/dev/null 2>&1 || return 0
  for _ in {1..60}; do
    ss -ltn 2>/dev/null | grep -q ":${port} " && return 0
    sleep 0.5
  done
  return 1
}

wait_health(){
  local url="$1"
  for _ in {1..30}; do
    curl -fsS "$url" >/dev/null && return 0
    sleep 1
  done
  return 1
}

# ---------- Start ----------
need_root
need_tools
cgroup_escape "$@"

ARCH_SYS="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
if [[ "$ARCH_SYS" != "$ARCH_REQ" ]]; then
  warn "Systemarchitektur ist '$ARCH_SYS', Release ist für '$ARCH_REQ'. Abbruch."
  exit 1
fi

OLD_VER="$(installed_version || true)"
if [[ -n "$OLD_VER" ]]; then
  info "Installiert: ${APP_NAME} ${OLD_VER}"
else
  info "Keine bestehende ${APP_NAME}-Installation gefunden."
fi

info "Ermittle Release aus ${REPO} (${CHANNEL}${TAG:+, tag=$TAG}) ..."
RELEASE_JSON="$(get_release_json)"
if [[ -z "$RELEASE_JSON" || "$RELEASE_JSON" == "null" ]]; then
  err "Keine passende Release gefunden."
  exit 1
fi

TAG_NAME="$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name')"
[[ -z "$TAG" ]] && TAG="$TAG_NAME"
VER_CLEAN="${TAG#v}"

DEB_URL_RAW="$(printf '%s' "$RELEASE_JSON" | pick_deb_from_release || true)"
DEB_URL="$(printf '%s' "$DEB_URL_RAW" | trim_one_line)"

if [[ -z "$DEB_URL" ]]; then
  err "Kein .deb Asset (arm64) in Release ${TAG} gefunden."
  exit 1
fi

TMPDIR="$(mktemp -d -t iomanager-install.XXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT
DEB_FILE="${TMPDIR}/iomanager_${VER_CLEAN}_${ARCH_REQ}.deb"

info "Lade: ${DEB_URL}"
curl -fL --retry 3 --retry-delay 1 -o "$DEB_FILE" "$DEB_URL"

if [[ "$(dpkg-deb -f "$DEB_FILE" Package)" != "$APP_NAME" ||
      "$(dpkg-deb -f "$DEB_FILE" Version)" != "$VER_CLEAN" ||
      "$(dpkg-deb -f "$DEB_FILE" Architecture)" != "$ARCH_REQ" ]]; then
  err "Das heruntergeladene Paket passt nicht zu ioManager, Version oder Architektur."
  exit 1
fi

# Service sauber stoppen (wichtig: list-units zeigt ggf. inactive nicht an)
systemctl stop "${APP_NAME}.service" 2>/dev/null || true

info "Installiere Paket ..."
if ! install_iomanager "$DEB_FILE"; then
  warn "dpkg -i scheiterte — versuche apt --fix-broken"
  ehive_apt_get update -y
  # Other packages involved in dependency repair retain their local configuration.
  ehive_apt_get -o Dpkg::Options::=--force-confold --no-remove -f install -y
  install_iomanager "$DEB_FILE"
fi
ok "Installiert: ${APP_NAME} ${VER_CLEAN}"

systemctl daemon-reload || true
systemctl enable "$APP_NAME" || true
systemctl restart "$APP_NAME"

PORT="$(get_port)"
URL="http://127.0.0.1:${PORT}/healthz"

info "Warte auf Port :${PORT} ..."
wait_port "$PORT" || { err "Port ${PORT} lauscht nicht."; journalctl -u "$APP_NAME" -n 200 --no-pager -o cat || true; exit 1; }

info "Prüfe Health ${URL} ..."
wait_health "$URL" || { err "Health-Check fehlgeschlagen."; journalctl -u "$APP_NAME" -n 200 --no-pager -o cat || true; exit 1; }

NEW_VER="$(installed_version || echo "$VER_CLEAN")"
ok "Fertig: ${APP_NAME} ${OLD_VER:+${OLD_VER} → }${NEW_VER} (healthy @ ${URL})"

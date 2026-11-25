#!/usr/bin/env bash
# install_iomanager.sh
# Main functions:
# - api/get_release_json/pick_deb_from_release: Select correct GitHub release asset (.deb arm64) and download URL
# - need_root/need_tools: Ensure prerequisites (root, curl, jq)
# - installed_version/get_port/wait_port/wait_health: Post-install checks and health verification
# - cgroup_escape: If started from within iomanager.service, re-run inside a separate systemd scope so stopping iomanager won't kill the updater

set -euo pipefail
umask 022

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
  command -v curl >/dev/null || { apt-get update -y; apt-get install -y curl; }
  command -v jq   >/dev/null || { apt-get update -y; apt-get install -y jq; }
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
  apt-get update -y
  # Other packages involved in dependency repair retain their local configuration.
  apt-get -o Dpkg::Options::=--force-confold --no-remove -f install -y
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

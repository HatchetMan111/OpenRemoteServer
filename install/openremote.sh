#!/usr/bin/env bash
# =============================================================================
#  🌐 OpenRemoteServer – Proxmox VE One-Liner Installer
#  Repo:   https://github.com/HatchetMan111/OpenRemoteServer
#
#  Installiert die Open-Source-IoT-Plattform OpenRemote (official/core) als
#  Docker-Compose-Stack in einem Debian-LXC:
#    • proxy (HAProxy, HTTPS/443 + MQTT/8883, Let's Encrypt bei Domain)
#    • postgresql, keycloak (Login/Realms/Rollen), manager (Java, UI/Regeln)
#
#  Zugriff nach der Installation: https://<CT-IP>/manager/  (Self-Signed-Zert.)
#  MQTT: mqtts://<CT-IP>:8883 · Keycloak-Admin: https://<CT-IP>/auth/admin/
#
#  USB: nur optional! Netzwerk-Protokolle (MQTT, Modbus TCP, KNX-IP, HTTP, SNMP)
#  brauchen kein USB. Für Z-Wave-Stick, USB-RS485 (Modbus RTU) oder Velbus:
#    --usb /dev/ttyACM0               (gleicher Pfad im Manager-Container)
#    --usb /dev/ttyACM0:/dev/ttyS0    (offizielles Z-Wave-Mapping)
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)"
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | --status | --uninstall | --debug
# =============================================================================
set -Eeuo pipefail

# ── Muss auf dem Proxmox-Host laufen, nicht im Container ────────────────────
if [ -f /run/systemd/container ] || [ -f /.dockerenv ] || grep -q "container=lxc" /proc/1/environ 2>/dev/null; then
  echo "✗ FEHLER: Dieser Installer muss AUF DEM PROXMOX-HOST laufen, NICHT im Container!" >&2
  exit 1
fi

# ── Konstanten ───────────────────────────────────────────────────────────────
APP_NAME="OpenRemote"
APP_SLUG="openremote"
REPO_OWNER="HatchetMan111"
REPO_NAME="OpenRemoteServer"
REPO_BRANCH="main"
REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}"
RAW_URL="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/install/openremote.sh"
ONE_LINER="bash -c \"\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})\""
APP_DIR="/opt/openremote"
SERVICE_NAME="openremote"
DEFAULT_CPU=4
DEFAULT_RAM=4096
DEFAULT_SWAP=2048
DEFAULT_DISK=24
DEFAULT_BRIDGE="vmbr0"
DEFAULT_OS="debian"
DEFAULT_OS_VERSION="13"
DEFAULT_TZ="Europe/Berlin"
MIN_RAM=3072
MIN_DISK=12

# ── Zustand (per Umgebungsvariable überschreibbar) ─────────────────────────
CTID="${CTID:-}"
CPU="${CPU:-$DEFAULT_CPU}"
RAM="${RAM:-$DEFAULT_RAM}"
SWAP="${SWAP:-$DEFAULT_SWAP}"
DISK="${DISK:-$DEFAULT_DISK}"
UNPRIV="${UNPRIV:-1}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
TZ_NAME="${TZ:-$DEFAULT_TZ}"
TZ_SET=0
PUBLIC_HOST="${PUBLIC_HOST:-}"          # OR_HOSTNAME (Domain oder IP), leer = CT-IP
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"    # OpenRemote/Keycloak admin-PW (leer = generieren)
USB_RAW="${USB_DEVICES:-}"              # z. B. "/dev/ttyACM0:/dev/ttyS0 /dev/ttyUSB0"
USB_MAPS=()                             # normalisiert: host:container
USB_CHANGED=0
CPU_COMPAT=0                            # 1 = x86_64 ohne AVX2 → ubi9-Manager-Kompatibilitäts-Build
NON_INTERACTIVE=0
ASSUME_YES=0
FORCE=0
DEBUG=0
ACTION="install"
CURRENT_STAGE="Initialisierung"
CT_IP=""
TEMPLATE_VOLID=""
STAGE_DIR=""
USE_LOCAL=0
LOCAL_ROOT=""

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'; BD=$'\033[1m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""; BD=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

show_container_diag() {
  local id="${CTID:-}"
  [ -n "$id" ] || return 0
  pct status "$id" &>/dev/null || return 0
  msg_info "---- Diagnose Container ${id} ----"
  pct exec "$id" -- bash -c 'tail -n 40 /var/log/openremote-setup.log 2>/dev/null || true' 2>/dev/null | sed 's/^/    /' >&2 || true
  pct exec "$id" -- docker compose -p openremote -f "${APP_DIR}/docker-compose.yml" -f "${APP_DIR}/docker-compose.override.yml" ps -a 2>/dev/null | sed 's/^/    /' >&2 || true
  pct exec "$id" -- docker compose -p openremote -f "${APP_DIR}/docker-compose.yml" -f "${APP_DIR}/docker-compose.override.yml" logs --tail 60 2>/dev/null | sed 's/^/    /' >&2 || true
  pct exec "$id" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null | sed 's/^/    /' >&2 || true
}

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf 'Setup-Log : /var/log/openremote-setup.log (im Container)\n'
    printf '================================================\n'
  } >&2
  show_container_diag || true
  msg_info "Für den vollen Trace erneut mit --debug starten:"
  msg_info "${ONE_LINER} -- --debug"
  exit "$exit_code"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME} – Proxmox VE One-Liner Installer

Installiert OpenRemote (offizielles Docker-Compose-Setup: proxy, postgresql,
keycloak, manager) in einem unprivilegierten Debian-LXC mit Docker CE.
Zugriff danach: https://<CT-IP>/manager/ (Self-Signed-Zertifikat) · MQTT 8883.

CPU-Hinweis: OpenRemote >=1.24 braucht AVX2 (x86-64-v3). Auf x86_64-CPUs ohne
AVX2 (z. B. Celeron J4105) baut der Installer automatisch eine ubi9-kompatible
Manager-Runtime aus dem offiziellen Image (OR_CPU_COMPAT=0 schaltet das ab).

Aufruf (auf dem Proxmox-Host als root):
  ${ONE_LINER}

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
  ${ONE_LINER} -- --id 250 --ip 10.120.1.50/24 --gateway 10.120.1.1

Optionen:
  --id <ctid>             Container-ID (Standard: nächste freie)
  --cores <n>             CPU-Kerne (Standard: ${DEFAULT_CPU})
  --memory <mb>           RAM in MB, mind. ${MIN_RAM} (Standard: ${DEFAULT_RAM})
  --swap <mb>             Swap in MB (Standard: ${DEFAULT_SWAP})
  --rootfs <gb>           Disk in GB, mind. ${MIN_DISK} (Standard: ${DEFAULT_DISK})
  --storage <name>        Storage für Rootfs (Standard: automatisch, Thin-Pool mit Reserve)
  --bridge <name>         Netzwerk-Bridge (Standard: ${DEFAULT_BRIDGE})
  --ip <ip/cidr|dhcp>     Statische IP statt DHCP (z. B. 10.120.1.50/24)
  --gateway <ip>          Gateway (nötig bei statischer IP)
  --public-host <host>    OR_HOSTNAME für URLs/Zertifikat (Standard: CT-IP; Domain für Let's Encrypt)
  --tz <zone>             Zeitzone (Standard: ${DEFAULT_TZ})
  --usb <dev>[:<ctdev>]   USB-Gerät vom Host an den Manager-Container durchreichen.
                          Optional! Nur für Z-Wave-Stick, USB-RS485 (Modbus RTU),
                          Velbus nötig. Beispiele: --usb /dev/ttyACM0
                          oder --usb /dev/ttyACM0:/dev/ttyS0 (Z-Wave-Doku).
                          Mehrfach angebbar. Liste bei --update vollständig angeben.
  --update                Images/Compose aktualisieren (Daten + .env bleiben)
  --status                Container-, Service- und HTTP-Status anzeigen
  --uninstall             Container inkl. Daten entfernen (fragt nach; --yes ohne Frage)
  --yes, -y               Rückfragen automatisch mit ja beantworten
  --force                 Bestehenden Container gleichen Namens löschen und neu installieren
                          (ACHTUNG: Datenverlust; braucht Bestätigung oder --yes)
  --debug, -x             Bash-Trace (set -x) für Fehlersuche
  --non-interactive       Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help              Diese Hilfe

Umgebungsvariablen: CTID CPU RAM SWAP DISK UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE TEMPLATE_STORAGE CT_PASSWORD PUBLIC_HOST TZ
                    ADMIN_PASSWORD USB_DEVICES OR_CPU_COMPAT (auto|1|0)
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
# `bash -c "$(wget …)" --id 150` setzt $0 auf "--id" (und $1 auf "150") –
# `bash -c "$(wget …)" -- --update` setzt $0 auf "--" und $1 auf "--update".
parse_args() {
  local -a args=("$@")
  if [[ "$0" == -* && "$0" != "--" ]]; then
    args=("$0" "${args[@]}")
  fi
  local i=0 arg n
  while (( i < ${#args[@]} )); do
    arg="${args[$i]}"
    n=$((i + 1))
    case "$arg" in
      ""|"--"|"\""|"'")     i=$((i + 1)) ;;
      --update)             ACTION="update"; i=$((i + 1)) ;;
      --status)             ACTION="status"; i=$((i + 1)) ;;
      --uninstall)          ACTION="uninstall"; i=$((i + 1)) ;;
      --yes|-y)             ASSUME_YES=1; i=$((i + 1)) ;;
      --debug|-x)           DEBUG=1; i=$((i + 1)) ;;
      --non-interactive)    NON_INTERACTIVE=1; i=$((i + 1)) ;;
      --force)              FORCE=1; i=$((i + 1)) ;;
      --id|--ctid)          CTID="${args[$n]:-}"; i=$((i + 2)) ;;
      --cores|--cpu)        CPU="${args[$n]:-}"; i=$((i + 2)) ;;
      --memory|--ram)       RAM="${args[$n]:-}"; i=$((i + 2)) ;;
      --swap)               SWAP="${args[$n]:-}"; i=$((i + 2)) ;;
      --rootfs|--disk)      DISK="${args[$n]:-}"; i=$((i + 2)) ;;
      --storage)            STORAGE="${args[$n]:-}"; i=$((i + 2)) ;;
      --bridge)             BRIDGE="${args[$n]:-}"; i=$((i + 2)) ;;
      --ip)                 STATIC_IP="${args[$n]:-}"; i=$((i + 2)) ;;
      --gateway)            GATEWAY="${args[$n]:-}"; i=$((i + 2)) ;;
      --public-host)        PUBLIC_HOST="${args[$n]:-}"; i=$((i + 2)) ;;
      --tz)                 TZ_NAME="${args[$n]:-}"; TZ_SET=1; i=$((i + 2)) ;;
      --usb)                USB_RAW+=" ${args[$n]:-}"; i=$((i + 2)) ;;
      --admin-password)     ADMIN_PASSWORD="${args[$n]:-}"; i=$((i + 2)) ;;
      -h|--help)            usage; exit 0 ;;
      *)                    msg_err "Unbekannte Option: $arg"; usage; exit 1 ;;
    esac
  done
}

# ── Validierung ─────────────────────────────────────────────────────────────
validate_ipv4() { # <ip> <bezeichnung>
  local ip=$1 label=${2:-IP} oct
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { msg_err "Ungültige ${label}: $ip"; return 1; }
  IFS='.' read -r -a oct <<< "$ip"
  local o
  for o in "${oct[@]}"; do
    if ! [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || (( 10#$o > 255 )); then
      msg_err "Ungültige ${label}: $ip (Oktett ungültig)"
      return 1
    fi
  done
  return 0
}

normalize_usb() {
  USB_MAPS=()
  local token host cont existing dup
  local -a tokens=()
  local cleaned
  cleaned="$(printf '%s' "$USB_RAW" | tr ',' ' ')"
  read -r -a tokens <<< "$cleaned"
  for token in "${tokens[@]+"${tokens[@]}"}"; do
    [ -n "$token" ] || continue
    if [[ "$token" != *"/"* && "$token" != *":"* ]]; then
      token="/dev/${token}"
    fi
    if [[ "$token" == *:* ]]; then
      host="${token%%:*}"
      cont="${token#*:}"
    else
      host="$token"
      cont="$token"
    fi
    if [[ "$host" != /* ]]; then host="/dev/${host}"; fi
    if [[ "$cont" != /* ]]; then cont="/dev/${cont}"; fi
    [[ "$host" =~ ^/dev/[A-Za-z0-9._/-]+$ && "$host" != *".."* ]] \
      || die "Ungültiger USB-Host-Pfad: ${token}"
    [[ "$cont" =~ ^/dev/[A-Za-z0-9._/-]+$ && "$cont" != *".."* ]] \
      || die "Ungültiger USB-Container-Pfad: ${token}"
    [[ -c "$host" ]] || die "USB-Gerät ${host} nicht gefunden oder kein Character-Device (am PVE-Host angeschlossen? ls -l /dev/serial/by-id/)"
    existing="${host}:${cont}"
    dup=0
    local m
    for m in "${USB_MAPS[@]+"${USB_MAPS[@]}"}"; do
      if [ "$m" = "$existing" ]; then dup=1; fi
    done
    if (( dup == 0 )); then
      USB_MAPS+=("$existing")
    fi
  done
}

validate_args() {
  [[ "$CPU" =~ ^[0-9]+$ ]] || die "Ungültige CPU-Anzahl: $CPU"
  (( CPU >= 1 && CPU <= 64 )) || die "CPU-Kerne müssen zwischen 1 und 64 liegen."
  [[ "$RAM" =~ ^[0-9]+$ ]] || die "Ungültiger RAM-Wert: $RAM"
  (( RAM >= MIN_RAM && RAM <= 1048576 )) || die "RAM muss zwischen ${MIN_RAM} und 1048576 MB liegen (OpenRemote braucht mind. ~3 GB)."
  if (( RAM < 4096 )) && (( ! NON_INTERACTIVE )); then
    msg_warn "RAM ${RAM} MB ist knapp – empfohlen sind 4096 MB (Produktion 6–8 GB)."
  fi
  [[ "$SWAP" =~ ^[0-9]+$ ]] || die "Ungültiger Swap-Wert: $SWAP"
  (( SWAP <= 1048576 )) || die "Swap-Wert zu groß: $SWAP"
  [[ "$DISK" =~ ^[0-9]+$ ]] || die "Ungültiger Disk-Wert: $DISK"
  (( DISK >= MIN_DISK && DISK <= 4096 )) || die "Disk muss zwischen ${MIN_DISK} und 4096 GB liegen."
  [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]] || die "UNPRIV muss 0 oder 1 sein."
  if [ -n "$CTID" ]; then
    [[ "$CTID" =~ ^[0-9]+$ ]] || die "Ungültige CT-ID: $CTID"
    (( CTID >= 100 && CTID <= 999999999 )) || die "CT-ID muss zwischen 100 und 999999999 liegen."
  fi
  [[ "$BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Ungültige Bridge: $BRIDGE"
  if [ -n "$STATIC_IP" ] && [ "$STATIC_IP" != "dhcp" ]; then
    [[ "$STATIC_IP" == */* ]] || die "Statische IP bitte mit Präfix angeben, z. B. 10.120.1.50/24 (oder 'dhcp')."
    validate_ipv4 "${STATIC_IP%%/*}" "IP" || exit 1
    local prefix="${STATIC_IP#*/}"
    [[ "$prefix" =~ ^(0|[1-9][0-9]?)$ ]] && (( 10#$prefix >= 1 && 10#$prefix <= 32 )) \
      || die "Ungültiges IP-Präfix: $STATIC_IP (1–32)"
    if [ -n "$GATEWAY" ]; then
      validate_ipv4 "$GATEWAY" "Gateway" || exit 1
    else
      die "Bei statischer IP ist --gateway nötig (z. B. --gateway 10.120.1.1)."
    fi
  fi
  [[ "$TZ_NAME" =~ ^[A-Za-z0-9_+./-]+$ ]] || die "Ungültige Zeitzone: $TZ_NAME"
  if [ -n "$PUBLIC_HOST" ]; then
    [[ "$PUBLIC_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || die "Ungültiger --public-host: $PUBLIC_HOST (nur Hostname/IP, keine URLs)"
  fi
  normalize_usb
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root auf dem Proxmox-Host ausführen (Proxmox-Shell oder sudo -i)."
  local tool missing=()
  for tool in pct pvesm pveam pvesh; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  (( ${#missing[@]} == 0 )) || die "Fehlende Proxmox-Werkzeuge: ${missing[*]} – dieser Installer läuft nur auf einem Proxmox-VE-Host."
}

# OpenRemote manager >= 1.24 (ubi10) braucht AVX2/x86-64-v3. Auf x86_64-CPUs
# ohne AVX2 (z. B. Celeron J4105) baut der Inner-Installer die Manager-Runtime
# mit ubi9 (x86-64-Baseline) neu. OR_CPU_COMPAT=1/0 erzwingt den Modus.
detect_cpu_compat() {
  CPU_COMPAT=0
  case "${OR_CPU_COMPAT:-auto}" in
    1|true|yes|on)   CPU_COMPAT=1; return 0 ;;
    0|false|no|off)  CPU_COMPAT=0; return 0 ;;
  esac
  if [ "$(uname -m 2>/dev/null || echo unknown)" = "x86_64" ]; then
    if ! grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
      CPU_COMPAT=1
    fi
  fi
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || answer=""
  else
    read -erp "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default y|n>
  local prompt=$1 default=${2:-n} answer="" hint="[j/N]"
  if (( NON_INTERACTIVE )); then
    [ "$default" = "y" ]
    return
  fi
  [ "$default" = "y" ] && hint="[J/n]"
  read -r -p "${prompt} ${hint}: " answer || answer=""
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

gen_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 16
  else
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

# ── Container-Helfer ────────────────────────────────────────────────────────
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { msg_err "CTID muss numerisch sein."; return 1; }
  (( id >= 100 && id <= 999999999 )) || { msg_err "CTID muss zwischen 100 und 999999999 liegen."; return 1; }
  if pct status "$id" &>/dev/null; then
    msg_err "CT ${id} existiert bereits."
    return 1
  fi
  if qm status "$id" &>/dev/null; then
    msg_err "VM ${id} existiert bereits (ID belegt)."
    return 1
  fi
  return 0
}

container_running() {
  local st
  st=$(pct status "$CTID" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}

find_ct_by_hostname() {
  local ids id host found="" count=0
  ids=$(pct list 2>/dev/null | LC_ALL=C awk 'NR > 1 {print $1}' | sort -n) || true
  for id in $ids; do
    host=$(pct config "$id" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ {print $2; exit}') || true
    if [ "$host" = "$APP_SLUG" ]; then
      found="$id"
      count=$((count + 1))
    fi
  done
  if (( count > 1 )); then
    msg_warn "Mehrere Container mit Hostname '${APP_SLUG}' gefunden – nutze den neuesten (CT ${found})."
  fi
  printf '%s\n' "$found"
}

resolve_existing_ctid() {
  if [ -n "$CTID" ]; then
    pct status "$CTID" &>/dev/null || die "Container ${CTID} existiert nicht."
    return 0
  fi
  local id
  id=$(find_ct_by_hostname)
  if [ -n "$id" ]; then
    CTID="$id"
    msg_info "Container ${CTID} (${APP_SLUG}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    die "Kein Container mit Hostname '${APP_SLUG}' gefunden – CTID=<id> setzen oder zuerst installieren."
  fi
  ask "Container-ID der bestehenden Installation" "" CTID
  [ -n "$CTID" ] || die "Keine Container-ID angegeben."
  pct status "$CTID" &>/dev/null || die "Container ${CTID} existiert nicht."
}

ensure_ct_running() {
  if ! container_running; then
    msg_info "Container ${CTID} ist gestoppt – starte ihn"
    pct start "$CTID" >/dev/null 2>&1 || true
  fi
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
select_storage() {
  if [[ -n "$STORAGE" ]]; then
    local ok
    ok=$(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk -v s="$STORAGE" 'NR > 1 && $1 == s {print $1; exit}') || true
    [[ -n "$ok" ]] || { msg_err "Storage '${STORAGE}' existiert nicht oder unterstützt kein rootdir."; exit 1; }
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  # pvesm status: Name Type Status Total Used Available %. PVE 9 druckt KiB
  # (Header enthält "KiB"), ältere Versionen Bytes – der Header verrät die Einheit.
  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        (( fits )) && [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        (( fits )) && [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres --rootfs wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  local arch avail tpl ver tpl_storage volid
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  avail=$(pveam available --section system 2>/dev/null || true)
  tpl=""
  for ver in "$DEFAULT_OS_VERSION" 12; do
    tpl=$(printf '%s\n' "$avail" | LC_ALL=C awk -v p="^${DEFAULT_OS}-${ver}-standard_" -v a="_${arch}.tar" \
        '$2 ~ p && index($2, a) {print $2}' | sort -V | tail -n1)
    [ -n "$tpl" ] && break
  done
  [[ -n "$tpl" ]] || { msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_VERSION}/12-standard (${arch}) verfügbar."; exit 1; }

  tpl_storage="${TEMPLATE_STORAGE:-local}"
  volid=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }') || true
  if [[ -z "$volid" ]]; then
    msg_info "Lade Template ${tpl} nach ${tpl_storage}"
    pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true
    volid=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
      {
        line = $0
        sub(/^.*\//, "", line)
        sub(/[[:space:]].*$/, "", line)
        if (line == b) { print $1; exit }
      }') || true
  fi
  [[ -n "$volid" ]] || { msg_err "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."; exit 1; }
  TEMPLATE_VOLID="$volid"
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

# ── Container erstellen ─────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0"
  if [[ -n "$STATIC_IP" && "$STATIC_IP" != "dhcp" ]]; then
    net="name=eth0,bridge=${BRIDGE},ip=${STATIC_IP},gw=${GATEWAY},firewall=0"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_SLUG} - ${REPO_URL}"
    --tags "openremote,iot"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  # PVE 9 setzt onboot nicht zuverlässig aus --onboot → explizit setzen und prüfen.
  pct set "$CTID" --onboot 1 >/dev/null
  local onboot
  onboot=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^onboot:/ {print $2; exit}') || true
  [[ "$onboot" == "1" ]] || die "onboot wurde nicht auf 1 gesetzt (pct config ${CTID})."
  msg_ok "Container ${CTID} erstellt und gestartet"
}

# ── USB-Passthrough (PVE 9: pct set --devN, funktioniert auch unprivileged) ──
apply_usb_config() {
  (( ${#USB_MAPS[@]} == 0 )) && return 0
  local conf spec host cont idx
  conf=$(pct config "$CTID" 2>/dev/null || true)
  for spec in "${USB_MAPS[@]}"; do
    host="${spec%%:*}"
    cont="${spec#*:}"
    if printf '%s\n' "$conf" | grep -F "path=${host}" >/dev/null; then
      msg_info "USB ${host} ist bereits in CT ${CTID} durchgereicht"
      continue
    fi
    idx=0
    while printf '%s\n' "$conf" | grep -E "^dev${idx}:" >/dev/null; do
      idx=$((idx + 1))
    done
    pct set "$CTID" "--dev${idx}" "path=${host},mode=0666" \
      || die "USB-Passthrough für ${host} fehlgeschlagen (pct set --dev${idx})."
    msg_ok "USB ${host} → LXC ${CTID} durchgereicht (Manager-Container: ${cont})"
    USB_CHANGED=1
    conf=$(pct config "$CTID" 2>/dev/null || true)
  done
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    container_running && break
    sleep 1
  done
  container_running || die "Container ${CTID} läuft nach 60 s nicht."

  CT_IP=""
  for ((i = 1; i <= 90; i++)); do
    CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  [[ -n "$CT_IP" ]] || die "Container ${CTID} hat keine IPv4-Adresse erhalten (DHCP/Bridge prüfen)."
  msg_ok "Container-IP: ${CT_IP}"
}

# ── Repo-Dateien holen (lokal aus Checkout oder von GitHub/CDN) ─────────────
detect_local_checkout() {
  USE_LOCAL=0
  LOCAL_ROOT=""
  if [ "${OPENREMOTE_FORCE_DOWNLOAD:-0}" != "1" ] && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    local dir root
    dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    root="$(cd "${dir}/.." && pwd)"
    if [ -f "${root}/install/openremote-inner.sh" ] && [ -f "${root}/deploy/docker-compose.yml" ]; then
      USE_LOCAL=1
      LOCAL_ROOT="$root"
    fi
  fi
}

fetch_repo_files() { # ZIELVERZEICHNIS
  local stage="$1" ok base
  if [ "$USE_LOCAL" -eq 1 ]; then
    cp "${LOCAL_ROOT}/install/openremote-inner.sh" "${stage}/inner.sh"
    cp "${LOCAL_ROOT}/deploy/docker-compose.yml" "${stage}/docker-compose.yml"
    msg_info "Nutze lokale Projektdateien (${LOCAL_ROOT})"
    return 0
  fi

  ok=0
  for base in "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}" \
              "https://cdn.jsdelivr.net/gh/${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH}"; do
    if wget --no-cache --no-cookies -qLO "${stage}/inner.sh" "${base}/install/openremote-inner.sh" 2>/dev/null; then
      ok=1
      break
    fi
  done
  [ "$ok" -eq 1 ] || die "Konnte install/openremote-inner.sh nicht von GitHub laden."
  grep -F "OPENREMOTE-INNER-VERSION" "${stage}/inner.sh" >/dev/null \
    || die "Inner-Skript ohne Versions-Marker – CDN-Lag? Bitte erneut versuchen."

  ok=0
  for base in "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}" \
              "https://cdn.jsdelivr.net/gh/${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH}"; do
    if wget --no-cache --no-cookies -qO "${stage}/docker-compose.yml" "${base}/deploy/docker-compose.yml" 2>/dev/null; then
      ok=1
      break
    fi
  done
  [ "$ok" -eq 1 ] || die "Konnte deploy/docker-compose.yml nicht von GitHub laden."
  grep -F "openremote/manager" "${stage}/docker-compose.yml" >/dev/null \
    || die "docker-compose.yml ohne openremote/manager-Eintrag – falsche Datei/CDN-Lag?"
}

push_and_run_inner() { # CTID PUBLIC_HOST TZ_VALUE
  local ctid="$1" public_host="$2" tz_value="${3:-}" usb_str=""
  STAGE_DIR="$(mktemp -d)"
  fetch_repo_files "$STAGE_DIR"

  msg_info "Übertrage Dateien in Container ${ctid}"
  pct push "$ctid" "${STAGE_DIR}/inner.sh" /root/openremote-inner.sh --perms 0700 >/dev/null
  pct push "$ctid" "${STAGE_DIR}/docker-compose.yml" /root/openremote-compose.yml --perms 0644 >/dev/null

  if (( ${#USB_MAPS[@]} > 0 )); then
    usb_str="${USB_MAPS[*]}"
  fi

  if [ "$CPU_COMPAT" = "1" ]; then
    msg_warn "CPU ohne AVX2 (x86-64-v3): OpenRemote-Manager wird als ubi9-Kompatibilitäts-Build gebaut (statt ubi10-Original)."
  fi

  msg_info "Führe Installation im Container aus (Docker + OpenRemote, kann einige Minuten dauern)"
  if ! pct exec "$ctid" -- env \
      APP_DIR="$APP_DIR" \
      SRC_COMPOSE="/root/openremote-compose.yml" \
      SYSTEMD_DIR="/etc/systemd/system" \
      PUBLIC_HOST="$public_host" \
      ADMIN_PASSWORD="$ADMIN_PASSWORD" \
      TZ_VALUE="$tz_value" \
      USB_MAPPINGS="$usb_str" \
      MANAGER_CPU_COMPAT="$CPU_COMPAT" \
      bash -c "set -o pipefail; bash /root/openremote-inner.sh 2>&1 | tee /var/log/openremote-setup.log" </dev/null
  then
    msg_err "Inneres Skript fehlgeschlagen – Details siehe oben."
    (( DEBUG )) || msg_err "Erneut mit --debug starten für bash -x."
    return 1
  fi
  rm -rf "$STAGE_DIR"
  STAGE_DIR=""
}

http_code_from_host() { # URL [HOSTHEADER]
  local url="$1" hostheader="${2:-}" code=""
  if [ -n "$hostheader" ]; then
    code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${hostheader}" "$url" 2>/dev/null || true)
  else
    code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)
  fi
  printf '%s' "${code:-000}"
}

verify_installation() { # CTID PUBLIC_HOST
  local id="$1" host="$2" code="" i svc="inactive" active=0
  CURRENT_STAGE="Verifikation"

  for ((i = 1; i <= 45; i++)); do
    svc=$(pct exec "$id" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    if [ "$svc" = "active" ]; then active=1; break; fi
    sleep 2
  done
  if (( active )); then
    msg_ok "systemd-Unit ${SERVICE_NAME} ist aktiv"
  else
    msg_err "systemd-Unit ${SERVICE_NAME} ist NICHT aktiv (Status: ${svc:-unbekannt})"
  fi

  local kc_code="000" manager_code="000"
  for ((i = 1; i <= 30; i++)); do
    kc_code=$(http_code_from_host "https://${CT_IP}/auth/realms/master/.well-known/openid-configuration" "$host")
    [[ "$kc_code" == "200" ]] && break
    sleep 2
  done
  for ((i = 1; i <= 30; i++)); do
    manager_code=$(http_code_from_host "https://${CT_IP}/manager/" "$host")
    [[ "$manager_code" =~ ^(200|301|302|303|307|308)$ ]] && break
    sleep 2
  done

  if [[ "$kc_code" == "200" ]]; then
    msg_ok "Keycloak antwortet (HTTP ${kc_code})"
  else
    msg_err "Keycloak antwortet nicht korrekt (HTTP ${kc_code:-000})"
  fi
  if [[ "$manager_code" =~ ^(200|301|302|303|307|308)$ ]]; then
    msg_ok "OpenRemote Manager antwortet (HTTP ${manager_code} auf /manager/)"
  else
    msg_err "OpenRemote Manager antwortet nicht korrekt (HTTP ${manager_code:-000} auf /manager/)"
  fi

  if (( ! active )) || [[ "$kc_code" != "200" ]] || ! [[ "$manager_code" =~ ^(200|301|302|303|307|308)$ ]]; then
    show_container_diag || true
    die "Verifikation fehlgeschlagen – Installation unvollständig (siehe Diagnose oben)."
  fi
}

read_env_value_from_ct() { # CTID KEY
  local id="$1" key="$2"
  pct exec "$id" -- sh -c "sed -n 's/^${key}=//p' '${APP_DIR}/.env' 2>/dev/null | head -n1" 2>/dev/null \
    | tr -d '\r' || true
}

print_summary() { # CTID IP HOST [ADMIN_PASSWORD]
  local ctid="$1" ip="$2" host="$3" pass="${4:-}"
  local cfg cores_c mem_m rootfs storage_info disk_info url kcurl mqtt
  cfg=$(pct config "$ctid" 2>/dev/null || true)
  cores_c=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^cores:/ {print $2; exit}')
  mem_m=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^memory:/ {print $2; exit}')
  rootfs=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^rootfs:/ {print $2; exit}')
  storage_info="${STORAGE:-}"
  [ -z "$storage_info" ] && [ -n "$rootfs" ] && storage_info="${rootfs%%:*}"
  disk_info=$(printf '%s\n' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  [ -n "$disk_info" ] || disk_info="${DISK}G"
  [ -n "$cores_c" ] || cores_c="$CPU"
  [ -n "$mem_m" ] || mem_m="$RAM"
  [ -n "$pass" ] || pass=$(read_env_value_from_ct "$ctid" "OR_ADMIN_PASSWORD")

  url="https://${host}/manager/"
  kcurl="https://${host}/auth/admin/"
  mqtt="mqtts://${host}:8883"

  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich installiert."
  printf '  Manager       : %s%s%s\n' "$BD" "$url" "$CL"
  printf '  Login         : admin / %s\n' "${pass:-<siehe /opt/openremote/.env>}"
  printf '  Keycloak      : %s\n' "$kcurl"
  printf '  MQTT          : %s\n' "$mqtt"
  printf '  Container     : %s (%s), %s vCPU, %s MB RAM, %s Disk' "$ctid" "$APP_SLUG" "$cores_c" "$mem_m" "$disk_info"
  [ -n "$storage_info" ] && printf ' (%s)' "$storage_info"
  printf '\n'
  if [ "$CPU_COMPAT" = "1" ]; then
    printf '  CPU-Modus     : x86-64-v2 (ohne AVX2) → Manager als ubi9-Kompatibilitäts-Build\n'
  fi
  if [ -n "$CT_PASSWORD" ]; then
    printf '  Root-PW (CT)  : %s (wird angezeigt – danach ändern)\n' "$CT_PASSWORD"
  fi
  if (( ${#USB_MAPS[@]} > 0 )); then
    printf '  USB           : %s\n' "${USB_MAPS[*]}"
  fi
  printf '  Daten         : Docker-Volumes openremote_postgresql-data / openremote_manager-data / openremote_proxy-data\n'
  printf '  Setup-Log     : /var/log/openremote-setup.log (im Container)\n'
  printf '  Logs          : pct exec %s -- docker compose -p openremote -f %s/docker-compose.yml -f %s/docker-compose.override.yml logs -f\n' "$ctid" "$APP_DIR" "$APP_DIR"
  printf '  Update        : CTID=%s %s -- --update\n' "$ctid" "$ONE_LINER"
  printf '  Status        : CTID=%s %s -- --status\n' "$ctid" "$ONE_LINER"
  printf '  Entfernen     : CTID=%s %s -- --uninstall --yes\n' "$ctid" "$ONE_LINER"
  printf '  Konsole       : pct enter %s\n' "$ctid"
  printf '\n'
  printf '  Erste Schritte:\n'
  printf '    1) %s öffnen → Browser-Warnung für das Self-Signed-Zertifikat akzeptieren.\n' "$url"
  printf '       (Bei --public-host <domain> mit erreichbaren Ports 80/443 holt der Proxy ein Let'"'"'s-Encrypt-Zertifikat.)\n'
  printf '    2) Mit admin / dem oben genannten Passwort anmelden; Passwort danach in Keycloak ändern.\n'
  printf '    3) Im Manager: Assets/Agenten (MQTT, Modbus, KNX, HTTP …) anlegen, Regeln + Insights-Dashboards bauen.\n'
  if (( ${#USB_MAPS[@]} == 0 )); then
    printf '    4) USB-Geräte (nur für Z-Wave/RS485/Velbus nötig) nachträglich: Installer mit --update --usb /dev/ttyACM0 starten.\n'
  fi
  printf '\n'
  msg_warn "Web-Zugriff ist HTTPS mit Self-Signed-Zertifikat – nicht ungeschützt ins Internet stellen. Backups der Docker-Volumes einplanen."
}

# ── Update ──────────────────────────────────────────────────────────────────
do_update() {
  local id ip public_host tz_value existing pass
  CURRENT_STAGE="Update"
  resolve_existing_ctid
  id="$CTID"
  ensure_ct_running
  if (( ${#USB_MAPS[@]} > 0 )); then
    apply_usb_config
    if (( USB_CHANGED )); then
      msg_info "Starte Container ${id} neu, damit die USB-Geräte durchgereicht werden"
      pct reboot "$id" >/dev/null 2>&1 || { pct stop "$id" >/dev/null 2>&1 || true; pct start "$id" >/dev/null 2>&1 || true; }
    fi
  fi
  wait_for_container
  ip="$CT_IP"

  if [ -n "$PUBLIC_HOST" ]; then
    public_host="$PUBLIC_HOST"
  else
    existing=$(read_env_value_from_ct "$id" "OR_HOSTNAME")
    if [ -n "$existing" ]; then
      if [[ "$existing" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [ "$existing" != "$ip" ]; then
        public_host="$ip"
      else
        public_host="$existing"
      fi
    else
      public_host="$ip"
    fi
  fi
  if (( TZ_SET )); then
    tz_value="$TZ_NAME"
  else
    tz_value=""
  fi

  msg_info "Aktualisiere OpenRemote-Stack in Container ${id} (Daten + .env bleiben erhalten)"
  push_and_run_inner "$id" "$public_host" "$tz_value"
  verify_installation "$id" "$public_host"

  pass=$(read_env_value_from_ct "$id" "OR_ADMIN_PASSWORD")
  print_summary "$id" "$ip" "$public_host" "$pass"
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  local id="$CTID" state="stopped" ip="" svc="inactive" mcode="000" kcode="000" ps_out="" host=""
  state=$(pct status "$id" 2>/dev/null | LC_ALL=C awk '{print $2}') || true
  if [ "$state" = "running" ]; then
    ip=$(pct exec "$id" -- hostname -I 2>/dev/null | tr ' ' '\n' | sed -n '1p') || true
    svc=$(pct exec "$id" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)
    if [ -n "$ip" ]; then
      host=$(read_env_value_from_ct "$id" "OR_HOSTNAME")
      [ -n "$host" ] || host="$ip"
      kcode=$(http_code_from_host "https://${ip}/auth/realms/master/.well-known/openid-configuration" "$host")
      mcode=$(http_code_from_host "https://${ip}/manager/" "$host")
    fi
    ps_out=$(pct exec "$id" -- docker compose -p openremote -f "${APP_DIR}/docker-compose.yml" -f "${APP_DIR}/docker-compose.override.yml" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
  fi
  printf '  Container : %s (%s)\n' "$id" "$APP_SLUG"
  printf '  Zustand   : %s\n' "$state"
  printf '  Service   : %s (%s)\n' "${svc:-unbekannt}" "$SERVICE_NAME"
  printf '  IP        : %s\n' "${ip:-<keine>}"
  printf '  Manager   : https://%s/manager/  (HTTP %s)\n' "${host:-<host>}" "${mcode:-000}"
  printf '  Keycloak  : https://%s/auth/admin/  (HTTP %s)\n' "${host:-<host>}" "${kcode:-000}"
  printf '  MQTT      : mqtts://%s:8883\n' "${host:-<host>}"
  if [ -n "$ps_out" ]; then
    printf '  Dienste:\n'
    printf '%s\n' "$ps_out" | sed 's/^/    /'
  fi
  if [ "$state" = "running" ] && [ "$svc" = "active" ] && [ "$kcode" = "200" ] \
     && [[ "$mcode" =~ ^(200|301|302|303|307|308)$ ]]; then
    return 0
  fi
  return 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  local id="$CTID"
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "Uninstall im non-interactive Modus benötigt --yes."
    fi
    if ! ask_yes_no "Container ${id} (${APP_NAME}) inkl. aller Daten wirklich löschen?" n; then
      msg_info "Abgebrochen."
      return 0
    fi
  fi
  if container_running; then
    pct stop "$id" --timeout 60 >/dev/null 2>&1 || true
  fi
  pct destroy "$id" --purge || die "Container ${id} konnte nicht gelöscht werden."
  msg_ok "Container ${id} (${APP_NAME}) entfernt (inkl. Daten/Volumes im Container)."
}

confirm_force_destroy() { # CTID
  local id="$1"
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "--force im non-interactive Modus benötigt --yes (löscht Container ${id} samt Daten)."
    fi
    if ! ask_yes_no "ACHTUNG: --force löscht bestehenden Container ${id} (${APP_NAME}) inkl. Daten. Wirklich?" n; then
      msg_info "Abgebrochen."
      exit 0
    fi
  fi
  msg_warn "Lösche bestehenden Container ${id} (--force)"
  pct stop "$id" --timeout 60 >/dev/null 2>&1 || true
  pct destroy "$id" --purge || die "Container ${id} konnte nicht gelöscht werden."
}

# ── Install ─────────────────────────────────────────────────────────────────
do_install() {
  local existing existing_host public_host tz_value

  # Bestehenden Container finden → Update anbieten (oder --force).
  if [ -n "$CTID" ]; then
    if pct status "$CTID" &>/dev/null; then
      existing_host=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ {print $2; exit}') || true
      if [ "$existing_host" = "$APP_SLUG" ]; then
        if (( FORCE )); then
          confirm_force_destroy "$CTID"
        else
          msg_info "Container '${APP_SLUG}' existiert bereits (${CTID}) – Update-Modus"
          do_update
          return 0
        fi
      else
        die "CT ${CTID} existiert bereits (Hostname: '${existing_host:-unbekannt}') – andere --id wählen."
      fi
    fi
  else
    existing=$(find_ct_by_hostname)
    if [ -n "$existing" ]; then
      if (( FORCE )); then
        confirm_force_destroy "$existing"
        CTID="$existing"
      else
        msg_info "Container '${APP_SLUG}' existiert bereits (${existing}) – Update-Modus"
        CTID="$existing"
        do_update
        return 0
      fi
    fi
  fi

  if [ -z "$CTID" ]; then
    CTID=$(next_free_id)
  fi

  # Interaktive Abfragen (Defaults in Klammern).
  if (( ! NON_INTERACTIVE )); then
    local input usb_input
    ask "Container-ID" "$CTID" input
    while ! validate_ctid "$input"; do
      ask "Container-ID" "$CTID" input
    done
    CTID="$input"

    ask "CPU-Kerne" "$CPU" CPU
    ask "RAM in MB" "$RAM" RAM
    ask "Swap in MB" "$SWAP" SWAP
    ask "Disk in GB" "$DISK" DISK

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" && "$STATIC_IP" != "dhcp" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Öffentlicher Hostname/Domain (leer = CT-IP)" "$PUBLIC_HOST" PUBLIC_HOST
    ask "Zeitzone" "$TZ_NAME" TZ_NAME
    TZ_SET=1
    ask "USB-Geräte am Host (z. B. /dev/ttyACM0:/dev/ttyS0, leer = keine)" "" usb_input
    if [ -n "$usb_input" ]; then USB_RAW+=" ${usb_input}"; fi

    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -base64 12)
  fi

  validate_args
  [[ -n "$ADMIN_PASSWORD" ]] || ADMIN_PASSWORD=$(gen_password)

  select_storage
  select_template
  validate_ctid "$CTID" || exit 1
  create_container

  if (( ${#USB_MAPS[@]} > 0 )); then
    apply_usb_config
    if (( USB_CHANGED )); then
      msg_info "Starte Container ${CTID} neu, damit die USB-Geräte durchgereicht werden"
      pct reboot "$CTID" >/dev/null 2>&1 || { pct stop "$CTID" >/dev/null 2>&1 || true; pct start "$CTID" >/dev/null 2>&1 || true; }
    fi
  fi

  wait_for_container

  if [ -n "$PUBLIC_HOST" ]; then
    public_host="$PUBLIC_HOST"
  else
    public_host="$CT_IP"
  fi
  tz_value="$TZ_NAME"

  push_and_run_inner "$CTID" "$public_host" "$tz_value"
  verify_installation "$CTID" "$public_host"
  print_summary "$CTID" "$CT_IP" "$public_host" "$ADMIN_PASSWORD"
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  if (( DEBUG )); then set -x; fi
  validate_args
  detect_cpu_compat
  require_root
  detect_local_checkout

  local rc=0
  case "$ACTION" in
    update)
      do_update
      exit 0
      ;;
    status)
      status_script || rc=$?
      exit "$rc"
      ;;
    uninstall)
      uninstall_script
      exit 0
      ;;
  esac

  do_install
}

main "$@"

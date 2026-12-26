#!/usr/bin/env bash
# =============================================================================
#  🧪 OpenRemoteServer – Mock-Harness
#  Testet install/openremote.sh gegen gemockte PVE-Umgebung (pct/pvesm/pveam/
#  pvesh/qm/curl/wget) und install/openremote-inner.sh in einem Sandbox-APP_DIR
#  mit gemocktem docker/systemctl/apt-get/curl.
#  Usage: bash harness/run.sh
# =============================================================================
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/openremote.sh"
INNER="$ROOT/install/openremote-inner.sh"
COMPOSE="$ROOT/deploy/docker-compose.yml"
for f in "$SCRIPT" "$INNER" "$COMPOSE"; do
  [[ -f "$f" ]] || { echo "✘ Datei fehlt: $f" >&2; exit 1; }
done

TMP=$(mktemp -d /tmp/openremote-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(behalten: $TMP)"; else rm -rf "$TMP"; fi
}
trap cleanup EXIT

BIN="$TMP/bin"
STATE="$TMP/state"
mkdir -p "$BIN" "$STATE"

PASSED=0
FAILED=0
CASES=0
CUR=""
OUT=""
RC=0

begin() { CUR="$1"; CASES=$((CASES + 1)); echo; echo "── ${CUR}"; }
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $1"; }
check_exit() { local want="$1" got="$2"; if [[ "$got" == "$want" ]]; then pass "Exit ${got}"; else fail "Exit ${got} (erwartet ${want})"; fi; }
check_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then pass "Ausgabe enthält: $1"; else fail "Ausgabe fehlt: $1"; fi; }
check_no_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then fail "Ausgabe enthält unerwartet: $1"; else pass "Ausgabe ohne: $1"; fi; }
check_grep() { local pat="$1" file="$2" msg="$3"; if [[ -f "$file" ]] && grep -Eq -- "$pat" "$file"; then pass "$msg"; else fail "$msg (in ${file#"$TMP"/})"; fi; }
check_not_grep() { local pat="$1" file="$2" msg="$3"; if [[ -f "$file" ]] && grep -Eq -- "$pat" "$file"; then fail "$msg (doch gefunden in ${file#"$TMP"/})"; else pass "$msg"; fi; }
check_contains_file() { local needle="$1" file="$2" msg="$3"; if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then pass "$msg"; else fail "$msg (in ${file#"$TMP"/})"; fi; }
check_not_contains_file() { local needle="$1" file="$2" msg="$3"; if [[ -f "$file" ]] && grep -Fq -- "$needle" "$file"; then fail "$msg (doch gefunden in ${file#"$TMP"/})"; else pass "$msg"; fi; }
check_file() { if [[ -f "$1" ]]; then pass "${2:-Datei vorhanden}"; else fail "${2:-Datei fehlt}: ${1#"$TMP"/}"; fi; }
check_not_file() { if [[ -f "$1" ]]; then fail "${2:-Datei unerwartet}: ${1#"$TMP"/}"; else pass "${2:-Datei nicht vorhanden}"; fi; }
run() { OUT=$(timeout 30 "$@" 2>&1); RC=$?; }

# ── Host-Mocks ──────────────────────────────────────────────────────────────
cat > "$BIN/pct" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
cmd="${1:-}"; shift || true
echo "pct ${cmd} $*" >> "$STATE/pct.log"
case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    for f in "$STATE"/ct-*; do
      [[ -e "$f" ]] || continue
      id="${f##*/ct-}"
      [[ "$id" =~ ^[0-9]+$ ]] || continue
      st="running"; [[ -f "$STATE/stopped-${id}" ]] && st="stopped"
      echo "${id}        ${st}                 ${MOCK_CT_NAME:-openremote}"
    done ;;
  status)
    id="${1:-}"
    if [[ -f "$STATE/ct-${id}" ]]; then
      if [[ -f "$STATE/stopped-${id}" ]]; then echo "status: stopped"; else echo "status: running"; fi
      exit 0
    fi
    echo "Configuration file does not exist" >&2; exit 1 ;;
  create)
    id="$1"; shift
    printf '%s\n' "$*" > "$STATE/ct-${id}-create.log"
    touch "$STATE/ct-${id}"
    rm -f "$STATE/stopped-${id}"
    exit 0 ;;
  set)
    id="${1:-}"; shift || true
    echo "${id} $*" >> "$STATE/set.log"
    if [[ "${1:-}" == --dev* ]]; then
      key="${1#--}"
      printf '%s: %s\n' "$key" "${2:-}" >> "$STATE/devs-${id}"
    fi
    exit 0 ;;
  config)
    id="${1:-}"
    [[ -f "$STATE/ct-${id}" ]] || { echo "Configuration file does not exist" >&2; exit 1; }
    echo "hostname: ${MOCK_CT_NAME:-openremote}"
    echo "onboot: 1"
    echo "unprivileged: 1"
    echo "cores: ${MOCK_CT_CORES:-4}"
    echo "memory: ${MOCK_CT_MEMORY:-4096}"
    echo "rootfs: ${MOCK_ROOTFS_STORAGE:-local}:vm-${id}-disk-0.raw,size=${MOCK_CT_DISK:-24}G"
    [[ -f "$STATE/devs-${id}" ]] && cat "$STATE/devs-${id}"
    exit 0 ;;
  reboot)  echo "reboot $*" >> "$STATE/reboot.log"; exit 0 ;;
  start)   rm -f "$STATE/stopped-${1:-}"; echo "$*" >> "$STATE/start.log"; exit 0 ;;
  stop)    touch "$STATE/stopped-${1:-}"; echo "$*" >> "$STATE/stop.log"; exit 0 ;;
  destroy) echo "$*" >> "$STATE/destroy.log"; rm -f "$STATE/ct-${1:-}" "$STATE/devs-${1:-}" "$STATE/stopped-${1:-}"; exit 0 ;;
  push)
    echo "$*" >> "$STATE/push.log"
    src="${2:-}"
    [[ -f "$src" ]] || { echo "push source missing: $src" >&2; exit 1; }
    exit 0 ;;
  exec)
    id="${1:-}"; shift || true
    [[ "${1:-}" == "--" ]] && shift
    echo "$*" >> "$STATE/exec.log"
    if [[ "$*" == *"ip -4 -o addr"* ]]; then
      echo "2: eth0    inet ${MOCK_CT_IP:-10.120.5.42}/24 scope global eth0"
      exit 0
    fi
    if [[ "$*" == *"hostname -I"* ]]; then
      echo "${MOCK_CT_IP:-10.120.5.42}"
      exit 0
    fi
    if [[ "$*" == *"systemctl is-active"* ]]; then
      if [[ "${MOCK_SVC_INACTIVE:-0}" == "1" ]]; then echo inactive; exit 3; fi
      echo active; exit 0
    fi
    if [[ "$*" == *"sed -n"* && "$*" == *".env"* ]]; then
      key=""
      [[ "$*" == *"OR_HOSTNAME"* ]] && key="OR_HOSTNAME"
      [[ "$*" == *"OR_ADMIN_PASSWORD"* ]] && key="OR_ADMIN_PASSWORD"
      if [[ -n "$key" && -f "$STATE/ct-env" ]]; then
        sed -n "s/^${key}=//p" "$STATE/ct-env" | head -n1
      fi
      exit 0
    fi
    if [[ "$*" == *"openremote-inner.sh"* ]]; then
      if [[ "${MOCK_INNER_RC:-0}" != "0" ]]; then
        echo "inneres Setup fehlgeschlagen (Mock)"
        exit "${MOCK_INNER_RC}"
      fi
      echo "inneres Setup ok (Mock)"
      exit 0
    fi
    if [[ "$*" == *"docker compose"* && "$*" == *" ps "* ]]; then
      printf '%s\n' "proxy running" "postgresql running" "keycloak running" "manager running"
      exit 0
    fi
    exit 0 ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesm" <<'MOCK'
#!/usr/bin/env bash
case "${MOCK_PVESM:-host}" in
  thin)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        43867428        23599988   61.68%"
    echo "local-lvm     lvmthin     active       165195776        20000000       145195776   12.00%" ;;
  full)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        70000000         1126168   98.42%"
    echo "local-lvm     lvmthin     active       165195776       164000000         1195776   99.28%" ;;
  *)
    echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
    echo "local             dir     active        71126168        30668324        36799092   43.12%"
    echo "local-lvm     lvmthin     active       165195776       130934172        34261603   79.26%" ;;
esac
MOCK

cat > "$BIN/pveam" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?}"
case "${1:-}" in
  update) exit 0 ;;
  available)
    echo "system          debian-12-standard_12.12-1_amd64.tar.zst"
    echo "system          debian-13-standard_13.6-1_amd64.tar.zst"
    echo "system          debian-13-standard_13.6-1_arm64.tar.zst"
    ;;
  list)
    storage="${2:-local}"
    echo "NAME                                                         SIZE"
    if [[ "${MOCK_PVEAM_HAVE:-1}" == "1" ]]; then
      echo "${storage}:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst    118.00MB"
      echo "${storage}:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst    123.93MB"
    fi
    if [[ -f "$STATE/pveam-downloaded" ]]; then
      echo "${storage}:vztmpl/$(cat "$STATE/pveam-downloaded")    123.93MB"
    fi ;;
  download)
    echo "${3:-}" > "$STATE/pveam-downloaded"
    echo "download ${2:-} ${3:-}" >> "$STATE/pveam.log"
    exit 0 ;;
  *) exit 0 ;;
esac
MOCK

cat > "$BIN/pvesh" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "get /cluster/nextid" ]]; then echo '"125"'; fi
exit 0
MOCK

cat > "$BIN/qm" <<'MOCK'
#!/usr/bin/env bash
id="${2:-}"
if [[ -n "${MOCK_VM_OCCUPIED:-}" && "$id" == "$MOCK_VM_OCCUPIED" ]]; then
  echo "status: running"; exit 0
fi
exit 1
MOCK

cat > "$BIN/curl" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:-/tmp}"
echo "curl $*" >> "$STATE/curl.log" 2>/dev/null || true
if [[ "$*" == *"%{http_code}"* ]]; then
  case "$*" in
    *openid-configuration*) echo "${MOCK_KC_CODE:-200}" ;;
    *"/manager/"*)          echo "${MOCK_MANAGER_CODE:-200}" ;;
    *)                      echo "${MOCK_HTTP_CODE:-200}" ;;
  esac
  exit 0
fi
exit 0
MOCK

cat > "$BIN/wget" <<'MOCK'
#!/usr/bin/env bash
STATE="${MOCK_STATE:-/tmp}"
echo "wget $*" >> "$STATE/wget.log" 2>/dev/null || true
prev=""; dest=""; url=""
for a in "$@"; do
  if [[ "$prev" == "-qLO" || "$prev" == "-qO" ]]; then dest="$a"; fi
  prev="$a"; url="$a"
done
case "$url" in
  *openremote-inner.sh) cp "${MOCK_REPO_DIR:?}/install/openremote-inner.sh" "$dest" || exit 1 ;;
  *docker-compose.yml)  cp "${MOCK_REPO_DIR:?}/deploy/docker-compose.yml" "$dest" || exit 1 ;;
  *) exit 1 ;;
esac
exit 0
MOCK

cat > "$BIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == "--print-architecture" ]] && echo amd64
exit 0
MOCK
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"

export MOCK_STATE="$STATE"
export MOCK_REPO_DIR="$ROOT"
export OR_CPU_COMPAT=0

# Root-Check im Test überspringen (Harness läuft nicht als root).
sed 's/^require_root() {$/require_root() { return 0  # MOCK/' "$SCRIPT" > "$TMP/install-under-test.sh"
UT="$TMP/install-under-test.sh"

reset_host() {
  rm -f "$STATE"/* 2>/dev/null || true
  unset MOCK_PVESM MOCK_PVEAM_HAVE MOCK_INNER_RC MOCK_VM_OCCUPIED MOCK_SVC_INACTIVE \
        MOCK_KC_CODE MOCK_MANAGER_CODE MOCK_HTTP_CODE MOCK_CT_IP MOCK_CT_NAME \
        MOCK_ROOTFS_STORAGE MOCK_CT_CORES MOCK_CT_MEMORY MOCK_CT_DISK \
        CTID CPU RAM SWAP DISK STORAGE TEMPLATE_STORAGE STATIC_IP GATEWAY \
        PUBLIC_HOST TZ ADMIN_PASSWORD USB_DEVICES 2>/dev/null || true
  printf 'OR_HOSTNAME=10.120.5.42\nOR_ADMIN_PASSWORD=fakepass123\n' > "$STATE/ct-env"
}

# =============================================================================
echo "═══ HOST-INSTALLER ═══"

# 1) --help
begin "Host: --help"
reset_host
run bash "$UT" --help
check_exit 0 "$RC"
check_out "--non-interactive"
check_out "--usb"

# 2) Frischer Install (thin voll → Fallback local)
begin "Host: frischer Install, Thin-Pool-Reserve greift → local"
reset_host
run env CTID=125 CT_PASSWORD=testpass bash "$UT" --non-interactive
check_exit 0 "$RC"
check_out "local (35.1 GB frei)"
check_out "https://10.120.5.42/manager/"
check_contains_file "--unprivileged 1" "$STATE/ct-125-create.log" "pct create unprivileged"
check_contains_file "--hostname openremote" "$STATE/ct-125-create.log" "pct create hostname"
check_contains_file "--rootfs local:24" "$STATE/ct-125-create.log" "pct create rootfs auf local"
check_contains_file "--cores 4" "$STATE/ct-125-create.log" "pct create 4 Kerne"
check_contains_file "--memory 4096" "$STATE/ct-125-create.log" "pct create 4096 MB RAM"
check_contains_file "--onboot 1" "$STATE/ct-125-create.log" "pct create onboot"
check_contains_file "--start 1" "$STATE/ct-125-create.log" "pct create start"
check_contains_file "--features nesting=1,keyctl=1" "$STATE/ct-125-create.log" "pct create Docker-Features"
check_contains_file "--onboot 1" "$STATE/set.log" "onboot explizit pct set"
check_contains_file "PUBLIC_HOST=10.120.5.42" "$STATE/exec.log" "Inner bekommt PUBLIC_HOST"
check_contains_file "ADMIN_PASSWORD=" "$STATE/exec.log" "Inner bekommt generiertes Admin-Passwort"
check_contains_file "MANAGER_CPU_COMPAT=0" "$STATE/exec.log" "CPU_COMPAT=0 durchgereicht"
if printf '%s' "$OUT" | grep -Eq '^  Login         : admin / [0-9a-f]{32}$'; then pass "Admin-Passwort (32 Hex) in Summary"; else fail "Admin-Passwort in Summary fehlt"; fi
check_out "Update        : CTID=125 bash -c"
check_out "raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh"
check_contains_file "openremote-inner.sh" "$STATE/push.log" "Inner-Skript gepusht"
check_contains_file "docker-compose.yml" "$STATE/push.log" "Compose gepusht"
check_contains_file "openid-configuration" "$STATE/curl.log" "Keycloak-HTTP-Check"
check_contains_file "/manager/" "$STATE/curl.log" "Manager-HTTP-Check"

# 3) Gesunder Thin-Pool → local-lvm
begin "Host: frischer Install, Thin-Pool frei → local-lvm"
reset_host
run env CTID=126 CT_PASSWORD=testpass MOCK_PVESM=thin bash "$UT" --non-interactive
check_exit 0 "$RC"
check_out "local-lvm (Thin-Pool"
check_contains_file "--rootfs local-lvm:24" "$STATE/ct-126-create.log" "pct create rootfs auf local-lvm"

# 4) Alles voll → Abbruch
begin "Host: alles voll → Abbruch vor pct create"
reset_host
run env CTID=127 CT_PASSWORD=testpass MOCK_PVESM=full bash "$UT" --non-interactive
check_exit 1 "$RC"
check_out "Kein Storage hat genug freien Platz"
check_not_file "$STATE/ct-127-create.log" "kein pct create bei vollem Storage"

# 5) USB durchreichen
begin "Host: --usb /dev/null:/dev/ttyS0 → pct dev0 + reboot + Override-Env"
reset_host
run env CTID=128 CT_PASSWORD=testpass bash "$UT" --non-interactive --usb /dev/null:/dev/ttyS0
check_exit 0 "$RC"
check_contains_file "128 --dev0 path=/dev/null,mode=0666" "$STATE/set.log" "pct set --dev0"
check_contains_file "reboot 128" "$STATE/reboot.log" "Neustart für USB-Konfig"
check_contains_file "USB_MAPPINGS=/dev/null:/dev/ttyS0" "$STATE/exec.log" "USB_MAPPINGS an Inner"
check_out "USB           : /dev/null:/dev/ttyS0"

# 6) USB ungültig
begin "Host: --usb mit nicht vorhandenem Gerät → Fehler"
reset_host
run env CTID=129 bash "$UT" --non-interactive --usb /dev/ttyACM99
check_exit 1 "$RC"
check_out "nicht gefunden"

# 7) ID-Kollision mit VM
begin "Host: ID 107 ist VM → Abbruch"
reset_host
run env CTID=107 MOCK_VM_OCCUPIED=107 bash "$UT" --non-interactive
check_exit 1 "$RC"
check_out "VM 107 existiert bereits"
check_not_file "$STATE/ct-107-create.log" "kein pct create bei VM-Kollision"

# 8) Template-Download-Pfad
begin "Host: Template nicht vorhanden → pveam download (arch amd64)"
reset_host
run env CTID=130 MOCK_PVEAM_HAVE=0 bash "$UT" --non-interactive
check_exit 0 "$RC"
check_contains_file "download local debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/pveam.log" "pveam download amd64"
check_contains_file "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "$STATE/ct-130-create.log" "Template-Vol-ID korrekt"

# 9) One-Liner-Formen
begin "Host: One-Liner mit --, ohne -- und mit Quote-Token"
reset_host
code=$(cat "$UT")
run env CTID=131 CT_PASSWORD=testpass bash -c "$code" -- --non-interactive
check_exit 0 "$RC"
check_contains_file "raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote-inner.sh" "$STATE/wget.log" "Download vom Raw-URL"
check_no_out "Nutze lokale Projektdateien"
reset_host
run env CTID=132 CT_PASSWORD=testpass bash -c "$code" --non-interactive
check_exit 0 "$RC"
reset_host
run env CTID=133 CT_PASSWORD=testpass bash -c "$code" -- --non-interactive '"'
check_exit 0 "$RC"

# 10) Update (inkl. IP-Wechsel-Erkennung)
begin "Host: --update erhält .env, erkennt geänderte CT-IP"
reset_host
touch "$STATE/ct-125"
printf 'OR_HOSTNAME=10.120.5.41\nOR_ADMIN_PASSWORD=fakepass123\nTZ=Europe/Berlin\n' > "$STATE/ct-env"
run env CTID=125 bash "$UT" --update --non-interactive
check_exit 0 "$RC"
check_out "Aktualisiere OpenRemote-Stack"
check_contains_file "PUBLIC_HOST=10.120.5.42" "$STATE/exec.log" "PUBLIC_HOST auf neue IP aktualisiert"
check_contains_file "TZ_VALUE=" "$STATE/exec.log" "TZ nicht überschrieben"
check_out "Login         : admin / fakepass123"
check_not_file "$STATE/ct-125-create.log" "Update legt keinen neuen CT an"

# 11) Status
begin "Host: --status"
reset_host
touch "$STATE/ct-125"
run env CTID=125 bash "$UT" --status
check_exit 0 "$RC"
check_out "Service   : active (openremote)"
check_out "https://10.120.5.42/manager/"
check_out "HTTP 200"

# 12) Uninstall-Schutz + --yes
begin "Host: --uninstall (Schutz + --yes)"
reset_host
touch "$STATE/ct-125"
run env CTID=125 bash "$UT" --uninstall --non-interactive
check_exit 1 "$RC"
check_out "benötigt --yes"
check_not_file "$STATE/destroy.log" "kein destroy ohne --yes"
run env CTID=125 bash "$UT" --uninstall --non-interactive --yes
check_exit 0 "$RC"
check_contains_file "125 --purge" "$STATE/destroy.log" "pct destroy --purge"

# 13) Unbekannte Option
begin "Host: unbekannte Option"
reset_host
run bash "$UT" --gibtwirklichnicht
check_exit 1 "$RC"
check_out "Unbekannte Option"

# 14) Idempotenz: bestehender CT per Hostname → Update
begin "Host: bestehender CT (Hostname) → automatischer Update-Modus"
reset_host
touch "$STATE/ct-125"
run env CTID= bash "$UT" --non-interactive
check_exit 0 "$RC"
check_out "Update-Modus"
check_out "Aktualisiere OpenRemote-Stack"
check_not_file "$STATE/ct-125-create.log" "kein neuer CT"

# 15) --force
begin "Host: --force braucht --yes und baut neu"
reset_host
touch "$STATE/ct-125"
run env CTID=125 bash "$UT" --force --non-interactive
check_exit 1 "$RC"
check_out "benötigt --yes"
run env CTID=125 CT_PASSWORD=testpass bash "$UT" --force --non-interactive --yes
check_exit 0 "$RC"
check_contains_file "125 --purge" "$STATE/destroy.log" "alter CT gelöscht"
check_file "$STATE/ct-125-create.log" "neuer CT erstellt"

# 16) Update mit neuem USB-Gerät
begin "Host: --update --usb ergänzt Gerät"
reset_host
touch "$STATE/ct-125"
run env CTID=125 bash "$UT" --update --non-interactive --usb /dev/null:/dev/ttyS9
check_exit 0 "$RC"
check_contains_file "125 --dev0 path=/dev/null,mode=0666" "$STATE/set.log" "USB bei Update gesetzt"
check_contains_file "reboot 125" "$STATE/reboot.log" "Reboot nach USB-Set"
check_contains_file "USB_MAPPINGS=/dev/null:/dev/ttyS9" "$STATE/exec.log" "USB_MAPPINGS an Inner"

# 16b) CPU-Kompatibilitätsmodus (ohne AVX2)
begin "Host: OR_CPU_COMPAT=1 → ubi9-Kompatibilitätsmodus an Inner"
reset_host
run env CTID=134 CT_PASSWORD=testpass OR_CPU_COMPAT=1 bash "$UT" --non-interactive
check_exit 0 "$RC"
check_out "CPU ohne AVX2"
check_out "ubi9-Kompatibilitäts-Build"
check_contains_file "MANAGER_CPU_COMPAT=1" "$STATE/exec.log" "CPU_COMPAT=1 durchgereicht"
check_out "CPU-Modus     : x86-64-v2"

# 17) Status ohne Container
begin "Host: --status ohne Container"
reset_host
run env CTID= bash "$UT" --status --non-interactive
check_exit 1 "$RC"
check_out "Kein Container mit Hostname"

# =============================================================================
echo
echo "═══ INNER-INSTALLER ═══"

INNERBIN="$TMP/inner-bin"
mkdir -p "$INNERBIN"

cat > "$INNERBIN/apt-get" <<'MOCK'
#!/usr/bin/env bash
echo "apt-get $*" >> "${MOCK_STATE:?}/inner-apt.log"
exit 0
MOCK
cat > "$INNERBIN/docker" <<'MOCK'
#!/usr/bin/env bash
echo "docker $*" >> "${MOCK_STATE:?}/inner-docker.log"
if [[ "${1:-}" == "build" ]]; then
  prev=""
  for a in "$@"; do
    if [[ "$prev" == "-f" && -f "$a" ]]; then cp "$a" "${MOCK_STATE:?}/built-manager.Dockerfile"; fi
    prev="$a"
  done
fi
exit 0
MOCK
cat > "$INNERBIN/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "systemctl $*" >> "${MOCK_STATE:?}/inner-systemctl.log"
exit 0
MOCK
cat > "$INNERBIN/curl" <<'MOCK'
#!/usr/bin/env bash
echo "curl $*" >> "${MOCK_STATE:?}/inner-curl.log"
if [[ "$*" == *"%{http_code}"* ]]; then
  echo "${MOCK_CURL_CODE:-200}"
  exit 0
fi
exit 0
MOCK
cat > "$INNERBIN/timedatectl" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$INNERBIN"/*

# PATH im Inner-Script auf die Mock-Bin umbiegen (nur Testkopie).
sed "s|^export PATH=.*|export PATH=\"${INNERBIN}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"|" \
  "$INNER" > "$TMP/inner-under-test.sh"
INNER_UT="$TMP/inner-under-test.sh"
ICASE=0

run_inner() { # <audit-dir> [extra env...]
  local dir="$1"; shift
  ICASE=$((ICASE + 1))
  local app="$dir/opt/openremote" sys="$dir/etc/systemd/system" ist="$dir/state"
  mkdir -p "$app" "$sys" "$ist"
  OUT=$(timeout 30 env \
    APP_DIR="$app" \
    SRC_COMPOSE="${INNER_SRC:-$COMPOSE}" \
    SYSTEMD_DIR="$sys" \
    PUBLIC_HOST="${INNER_PUBLIC_HOST:-10.120.5.42}" \
    ADMIN_PASSWORD="${INNER_ADMIN_PASSWORD-testadminpw}" \
    TZ_VALUE="${INNER_TZ:-Europe/Berlin}" \
    USB_MAPPINGS="${INNER_USB:-}" \
    MANAGER_CPU_COMPAT="${INNER_COMPAT:-0}" \
    SRC_MANAGER_DOCKERFILE="${INNER_MGR_DOCKERFILE:-}" \
    HEALTH_TRIES="${INNER_TRIES:-2}" \
    HEALTH_SLEEP=0 \
    MOCK_STATE="$ist" \
    MOCK_CURL_CODE="${MOCK_CURL_CODE:-200}" \
    PATH="$INNERBIN:$PATH" \
    bash "$INNER_UT" 2>&1)
  RC=$?
  I_APP="$app"; I_SYS="$sys"; I_STATE="$ist"
}

# I1) Frischer Inner-Install
begin "Inner: frischer Install (Docker, .env, Override, systemd, Health)"
DIR="$TMP/inner1"
run_inner "$DIR"
check_exit 0 "$RC"
check_file "$I_APP/docker-compose.yml" "Compose kopiert"
check_file "$I_APP/docker-compose.override.yml" "Override angelegt"
check_file "$I_APP/.env" ".env angelegt"
check_contains_file "OR_HOSTNAME=10.120.5.42" "$I_APP/.env" ".env OR_HOSTNAME"
check_contains_file "OR_ADMIN_PASSWORD=testadminpw" "$I_APP/.env" ".env Admin-PW"
check_contains_file "TZ=Europe/Berlin" "$I_APP/.env" ".env TZ"
check_contains_file "services: {}" "$I_APP/docker-compose.override.yml" "leerer Override gültig"
check_file "$I_SYS/openremote.service" "systemd-Unit"
check_contains_file "ExecStart=/usr/bin/docker compose -p openremote" "$I_SYS/openremote.service" "Unit ExecStart"
check_contains_file "up -d --remove-orphans" "$I_SYS/openremote.service" "Unit up"
check_contains_file "docker compose -p openremote -f $I_APP/docker-compose.yml -f $I_APP/docker-compose.override.yml config -q" "$I_STATE/inner-docker.log" "compose config -q"
check_contains_file "pull --quiet" "$I_STATE/inner-docker.log" "compose pull"
check_not_contains_file "pull --quiet proxy" "$I_STATE/inner-docker.log" "normaler Modus pullt alle Services"
check_contains_file "up -d --remove-orphans" "$I_STATE/inner-docker.log" "compose up"
check_contains_file "daemon-reload" "$I_STATE/inner-systemctl.log" "systemctl daemon-reload"
check_contains_file "enable openremote" "$I_STATE/inner-systemctl.log" "systemctl enable"
check_contains_file "restart openremote" "$I_STATE/inner-systemctl.log" "systemctl restart"
check_contains_file "openid-configuration" "$I_STATE/inner-curl.log" "Keycloak-Healthcheck"
check_contains_file "https://127.0.0.1/manager/" "$I_STATE/inner-curl.log" "Manager-Healthcheck"

# I2) Update erhält .env-Werte, aktualisiert OR_HOSTNAME
begin "Inner: Update erhält Admin-PW + SMTP, aktualisiert OR_HOSTNAME"
printf '# custom\nOR_EMAIL_HOST=smtp.example.de\n' >> "$I_APP/.env"
INNER_PUBLIC_HOST=10.120.5.43 INNER_ADMIN_PASSWORD=ignored INNER_TZ="" run_inner "$DIR"
check_exit 0 "$RC"
check_contains_file "OR_HOSTNAME=10.120.5.43" "$I_APP/.env" "OR_HOSTNAME aktualisiert"
check_contains_file "OR_ADMIN_PASSWORD=testadminpw" "$I_APP/.env" "Admin-PW erhalten"
check_not_contains_file "OR_ADMIN_PASSWORD=ignored" "$I_APP/.env" "übergebenes PW nicht übernommen"
check_contains_file "OR_EMAIL_HOST=smtp.example.de" "$I_APP/.env" "SMTP erhalten"
check_contains_file "# custom" "$I_APP/.env" "Kommentar erhalten"
check_contains_file "TZ=Europe/Berlin" "$I_APP/.env" "TZ erhalten"

# I3) USB-Override + Erhalt ohne erneute --usb-Angabe
begin "Inner: USB-Override schreiben und ohne USB-Angabe erhalten"
DIR="$TMP/inner3"
INNER_USB="/dev/ttyACM0:/dev/ttyS0 /dev/ttyUSB0" run_inner "$DIR"
check_exit 0 "$RC"
check_contains_file "- /dev/ttyACM0:/dev/ttyS0" "$I_APP/docker-compose.override.yml" "ACM-Mapping"
check_contains_file "- /dev/ttyUSB0:/dev/ttyUSB0" "$I_APP/docker-compose.override.yml" "USB-Mapping gleicher Pfad"
check_contains_file "zwave-data:/zwave" "$I_APP/docker-compose.override.yml" "Z-Wave-Volume"
INNER_USB="" run_inner "$DIR"
check_exit 0 "$RC"
check_contains_file "- /dev/ttyACM0:/dev/ttyS0" "$I_APP/docker-compose.override.yml" "Override bei Update erhalten"

# I3b) CPU-Kompatibilitätsmodus (ubi9-Manager-Build)
begin "Inner: CPU-Compat baut Manager mit ubi9 aus offiziellem Image"
cat > "$TMP/manager-fixture.Dockerfile" <<'FIXTURE'
FROM registry.access.redhat.com/ubi10/openjdk-21-runtime:1.24-25
USER root
ARG OR_HOSTNAME=localhost
ENV OR_HOSTNAME=${OR_HOSTNAME}

RUN mkdir -p /deployment/manager/extensions
WORKDIR /opt/app

ADD lib /opt/app/lib
ADD opentelemetry /opt/opentelemetry
ADD web /opt/web
ADD map /opt/map

EXPOSE 8080
HEALTHCHECK --interval=5s --timeout=60s --start-period=5s --retries=120 CMD curl --fail --silent http://localhost:8080 || exit 1

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
COPY heapdump-rename.sh /heapdump-rename.sh
RUN chmod +x /heapdump-rename.sh
ENTRYPOINT ["/entrypoint.sh"]
FIXTURE
DIR="$TMP/inner3b"
INNER_COMPAT=1 INNER_MGR_DOCKERFILE="$TMP/manager-fixture.Dockerfile" run_inner "$DIR"
check_exit 0 "$RC"
check_contains_file "pull openremote/manager:latest" "$I_STATE/inner-docker.log" "Upstream-Manager gepullt"
check_contains_file "tag openremote/manager:latest openremote/manager:cpu-compat-upstream" "$I_STATE/inner-docker.log" "Staging-Tag gesetzt"
check_contains_file "build -t openremote/manager:latest -f" "$I_STATE/inner-docker.log" "Compat-Image gebaut"
check_contains_file "rmi openremote/manager:cpu-compat-upstream" "$I_STATE/inner-docker.log" "Staging-Tag entfernt"
check_contains_file "pull --quiet proxy postgresql keycloak" "$I_STATE/inner-docker.log" "nur übrige Services gepullt"
check_not_grep 'pull --quiet$' "$I_STATE/inner-docker.log" "kein voller compose pull im Compat-Modus"
check_contains_file "FROM registry.access.redhat.com/ubi9/openjdk-21-runtime:latest" "$I_STATE/built-manager.Dockerfile" "FROM auf ubi9 getauscht"
check_contains_file "COPY --from=openremote/manager:cpu-compat-upstream /opt/app/lib /opt/app/lib" "$I_STATE/built-manager.Dockerfile" "App-Dateien aus offiziellem Image"
check_contains_file "COPY --from=openremote/manager:cpu-compat-upstream /entrypoint.sh /entrypoint.sh" "$I_STATE/built-manager.Dockerfile" "Entrypoint kopiert"
check_contains_file "ENV OR_HOSTNAME=\${OR_HOSTNAME}" "$I_STATE/built-manager.Dockerfile" "ENV-Block erhalten"
check_not_grep '^ADD ' "$I_STATE/built-manager.Dockerfile" "keine ADD-Zeilen mehr"
check_not_grep '^COPY (entrypoint|heapdump)' "$I_STATE/built-manager.Dockerfile" "keine lokalen COPY-Zeilen mehr"

# I4) Health-Fehler
begin "Inner: Health-Timeout → Fehler + Diagnose-Logs"
DIR="$TMP/inner4"
MOCK_CURL_CODE=503 INNER_TRIES=1 run_inner "$DIR"
if [[ "$RC" -ne 0 ]]; then pass "Exit ${RC} != 0"; else fail "Exit 0 trotz Health-Fehler"; fi
check_out "Keycloak antwortet nicht"
check_contains_file "logs --tail 80" "$I_STATE/inner-docker.log" "Logs bei Health-Fehler ausgegeben"

# I5) Falsche Compose-Datei
begin "Inner: Compose ohne openremote/manager → Abbruch"
DIR="$TMP/inner5"
mkdir -p "$DIR"
printf 'services:\n  foo:\n    image: bar\n' > "$DIR/bad-compose.yml"
INNER_SRC="$DIR/bad-compose.yml" run_inner "$DIR"
if [[ "$RC" -ne 0 ]]; then pass "Exit ${RC} != 0"; else fail "Exit 0 trotz falscher Compose"; fi
check_out "ohne openremote/manager"

# I6) Admin-PW wird generiert, wenn leer
begin "Inner: leeres Admin-PW → 32-Hex-Passwort in .env"
DIR="$TMP/inner6"
INNER_ADMIN_PASSWORD="" run_inner "$DIR"
check_exit 0 "$RC"
check_grep '^OR_ADMIN_PASSWORD=[0-9a-f]{32}$' "$I_APP/.env" "generiertes Admin-PW"

# =============================================================================
echo
echo "════════════════════════════════════════════════════════════════"
echo "Case-Gruppen: ${CASES} · Checks bestanden: ${PASSED} · Fehlgeschlagen: ${FAILED}"
if (( FAILED > 0 )); then
  echo "ERGEBNIS: FEHLGESCHLAGEN"
  exit 1
fi
echo "ERGEBNIS: ALLE CASES GRÜN"

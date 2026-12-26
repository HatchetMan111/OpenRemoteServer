#!/usr/bin/env bash
# =============================================================================
#  OpenRemoteServer – In-Container-Setup (läuft im LXC, nicht auf dem Host)
#  OPENREMOTE-INNER-VERSION 1
#
#  Installiert Docker CE (offizielles Debian-Repo), legt /opt/openremote an,
#  schreibt .env + docker-compose.yml (+ optionalen USB-Override), startet den
#  offiziellen OpenRemote-Stack (proxy, postgresql, keycloak, manager) über
#  eine systemd-Unit und wartet auf Keycloak + Manager hinter dem HTTPS-Proxy.
#  Idempotent: bei Update bleiben .env, Override und Docker-Volumes erhalten.
# =============================================================================
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/opt/openremote}"
SRC_COMPOSE="${SRC_COMPOSE:-/root/openremote-compose.yml}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
SERVICE_NAME="openremote"
COMPOSE_PROJECT="openremote"
PUBLIC_HOST="${PUBLIC_HOST:-}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
TZ_VALUE="${TZ_VALUE:-}"
USB_MAPPINGS="${USB_MAPPINGS:-}"          # Leerzeichen-getrennt: /dev/host[:/dev/container]
MANAGER_CPU_COMPAT="${MANAGER_CPU_COMPAT:-0}"  # 1 = x86_64 ohne AVX2 → Manager mit ubi9-Runtime bauen
SRC_MANAGER_DOCKERFILE="${SRC_MANAGER_DOCKERFILE:-}"  # optional (Tests): lokale Upstream-Dockerfile
HEALTH_TRIES="${HEALTH_TRIES:-180}"       # 180 × 2 s = 360 s Ersteinrichtung
HEALTH_SLEEP="${HEALTH_SLEEP:-2}"
DEFAULT_TZ="Europe/Berlin"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive

info() { echo "ℹ $*"; }
ok()   { echo "✔ $*"; }
warn() { echo "⚠ $*" >&2; }
die()  { echo "✘ $*" >&2; exit 1; }

COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
OVERRIDE_FILE="${APP_DIR}/docker-compose.override.yml"
ENV_FILE="${APP_DIR}/.env"

compose() {
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" -f "$OVERRIDE_FILE" "$@"
}

apt_install() {
    local attempt ok=0
    for attempt in 1 2 3 4 5; do
        if apt-get update -qq -o Acquire::Retries=3 \
           && apt-get install -y -qq "$@"; then
            ok=1
            break
        fi
        warn "apt-Versuch ${attempt} fehlgeschlagen (evtl. Lock) – warte 10 s"
        sleep 10
    done
    [ "$ok" -eq 1 ] || die "apt-Installation fehlgeschlagen: $*"
    apt-get check >/dev/null || die "apt-get check fehlgeschlagen"
}

install_docker() {
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        info "Docker bereits vorhanden: $(docker --version 2>/dev/null | head -1)"
        return 0
    fi

    info "Docker CE installieren (offizielles Debian-Repo)"
    mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
    curl -fsSL --retry 3 --retry-delay 2 -o /etc/apt/keyrings/docker.asc \
        https://download.docker.com/linux/debian/gpg \
        || die "Docker-GPG-Key nicht ladbar (https://download.docker.com/linux/debian/gpg). Debug: pct enter <CT> && curl -fsSL https://download.docker.com/linux/debian/gpg | head"
    chmod a+r /etc/apt/keyrings/docker.asc

    local codename arch
    codename="$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true)"
    codename="${codename:-bookworm}"
    arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
        "$arch" "$codename" > /etc/apt/sources.list.d/docker.list

    apt_install docker-ce docker-ce-cli containerd.io docker-compose-plugin

    command -v docker >/dev/null 2>&1 || die "docker fehlt nach der Installation (PATH: $PATH)"
    docker compose version >/dev/null 2>&1 || die "docker compose (v2-Plugin) fehlt. Debug: pct enter <CT> && ls /usr/libexec/docker/cli-plugins/"
    ok "Docker CE installiert: $(docker --version 2>/dev/null | head -1)"
}

start_docker() {
    systemctl enable docker >/dev/null 2>&1 || true
    if ! docker info >/dev/null 2>&1; then
        systemctl start docker >/dev/null 2>&1 || true
        local i
        for ((i = 1; i <= 30; i++)); do
            docker info >/dev/null 2>&1 && break
            sleep 1
        done
    fi
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht. Debug: pct enter <CT> && systemctl status docker && journalctl -u docker -e"
    ok "Docker-Daemon bereit"
}

# Schlüssel in .env setzen/ergänzen, ohne andere Zeilen anzufassen.
set_env_value() {
    local file=$1 key=$2 value=$3 tmp
    tmp="$(mktemp "${file}.XXXXXX")"
    awk -v k="$key" -v v="$value" '
        BEGIN { done = 0 }
        index($0, k "=") == 1 { if (!done) { print k "=" v; done = 1 } next }
        { print }
        END { if (!done) print k "=" v }
    ' "$file" > "$tmp"
    mv "$tmp" "$file"
    chmod 600 "$file"
}

write_override() {
    if [ -n "$USB_MAPPINGS" ]; then
        local spec host cont tmp
        tmp="$(mktemp "${OVERRIDE_FILE}.XXXXXX")"
        {
            echo "# OpenRemoteServer – USB-Passthrough für den Manager-Container"
            echo "volumes:"
            echo "  zwave-data:"
            echo "services:"
            echo "  manager:"
            echo "    devices:"
            for spec in $USB_MAPPINGS; do
                host="${spec%%:*}"
                cont="${spec#*:}"
                if [ "$spec" = "$host" ]; then cont="$host"; fi
                [[ "$host" =~ ^/dev/[A-Za-z0-9._/-]+$ && "$host" != *".."* ]] \
                    || die "Ungültiger USB-Host-Pfad: $host"
                [[ "$cont" =~ ^/dev/[A-Za-z0-9._/-]+$ && "$cont" != *".."* ]] \
                    || die "Ungültiger USB-Container-Pfad: $cont"
                printf '      - %s:%s\n' "$host" "$cont"
            done
            echo "    volumes:"
            echo "      - zwave-data:/zwave"
        } > "$tmp"
        mv "$tmp" "$OVERRIDE_FILE"
        chmod 644 "$OVERRIDE_FILE"
        ok "USB-Override geschrieben (${USB_MAPPINGS})"
    elif [ ! -f "$OVERRIDE_FILE" ]; then
        printf '# OpenRemoteServer – keine USB-Geräte durchgereicht\nservices: {}\n' > "$OVERRIDE_FILE"
        chmod 644 "$OVERRIDE_FILE"
        ok "Compose-Override (leer) angelegt"
    else
        info "Vorhandenen Compose-Override beibehalten"
    fi
}

write_config() {
    info "Schreibe Konfiguration unter ${APP_DIR}"
    [ -s "$SRC_COMPOSE" ] || die "Compose-Datei fehlt (${SRC_COMPOSE})"
    if ! grep -F "openremote/manager" "$SRC_COMPOSE" >/dev/null; then
        die "Compose-Datei ohne openremote/manager – falsche Datei/CDN-Lag?"
    fi

    mkdir -p "$APP_DIR" "$APP_DIR/deployment"
    install -m 0644 "$SRC_COMPOSE" "${COMPOSE_FILE}.tmp"
    mv "${COMPOSE_FILE}.tmp" "$COMPOSE_FILE"
    ok "docker-compose.yml aktualisiert"

    local existing_host="" existing_pass="" existing_tz="" env_exists=0 k v
    if [ -f "$ENV_FILE" ]; then
        env_exists=1
        while IFS='=' read -r k v; do
            case "$k" in
                OR_HOSTNAME)       existing_host="$v" ;;
                OR_ADMIN_PASSWORD) existing_pass="$v" ;;
                TZ)                existing_tz="$v" ;;
            esac
        done < "$ENV_FILE"
    fi

    local final_host="${PUBLIC_HOST:-${existing_host:-}}"
    local final_pass="${existing_pass:-${ADMIN_PASSWORD:-}}"
    if [ -z "$final_pass" ]; then
        command -v openssl >/dev/null 2>&1 || die "openssl fehlt zur Passwort-Erzeugung"
        final_pass="$(openssl rand -hex 16)"
    fi
    [ -n "$final_host" ] || die "Kein OR_HOSTNAME/PUBLIC_HOST übergeben"
    local final_tz="${TZ_VALUE:-${existing_tz:-$DEFAULT_TZ}}"

    if [ "$env_exists" -eq 0 ]; then
        cat > "$ENV_FILE" <<EOF
# OpenRemote – Konfiguration (von OpenRemoteServer-Installer erzeugt)
# Nachträgliche Änderungen bleiben bei "--update" erhalten.
OR_HOSTNAME=${final_host}
OR_ADMIN_PASSWORD=${final_pass}
TZ=${final_tz}

# Optional (siehe https://github.com/openremote/core/blob/main/profile/deploy.yml):
# OR_EMAIL_ADMIN=admin@example.de
# OR_EMAIL_HOST=smtp.example.de
# OR_EMAIL_USER=...
# OR_EMAIL_PASSWORD=...
# OR_EMAIL_FROM=openremote@example.de
# OR_DATA_POINTS_MAX_AGE_WEEKS=52
# OR_DB_RAM=768m
# MANAGER_VERSION=1.36.0
EOF
        chmod 600 "$ENV_FILE"
    else
        set_env_value "$ENV_FILE" "OR_HOSTNAME" "$final_host"
        set_env_value "$ENV_FILE" "TZ" "$final_tz"
        if [ -z "$existing_pass" ]; then
            set_env_value "$ENV_FILE" "OR_ADMIN_PASSWORD" "$final_pass"
        fi
        chmod 600 "$ENV_FILE"
    fi
    ok ".env geschrieben (OR_HOSTNAME=${final_host})"

    write_override

    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone "$final_tz" >/dev/null 2>&1 || true
    fi
}

fetch_manager_dockerfile() { # ZIEL MANAGER_TAG
    local dest="$1" tag="$2" ok=0 url
    if [ -n "$SRC_MANAGER_DOCKERFILE" ] && [ -s "$SRC_MANAGER_DOCKERFILE" ]; then
        cp "$SRC_MANAGER_DOCKERFILE" "$dest"
        return 0
    fi
    local -a urls=()
    if [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        urls+=("https://raw.githubusercontent.com/openremote/core/${tag}/manager/Dockerfile")
    fi
    urls+=("https://raw.githubusercontent.com/openremote/core/main/manager/Dockerfile")
    urls+=("https://cdn.jsdelivr.net/gh/openremote/core@main/manager/Dockerfile")
    for url in "${urls[@]}"; do
        if curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 10 --max-time 30 \
             -o "$dest" "$url" 2>/dev/null && [ -s "$dest" ]; then
            ok=1
            break
        fi
    done
    [ "$ok" -eq 1 ] || die "Upstream manager/Dockerfile nicht ladbar (CPU-Kompatibilitätsmodus). Debug: pct enter <CT> && curl -fsSL https://raw.githubusercontent.com/openremote/core/main/manager/Dockerfile | head"
}

# OpenRemote manager >= 1.24 nutzt ubi10/openjdk-21-runtime und braucht AVX2
# (x86-64-v3). Auf x86_64-CPUs ohne AVX2 (z. B. Celeron J4105) bauen wir die
# offizielle Manager-App mit der ubi9-Java-21-Runtime (x86-64-Baseline) neu:
# gleiche Dateien/Env/Healthcheck, nur Basis-Image getauscht.
build_compat_manager() {
    local manager_tag upstream staging tmpdir newdf n
    manager_tag=$(sed -n 's/^MANAGER_VERSION=\([^[:space:]]*\).*/\1/p' "$ENV_FILE" 2>/dev/null | head -n1) || true
    [ -n "$manager_tag" ] || manager_tag="latest"
    upstream="openremote/manager:${manager_tag}"
    staging="openremote/manager:cpu-compat-upstream"

    info "CPU ohne AVX2 (x86-64-v3): baue CPU-kompatible Manager-Runtime (ubi9 + ${upstream})"
    docker pull "$upstream" || die "docker pull ${upstream} fehlgeschlagen (CPU-Kompatibilitätsmodus). Debug: pct enter <CT> && docker pull ${upstream}"
    docker tag "$upstream" "$staging" || die "docker tag ${upstream} → ${staging} fehlgeschlagen"

    tmpdir="$(mktemp -d)"
    fetch_manager_dockerfile "${tmpdir}/upstream.Dockerfile" "$manager_tag"
    newdf="${tmpdir}/Dockerfile"
    sed -e 's|^FROM .*|FROM registry.access.redhat.com/ubi9/openjdk-21-runtime:latest|' \
        -e "s|^ADD lib /opt/app/lib|COPY --from=${staging} /opt/app/lib /opt/app/lib|" \
        -e "s|^ADD opentelemetry /opt/opentelemetry|COPY --from=${staging} /opt/opentelemetry /opt/opentelemetry|" \
        -e "s|^ADD web /opt/web|COPY --from=${staging} /opt/web /opt/web|" \
        -e "s|^ADD map /opt/map|COPY --from=${staging} /opt/map /opt/map|" \
        -e "s|^COPY entrypoint.sh /entrypoint.sh|COPY --from=${staging} /entrypoint.sh /entrypoint.sh|" \
        -e "s|^COPY heapdump-rename.sh /heapdump-rename.sh|COPY --from=${staging} /heapdump-rename.sh /heapdump-rename.sh|" \
        "${tmpdir}/upstream.Dockerfile" > "$newdf"

    grep -Fq "FROM registry.access.redhat.com/ubi9/openjdk-21-runtime:latest" "$newdf" \
        || die "Compat-Dockerfile: FROM-Zeile nicht ersetzt (Upstream-Dockerfile geändert?)"
    if grep -Eq '^ADD |^COPY (entrypoint|heapdump)' "$newdf"; then
        die "Compat-Dockerfile: ADD/COPY-Zeilen nicht vollständig ersetzt (Upstream-Dockerfile geändert?)"
    fi
    n=$(grep -cF "COPY --from=${staging}" "$newdf" || true)
    [ "$n" -ge 4 ] || die "Compat-Dockerfile: zu wenige COPY --from-Zeilen (${n}) – Upstream-Dockerfile geändert?"

    docker build -t "$upstream" -f "$newdf" "$tmpdir" \
        || die "CPU-kompatibler Manager-Build fehlgeschlagen. Debug: pct enter <CT> && tail -n 60 /var/log/openremote-setup.log"
    docker rmi "$staging" >/dev/null 2>&1 || true
    rm -rf "$tmpdir"
    ok "CPU-kompatibler Manager gebaut: ${upstream} (ubi9-Runtime, App aus dem offiziellen Image)"
}

write_unit() {
    mkdir -p "$SYSTEMD_DIR"
    cat > "${SYSTEMD_DIR}/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=OpenRemote IoT Platform (Docker Compose)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
TimeoutStartSec=300
ExecStart=/usr/bin/docker compose -p ${COMPOSE_PROJECT} -f ${COMPOSE_FILE} -f ${OVERRIDE_FILE} up -d --remove-orphans
ExecStop=/usr/bin/docker compose -p ${COMPOSE_PROJECT} -f ${COMPOSE_FILE} -f ${OVERRIDE_FILE} stop

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
    ok "systemd-Unit ${SERVICE_NAME}.service geschrieben und aktiviert"
}

pull_and_start() {
    compose config -q \
        || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen). Debug: pct enter <CT> && cd ${APP_DIR} && docker compose config"

    local attempt pulled=0 started=0
    if [ "$MANAGER_CPU_COMPAT" = "1" ]; then
        # Manager-Image wird lokal CPU-kompatibel gebaut – nicht per compose pull überschreiben.
        build_compat_manager
        for attempt in 1 2 3; do
            if compose pull --quiet proxy postgresql keycloak; then
                pulled=1
                break
            fi
            warn "docker compose pull (proxy/postgresql/keycloak) fehlgeschlagen (Versuch ${attempt}/3)"
            [ "$attempt" -lt 3 ] && sleep 4
        done
    else
        for attempt in 1 2 3; do
            if compose pull --quiet; then
                pulled=1
                break
            fi
            warn "docker compose pull fehlgeschlagen (Versuch ${attempt}/3)"
            [ "$attempt" -lt 3 ] && sleep 4
        done
    fi
    [ "$pulled" -eq 1 ] \
        || die "docker compose pull nach 3 Versuchen fehlgeschlagen. Debug: pct enter <CT> && cd ${APP_DIR} && docker compose pull"
    ok "Docker-Images geladen"

    for attempt in 1 2 3; do
        if compose up -d --remove-orphans; then
            started=1
            break
        fi
        warn "docker compose up -d fehlgeschlagen (Versuch ${attempt}/3)"
        [ "$attempt" -lt 3 ] && sleep 4
    done
    [ "$started" -eq 1 ] \
        || die "docker compose up -d nach 3 Versuchen fehlgeschlagen. Debug: pct enter <CT> && cd ${APP_DIR} && docker compose ps -a && docker compose logs --tail 80"
    if [ "$MANAGER_CPU_COMPAT" = "1" ]; then
        # Alte (dangling) Manager-Images nach dem Recreate aufräumen – spart Disk.
        docker image prune -f >/dev/null 2>&1 || true
    fi
    ok "Container gestartet (proxy, postgresql, keycloak, manager)"
}

wait_http() { # URL REGEX VERSUCHE [SLEEP]
    local url="$1" pattern="$2" tries="$3" delay="${4:-$HEALTH_SLEEP}" code="" i
    for ((i = 1; i <= tries; i++)); do
        code="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 8 \
            -H "Host: ${PUBLIC_HOST}" "$url" 2>/dev/null || true)"
        if [[ "$code" =~ $pattern ]]; then
            echo "$code"
            return 0
        fi
        sleep "$delay"
    done
    echo "${code:-000}"
    return 1
}

wait_services() {
    local code
    info "Warte auf Keycloak (HTTPS /auth)"
    if ! code="$(wait_http "https://127.0.0.1/auth/realms/master/.well-known/openid-configuration" '^200$' "$HEALTH_TRIES")"; then
        compose ps -a >&2 2>/dev/null || true
        compose logs --tail 80 >&2 2>/dev/null || true
        die "Keycloak antwortet nicht (letzter HTTP-Code: ${code}). Debug: pct enter <CT> && docker compose -f ${COMPOSE_FILE} logs --tail 80 keycloak"
    fi
    ok "Keycloak antwortet (HTTP ${code})"

    info "Warte auf OpenRemote Manager (HTTPS /manager/, Ersteinrichtung kann 1–3 Minuten dauern)"
    if ! code="$(wait_http "https://127.0.0.1/manager/" '^(200|301|302|303|307|308)$' "$HEALTH_TRIES")"; then
        compose ps -a >&2 2>/dev/null || true
        compose logs --tail 80 >&2 2>/dev/null || true
        die "OpenRemote Manager antwortet nicht (letzter HTTP-Code: ${code}). Debug: pct enter <CT> && docker compose -f ${COMPOSE_FILE} logs --tail 100 manager"
    fi
    ok "OpenRemote Manager erreichbar (HTTP ${code})"
}

main() {
    info "OpenRemote-Setup startet (OR_HOSTNAME=${PUBLIC_HOST:-<leer>}, TZ=${TZ_VALUE:-$DEFAULT_TZ})"
    apt_install curl ca-certificates gnupg openssl
    command -v curl >/dev/null 2>&1 || die "curl fehlt nach apt-Installation"
    ok "Basiswerkzeuge vorhanden"
    install_docker
    start_docker
    write_config
    pull_and_start
    write_unit
    systemctl restart "$SERVICE_NAME" \
        || die "systemd-Unit ${SERVICE_NAME} lässt sich nicht starten (systemctl status ${SERVICE_NAME})"
    wait_services
    echo
    ok "Setup abgeschlossen: OpenRemote unter https://${PUBLIC_HOST}/manager/"
}

main "$@"

# 🌐 OpenRemoteServer

**Repository:** [github.com/HatchetMan111/OpenRemoteServer](https://github.com/HatchetMan111/OpenRemoteServer)

Self-hosted **[OpenRemote](https://github.com/openremote/core)** (100 % Open-Source-IoT-Plattform, AGPLv3) als **Proxmox-LXC**: ein One-Click-Installer für den offiziellen Docker-Compose-Stack mit **Proxy (HTTPS + MQTT), PostgreSQL, Keycloak und Manager**. Geräte per MQTT, Modbus, KNX, HTTP, SNMP & Co. anbinden, Assets modellieren, Regeln (When-Then / Flow / Groovy) bauen, Insights-Dashboards erstellen – ohne Cloud-Zwang.

![Vorschaubild der OpenRemote Manager-Web-UI](docs/preview.png)

<details>
<summary>Mobile Ansicht (390×844)</summary>

![Mobile Ansicht der OpenRemote Manager-Web-UI](docs/preview-mobile.png)

</details>

- **Manager-UI:** `https://<CT-IP>/manager/` (HTTPS, Self-Signed-Zertifikat)
- **Keycloak (Login/Realms/Rollen):** `https://<CT-IP>/auth/admin/`
- **MQTT:** `mqtts://<CT-IP>:8883`
- Offizielles Compose-Setup aus `openremote/core`: `proxy` (HAProxy, Ports 80/443 + 8883), `postgresql`, `keycloak`, `manager`

> **USB ist optional!** Die meisten OpenRemote-Anbindungen laufen über Netzwerk (MQTT, Modbus TCP, KNX-IP-Router, HTTP, SNMP) und brauchen kein USB. Nur für **Z-Wave-Stick, Modbus RTU/RS-485-USB-Adapter oder Velbus-USB** gibt es den optionalen Schalter `--usb` (siehe unten).

## Voraussetzungen

- Proxmox VE Host (getestet auf **9.1.1**), root-Zugang
- `pct`, `pvesm`, `pveam`, `pvesh` (auf dem PVE-Host vorhanden)
- Debian-Template (`debian-13-standard` bzw. `debian-12-standard`, passende Architektur) – wird bei Bedarf automatisch nach `local` geladen
- Ausgehendes HTTP/HTTPS im Container (Docker Hub, GitHub, Debian-Repos)
- **Ressourcen (Default):** 4 vCPU, 4096 MB RAM, 2048 MB Swap, 24 GB Disk
  - Die Compose-Limits summieren sich auf ~2,8 GB (`manager` 1 GB, `keycloak` 768 MB, `postgresql` 768 MB, `proxy` 256 MB) plus OS/Docker.
  - Für echten Produktivbetrieb mit mehreren Geräten/Regeln: **6–8 GB RAM**, 40–60 GB Disk.
- **CPU:** x86_64 mit AVX2 (x86-64-v3) für den offiziellen Manager; ohne AVX2 (z. B. Celeron J4105) baut der Installer automatisch eine ubi9-kompatible Runtime – siehe [CPU-Anforderung & Kompatibilitätsmodus](#cpu-anforderung--kompatibilitätsmodus-ohne-avx2).
- **Disk-Verbrauch nach Installation:** ca. 8 GB (OS + Docker + Images, davon PostgreSQL ~3,4 GB, Manager ~1,1 GB, Keycloak ~0,8 GB) → bei 24 GB Disk bleiben ~15 GB für Daten/Backups.
- **LXC statt VM:** OpenRemote braucht kein eigenes Kernel-Modul/GPU; Docker CE läuft im unprivilegierten LXC mit `nesting=1,keyctl=1`. Nur **Bluetooth Mesh** (Bluez/DBus) ist ein VM-Fall.
- Kein Community-Script vorhanden (Stand 26.12.2026: `community-scripts/ProxmoxVE` hat kein OpenRemote-Script).

## Installation (One-Liner auf dem Proxmox-Host)

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)" -- \
  --id 250 --ip 10.120.1.50/24 --gateway 10.120.1.1 --memory 6144
```

Der Installer legt einen unprivilegierten Debian-13-LXC an (`nesting=1,keyctl=1`, `onboot=1`), installiert Docker CE aus dem offiziellen Debian-Repo, schreibt unter `/opt/openremote` die `docker-compose.yml`, eine `.env` (mit generiertem Admin-Passwort) und einen Compose-Override, startet den Stack über die systemd-Unit `openremote.service` und prüft Keycloak + Manager per HTTPS.

### Optionen

| Option | Standard | Beschreibung |
|---|---|---|
| `--id <ctid>` | nächste freie | Container-ID |
| `--cores <n>` | `4` | CPU-Kerne |
| `--memory <mb>` | `4096` | RAM in MB (mind. 3072) |
| `--swap <mb>` | `2048` | Swap in MB |
| `--rootfs <gb>` | `24` | Disk in GB (mind. 12) |
| `--storage <name>` | automatisch | Storage für Rootfs (Thin-Pool nur mit 25 %/min. 5 GB Reserve, sonst `dir`/`lvm`) |
| `--bridge <name>` | `vmbr0` | Netzwerk-Bridge |
| `--ip <ip/cidr\|dhcp>` | `dhcp` | Statische IP (mit `--gateway`) |
| `--gateway <ip>` | – | Gateway (Pflicht bei statischer IP) |
| `--public-host <host>` | CT-IP | `OR_HOSTNAME` für URLs/Zertifikat (z. B. Domain für Let's Encrypt) |
| `--tz <zone>` | `Europe/Berlin` | Zeitzone |
| `--usb <dev>[:<ctdev>]` | – | USB-Passthrough (optional, mehrfach; siehe unten) |
| `--admin-password <pw>` | generiert | Admin-Passwort für OpenRemote/Keycloak (`admin`) |
| `--update` | – | Images/Compose aktualisieren (Daten + `.env` bleiben) |
| `--status` | – | Container-, Service- und HTTP-Status |
| `--uninstall` | – | Container inkl. Daten entfernen (fragt nach; `--yes` ohne Frage) |
| `--yes`, `-y` | – | Rückfragen automatisch bejahen |
| `--force` | – | Bestehenden Container gleichen Namens löschen und neu installieren (Datenverlust; Bestätigung/`--yes` nötig) |
| `--non-interactive` | – | Keine Rückfragen (Env-Variablen nutzen) |
| `--debug` | – | `bash -x`-Trace |

Umgebungsvariablen: `CTID`, `CPU`, `RAM`, `SWAP`, `DISK`, `UNPRIV`, `BRIDGE`, `STATIC_IP`, `GATEWAY`, `STORAGE`, `TEMPLATE_STORAGE`, `CT_PASSWORD`, `PUBLIC_HOST`, `TZ`, `ADMIN_PASSWORD`, `USB_DEVICES`, `OR_CPU_COMPAT`.

### Nach dem Paste

1. Abfragen (Container-ID, CPU/RAM/Disk, statische IP, öffentlicher Host, Zeitzone, optional USB, Root-Passwort) – oder `--non-interactive`.
2. Storage-/Template-Wahl, Container-Erstellung (`pct create`, `onboot=1` verifiziert).
3. Docker CE + Compose-Stack im Container (`/var/log/openremote-setup.log`).
4. Health-Checks: Keycloak `openid-configuration` (HTTP 200), Manager `/manager/` (HTTP 200/3xx).
5. Zusammenfassung mit URL, Login, Admin-Passwort und Update-/Status-/Uninstall-Befehlen.

## Erste Schritte im Manager

1. `https://<CT-IP>/manager/` öffnen → Browser-Warnung für das **Self-Signed-Zertifikat** akzeptieren (bei `--public-host <domain>` mit aus dem Internet erreichbaren Ports 80/443 holt der Proxy automatisch ein Let's-Encrypt-Zertifikat).
2. Login: `admin` / das in der Zusammenfassung gezeigte Passwort (auch in `/opt/openremote/.env`). Passwort danach in Keycloak ändern.
3. Assets/Agenten anlegen: **MQTT** (Broker ist eingebaut, Port 8883), **Modbus TCP**, **KNX** (über KNX-IP-Interface/Router), **HTTP**, **SNMP**, **TCP/UDP/WebSocket**, **LoRa** (ChirpStack/TTN), **Z-Wave** (USB-Stick), **Velbus**, **Serial** u. a.
4. Regeln (When-Then, Flow, Groovy) und Insights-Dashboards bauen; weitere Nutzer/Realms in Keycloak (`https://<CT-IP>/auth/admin/`) oder per SSO (OIDC/SAML) anbinden.

## USB-Passthrough (optional)

**Braucht man USB?** Nur wenn ein Gerät physisch per USB am Proxmox-Host hängt:

| Protokoll | USB nötig? |
|---|---|
| MQTT, Modbus TCP, KNX (IP-Interface), HTTP, SNMP, TCP/UDP/WebSocket | ❌ nein – normales IP-Netz |
| Modbus RTU / RS-485 | ✅ USB-RS485-Adapter (z. B. `/dev/ttyUSB0`) |
| Z-Wave | ✅ USB-Stick (getestet: Aeotec Z-Stick Gen5 → `/dev/ttyACM0`) |
| Velbus | ✅ USB-Interface |
| Bluetooth Mesh | ⚠️ braucht Bluez/DBus → **VM** statt LXC |

Der Installer reicht USB-Serial-Geräte in den LXC und in den `manager`-Container durch (PVE 9: `pct set <CT> --devN path=/dev/ttyACM0,mode=0666` + Compose-Override mit `devices:` und `zwave-data:/zwave`):

```bash
# Z-Wave-Stick (offizielles Mapping aus der OpenRemote-Doku):
... " -- --usb /dev/ttyACM0:/dev/ttyS0

# USB-RS485-Adapter für Modbus RTU (gleicher Pfad im Container):
... " -- --usb /dev/ttyUSB0

# Mehrere Geräte:
... " -- --usb /dev/ttyACM0:/dev/ttyS0 --usb /dev/ttyUSB0
```

- Gerät muss am **PVE-Host** angeschlossen sein (`ls -l /dev/serial/by-id/` zeigt stabile Namen; der Installer prüft `-c /dev/...`).
- Nachträglich ergänzen/ändern: Installer mit `--update --usb ...` erneut ausführen (Liste dabei vollständig angeben; ohne `--usb` bleibt der vorhandene Override erhalten).
- Im Manager dann beim Agenten den passenden `serialPort` eintragen (Z-Wave: `/dev/ttyS0` laut Doku, bei gleichem Pfad `/dev/ttyUSB0`).
- Der Container bekommt das Gerät mit Modus `0666` (nur innerhalb des isolierten LXC); privilegiert ist nicht nötig.
- `/dev/ttyACM0`/`/dev/ttyUSB0` können sich bei mehreren Adaptern nach Reboot/Umstecken ändern – Geräte fest eingesteckt lassen oder Pfad prüfen und per `--update --usb` korrigieren.

## CPU-Anforderung & Kompatibilitätsmodus (ohne AVX2)

OpenRemote **≥ 1.24** baut den Manager auf `registry.access.redhat.com/ubi10/openjdk-21-runtime` und braucht damit **AVX2 (x86-64-v3)** (Upstream-Issue [#3182](https://github.com/openremote/core/issues/3182); Ursache ist der Wechsel auf ubi10 in 1.24.0). Auf x86_64-CPUs **ohne AVX2** – z. B. Intel Celeron J4105 (Gemini Lake), ältere Xeons – startet das offizielle Manager-Image sonst mit `Fatal glibc error: CPU does not support x86-64-v3` in einer Restart-Schleife (Keycloak/PostgreSQL/Proxy laufen dort normal).

Der Installer erkennt das automatisch (`uname -m == x86_64` und kein `avx2` in `/proc/cpuinfo`) und aktiviert den **CPU-Kompatibilitätsmodus**:

1. `docker pull openremote/manager:<tag>` (offizielles Manager-Image, z. B. `latest` = 1.36.0) und als Staging-Tag sichern.
2. Upstream `manager/Dockerfile` laden (Tag-spezifisch bzw. `main`, Fallback jsDelivr).
3. Dockerfile transformieren: `FROM` → `registry.access.redhat.com/ubi9/openjdk-21-runtime:latest` (Java 21, x86-64-Baseline); die `ADD`-/`COPY`-Zeilen für `/opt/app/lib`, `/opt/opentelemetry`, `/opt/web`, `/opt/map`, `/entrypoint.sh`, `/heapdump-rename.sh` werden zu `COPY --from=<staging>` (App, ENV-Defaults aus dem Upstream-Dockerfile, Healthcheck und Entrypoint bleiben identisch).
4. Lokal nach `openremote/manager:<tag>` bauen (`docker build`, ~1–2 min) und Staging-Tag entfernen. Die übrigen Services (`proxy`, `postgresql`, `keycloak`) werden normal gepullt; der Stack läuft unverändert weiter.

- `OR_CPU_COMPAT=0` schaltet den Modus ab (dann bleibt nur der offizielle ubi10-Manager), `OR_CPU_COMPAT=1` erzwingt ihn (z. B. zum Testen auf AVX2-Hardware).
- **Update:** `--update` wiederholt den Build automatisch (neuester Upstream-Stand). Im Compat-Modus **nicht** manuell `docker compose pull` ohne Service-Liste ausführen – das würde den lokalen Manager-Tag mit dem ubi10-Original überschreiben; `--update` pullt gezielt `proxy postgresql keycloak` und baut den Manager neu.
- **Grenzen:** lokal getesteter Workaround, kein offizieller OpenRemote-Support. Ändert Upstream die Struktur des Manager-Dockerfiles grundlegend, bricht der Build mit klarer Meldung ab (dann `OR_CPU_COMPAT=0` oder Update des Installers abwarten). Auf ARM64 gibt es keinen Compat-Modus (kein AVX2-Thema).
- Getestet auf ProxSmartHome (Celeron J4105, kein AVX2): Manager 1.36.0 (ubi9-Build) wird `healthy`, UI/Keycloak per HTTPS 200, Reboot- und Update-Test grün.

## HTTPS, Domain und Zertifikate

- Standard: `--public-host` leer → `OR_HOSTNAME=<CT-IP>`, Proxy nutzt ein **Self-Signed-Zertifikat** (`https://<CT-IP>`). Browser-Warnung ist normal.
- Domain: DNS auf die CT-IP zeigen lassen (bzw. Reverse Proxy auf 443) und `--public-host iot.example.de` setzen; Ports **80/443** müssen für Let's Encrypt vom Internet erreichbar sein. Der `proxy`-Container holt und erneuert das Zertifikat automatisch (`LE_EMAIL` = `OR_EMAIL_ADMIN` in `.env`).
- Eigenes Zertifikat: siehe `openremote/proxy` (Volume nach `/data/proxy/certs`); oder externen Reverse Proxy vor den CT setzen (dann `OR_HOSTNAME` auf den externen Namen).
- `OR_HOSTNAME`/Ports: 80 (ACME/Redirect), 443 (HTTPS), 8883 (MQTTS). Nicht ungeschützt ins Internet stellen; für Fernzugriff VPN/Tailscale oder Reverse Proxy mit Auth davor.

## Daten, Backup und Retention

- Persistente Daten liegen in Docker-Volumes (Projekt `openremote`): `openremote_postgresql-data`, `openremote_manager-data`, `openremote_proxy-data`.
- Backup (Beispiel):
  ```bash
  pct exec <CTID> -- docker run --rm -v openremote_postgresql-data:/data -v /root:/backup alpine \
    tar czf /backup/openremote-pg-$(date +%F).tgz -C /data .
  ```
  (besser konsistent mit `pg_dump`; `manager-data`/`proxy-data` analog sichern.)
- Datapoint-Retention: standardmäßig unbegrenzt – in `/opt/openremote/.env` z. B. `OR_DATA_POINTS_MAX_AGE_WEEKS=52` setzen und `--update` ausführen (löscht ältere Datenpunkte). Faustregel: ~1 Mio. Datapoints ≈ 300 MB DB.
- DB-Tuning für größere Instanzen über `OR_DB_RAM`, `OR_DB_SHM`, `OR_DB_SHARED_BUFFERS`, `OR_DB_CACHE_SIZE`, `OR_DB_MAINTENANCE_WORK_MEM`, `OR_DB_WORK_MEM` in `.env` (siehe `profile/deploy.yml` im Upstream).

## Update / Status / Deinstallieren

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)" -- --update
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)" -- --status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh)" -- --uninstall
```

- `--update` lädt die neuesten Images (`docker compose pull`), aktualisiert `docker-compose.yml` aus dem Repo, behält `.env`, Admin-Passwort, Override und alle Docker-Volumes; `OR_HOSTNAME` wird bei geänderter CT-IP automatisch nachgezogen.
- Images nutzen standardmäßig die offiziellen `latest`-Tags. Für reproduzierbare Versionen in `.env` pinnen: `MANAGER_VERSION=1.36.0`, `POSTGRESQL_VERSION=17.11.1.1-slim`, `KEYCLOAK_VERSION=26.8.2.1`, `PROXY_VERSION=3.2.19.0` (Stand 26.12.2026).
- `--uninstall --yes` löscht den LXC (`pct destroy --purge`) inklusive Daten/Volumes.

## Bekannte Stolpersteine

- **Ersteinrichtung dauert:** Beim ersten Start initialisiert Keycloak + PostgreSQL + Manager die Datenbank; die Health-Checks warten bis zu ~6 Minuten.
- **Self-Signed-Warnung:** Browser müssen das Zertifikat akzeptieren; MQTT-Clients brauchen ggf. `--insecure` bzw. das Zertifikat.
- **Keycloak-Zeit:** Token sind kurzlebig – Uhrzeit/NTP muss stimmen (LXC erbt Host-Zeit; `TZ` in `.env` gesetzt).
- **DHCP:** Bei DHCP kann sich die CT-IP ändern → Login-URLs/Keycloak-Hostname brechen, bis `--update` die neue IP einträgt. Besser statische IP (`--ip`/`--gateway`) oder DHCP-Reservierung.
- **Speicher:** Compose-Limits (~2,8 GB) + OS/Docker → unter 3 GB RAM wird es eng; 4 GB Default, 6–8 GB für Produktion. Die Images brauchen entpackt ~6 GB Disk (PostgreSQL ~3,4 GB, Manager ~1,1 GB, Keycloak ~0,8 GB); 24 GB Default, 40 GB+ für Daten/Backups.
- **CPU ohne AVX2 (x86-64-v3):** Seit OpenRemote 1.24 (ubi10-Basis) startet der offizielle Manager nur mit AVX2. Der Installer baut in dem Fall automatisch die ubi9-Variante (gleiche Manager-App/Version aus dem offiziellen Image). Das ist ein Kompatibilitäts-Workaround, kein offizieller OpenRemote-Support; Details siehe Abschnitt „CPU".
- **Arbeitsverzeichnis für Updates:** Nicht `docker compose` manuell ohne die beiden `-f`-Dateien (`docker-compose.yml` + `docker-compose.override.yml`) und `-p openremote` aufrufen, sonst fehlt der Override.
- **USB:** Nur Serial-Geräte; Bluetooth/DBus nicht im LXC. Wenn mehrere Adapter: `/dev/ttyACM*`/`ttyUSB*` können wandern.
- **Bluetooth Mesh:** dafür VM nutzen (Bluez braucht DBus/Host-Zugriff).

## Getestet

**Real auf Proxmox VE 9.1.1 getestet (2026-12-26, ProxSmartHome 10.120.1.11, Celeron J4105 ohne AVX2):**

- **Frischer Install** über den veröffentlichten One-Liner (`raw.githubusercontent.com/HatchetMan111/OpenRemoteServer/main/install/openremote.sh`, Commit `732c23d`) mit `-- --non-interactive` → Exit 0, Log `/root/openremote-install-2026-12-26-163043.log`
- **CT 109 `openremote`** @ `10.120.1.248:443` (DHCP), unprivileged, `onboot: 1`, `nesting=1,keyctl=1`, 4 vCPU / 4096 MB RAM / 2048 MB Swap / 24 GB Disk auf Storage `local` (Thin-Pool `local-lvm` hatte nicht die 25-%-Reserve → `dir`-Fallback griff), Debian 13
- **CPU-Kompatibilitätsmodus** automatisch aktiv (J4105 ohne AVX2): Manager 1.36.0 als ubi9-Build gebaut, alle 4 Container `running/healthy` (`keycloak`, `manager`, `postgresql`, `proxy`)
- **Service/HTTP:** `systemctl is-active openremote` = `active`; `/manager/` = HTTP 200; Keycloak `openid-configuration` = HTTP 200; MQTT-Port 8883 offen
- **Installationsdauer:** ~14 min (dominiert vom Image-Download ~4,8 GB); nach Installation 8,1 GB Disk belegt (15 GB frei)
- **Reboot-Test:** `pct reboot 109` → nach ~90 s Service wieder `active`, `/manager/` HTTP 200, IP unverändert (`10.120.1.248`)
- **Update-Test:** derselbe veröffentlichte One-Liner mit `-- --update` → Exit 0 (~3 min inkl. Compat-Rebuild), `.env`-SHA256 vorher/nachher identisch (`63e83622…`), Admin-Passwort unverändert, Docker-Volumes unverändert, alle Container healthy, HTTP 200
- **Status-Test:** veröffentlichter One-Liner `-- --status` → Exit 0, Manager/Keycloak 200, alle 4 Dienste `running`
- **UI-Check (Playwright, Chromium):** Login über Keycloak (Inputs 16 px), Manager-Karte („OpenRemote Manager - Karte“); Desktop 768/1024/1280/1440/1920 px und Mobile 320/360/375/390/414/430 px ohne horizontales Seiten-Scrolling (`documentElement.scrollWidth == innerWidth`, `scrollX == 0`); Screenshots `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844) aus der Live-Instanz
- **USB-Passthrough-Mechanik:** PVE-9 `pct set 109 --dev0 path=/dev/full,mode=0666` hotplug live getestet (Device-Node im CT als `root:root`, Modus `0666`), danach `pct set 109 --delete dev0`; **echter Z-Wave-Stick/USB-RS485 nicht vorhanden** → physischer USB-Gerätetest offen (Mechanik + Compose-Override per Mock-Harness getestet)
- **Uninstall:** im Mock-Harness getestet (`pct destroy --purge`); am Live-CT nicht ausgeführt, damit die Instanz zur Begutachtung weiterläuft (`--uninstall --yes` entfernt sie jederzeit)
- **Mock-Harness:** 25 Case-Gruppen, 139/139 Checks grün (`bash harness/run.sh`)

Hinweis: Die UI ist die offizielle OpenRemote-Manager-SPA (kein eigenes PWA/Frontend); im Browser-Log erscheint ein harmloses 404 auf `/consoleappconfig/master.json` (optionale Custom-App-Config) sowie Keycloakify-Locale-Warnungen.

## Lizenz

- Installer-Skripte in diesem Repo: MIT (siehe [LICENSE](LICENSE)).
- OpenRemote selbst: **AGPLv3** (siehe [openremote/core](https://github.com/openremote/core/blob/main/LICENSE.txt)). Bei Betrieb als Netzwerkdienst für Dritte gelten die AGPL-Pflichten.

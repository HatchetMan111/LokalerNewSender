#!/bin/bash
# =============================================================================
#  LokalerNewSender ("Local News Platform") - Proxmox-LXC-Installer
#  Upstream: https://github.com/HatchetMan111/LokalerNewSender
#  (RSS -> KI-Script -> TTS -> FFmpeg-Render -> MP4/MP3, Web-UI "LOCAL NEWSROOM")
#
#  Erstellt einen UNPRIVILEGIERTEN LXC (Debian-Standard-Template) mit den
#  Features nesting=1,keyctl=1 und installiert darin den offiziellen
#  Docker-Compose-Stack des Upstreams (nginx-Frontend :80, FastAPI,
#  Celery Worker/Scheduler, PostgreSQL 16, Redis 7, FFmpeg-Renderer).
#  Die App laeuft also wie vorgesehen in Docker - nur der Container darunter
#  ist ein LXC statt einer VM (s. "Bekannte Stolpersteine" in der Doku unten).
#
#  WICHTIG ZUERST:
#    * Vor dem Ausfuehren auf dem Host ein Backup/Snapshot machen
#      (z. B. `pct snapshot <ID> vor-local-news` fuer Folgeinstallationen
#      bzw. ein Host-Backup vor der ersten Einrichtung).
#    * Die App hat KEINE eigene Authentifizierung - die Web-Oberflaeche ist
#      offen. Nur im LAN/VLAN betreiben, NICHT ins Internet exponieren.
#    * Es gibt in community-scripts/ProxmoxVE KEINEN Eintrag fuer diese App
#      (geprueft 2026-12-14; vorhandenes ct/docker.sh ist nur generisches
#      Docker). Dieses Skript ist ein eigener LXC-Installer im selben Stil.
#    * Im Upstream-Repo existieren keine Releases/Tags (Stand 2026-12-14),
#      daher wird der aktuelle "main"-HEAD von github.com geklont und die
#      SHA im Log + in der Zusammenfassung dokumentiert (keine Spiegel).
#    * Docker im unprivilegierten LXC braucht nesting+keyctl (setzt das
#      Skript). Privileged wird NICHT benoetigt - nur auf ausdruecklichen
#      Wunsch per --privileged (mit Warnung).
#
#  Aufruf (stdin bleibt Terminal -> interaktive Abfragen moeglich):
#    bash local-news-lxc-installer.sh                        (lokale Datei)
#    bash -c "$(curl -fsSL https://DEINE-URL/local-news-lxc-installer.sh)"
#
#  Optionen (nicht-interaktiv / fuer Skripte):
#    --id N --hostname NAME --cores N --memory MB --disk GB
#    --storage NAME --bridge vmbr0 --vlan TAG
#    --dhcp | --static-ip CIDR --gateway IP --nameserver "IP[,IP...]"
#    Env GITHUB_TOKEN: nur fuer den initialen Clone (wird danach aus der
#    .git/config entfernt), lesend/readonly empfohlen.
#    --http-port 80 --password PW --postgres-password PW
#    --branch main --privileged --yes
#    --update [--id N] | --status [--id N] | --uninstall --id N | --help
#  Ohne Optionen und mit Terminal erscheint ein Menue:
#    1) Installieren  2) Update  3) Status  4) Deinstallieren  0) Abbruch
# =============================================================================

set -Eeuo pipefail

APP_NAME="LokalerNewSender (Local News Platform)"
REPO_URL="https://github.com/HatchetMan111/LokalerNewSender.git"
APP_DIR="/opt/local-news"
WEB_PORT=80

# Defaults (ueber Prompt/Flags aenderbar)
CT_HOSTNAME="local-news"
CORES=4
MEMORY=8192
DISK=64
STORAGE=""
BRIDGE="vmbr0"
VLAN=""
NET_MODE="dhcp"          # dhcp | static
STATIC_IP=""
GATEWAY=""
NAMESERVER=""
UNPRIVILEGED=1
CT_PASSWORD=""
POSTGRES_PASSWORD=""
REPO_BRANCH="main"
FORCE_ID=""
INSTALL_TMPDIR=""
CLEANUP_CTID=""
GENERATED_CT_PW=0
MODE=""                  # install|update|status|uninstall
ASSUME_YES=0
FLAGS_GIVEN=0

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi
info(){ printf '%s[i]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok(){ printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err(){ printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
header(){ printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die(){ err "$*"; exit 1; }

# Lock gegen Parallelstarts (zweite Instanz wuerde auf dieselbe CTID racen)
exec 9>/var/lock/local-news-installer.lock
flock -n 9 || die "Ein anderer local-news-Installer laeuft bereits (Lock /var/lock/local-news-installer.lock)."

is_tty(){ [ -t 0 ] || { [ -r /dev/tty ] && ( : < /dev/tty ) 2>/dev/null; }; }
interactive(){ [ "$ASSUME_YES" -eq 0 ] && is_tty; }

ask(){
  local var="$1" prompt="$2" def="${3:-}" validator="${4:-}" ans="" tries=0
  if ! interactive; then printf -v "$var" '%s' "$def"; return 0; fi
  while :; do
    printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
    IFS= read -r ans < /dev/tty || ans=""
    ans="${ans:-$def}"
    if [ -n "$validator" ] && ! "$validator" "$ans"; then
      tries=$((tries+1)); warn "Ungueltige Eingabe ($tries/5). Bitte erneut versuchen."
      [ "$tries" -ge 5 ] && die "Zu viele fehlerhafte Eingaben - Abbruch."
      continue
    fi
    printf -v "$var" '%s' "$ans"; return 0
  done
}
ask_yesno(){
  local var="$1" prompt="$2" def="${3:-j}" ans=""
  if ! interactive; then printf -v "$var" '%s' "$def"; return 0; fi
  while :; do
    printf '%s [%s]: ' "$prompt" "$def" > /dev/tty
    IFS= read -r ans < /dev/tty || ans=""
    case "${ans:-$def}" in
      j|J|y|Y|ja|Ja|JA) printf -v "$var" '1'; return 0 ;;
      n|N|nein|Nein|NEIN) printf -v "$var" '0'; return 0 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

# --------------------------------------------------------------- Validierung
v_uint(){ [[ "${1:-}" =~ ^[0-9]+$ ]]; }
v_range(){ local v="$1" min="$2" max="$3"; v_uint "$v" && [ "$v" -ge "$min" ] && [ "$v" -le "$max" ]; }
v_cores(){ v_range "$1" 1 64; }
v_memory(){ v_range "$1" 512 1048576; }
v_disk(){ v_range "$1" 8 2000; }
v_port(){ v_range "$1" 1 65535; }
v_hostname(){ [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }
v_id(){ v_range "$1" 100 999999999; }
v_name(){ [[ "${1:-}" =~ ^[A-Za-z0-9._-]+$ ]]; }
v_optional_name(){ [ -z "${1:-}" ] || v_name "$1"; }
v_vlan(){ [ -z "${1:-}" ] || v_range "$1" 1 4094; }
v_ip(){
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -ra _o <<<"$ip"
  for o in "${_o[@]}"; do [ "$o" -le 255 ] || return 1; done
  return 0
}
v_cidr(){
  local ip="${1%%/*}" p="${1##*/}"
  [[ "$1" == */* ]] && v_ip "$ip" && v_range "$p" 8 30
}
v_nameserver(){ # leer oder Liste gueltiger IPs (Komma- oder Leerzeichen-getrennt)
  local ns
  [ -z "${1:-}" ] && return 0
  for ns in $(printf '%s' "$1" | tr ',' '\n' | tr ' ' '\n' | grep -v '^$'); do v_ip "$ns" || return 1; done
  return 0
}
v_ref(){ [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$1" != *".."* ]]; }
v_secret(){ # kein Whitespace/#/: bricht .env und Compose-Interpolation
  [[ "${1:-}" =~ ^[^[:space:]#]+$ ]]
}

usage(){
  cat <<'USAGE_EOF'
LokalerNewSender (Local News Platform) - Proxmox-LXC-Installer
Menue (ohne Optionen, Terminal): 1 Installieren | 2 Update | 3 Status | 4 Deinstallieren
Optionen:
  --id N --hostname NAME --cores N --memory MB --disk GB
  --storage NAME --bridge vmbr0 --vlan TAG
  --dhcp | --static-ip CIDR --gateway IP --nameserver "IP[,IP...]"
  --http-port 80 --password PW --postgres-password PW
  --branch main --privileged --yes --update --status --uninstall --id N --help
Env: GITHUB_TOKEN (nur fuer initialen Clone, wird danach aus .git/config entfernt)
USAGE_EOF
}

parse_args(){
  while [ $# -gt 0 ]; do
    FLAGS_GIVEN=1
    case "$1" in
      --id) FORCE_ID="${2:-}"; shift 2 ;;
      --hostname) CT_HOSTNAME="${2:-}"; shift 2 ;;
      --cores) CORES="${2:-}"; shift 2 ;;
      --memory) MEMORY="${2:-}"; shift 2 ;;
      --disk) DISK="${2:-}"; shift 2 ;;
      --storage) STORAGE="${2:-}"; shift 2 ;;
      --bridge) BRIDGE="${2:-}"; shift 2 ;;
      --vlan) VLAN="${2:-}"; shift 2 ;;
      --dhcp) NET_MODE="dhcp"; STATIC_IP=""; shift ;;
      --static-ip) NET_MODE="static"; STATIC_IP="${2:-}"; shift 2 ;;
      --gateway) GATEWAY="${2:-}"; shift 2 ;;
      --nameserver) NAMESERVER="${2:-}"; shift 2 ;;
      --http-port) WEB_PORT="${2:-}"; shift 2 ;;
      --password) CT_PASSWORD="${2:-}"; shift 2 ;;
      --postgres-password) POSTGRES_PASSWORD="${2:-}"; shift 2 ;;
      --branch) REPO_BRANCH="${2:-}"; shift 2 ;;
      --privileged) UNPRIVILEGED=0; shift ;;
      --update) MODE="update"; shift ;;
      --status) MODE="status"; shift ;;
      --uninstall) MODE="uninstall"; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unbekannte Option: $1 (mit --help anzeigen)" ;;
    esac
  done
}

# --------------------------------------------------------------- Host-Checks
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Befehl nicht gefunden: $1"; }

preflight(){
  [ "$(id -u)" -eq 0 ] || die "Bitte als root auf dem Proxmox-Host ausfuehren."
  command -v pveversion >/dev/null 2>&1 || die "Kein Proxmox VE erkannt (pveversion fehlt) - Abbruch."
  info "Proxmox VE: $(pveversion 2>/dev/null | head -n1)"
  for c in pct pveam pvesm awk sed grep curl openssl; do need_cmd "$c"; done
}

ct_exists(){ pct status "$1" >/dev/null 2>&1; }

next_free_id(){
  local id=100
  while ct_exists "$id"; do id=$((id + 1)); done
  printf '%s' "$id"
}

find_ctid(){
  # --id gewinnt, sonst CT mit passendem Hostname suchen
  if [ -n "$FORCE_ID" ]; then printf '%s' "$FORCE_ID"; return 0; fi
  local id host
  for id in $(pct list 2>/dev/null | awk 'NR>1{print $1}'); do
    host="$(pct config "$id" 2>/dev/null | awk -F':[[:space:]]' '/^hostname:/{print $2; exit}')"
    if [ "$host" = "$CT_HOSTNAME" ]; then printf '%s' "$id"; return 0; fi
  done
  return 1
}

active_storages(){
  # $1 = benoetigter Inhalt (rootdir|vztmpl|images); nur aktive Storages
  pvesm status --content "$1" 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}'
}

pick_storage(){
  # $1=Inhalt, $2=bevorzugter Name (leer = auto: erst Praeferenz, dann erster)
  local content="$1" pref="${2:-}" list first
  list="$(active_storages "$content")"
  [ -n "$list" ] || die "Kein aktiver Storage mit Inhalt '$content' gefunden (pvesm status pruefen)."
  if [ -n "$pref" ]; then
    printf '%s\n' "$list" | grep -qx "$pref" || die "Storage '$pref' ist nicht aktiv oder hat keinen Inhalt '$content'. Aktiv: $(printf '%s' "$list" | tr '\n' ' ')"
    printf '%s' "$pref"; return 0
  fi
  if [ "$content" = "rootdir" ] && printf '%s\n' "$list" | grep -qx "local-lvm"; then
    printf '%s' "local-lvm"; return 0
  fi
  first="$(printf '%s\n' "$list" | head -n1)"
  printf '%s' "$first"
}

prompt_config(){
  header "Konfiguration - $APP_NAME"

  local def_id; def_id="$(next_free_id)"
  local ans_id="$FORCE_ID"
  if interactive; then
    while :; do
      ask ans_id "Container-ID" "$def_id" v_id
      if ct_exists "$ans_id"; then
        warn "CTID $ans_id ist bereits belegt. Naechste freie ID: $(next_free_id)"
        continue
      fi
      break
    done
    FORCE_ID="$ans_id"
  elif [ -z "$FORCE_ID" ]; then
    FORCE_ID="$def_id"
  fi

  ask CT_HOSTNAME "Hostname" "$CT_HOSTNAME" v_hostname
  ask CORES "CPU-Kerne" "$CORES" v_cores
  ask MEMORY "RAM in MB (8192 = 8 GB empfohlen)" "$MEMORY" v_memory
  ask DISK "Disk-Groesse in GB (64 empfohlen; Docker-Images + Medien)" "$DISK" v_disk

  local storages_root storages_tmpl
  storages_root="$(active_storages rootdir | tr '\n' ' ')"
  storages_tmpl="$(active_storages vztmpl | tr '\n' ' ')"
  info "Rootfs-Storages (aktiv): ${storages_root:-keine}"
  info "Template-Storages (aktiv): ${storages_tmpl:-keine}"
  ask STORAGE "Storage fuer Rootfs (leer = automatisch, bevorzugt local-lvm)" "$STORAGE" v_optional_name
  ask BRIDGE "Bridge" "$BRIDGE" v_name
  ask VLAN "VLAN-Tag (leer = kein Tag)" "$VLAN" v_vlan

  local want_static=0
  if [ "$NET_MODE" = "static" ] && [ -n "$STATIC_IP" ]; then
    want_static=1
  elif interactive; then
    ask_yesno want_static "Statische IP vergeben? (n = DHCP)" "n"
  fi
  if [ "$want_static" = "1" ]; then
    NET_MODE="static"
    ask STATIC_IP "Statische IP mit Praefix, z. B. 192.168.178.50/24" "$STATIC_IP" v_cidr
    local def_gw="${GATEWAY:-$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')}"
    ask GATEWAY "Gateway" "$def_gw" v_ip
    ask NAMESERVER "Nameserver (leer = Gateway)" "$NAMESERVER" v_nameserver
  else
    NET_MODE="dhcp"; STATIC_IP=""
  fi

  local unpriv=1
  if interactive; then
    local def_priv="j"; [ "$UNPRIVILEGED" != "1" ] && def_priv="n"
    ask_yesno unpriv "Unprivilegierter Container? (empfohlen; Docker braucht kein privileged)" "$def_priv"
    if [ "$unpriv" = "0" ]; then
      warn "PRIVILEGED gewaehlt: Gebuehrende Vorsicht - der CT hat vollen Host-Zugriff."
      warn "Nur noetig, falls Docker im unprivilegierten LXC nicht startet. Nachtraegliches Umschalten auf unprivileged ist nicht sauber moeglich - ggf. CT loeschen und neu erstellen."
      UNPRIVILEGED=0
    else
      UNPRIVILEGED=1
    fi
  fi

  ask WEB_PORT "Web-Port im CT (80 = Standard-URL ohne Port)" "$WEB_PORT" v_port

  if interactive && [ -z "$CT_PASSWORD" ]; then
    printf 'CT-root-Passwort (leer = automatisch erzeugen): ' > /dev/tty
    IFS= read -rs CT_PASSWORD < /dev/tty || CT_PASSWORD=""
    printf '\n' > /dev/tty
  fi
  if interactive && [ -z "$POSTGRES_PASSWORD" ]; then
    printf 'PostgreSQL-Passwort fuer die App (leer = automatisch erzeugen): ' > /dev/tty
    IFS= read -rs POSTGRES_PASSWORD < /dev/tty || POSTGRES_PASSWORD=""
    printf '\n' > /dev/tty
  fi

  validate_config

  if interactive; then
    [ "$MEMORY" -lt 4096 ] && warn "Wenig RAM (<4 GB): Docker-Build + FFmpeg-Render werden langsam."
    [ "$DISK" -lt 32 ] && warn "Kleine Disk (<32 GB): wenig Platz fuer Docker-Images und gerenderte Sendungen."
    printf '\nZusammenfassung vor Erstellung:\n'
    printf '  CTID %s  Hostname %s  %s Cores  %s MB RAM  %s GB  Storage %s\n' \
      "$FORCE_ID" "$CT_HOSTNAME" "$CORES" "$MEMORY" "$DISK" "${STORAGE:-auto}"
    printf '  Netz %s / %s %s  unprivileged=%s  Web-Port %s\n\n' \
      "$BRIDGE" "$NET_MODE" "${STATIC_IP:-}" "$UNPRIVILEGED" "$WEB_PORT"
    local go=0
    ask_yesno go "Jetzt Container erstellen und installieren?" "j"
    [ "$go" = "1" ] || die "Abgebrochen."
  fi
}

validate_config(){
  v_id "$FORCE_ID" || die "Ungueltige Container-ID: '$FORCE_ID'"
  ct_exists "$FORCE_ID" && die "CTID $FORCE_ID existiert bereits. Andere ID waehlen oder loeschen: pct destroy $FORCE_ID --purge"
  v_hostname "$CT_HOSTNAME" || die "Ungueltiger Hostname: '$CT_HOSTNAME'"
  v_cores "$CORES" || die "CPU-Kerne ungueltig (1-64): '$CORES'"
  v_memory "$MEMORY" || die "RAM ungueltig (MB, 512-1048576): '$MEMORY'"
  v_disk "$DISK" || die "Disk ungueltig (GB, 8-2000): '$DISK'"
  v_port "$WEB_PORT" || die "Web-Port ungueltig: '$WEB_PORT'"
  v_vlan "$VLAN" || die "VLAN-Tag ungueltig (1-4094 oder leer): '$VLAN'"
  v_ref "$REPO_BRANCH" || die "Ungueltiger Branch/Ref (erlaubt: [A-Za-z0-9._/-], kein '..', kein fuehrendes '-'): '$REPO_BRANCH'"
  v_name "$BRIDGE" || die "Bridge-Name ungueltig: '$BRIDGE'"
  ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge '$BRIDGE' auf dem Host nicht gefunden (ip link show pruefen)."
  if [ "$NET_MODE" = "static" ]; then
    v_cidr "$STATIC_IP" || die "Statische IP muss CIDR sein, z. B. 192.168.178.50/24 - ist: '$STATIC_IP'"
    [ -z "$GATEWAY" ] && GATEWAY="$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')"
    v_ip "$GATEWAY" || die "Kein gueltiges Gateway (per --gateway setzen): '$GATEWAY'"
    v_nameserver "$NAMESERVER" || die "Nameserver ungueltig: '$NAMESERVER'"
    NAMESERVER="$(printf '%s' "$NAMESERVER" | tr ' ' ',' | sed 's/,\+/,/g; s/^,//; s/,$//')"
  fi
  if [ -n "$NAMESERVER" ]; then
    v_nameserver "$NAMESERVER" || die "Nameserver ungueltig: '$NAMESERVER'"
    NAMESERVER="$(printf '%s' "$NAMESERVER" | tr ' ' ',' | sed 's/,\+/,/g; s/^,//; s/,$//')"
  fi
  if [ -n "$CT_PASSWORD" ]; then v_secret "$CT_PASSWORD" || die "CT-Passwort darf keine Leerzeichen oder '#' enthalten."; fi
  if [ -n "$POSTGRES_PASSWORD" ]; then v_secret "$POSTGRES_PASSWORD" || die "PostgreSQL-Passwort darf keine Leerzeichen oder '#' enthalten."; fi
}

# --------------------------------------------------------------- Template
ensure_template(){
  local tstorage="$1" arch avail
  arch="$(dpkg --print-architecture)"
  info "Aktualisiere Template-Index (pveam update) ..." >&2
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen - verwende vorhandene Liste."
  avail="$(pveam available 2>/dev/null | grep -oE "debian-[0-9]+-standard_[^_[:space:]]+_${arch}\.tar\.(zst|xz|gz)" | sort -rV | head -n1 || true)"
  [ -n "$avail" ] || avail="$(pveam list "$tstorage" 2>/dev/null | grep -oE "debian-[0-9]+-standard_[^_[:space:]]+_${arch}\.tar\.(zst|xz|gz)" | sort -rV | head -n1 || true)"
  [ -n "$avail" ] || die "Kein Debian-Standard-Template fuer Architektur '$arch' gefunden. Bitte 'pveam update' pruefen und Template manuell laden: pveam download $tstorage <template>"
  if pveam list "$tstorage" 2>/dev/null | grep -qF "$avail"; then
    ok "Template vorhanden: $avail (auf $tstorage)" >&2
  else
    info "Lade Template $avail nach $tstorage ..." >&2
    pveam download "$tstorage" "$avail" || die "pveam download fehlgeschlagen: pveam download $tstorage $avail"
    ok "Template geladen: $avail" >&2
  fi
  printf '%s:%s' "$tstorage" "$avail"
}

# --------------------------------------------------------------- In-CT-Skript
# Wird in den CT gepusht und dort als root ausgefuehrt. Konfiguration kommt
# ueber /root/ct-env.sh (0600, wird nach der Installation wieder geloescht).
write_inner_script(){
  local outfile="$1"
  cat > "$outfile" <<'INNER_EOF'
#!/usr/bin/env bash
# In-CT-Installer: Docker (offizielles apt-Repo von download.docker.com)
# + Upstream-Repo + .env + Docker-Compose-Stack. Laeuft als root im LXC.
set -Eeuo pipefail
ENV_FILE="${1:-/root/ct-env.sh}"
# shellcheck disable=SC1090
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
: "${APP_DIR:?APP_DIR fehlt in ct-env.sh}"
: "${REPO_URL:?REPO_URL fehlt}"
: "${REPO_BRANCH:=main}"
: "${HTTP_PORT:=80}"
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD fehlt}"
CLONE_REF="${RESOLVED_REF:-$REPO_BRANCH}"

log(){ printf '[inner] %s\n' "$*"; }
die(){ printf '[inner][FEHL] %s\n' "$*" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-o Acquire::Retries=5 -o Acquire::http::Timeout=60 -o Acquire::https::Timeout=60)

# ---- Basis + Docker ---------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  log "Installiere Basispakete (curl, git, gnupg) ..."
  apt-get update "${APT_OPTS[@]}"
  apt-get install -y "${APT_OPTS[@]}" ca-certificates curl git gnupg
  log "Installiere Docker CE aus dem offiziellen Docker-apt-Repo ..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  . /etc/os-release
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
    "$(dpkg --print-architecture)" "${VERSION_CODENAME:?VERSION_CODENAME fehlt}" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update "${APT_OPTS[@]}"
  apt-get install -y "${APT_OPTS[@]}" docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin || die "Docker-Installation fehlgeschlagen (Netz/DNS im CT pruefen)"
  systemctl enable --now docker
fi
command -v docker >/dev/null 2>&1 || die "docker nicht verfuegbar nach Installation"

# Docker-in-LXC-Test: scheitert der Storage-Treiber (Overlay-Probleme),
# auf fuse-overlayfs ausweichen statt abzubrechen.
log "Teste Docker im LXC (nesting) ..."
HW_OUT="$(docker run --rm hello-world 2>&1)" || HW_OUT="FEHLER: $HW_OUT"
if [ "${HW_OUT#FEHLER}" != "$HW_OUT" ]; then
  if ! printf '%s' "$HW_OUT" | grep -qiE 'overlay|graphdriver|fuse|storage driver'; then
    log "Docker-Test fehlgeschlagen (vermutlich Netz/Pull, kein Storage-Problem):"
    printf '%s\n' "$HW_OUT" | tail -n 5
    die "Docker kann Images nicht laden (Netz/DNS/Registry im CT pruefen) - Abbruch ohne Aenderung der Storage-Konfiguration."
  fi
  log "Overlay-Storage funktioniert nicht - weiche auf fuse-overlayfs aus ..."
  apt-get install -y "${APT_OPTS[@]}" fuse-overlayfs || true
  mkdir -p /etc/docker
  if [ -f /etc/docker/daemon.json ]; then
    log "WARNUNG: /etc/docker/daemon.json existiert bereits - lasse sie unveraendert:"
    cat /etc/docker/daemon.json
  else
    printf '{"storage-driver":"fuse-overlayfs"}\n' > /etc/docker/daemon.json
    systemctl restart docker || die "docker startet auch mit fuse-overlayfs nicht - Container-Features nesting/keyctl pruefen"
  fi
  docker run --rm hello-world >/dev/null 2>&1 || die "Docker laeuft im LXC nicht. Optionen: Container privilegiert erstellen (--privileged, nur als letzter Ausweg) oder offiziellen VM-Installer des Upstreams verwenden."
fi
ok_docker="$(docker --version)"
log "Docker OK: $ok_docker"

wait_stack_healthy(){
  local i
  for i in $(seq 1 72); do
    if curl -s -m 3 "http://127.0.0.1:${HTTP_PORT}/api/health" 2>/dev/null | grep -q '"ok"'; then
      return 0
    fi
    [ "$((i % 12))" -eq 0 ] && log "Wartee auf Backend ... ($((i * 5)) s)"
    sleep 5
  done
  return 1
}

# ---- Repository laden (nur offizielles github.com, keine Spiegel) ----------
set_env_key(){ # $1=Datei $2=Key $3=Wert ; Key wird sicher ersetzt/angehaengt
  local f="$1" k="$2" v="$3" tmp
  tmp="$(mktemp)"
  grep -v "^${k}=" "$f" > "$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$k" "$v" >> "$tmp"
  mv "$tmp" "$f"
}

if [ ! -f "${APP_DIR}/docker-compose.yml" ]; then
  log "Klone $REPO_URL (Branch $REPO_BRANCH) nach $APP_DIR ..."
  rm -rf "$APP_DIR"; mkdir -p "$(dirname "$APP_DIR")"
  clone_url="$REPO_URL"
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    clone_url="${REPO_URL/https:\/\//https:\/\/${GITHUB_TOKEN}@}"
    log "GitHub-Token wird fuer den Clone verwendet (nur lesend empfohlen)."
  fi
  if git clone --quiet "$clone_url" "$APP_DIR" && git -C "$APP_DIR" checkout --quiet "$CLONE_REF"; then
    # Token niemals in der .git/config persistieren
    git -C "$APP_DIR" remote set-url origin "$REPO_URL" || true
  else
    log "git clone/checkout fehlgeschlagen - Fallback: Tarball von codeload.github.com (Ref $CLONE_REF)"
    repo_path="$(printf '%s' "$REPO_URL" | sed 's|\.git$||; s|https://[^@]*@github.com/||; s|https://github.com/||')"
    rm -rf "$APP_DIR"; mkdir -p "$APP_DIR"
    curl -fsSL "https://codeload.github.com/${repo_path}/tar.gz/${CLONE_REF}" \
      | tar xz -C "$APP_DIR" --strip-components=1 || die "Repository nicht ladbar (weder Clone noch Tarball)"
  fi
fi
[ -f "${APP_DIR}/docker-compose.yml" ] || die "docker-compose.yml fehlt in $APP_DIR"
log "Repo-Stand: $(git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null || echo 'Tarball ohne .git')"
cd "$APP_DIR"

# ---- .env (Secrets nur hier; DB-Passwort wird vom Host-Installer erzeugt) --
if [ ! -f .env ]; then
  if [ -f .env.example ]; then
    cp .env.example .env
  else
    cat > .env <<'ENV_EOF'
POSTGRES_DB=localnews
POSTGRES_USER=localnews
POSTGRES_PASSWORD=CHANGE_ME
HTTP_PORT=80
LLM_PROVIDER=mock
OPENAI_API_KEY=
TTS_PROVIDER=edge
TTS_VOICE=de-DE-KatjaNeural
TZ=Europe/Berlin
ENV_EOF
  fi
fi
set_env_key .env POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
set_env_key .env HTTP_PORT "$HTTP_PORT"
chmod 600 .env

# ---- Update-Skript fuer spaetere Wartung (im CT ablegen) ---------------------
cat > /usr/local/bin/local-news-update <<UPD_EOF
#!/usr/bin/env bash
# Local News Platform aktualisieren: Repo auf Branch ziehen + Stack neu bauen.
# .env (Secrets) und Docker-Volumes bleiben erhalten.
set -Eeuo pipefail
APP_DIR="${APP_DIR}"
REPO_BRANCH="${REPO_BRANCH}"
REPO_URL="${REPO_URL}"
HTTP_PORT="\${HTTP_PORT:-80}"
[ -f "\${APP_DIR}/.env" ] && HTTP_PORT="\$(sed -n 's/^HTTP_PORT=//p' "\${APP_DIR}/.env" | tail -n1 | tr -d '[:space:]')"
cd "\$APP_DIR"
if [ -d .git ]; then
  echo "[update] git fetch + pull --ff-only (Branch \$REPO_BRANCH)"
  git fetch origin "\$REPO_BRANCH"
  if git symbolic-ref -q HEAD >/dev/null 2>&1; then
    git pull --ff-only origin "\$REPO_BRANCH" || { echo "[update] FEHL: kein Fast-Forward moeglich - bitte manuell pruefen (git status)"; exit 1; }
  else
    echo "[update] Detached HEAD (SHA-Pinning) - wechsle auf Branch \$REPO_BRANCH"
    git checkout -B "\$REPO_BRANCH" "origin/\$REPO_BRANCH"
  fi
else
  echo "[update] Kein .git vorhanden - lade Tarball von codeload.github.com neu"
  repo_path="\$(printf '%s' "\$REPO_URL" | sed 's|\\.git\$||; s|https://[^@]*@github.com/||; s|https://github.com/||')"
  tmp="\$(mktemp -d)"; mkdir -p "\$tmp/src"
  curl -fsSL "https://codeload.github.com/\${repo_path}/tar.gz/refs/heads/\${REPO_BRANCH}" | tar xz -C "\$tmp/src" --strip-components=1
  cp "\$APP_DIR/.env" "\$tmp/env.bak" 2>/dev/null || true
  cp -a "\$tmp/src/." "\$APP_DIR/"
  [ -f "\$tmp/env.bak" ] && cp "\$tmp/env.bak" "\$APP_DIR/.env"
  rm -rf "\$tmp"
fi
echo "[update] Repo-Stand: \$(git rev-parse --short HEAD 2>/dev/null || echo Tarball)"
docker compose up -d --build
for _try in \$(seq 1 72); do
  curl -s -m 3 "http://127.0.0.1:\${HTTP_PORT}/api/health" 2>/dev/null | grep -q '"ok"' && { echo "[update] OK: Stack gesund"; exit 0; }
  sleep 5
done
echo "[update] FEHL: Backend antwortet nicht - docker compose logs --tail=50" >&2
exit 1
UPD_EOF
chmod 0755 /usr/local/bin/local-news-update

# ---- Stack starten (Docker-Autostart via enable + restart-Policy im Compose) -
ATTEMPT=0; COMPOSE_OK=no
until [ "$ATTEMPT" -ge 3 ]; do
  ATTEMPT=$((ATTEMPT + 1))
  log "Docker Compose Start - Versuch $ATTEMPT von 3 (erster Build dauert einige Minuten) ..."
  if docker compose up -d --build; then COMPOSE_OK=yes; break; fi
  log "Versuch fehlgeschlagen - warte 30 s ..."
  sleep 30
done
[ "$COMPOSE_OK" = "yes" ] || { docker compose logs --tail=30 2>/dev/null || true; die "docker compose up --build nach 3 Versuchen fehlgeschlagen"; }

docker compose ps || true
if wait_stack_healthy; then
  log "OK: Local News Platform antwortet auf http://127.0.0.1:${HTTP_PORT}/api/health"
else
  log "FEHLER: Backend nach ~6 Min. nicht gesund - Details:"
  log "  pct exec <CTID> -- docker compose -f ${APP_DIR}/docker-compose.yml ps"
  log "  pct exec <CTID> -- docker compose -f ${APP_DIR}/docker-compose.yml logs --tail=50"
  die "Stack nicht gesund nach ~6 Min. - Installation als fehlgeschlagen gewertet (kein stiller Erfolg)."
fi
INNER_EOF
}

# --------------------------------------------------------------- CT-Status
ct_ip(){
  local id="$1"
  if [ "$NET_MODE" = "static" ] && [ -n "$STATIC_IP" ]; then
    printf '%s' "${STATIC_IP%%/*}"; return 0
  fi
  pct exec "$id" -- hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true
}

wait_ct_ready(){
  local id="$1"
  for _try in $(seq 1 24); do
    pct exec "$id" -- true >/dev/null 2>&1 && return 0
    sleep 5
  done
  die "CT $id antwortet nach 2 Min. nicht auf pct exec (Boot/DNS pruefen): pct enter $id | Erneut starten: pct start $id | Loeschen und neu: dieses Script mit --uninstall --id $id"
}

run_app_update(){
  local id="$1"
  ct_exists "$id" || die "CT $id existiert nicht."
  pct exec "$id" -- test -x /usr/local/bin/local-news-update \
    || die "Kein Update-Skript im CT $id gefunden - zuerst installieren."
  info "Aktualisiere $APP_NAME in CT $id ..."
  pct exec "$id" -- /usr/local/bin/local-news-update
  ok "Update abgeschlossen."
}

run_status(){
  local id="$1"
  header "Status - CT $id"
  pct status "$id" || true
  pct config "$id" 2>/dev/null | grep -E '^(hostname|memory|cores|swap|features|unprivileged|rootfs|net0):' || true
  if pct exec "$id" -- true >/dev/null 2>&1; then
    info "Docker-Compose-Status:"
    pct exec "$id" -- docker compose -f "$APP_DIR/docker-compose.yml" ps 2>&1 || warn "docker compose ps fehlgeschlagen (Stack nicht installiert?)"
    local ip; ip="$(ct_ip "$id")"
    [ -n "$ip" ] && info "CT-IP: $ip  ->  http://${ip}:${WEB_PORT}/"
  else
    warn "CT laeuft nicht oder pct exec nicht verfuegbar."
  fi
}

run_uninstall(){
  local id="$1" go=0
  header "Deinstallieren - CT $id"
  warn "Loescht den Container $id komplett inkl. aller Daten darin (DB, Medien, Docker-Images)."
  if interactive; then
    ask_yesno go "Wirklich loeschen?" "n"; [ "$go" = "1" ] || die "Abgebrochen."
  else
    [ "$ASSUME_YES" = "1" ] || die "Nicht-interaktiv: Deinstallation nur mit --yes (zum Schutz vor versehentlichem Loeschen)."
  fi
  pct shutdown "$id" --timeout 60 >/dev/null 2>&1 || true
  pct destroy "$id" --purge
  ok "CT $id geloescht."
}

# --------------------------------------------------------------- Install
run_install(){
  header "Installation - $APP_NAME"
  warn "Hinweis: Vorher Host-Backup/Snapshot erstellen (s. Kopf-Kommentar)."
  warn "Die App-Oberflaeche hat KEINE Authentifizierung - nur im LAN/VLAN betreiben."

  [ -z "$FORCE_ID" ] && FORCE_ID="$(next_free_id)"
  v_id "$FORCE_ID" || die "Ungueltige Container-ID: '$FORCE_ID'"
  ct_exists "$FORCE_ID" && die "CTID $FORCE_ID existiert bereits."

  if [ -z "$CT_PASSWORD" ]; then
    CT_PASSWORD="$(openssl rand -base64 18 | tr -d '\n' | tr '/+' 'Aa')"; GENERATED_CT_PW=1
    [ -n "$CT_PASSWORD" ] && info "CT-root-Passwort automatisch erzeugt (s. Zusammenfassung am Ende)."
  fi
  if [ -z "$POSTGRES_PASSWORD" ]; then
    POSTGRES_PASSWORD="$(openssl rand -hex 24)"
    info "PostgreSQL-Passwort automatisch erzeugt."
  fi
  v_secret "$CT_PASSWORD" || die "CT-Passwort enthaelt unzulaessige Zeichen."
  v_secret "$POSTGRES_PASSWORD" || die "PostgreSQL-Passwort enthaelt unzulaessige Zeichen."

  local rootfs_storage tstorage template
  rootfs_storage="$(pick_storage rootdir "$STORAGE")"
  tstorage="$(pick_storage vztmpl "")"
  template="$(ensure_template "$tstorage")"

  # Upstream-Stand dokumentieren (es gibt keine Releases/Tags)
  local upstream_sha="unbekannt"
  upstream_sha="$(curl -fsSL "https://api.github.com/repos/HatchetMan111/LokalerNewSender/commits/${REPO_BRANCH}" 2>/dev/null \
    | sed -n 's/.*"sha": *"\([^"]*\)".*/\1/p' | head -n1 || true)"
  [ -n "$upstream_sha" ] || { upstream_sha="unbekannt"; warn "Upstream-SHA per API nicht aufloesbar - Inner installiert dann den Branch '$REPO_BRANCH' (nicht gepinnt)."; }
  info "Upstream-Commit (${REPO_BRANCH}): $upstream_sha"

  # Netzwerk zusammenbauen
  local net0="name=eth0,bridge=${BRIDGE}"
  [ -n "$VLAN" ] && net0="${net0},tag=${VLAN}"
  if [ "$NET_MODE" = "static" ]; then
    [ -z "$GATEWAY" ] && GATEWAY="$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')"
    net0="${net0},ip=${STATIC_IP},gw=${GATEWAY}"
  else
    net0="${net0},ip=dhcp"
  fi

  [ "$UNPRIVILEGED" = "0" ] && warn "PRIVILEGED-Container wird erstellt (Host-Zugriff!) - nur falls Docker in unprivileged nicht laeuft."

  local -a create_opts=(
    --hostname "$CT_HOSTNAME"
    --cores "$CORES"
    --memory "$MEMORY"
    --swap 1024
    --rootfs "${rootfs_storage}:${DISK}"
    --net0 "$net0"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --unprivileged "$UNPRIVILEGED"
    --ostype debian
    --password "$CT_PASSWORD"
    --description "LokalerNewSender (Local News) - Docker-Compose-Stack, unprivileged LXC"
  )
  [ -n "$NAMESERVER" ] && create_opts+=(--nameserver "$NAMESERVER")

  info "Erstelle CT $FORCE_ID ($CT_HOSTNAME) ..."
  if ! pct create "$FORCE_ID" "$template" "${create_opts[@]}"; then
    die "pct create fehlgeschlagen (Netz/Storage/Template oben pruefen)."
  fi
  ok "CT $FORCE_ID erstellt."

  info "Starte CT $FORCE_ID ..."
  pct start "$FORCE_ID" >/dev/null 2>&1 || pct start "$FORCE_ID"
  wait_ct_ready "$FORCE_ID"

  # In-CT-Dateien pushen: Installer + Env mit Secrets (0600, danach loeschen)
  local tmpdir; tmpdir="$(mktemp -d)"; INSTALL_TMPDIR="$tmpdir"
  write_inner_script "$tmpdir/inner.sh"
  {
    printf 'REPO_URL=%q\n' "$REPO_URL"
    printf 'REPO_BRANCH=%q\n' "$REPO_BRANCH"
    printf 'APP_DIR=%q\n' "${APP_DIR}"
    printf 'HTTP_PORT=%q\n' "$WEB_PORT"
    printf 'POSTGRES_PASSWORD=%q\n' "$POSTGRES_PASSWORD"
    printf 'GITHUB_TOKEN=%q\n' "${GITHUB_TOKEN:-}"
    if [[ "$upstream_sha" =~ ^[0-9a-f]{40}$ ]]; then printf 'RESOLVED_REF=%q\n' "$upstream_sha"; else printf 'RESOLVED_REF=%q\n' ""; fi
  } > "$tmpdir/ct-env.sh"
  chmod 600 "$tmpdir/ct-env.sh"

  pct push "$FORCE_ID" "$tmpdir/inner.sh" /root/local-news-install-inner.sh >/dev/null
  pct push "$FORCE_ID" "$tmpdir/ct-env.sh" /root/ct-env.sh >/dev/null
  pct exec "$FORCE_ID" -- chmod 600 /root/ct-env.sh
  CLEANUP_CTID="$FORCE_ID"

  info "Installiere im CT (Docker + Stack-Build kann 5-20 Min. dauern) ..."
  pct exec "$FORCE_ID" -- bash /root/local-news-install-inner.sh /root/ct-env.sh

  # Secret-Datei im CT entfernen (DB-Passwort bleibt nur in der .env des Stacks)
  pct exec "$FORCE_ID" -- rm -f /root/ct-env.sh /root/local-news-install-inner.sh >/dev/null 2>&1 || true

  local ip=""; ip="$(ct_ip "$FORCE_ID" || true)"
  [ -z "$ip" ] && ip="<CT-IP>"
  [ "$NET_MODE" = "static" ] && ip="${STATIC_IP%%/*}"

  # Erreichbarkeit vom Host aus pruefen (kurz; Build kann laenger dauern)
  if [ "$ip" != "<CT-IP>" ]; then
    info "Pruefe http://${ip}:${WEB_PORT}/api/health (kurze Probe) ..."
    local web_ok=0
    for _try in $(seq 1 12); do
      if curl -s -m 3 "http://${ip}:${WEB_PORT}/api/health" 2>/dev/null | grep -q '"ok"'; then web_ok=1; break; fi
      sleep 5
    done
    if [ "$web_ok" = "1" ]; then
      ok "Weboberflaeche antwortet bereits."
    else
      warn "Noch nicht antwortend - Build kann auf kleinen Hosts laenger dauern."
      warn "Status: pct exec $FORCE_ID -- docker compose -f $APP_DIR/docker-compose.yml ps"
    fi
  fi

  header "Fertig - $APP_NAME"
  printf '  Container    : CTID %s (%s, %s Cores, %s MB RAM, %s GB, Storage %s)\n' \
    "$FORCE_ID" "$CT_HOSTNAME" "$CORES" "$MEMORY" "$DISK" "$rootfs_storage"
  printf '  Upstream     : %s Branch %s Commit %s\n' "$REPO_URL" "$REPO_BRANCH" "$upstream_sha"
  printf '  Weboberflaeche: %shttp://%s:%s/%s\n' "$C_BOLD" "$ip" "$WEB_PORT" "$C_RESET"
  [ "$WEB_PORT" != "80" ] || printf '  (Port 80: URL ohne Port - http://%s/)\n' "$ip"
  printf '  API-Doku     : http://%s:%s/api/docs\n' "$ip" "$WEB_PORT"
  printf '  Health       : http://%s:%s/api/health\n' "$ip" "$WEB_PORT"
  if [ "$GENERATED_CT_PW" = "1" ]; then printf '  CT-root-Passwort: %s\n' "$CT_PASSWORD"; else printf '  CT-root-Passwort: gesetzt (Wert wird nicht angezeigt)\n'; fi
  printf '  PostgreSQL-Passwort (in CT): %s/.env (chmod 600, nur dort gespeichert)\n' "$APP_DIR"
  printf '  Wartung      : Im Host-Menue "Update" oder: pct exec %s -- /usr/local/bin/local-news-update\n' "$FORCE_ID"
  printf '  Status       : pct exec %s -- docker compose -f %s/docker-compose.yml ps\n' "$FORCE_ID" "$APP_DIR"
  printf '  Konsole      : pct enter %s\n' "$FORCE_ID"
  warn "Kein Web-Login vorhanden - Oberflaeche nur im LAN/VLAN nutzen."
  warn "API-Keys fuer LLM/TTS (OpenAI/OpenRouter/Anthropic) in der Web-Oberflaeche unter Einstellungen eintragen; Secrets bleiben in $APP_DIR/.env."
}

cleanup_tmpdir(){
  [ -n "${INSTALL_TMPDIR:-}" ] && rm -rf "$INSTALL_TMPDIR"
  if [ -n "${CLEANUP_CTID:-}" ]; then
    pct exec "$CLEANUP_CTID" -- rm -f /root/ct-env.sh /root/local-news-install-inner.sh >/dev/null 2>&1 || true
  fi
}
trap cleanup_tmpdir EXIT

# --------------------------------------------------------------- Main
main(){
  parse_args "$@"
  preflight

  if [ -z "$MODE" ] && [ "$FLAGS_GIVEN" -eq 0 ] && interactive; then
    header "$APP_NAME - Proxmox-LXC-Installer"
    printf '  1) Installieren\n  2) Update (bestehender CT)\n  3) Status\n  4) Deinstallieren\n  0) Abbruch\n'
    local choice=""
    printf 'Auswahl [1]: ' > /dev/tty
    IFS= read -r choice < /dev/tty || choice=""
    case "${choice:-1}" in
      1) MODE="install" ;;
      2) MODE="update" ;;
      3) MODE="status" ;;
      4) MODE="uninstall" ;;
      0) die "Abgebrochen." ;;
      *) die "Ungueltige Auswahl: $choice" ;;
    esac
  fi
  [ -n "$MODE" ] || MODE="install"

  case "$MODE" in
    install)
      if interactive && [ "$ASSUME_YES" -eq 0 ] && [ "$FLAGS_GIVEN" -eq 0 ]; then
        prompt_config
      elif interactive && [ "$FLAGS_GIVEN" -eq 1 ]; then
        # Flags gegeben: nur fehlende Werte interaktiv ergaenzen, Rest = Flags
        [ -z "$FORCE_ID" ] && FORCE_ID="$(next_free_id)"
        prompt_config
      else
        validate_config
      fi
      run_install
      ;;
    update|status|uninstall)
      local id=""
      id="$(find_ctid || true)"
      [ -n "$id" ] || die "Kein CT mit Hostname '$CT_HOSTNAME' gefunden - IDs: pct list (oder --id N angeben)."
      v_id "$id" || die "Ungueltige ID: $id"
      if [ "$MODE" = "update" ]; then run_app_update "$id";
      elif [ "$MODE" = "status" ]; then run_status "$id";
      else run_uninstall "$id"; fi
      ;;
    *) die "Unbekannter Modus: $MODE" ;;
  esac
}

main "$@"

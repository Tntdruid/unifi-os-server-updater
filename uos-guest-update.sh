#!/usr/bin/env bash
# uos-guest-update — robust updater for UniFi OS Server on Linux (runs INSIDE the LXC/VM)
#
#   uos-guest-update --check        show installed vs. latest version and certificate status
#   uos-guest-update --diagnose     collect info on why the built-in updater fails
#   uos-guest-update --run          update (detaches into systemd, survives SSH drop)
#   uos-guest-update --setup-cert DOMAIN [--email ADDR]
#                                   Let's Encrypt via Cloudflare DNS + automatic import on renewal
#   uos-guest-update --save-token   store a Cloudflare API token read from stdin
#   uos-guest-update --import-cert  put the current Let's Encrypt certificate into UniFi OS
#
# Options for --run:
#   --force            reinstall even if already on latest / version unknown
#   --no-os-upgrade    skip "apt-get upgrade" before installing
#   --foreground       do not detach into a systemd unit
#   --detach           detach and return immediately (used by the host script)
#   --run-id ID        tag written to the result file (used by the host script)
#
# Exit/result: /var/lib/uos-update/last-result  (status=updated|uptodate|failed)

set -Eeuo pipefail

API_URL="https://fw-update.ui.com/api/firmware-latest"
STATE_DIR="/var/lib/uos-update"
RESULT_FILE="$STATE_DIR/last-result"
LOG="/var/log/uos-update.log"
WORK_DIR="/var/tmp/uos-update"
LOCK="/run/uos-update.lock"
HEALTH_URL="https://127.0.0.1:11443/"
HEALTH_TIMEOUT=900      # seconds to wait for the web UI after install
INSTALL_TIMEOUT=2700    # max seconds for the Ubiquiti installer
INSTALL_PATH="/usr/local/sbin/uos-guest-update"
LE_DIR="/etc/letsencrypt"
CF_TOKEN_FILE="$LE_DIR/uos-cloudflare.ini"
CERT_WARN_DAYS=14
SELF="$(readlink -f "$0")"
# /usr/local/sbin first: the community LXC script puts a tolerant sysctl wrapper there
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

in_container() { systemd-detect-virt -c -q 2>/dev/null || [[ -f /run/.containerenv || -e /proc/1/environ && "$(tr '\0' '\n' </proc/1/environ 2>/dev/null)" == *container=lxc* ]]; }

MODE=""
FORCE=0
OS_UPGRADE=1
FOREGROUND=0
DETACH=0
RUN_ID=""
PASSTHRU=()

STATUS="failed"
FROM_VER="unknown"
TO_VER="unknown"
UPDATER_WAS_ACTIVE=0
CERT_DOMAIN=""
CERT_EMAIL=""
CERT_DIRTY=0            # 1 while new certificate files are in place but not verified

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

usage() { sed -n '2,21p' "$SELF" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ---------------------------------------------------------------- helpers ---

ensure_tools() {
  local missing=()
  for t in curl jq sha256sum; do command -v "$t" >/dev/null || missing+=("$t"); done
  if [[ ${#missing[@]} -gt 0 ]]; then
    log "Installing missing tools: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq jq curl coreutils >/dev/null
  fi
}

platform() {
  case "$(uname -m)" in
  x86_64) echo "linux-x64" ;;
  aarch64) echo "linux-arm64" ;;
  *) die "Unsupported architecture $(uname -m)" ;;
  esac
}

uos_user() { getent passwd uosserver >/dev/null && echo uosserver || true; }

# Run podman as root and as the uosserver user (rootless), concatenating output.
podman_all() {
  command -v podman >/dev/null || return 0
  podman "$@" 2>/dev/null || true
  local u uid
  u="$(uos_user)"
  if [[ -n "$u" ]]; then
    uid="$(id -u "$u")"
    (cd / && timeout 120 runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" podman "$@" 2>/dev/null) || true
  fi
}

# Highest x.y.z found on stdin (never fails, so it is safe under set -e/pipefail)
semver() { { grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true; } | sort -V | tail -1; }

installed_version() {
  local v=""
  if command -v uosserver >/dev/null; then
    v="$( { timeout 20 uosserver version 2>/dev/null || timeout 20 uosserver --version 2>/dev/null || true; } | semver)"
  fi
  # Image of the running container is the most reliable live source
  [[ -z "$v" ]] && v="$(podman_all ps --format '{{.Image}}' | { grep -i -E 'uos|unifi' || true; } | semver)"
  [[ -z "$v" && -s "$STATE_DIR/installed-version" ]] && v="$(<"$STATE_DIR/installed-version")"
  echo "${v:-unknown}"
}

fetch_latest() {
  local json plat
  plat="$(platform)"
  json="$(curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors --max-time 60 "$API_URL")" ||
    die "Could not reach Ubiquiti firmware API ($API_URL)"
  LATEST_JSON="$(jq -c --arg p "$plat" '
    ._embedded.firmware
    | map(select(.product == "unifi-os-server" and .platform == $p))
    | sort_by(.version_major, .version_minor, .version_patch) | last' <<<"$json")"
  LATEST_VER="$(jq -r '.version // empty' <<<"$LATEST_JSON" | sed 's/^v//')"
  LATEST_URL="$(jq -r '._links.data.href // empty' <<<"$LATEST_JSON")"
  LATEST_SHA="$(jq -r '.sha256_checksum // empty' <<<"$LATEST_JSON")"
  LATEST_SIZE="$(jq -r '.file_size // 0' <<<"$LATEST_JSON")"
  [[ -n "$LATEST_VER" && -n "$LATEST_URL" ]] || die "Could not parse latest version from API"
}

version_lt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }

free_bytes() { df --output=avail -B1 "$1" | tail -1 | tr -d ' '; }
human() { numfmt --to=iec "$1" 2>/dev/null || echo "$1"; }

sync_clock() {
  if in_container; then return 0; fi   # LXC uses the host clock
  timedatectl set-ntp true 2>/dev/null || true
  for _ in {1..6}; do
    [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]] && return 0
    sleep 5
  done
  local d
  if d="$(curl -fsSI --max-time 10 https://deb.debian.org | sed -n 's/^[Dd]ate: //p' | tr -d '\r')" && [[ -n "$d" ]]; then
    date -s "$d" >/dev/null && log "Clock set from HTTP Date header"
  else
    log "WARNING: clock not synchronised (TLS/apt may fail)"
  fi
}

free_space() {
  log "Freeing disk space (apt cache, journal, dangling images, old downloads)"
  apt-get clean || true
  journalctl --vacuum-size=200M >/dev/null 2>&1 || true
  podman_all image prune -f >/dev/null
  find "$WORK_DIR" -maxdepth 1 -name 'unifi-os-server-*.bin' ! -name "unifi-os-server-${LATEST_VER}.bin" -delete 2>/dev/null || true
  # Leftovers from Ubiquiti's own updater
  find /tmp /var/tmp -maxdepth 2 -name '*unifi-os-server*' -mmin +60 ! -path "$WORK_DIR/*" -delete 2>/dev/null || true
}

check_space() {
  local need avail
  need=$(( LATEST_SIZE * 4 + 2 * 1024 * 1024 * 1024 ))
  avail="$(free_bytes /)"
  log "Free space on /: $(human "$avail") (need ~$(human "$need"))"
  if (( avail < need )); then
    if in_container; then
      die "Not enough disk space. Grow it on the Proxmox host: pct resize <CTID> rootfs +10G"
    fi
    die "Not enough disk space. Grow it on the Proxmox host (qm resize <VMID> scsi0 +16G), then in the VM: growpart /dev/sda 1 && resize2fs /dev/sda1"
  fi
  local mem
  mem=$(awk '/MemAvailable/ {print $2*1024}' /proc/meminfo)
  (( mem > 1024 * 1024 * 1024 )) || log "WARNING: less than 1 GiB RAM available ($(human "$mem"))"
}

download() {
  BIN="$WORK_DIR/unifi-os-server-${LATEST_VER}.bin"
  for attempt in 1 2 3; do
    if [[ -f "$BIN" ]] && [[ -z "$LATEST_SHA" || "$(sha256sum "$BIN" | cut -d' ' -f1)" == "$LATEST_SHA" ]]; then
      [[ -n "$LATEST_SHA" ]] && log "Installer checksum OK ($LATEST_SHA)"
      chmod 0755 "$BIN"
      return 0
    fi
    [[ -f "$BIN" && $attempt -gt 1 ]] && { log "Checksum mismatch, re-downloading"; rm -f "$BIN"; }
    log "Downloading UniFi OS Server $LATEST_VER ($(human "$LATEST_SIZE")), attempt $attempt"
    curl -fL --retry 5 --retry-delay 10 --retry-all-errors --connect-timeout 30 -C - -o "$BIN" "$LATEST_URL" ||
      log "Download attempt $attempt failed"
  done
  die "Could not download a valid installer"
}

wait_healthy() {
  local deadline code
  deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
  log "Waiting for UniFi OS web UI on $HEALTH_URL (max ${HEALTH_TIMEOUT}s)"
  while (( $(date +%s) < deadline )); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "$HEALTH_URL" || true)"
    if [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]; then
      if ! systemctl list-unit-files uosserver.service >/dev/null 2>&1 || systemctl is-active --quiet uosserver.service; then
        log "Web UI answers (HTTP $code)"
        return 0
      fi
    fi
    sleep 10
  done
  return 1
}

write_result() {
  local rc=$?
  [[ "$MODE" == "run" ]] || return 0
  [[ "$STATUS" == "failed" && $rc -eq 0 ]] && rc=1
  printf 'run_id=%s\nstatus=%s\nrc=%s\nfrom=%s\nto=%s\ntime=%s\n' \
    "$RUN_ID" "$STATUS" "$rc" "$FROM_VER" "$TO_VER" "$(date -Is)" >"$RESULT_FILE.tmp"
  mv -f "$RESULT_FILE.tmp" "$RESULT_FILE"
  if (( UPDATER_WAS_ACTIVE )); then systemctl start uosserver-updater.service 2>/dev/null || true; fi
  log "Result: $STATUS ($FROM_VER -> $TO_VER)"
}

# ------------------------------------------------------------ certificates ---

uos_config_dir() {
  local home
  home="$(getent passwd uosserver | cut -d: -f6 || true)"
  echo "${home:-/home/uosserver}/.local/share/containers/storage/volumes/uosserver_data/_data/unifi-core/config"
}

# podman as the user that owns the UniFi OS container (9>&-: a child must not keep our lock)
uos_podman() {
  local home
  if podman container exists uosserver 2>/dev/null; then podman "$@" 9>&-; return; fi
  home="$(getent passwd uosserver | cut -d: -f6)"
  (cd / && runuser -u uosserver -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$(id -u uosserver)" podman "$@") 9>&-
}

# Make UniFi OS load the certificate files. Not through the uosserver command: its start/stop
# subcommands are gone in 5.1.42. unifi-core, inside the container, is what reads the files.
reload_unifi_core() {
  uos_podman exec uosserver systemctl restart unifi-core || return 1
  uos_podman exec uosserver systemctl try-reload-or-restart nginx >/dev/null 2>&1 || true
}

# Certificate UniFi OS actually serves right now (PEM, empty if unreachable)
served_cert() {
  timeout 10 openssl s_client -connect 127.0.0.1:11443 </dev/null 2>/dev/null | openssl x509 2>/dev/null || true
}

# SHA256 fingerprint of the first certificate on stdin (empty if there is none)
cert_fp() { openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true; }

# Domain whose Let's Encrypt certificate belongs in UniFi OS. Without --setup-cert it is
# recognised by the served certificate naming a domain that certbot manages.
cert_domain() { # <served PEM>
  local n
  if [[ -s "$STATE_DIR/cert-domain" ]]; then cat "$STATE_DIR/cert-domain"; return 0; fi
  for n in $(openssl x509 -noout -ext subjectAltName 2>/dev/null <<<"$1" | grep -oE 'DNS:[A-Za-z0-9.-]+' | cut -d: -f2 || true); do
    if [[ -e "$LE_DIR/live/$n/fullchain.pem" ]]; then echo "$n"; return 0; fi
  done
}

# Prints CERT_STATUS=ok|expiring|expired|not-imported|default|unknown, CERT_EXPIRES, CERT_DAYS
cert_status() {
  local pem end days domain live status
  pem="$(served_cert)"
  if [[ -z "$pem" ]]; then echo "CERT_STATUS=unknown"; return 0; fi
  end="$(openssl x509 -noout -enddate <<<"$pem" | cut -d= -f2)"
  days=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
  domain="$(cert_domain "$pem")"
  live="$LE_DIR/live/$domain/fullchain.pem"
  if [[ -n "$domain" && -e "$live" ]] && openssl x509 -checkend 0 -noout <"$live" >/dev/null &&
    [[ "$(cert_fp <"$live")" != "$(cert_fp <<<"$pem")" ]]; then
    status="not-imported"
  elif [[ "$(openssl x509 -noout -subject_hash <<<"$pem")" == "$(openssl x509 -noout -issuer_hash <<<"$pem")" ]]; then
    status="default"
  elif ! openssl x509 -checkend 0 -noout <<<"$pem" >/dev/null; then
    status="expired"
  elif (( days < CERT_WARN_DAYS )); then
    status="expiring"
  else
    status="ok"
  fi
  echo "CERT_STATUS=$status"
  echo "CERT_EXPIRES=$end"
  echo "CERT_DAYS=$days"
}

# Replace a file in one step, keeping owner and mode of the one it replaces
put_file() { # <src> <dest>
  local tmp="$2.uos-new"
  (umask 077 && cat "$1" >"$tmp")
  if [[ -e "$2" ]]; then
    chown --reference="$2" "$tmp"
    chmod --reference="$2" "$tmp"
  else
    chown root:uosserver "$tmp"
    chmod 640 "$tmp"
  fi
  mv -f "$tmp" "$2"
}

# EXIT trap: put the previous certificate back if the new one was not verified
restore_cert() {
  (( CERT_DIRTY )) || return 0
  CERT_DIRTY=0
  local dir f
  dir="$(uos_config_dir)"
  log "Restoring the previous certificate"
  for f in unifi-core.crt unifi-core.key; do
    if [[ -e "$dir/$f.uos-bak" ]]; then cp -p "$dir/$f.uos-bak" "$dir/$f"; else rm -f "$dir/$f"; fi
  done
  reload_unifi_core || systemctl restart uosserver.service || log "ERROR: could not restart UniFi OS"
}

wait_served() { # <fingerprint> <tries, 10 s apart>
  local i
  for ((i = 0; i < $2; i++)); do
    [[ "$(served_cert | cert_fp)" == "$1" ]] && return 0
    sleep 10
  done
  return 1
}

install_cert() { # <domain>
  local crt="$LE_DIR/live/$1/fullchain.pem" key="$LE_DIR/live/$1/privkey.pem" dir fp f
  [[ -e "$crt" && -e "$key" ]] || die "No Let's Encrypt certificate for $1 in $LE_DIR/live"
  openssl x509 -checkend 0 -noout <"$crt" >/dev/null || die "The certificate for $1 has expired; certbot has not renewed it"
  [[ "$(openssl x509 -noout -pubkey <"$crt")" == "$(openssl pkey -pubout <"$key")" ]] || die "Certificate and private key do not match"
  openssl x509 -noout -text <"$crt" | grep -q 'Public Key Algorithm: rsaEncryption' ||
    log "WARNING: not an RSA key; UniFi OS may not accept it"
  dir="$(uos_config_dir)"
  [[ -d "$dir" ]] || die "UniFi OS config folder not found: $dir"
  fp="$(cert_fp <"$crt")"
  if [[ "$(served_cert | cert_fp)" == "$fp" ]]; then
    log "UniFi OS already uses the current certificate for $1"
    return 0
  fi

  for f in unifi-core.crt unifi-core.key; do
    rm -f "$dir/$f.uos-bak"
    if [[ -e "$dir/$f" ]]; then cp -p "$dir/$f" "$dir/$f.uos-bak"; fi
  done
  log "Installing the certificate for $1 (the web UI restarts)"
  CERT_DIRTY=1
  put_file "$crt" "$dir/unifi-core.crt"
  put_file "$key" "$dir/unifi-core.key"
  if ! { reload_unifi_core && wait_served "$fp" 18; }; then
    log "Restarting unifi-core was not enough, restarting uosserver.service"
    systemctl restart uosserver.service || die "Could not restart UniFi OS"
    wait_served "$fp" 30 || die "UniFi OS does not serve the new certificate"
  fi
  wait_healthy || die "UniFi OS did not come up with the new certificate"
  CERT_DIRTY=0
  log "Certificate installed, valid until $(openssl x509 -noout -enddate <"$crt" | cut -d= -f2)"
}

# ------------------------------------------------------------------ modes ---

# Also run by certbot's deploy hook
do_import_cert() {
  local domain
  exec > >(tee -a "$LOG") 2>&1
  trap restore_cert EXIT
  trap 'log "Failed at line $LINENO: $BASH_COMMAND"' ERR
  [[ -s "$STATE_DIR/cert-domain" ]] || die "No domain set up. Run --setup-cert first."
  domain="$(<"$STATE_DIR/cert-domain")"
  if [[ -n "${RENEWED_LINEAGE:-}" && "${RENEWED_LINEAGE##*/}" != "$domain" ]]; then exit 0; fi
  exec 9>"$LOCK"
  flock -w 3600 9 || die "An update is still running"
  install_cert "$domain"
}

do_save_token() {
  local token
  IFS= read -r token || true
  [[ "$token" =~ ^[A-Za-z0-9_-]{20,}$ ]] || die "That does not look like a Cloudflare API token"
  mkdir -p "$LE_DIR"
  rm -f "$CF_TOKEN_FILE"
  (umask 077 && printf 'dns_cloudflare_api_token = %s\n' "$token" >"$CF_TOKEN_FILE")
}

do_setup_cert() {
  local d="$CERT_DOMAIN" crt="$LE_DIR/live/$CERT_DOMAIN/fullchain.pem" hooks="$LE_DIR/renewal-hooks/deploy" h lines rc=0
  local email=(--register-unsafely-without-email)
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ && "$d" != *..* ]] || die "Not a valid domain: $d"
  [[ -n "$CERT_EMAIL" ]] && email=(-m "$CERT_EMAIL")
  [[ -d "$(uos_config_dir)" ]] || die "UniFi OS config folder not found: $(uos_config_dir)"

  # Our hook replaces hooks that call the third-party import script; both would restart UniFi OS
  mkdir -p "$hooks"
  for h in "$hooks"/*; do
    if [[ -f "$h" && -x "$h" ]] && grep -q 'unifi-osserver-ssl-import' "$h"; then
      log "Disabling old hook $h (replaced by uos-import-cert)"
      chmod a-x "$h"
    fi
  done

  if [[ -e "$crt" ]] && openssl x509 -checkend 0 -noout <"$crt" >/dev/null; then
    log "Using the existing certbot certificate for $d"
  elif [[ -e "$LE_DIR/renewal/$d.conf" ]]; then
    log "Renewing the existing certbot certificate for $d"
    certbot renew --cert-name "$d" --no-random-sleep-on-renew
  else
    [[ -s "$CF_TOKEN_FILE" ]] || die "No Cloudflare API token stored (use --save-token)"
    log "Installing certbot"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq certbot python3-certbot-dns-cloudflare >/dev/null
    log "Requesting a Let's Encrypt certificate for $d"
    certbot certonly --non-interactive --agree-tos "${email[@]}" \
      --dns-cloudflare --dns-cloudflare-credentials "$CF_TOKEN_FILE" --dns-cloudflare-propagation-seconds 30 \
      --key-type rsa --rsa-key-size 2048 --cert-name "$d" -d "$d"
  fi

  [[ "$SELF" == "$INSTALL_PATH" ]] || install -m 0755 "$SELF" "$INSTALL_PATH"
  printf '%s\n' "$d" >"$STATE_DIR/cert-domain"
  printf '#!/bin/sh\nexec %s --import-cert\n' "$INSTALL_PATH" >"$hooks/uos-import-cert"
  chmod 0755 "$hooks/uos-import-cert"
  systemctl enable --now certbot.timer >/dev/null 2>&1 || log "WARNING: certbot.timer is not available; make sure certbot runs regularly"
  log "Automatic import after renewal is set up"

  # In its own unit, so a dropped connection cannot stop it halfway
  touch "$LOG"
  lines="$(wc -l <"$LOG")"
  systemd-run --quiet --collect --wait --unit "uos-cert-$(date +%s)" "$INSTALL_PATH" --import-cert || rc=$?
  tail -n "+$((lines + 1))" "$LOG"
  (( rc == 0 )) || die "The certificate could not be imported"
}

do_check() {
  ensure_tools
  fetch_latest
  local inst
  inst="$(installed_version)"
  echo "INSTALLED=$inst"
  echo "LATEST=$LATEST_VER"
  if [[ "$inst" == "unknown" ]] || version_lt "$inst" "$LATEST_VER"; then
    echo "UPDATE_AVAILABLE=yes"
  else
    echo "UPDATE_AVAILABLE=no"
  fi
  cert_status || true
}

do_diagnose() {
  ensure_tools
  echo "===== system"; uname -a; grep PRETTY_NAME /etc/os-release; uptime
  echo "virt: $(systemd-detect-virt 2>/dev/null || echo unknown)"
  if in_container; then
    echo "===== LXC prerequisites"
    [[ -e /dev/net/tun ]] && echo "/dev/net/tun: present" || echo "/dev/net/tun: MISSING (UniFi OS needs TUN)"
    [[ -x /usr/local/sbin/sysctl ]] && echo "sysctl wrapper: present" || echo "sysctl wrapper: MISSING (installer may fail on sysctl in LXC)"
    echo "PATH used by uosserver-updater: $(systemctl show uosserver-updater.service -p Environment --value 2>/dev/null)"
  fi
  echo "===== versions"; (do_check) || true
  echo "===== podman"; podman --version 2>&1 || echo "podman missing"
  echo "===== disk"; df -h / /var /home 2>/dev/null | sort -u
  echo "===== memory"; free -h
  echo "===== clock"; timedatectl 2>/dev/null | grep -E 'Local|synchron' || true
  echo "===== services"
  systemctl --no-pager --full status uosserver.service uosserver-updater.service 2>&1 | head -40 || true
  echo "===== containers"; podman_all ps -a --format '{{.Names}}  {{.Image}}  {{.Status}}'
  echo "===== images"; podman_all images --format '{{.Repository}}:{{.Tag}}  {{.Size}}'
  echo "===== built-in updater log (last 80 lines)"
  journalctl -u uosserver-updater.service -n 80 --no-pager 2>&1 || true
  echo "===== uosserver log errors (last 40)"
  journalctl -u uosserver.service --no-pager -n 2000 2>/dev/null | grep -iE 'error|fail|denied|space|timeout' | tail -40 || true
  if journalctl -u uosserver.service --no-pager -n 500 2>/dev/null | grep -q 'invalid peer certificate'; then
    echo "===== !!! KNOWN PROBLEM"
    echo "uosserver-service cannot connect to the container (custom TLS certificate does not cover 127.0.0.1)."
    echo "The web UI's 'Update' therefore never reaches uosserver-updater -> 'Update Failed'."
    echo "Fix: use the default certificate (or update with uos-host-update.sh, which bypasses this path)."
  fi
  echo "===== recent kernel OOM"; journalctl -k --no-pager -n 2000 2>/dev/null | grep -i -E 'out of memory|oom' | tail -5 || true
  echo "===== last uos-update result"; cat "$RESULT_FILE" 2>/dev/null || echo "none"
}

do_run() {
  # Detach into a transient systemd unit so an SSH drop / qm guest exec timeout can't kill the install
  if [[ -z "${UOS_DETACHED:-}" && $FOREGROUND -eq 0 ]]; then
    local unit="uos-update-$(date +%s)"
    systemctl list-units --no-legend --state=active,activating 'uos-update-*' 2>/dev/null | grep -q . &&
      die "An update is already running"
    systemd-run --quiet --collect --unit "$unit" --description "UniFi OS Server update" \
      --setenv=UOS_DETACHED=1 "$SELF" --run "${PASSTHRU[@]}"
    echo "Started as systemd unit $unit (log: $LOG)"
    (( DETACH )) && exit 0
    echo "Following log — Ctrl+C only stops viewing, the update continues."
    touch "$LOG"
    tail -n0 -F "$LOG" &
    local tp=$!
    sleep 2
    while [[ "$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)" =~ ^(active|activating)$ ]]; do sleep 3; done
    sleep 1; kill "$tp" 2>/dev/null || true
    grep -q '^status=\(updated\|uptodate\)$' "$RESULT_FILE"
    exit $?
  fi

  exec > >(tee -a "$LOG") 2>&1
  trap write_result EXIT
  trap 'log "Failed at line $LINENO: $BASH_COMMAND"' ERR
  exec 9>"$LOCK"
  flock -n 9 || die "Another update is running"

  log "===== UniFi OS Server update started (run_id=${RUN_ID:-manual})"
  ensure_tools
  sync_clock
  fetch_latest
  FROM_VER="$(installed_version)"
  TO_VER="$LATEST_VER"
  log "Installed: $FROM_VER  Latest: $LATEST_VER"

  if [[ "$FROM_VER" != "unknown" ]] && ! version_lt "$FROM_VER" "$LATEST_VER" && (( ! FORCE )); then
    STATUS="uptodate"
    log "Already up to date"
    exit 0
  fi
  if [[ "$FROM_VER" == "unknown" ]] && (( ! FORCE )); then
    die "Could not detect installed version. Re-run with --force to install $LATEST_VER anyway."
  fi

  free_space
  check_space

  if (( OS_UPGRADE )); then
    log "Updating OS packages (podman, uidmap, slirp4netns, ...)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
    apt-get -y -qq install podman uidmap slirp4netns >/dev/null
  fi

  download

  # Keep Ubiquiti's own updater from racing us
  if systemctl is-active --quiet uosserver-updater.service 2>/dev/null; then
    UPDATER_WAS_ACTIVE=1
    log "Pausing uosserver-updater.service during install"
    systemctl stop uosserver-updater.service || true
  fi

  log "Running installer (timeout ${INSTALL_TIMEOUT}s)"
  local rc=0
  timeout "$INSTALL_TIMEOUT" "$BIN" < <(yes y) 9>&- || rc=$?
  (( rc == 0 )) || die "Installer exited with code $rc"

  wait_healthy || die "UniFi OS did not come up within ${HEALTH_TIMEOUT}s after install"

  local now
  now="$(installed_version)"
  if [[ "$now" != "unknown" && "$now" != "$LATEST_VER" ]]; then
    die "Installer finished but running version is $now (expected $LATEST_VER)"
  fi
  echo "$LATEST_VER" >"$STATE_DIR/installed-version"

  log "Removing old container images and installer"
  podman_all image prune -af >/dev/null
  rm -f "$BIN"

  STATUS="updated"
  log "===== Update to $LATEST_VER completed"
}

# Sourced by the tests: only define the functions
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --check) MODE="check" ;;
  --diagnose) MODE="diagnose" ;;
  --run) MODE="run" ;;
  --setup-cert) MODE="setup-cert"; CERT_DOMAIN="${2:?--setup-cert needs a domain}"; shift ;;
  --email) CERT_EMAIL="${2:?--email needs a value}"; shift ;;
  --save-token) MODE="save-token" ;;
  --import-cert) MODE="import-cert" ;;
  --force) FORCE=1; PASSTHRU+=("$1") ;;
  --no-os-upgrade) OS_UPGRADE=0; PASSTHRU+=("$1") ;;
  --foreground) FOREGROUND=1 ;;
  --detach) DETACH=1 ;;
  --run-id) RUN_ID="${2:?--run-id needs a value}"; PASSTHRU+=("$1" "$2"); shift ;;
  -h | --help) usage 0 ;;
  *) echo "Unknown option: $1" >&2; usage 2 ;;
  esac
  shift
done
[[ -n "$MODE" ]] || usage 2
[[ $EUID -eq 0 ]] || { echo "Run as root" >&2; exit 1; }
mkdir -p "$STATE_DIR" "$WORK_DIR"

case "$MODE" in
check) do_check ;;
diagnose) do_diagnose ;;
run) do_run ;;
setup-cert) do_setup_cert ;;
save-token) do_save_token ;;
import-cert) do_import_cert ;;
esac

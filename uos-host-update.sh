#!/usr/bin/env bash
# uos-host-update — update UniFi OS Server in a Proxmox LXC container or VM safely (runs on the PROXMOX HOST)
#
#   ./uos-host-update.sh <ID>              snapshot -> update -> health check -> rollback on failure
#   ./uos-host-update.sh <ID> --check      only show installed vs. latest version and certificate status
#   ./uos-host-update.sh <ID> --diagnose   show why the built-in updater fails
#   ./uos-host-update.sh <ID> --setup-cert unifi.example.com [--email you@example.com]
#                                          Let's Encrypt via Cloudflare DNS, imported automatically on renewal
#
# Options:
#   --force           reinstall even if up to date / version unknown
#   --no-snapshot     do not take a snapshot (and therefore no rollback)
#   --no-rollback     keep the guest as-is on failure (for debugging)
#   --no-os-upgrade   skip apt upgrade inside the guest
#   --keep N          keep the N newest uos_* snapshots (default 2)
#   --timeout MIN     max minutes to wait for the update (default 60)
#
# Works with both LXC (pct, community "unifi-os-server" CT script) and VMs (qm + qemu-guest-agent).
# Expects uos-guest-update.sh next to this script; it is pushed into the guest each run.

set -Eeuo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
GUEST_SCRIPT="$HERE/uos-guest-update.sh"
GUEST_PATH="/usr/local/sbin/uos-guest-update"

ID=""
KIND=""
MODE="run"
FORCE=0
SNAPSHOT=1
ROLLBACK=1
OS_UPGRADE=1
KEEP=2
TIMEOUT_MIN=60
CERT_DOMAIN=""
CERT_EMAIL=""

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }
usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
  --check) MODE="check" ;;
  --diagnose) MODE="diagnose" ;;
  --setup-cert) MODE="setup-cert"; CERT_DOMAIN="${2:?--setup-cert needs a domain}"; shift ;;
  --email) CERT_EMAIL="${2:?--email needs an address}"; shift ;;
  --force) FORCE=1 ;;
  --no-snapshot) SNAPSHOT=0; ROLLBACK=0 ;;
  --no-rollback) ROLLBACK=0 ;;
  --no-os-upgrade) OS_UPGRADE=0 ;;
  --keep) KEEP="${2:?}"; shift ;;
  --timeout) TIMEOUT_MIN="${2:?}"; shift ;;
  -h | --help) usage 0 ;;
  -*) echo "Unknown option: $1" >&2; usage 2 ;;
  *) ID="$1" ;;
  esac
  shift
done

[[ "$ID" =~ ^[0-9]+$ ]] || usage 2
if [[ "$MODE" == "setup-cert" ]]; then
  [[ "$CERT_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ && "$CERT_DOMAIN" != *..* ]] ||
    die "Not a valid domain: $CERT_DOMAIN"
fi
command -v pct >/dev/null || command -v qm >/dev/null || die "Run this on the Proxmox host"
command -v jq >/dev/null || die "jq missing: apt install jq"
[[ -f "$GUEST_SCRIPT" ]] || die "Missing $GUEST_SCRIPT"

if pct config "$ID" >/dev/null 2>&1; then
  KIND="lxc"; PVE="pct"
elif qm config "$ID" >/dev/null 2>&1; then
  KIND="qemu"; PVE="qm"
else
  die "No container or VM with ID $ID on this node ($(hostname))"
fi

# ------------------------------------------------- guest access (LXC / VM) ---

# gexec <timeout-sec> cmd...  -> prints output, returns the guest exit code
gexec() {
  local t="$1"; shift
  if [[ "$KIND" == "lxc" ]]; then
    timeout "$t" pct exec "$ID" -- "$@" 2>&1
    return
  fi
  local json rc
  json="$(qm guest exec "$ID" --timeout "$t" -- "$@" 2>/dev/null)" || true
  if ! jq -e . >/dev/null 2>&1 <<<"$json"; then
    echo "qm guest exec failed: $*" >&2
    return 255
  fi
  jq -r '(."out-data" // "") + (."err-data" // "")' <<<"$json"
  [[ "$(jq -r '.exited // 0' <<<"$json")" == "1" ]] || return 124
  rc="$(jq -r '.exitcode // 1' <<<"$json")"
  return "$rc"
}

is_running() { [[ "$($PVE status "$ID" 2>/dev/null)" == *running* ]]; }

guest_ok() {
  if [[ "$KIND" == "lxc" ]]; then
    is_running && timeout 20 pct exec "$ID" -- true >/dev/null 2>&1
  else
    qm agent "$ID" ping >/dev/null 2>&1
  fi
}

wait_guest() {
  local i
  for ((i = 0; i < ${1:-60}; i++)); do guest_ok && return 0; sleep 5; done
  return 1
}

push_guest_script() {
  if [[ "$KIND" == "lxc" ]]; then
    pct push "$ID" "$GUEST_SCRIPT" "$GUEST_PATH" --perms 0755 || die "Could not copy updater into CT $ID"
  else
    qm guest exec "$ID" --pass-stdin 1 --timeout 30 -- /bin/sh -c \
      "cat > ${GUEST_PATH}.tmp && chmod 0755 ${GUEST_PATH}.tmp && mv -f ${GUEST_PATH}.tmp ${GUEST_PATH}" \
      <"$GUEST_SCRIPT" >/dev/null || die "Could not copy updater into VM $ID"
  fi
}

# The token goes through stdin, so it never shows up in a process list or shell history
save_token() {
  if [[ "$KIND" == "lxc" ]]; then
    printf '%s\n' "$1" | pct exec "$ID" -- "$GUEST_PATH" --save-token
  else
    local json
    json="$(printf '%s\n' "$1" | qm guest exec "$ID" --pass-stdin 1 --timeout 30 -- "$GUEST_PATH" --save-token)" &&
      [[ "$(jq -r '.exitcode // 1' <<<"$json")" == "0" ]]
  fi
}

setup_cert() {
  local token="" args=(--setup-cert "$CERT_DOMAIN")
  if ! gexec 30 test -e "/etc/letsencrypt/renewal/$CERT_DOMAIN.conf" >/dev/null &&
    ! gexec 30 test -s /etc/letsencrypt/uos-cloudflare.ini >/dev/null; then
    [[ -t 0 ]] || die "Run --setup-cert in a terminal: it asks for a Cloudflare API token"
    echo "Create a Cloudflare API token with the template \"Edit zone DNS\", limited to your domain."
    echo "It is stored in the guest, readable by root only. By continuing you accept the Let's Encrypt terms of service."
    read -rsp "Cloudflare API token (hidden): " token
    echo
    save_token "$token" || die "Could not store the token"
  fi
  [[ -n "$CERT_EMAIL" ]] && args+=(--email "$CERT_EMAIL")
  log "Setting up the certificate for $CERT_DOMAIN (can take several minutes)"
  gexec 3000 "$GUEST_PATH" "${args[@]}" || die "Certificate setup failed (see /var/log/uos-update.log in the guest)"
  log "SUCCESS: certificate for $CERT_DOMAIN is installed and will be renewed automatically"
}

# Turns the CERT_* lines from the guest into one readable line
report_cert() { # <check output>
  local status end days
  status="$(sed -n 's/^CERT_STATUS=//p' <<<"$1")"
  end="$(sed -n 's/^CERT_EXPIRES=//p' <<<"$1")"
  days="$(sed -n 's/^CERT_DAYS=//p' <<<"$1")"
  case "$status" in
  ok) log "Certificate: OK, valid until $end ($days days)" ;;
  default) log "Certificate: UniFi OS default (self-signed)" ;;
  expiring) log "WARNING: the certificate expires in $days days ($end)" ;;
  expired) log "WARNING: the certificate EXPIRED on $end" ;;
  not-imported) log "WARNING: certbot has a newer certificate that UniFi OS does not use. Fix: $0 $ID --setup-cert <domain>" ;;
  *) log "Certificate: could not be read" ;;
  esac
}

prune_snapshots() {
  local snaps n
  mapfile -t snaps < <(pvesh get "/nodes/$(hostname)/$KIND/$ID/snapshot" --output-format json 2>/dev/null |
    jq -r '.[].name | select(startswith("uos_"))' | sort)
  n=${#snaps[@]}
  if (( n > KEEP )); then
    for s in "${snaps[@]:0:n-KEEP}"; do
      log "Deleting old snapshot $s"
      $PVE delsnapshot "$ID" "$s" || log "WARNING: could not delete $s"
    done
  fi
}

rollback() {
  local snap="$1"
  log "Rolling back $KIND $ID to snapshot $snap"
  if is_running; then $PVE stop "$ID" || true; fi
  $PVE rollback "$ID" "$snap"
  is_running || $PVE start "$ID"
  if wait_guest 60; then
    log "Guest is back on the previous version"
  else
    log "WARNING: rolled back, but guest does not answer yet"
  fi
}

# ------------------------------------------------------------------- main ---

log "$ID is an $( [[ $KIND == lxc ]] && echo 'LXC container' || echo 'VM' ) ($(hostname))"
is_running || die "$KIND $ID is not running"
if ! guest_ok; then
  [[ "$KIND" == "qemu" ]] && die "QEMU guest agent in VM $ID does not answer (systemctl status qemu-guest-agent in the VM)"
  die "Cannot exec into CT $ID"
fi
push_guest_script

if [[ "$MODE" == "diagnose" ]]; then
  gexec 300 "$GUEST_PATH" --diagnose || true
  exit 0
fi

if [[ "$MODE" == "setup-cert" ]]; then
  setup_cert
  exit 0
fi

CHECK="$(gexec 120 "$GUEST_PATH" --check)" || die "Version check failed: $CHECK"
INSTALLED="$(sed -n 's/^INSTALLED=//p' <<<"$CHECK")"
LATEST="$(sed -n 's/^LATEST=//p' <<<"$CHECK")"
AVAILABLE="$(sed -n 's/^UPDATE_AVAILABLE=//p' <<<"$CHECK")"
log "$KIND $ID: installed=$INSTALLED latest=$LATEST update_available=$AVAILABLE"
report_cert "$CHECK"

[[ "$MODE" == "check" ]] && exit 0
if [[ "$AVAILABLE" != "yes" && $FORCE -eq 0 ]]; then
  log "Nothing to do"
  exit 0
fi
if [[ "$INSTALLED" == "unknown" && $FORCE -eq 0 ]]; then
  die "Installed version could not be detected. Re-run with --force to install $LATEST."
fi

SNAP=""
if (( SNAPSHOT )); then
  SNAP="uos_$(date +%Y%m%d_%H%M%S)"
  log "Creating snapshot $SNAP"
  $PVE snapshot "$ID" "$SNAP" --description "Before UniFi OS update ${INSTALLED} -> ${LATEST}" ||
    die "Snapshot failed (storage without snapshot support?). Use --no-snapshot, or take a vzdump backup first."
fi

RUN_ID="$(date +%s)"
ARGS=(--run --detach --run-id "$RUN_ID")
(( FORCE )) && ARGS+=(--force)
(( OS_UPGRADE )) || ARGS+=(--no-os-upgrade)

# Remember how far the guest log is, so we only print this run's lines
lines="$(gexec 30 sh -c 'cat /var/log/uos-update.log 2>/dev/null | wc -l' | tr -dc '0-9' || true)"
lines="${lines:-0}"

log "Starting update inside the guest"
gexec 60 "$GUEST_PATH" "${ARGS[@]}" || die "Could not start update in the guest"

# Follow the guest log and wait for the result file with our run id
deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
STATUS=""
misses=0
while (( $(date +%s) < deadline )); do
  sleep 15
  if ! guest_ok; then
    misses=$((misses + 1))
    (( misses % 4 == 0 )) && log "Guest not answering (${misses}x) — waiting"
    continue
  fi
  misses=0
  new="$(gexec 30 sh -c "tail -n +$((lines + 1)) /var/log/uos-update.log 2>/dev/null" || true)"
  if [[ -n "$new" ]]; then
    printf '%s\n' "$new" | sed 's/^/  [guest] /'
    lines=$(( lines + $(printf '%s\n' "$new" | wc -l) ))
  fi
  res="$(gexec 30 cat /var/lib/uos-update/last-result 2>/dev/null || true)"
  if [[ "$(sed -n 's/^run_id=//p' <<<"$res")" == "$RUN_ID" ]]; then
    STATUS="$(sed -n 's/^status=//p' <<<"$res")"
    break
  fi
done

case "$STATUS" in
updated | uptodate)
  log "SUCCESS: UniFi OS Server is on $LATEST"
  (( SNAPSHOT )) && prune_snapshots
  exit 0
  ;;
"")
  log "Update did not finish within ${TIMEOUT_MIN} minutes"
  ;;
*)
  log "Update FAILED inside the guest (see /var/log/uos-update.log in the guest)"
  ;;
esac

if (( ROLLBACK )) && [[ -n "$SNAP" ]]; then
  rollback "$SNAP"
else
  log "No rollback performed.${SNAP:+ Manual: $PVE rollback $ID $SNAP && $PVE start $ID}"
fi
exit 1

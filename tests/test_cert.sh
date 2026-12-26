#!/usr/bin/env bash
# Certificate tests: real openssl, everything that touches the system is stubbed. Run: bash tests/test_cert.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORIG_PATH="$PATH"
BASH_ARGV0="$ROOT/tests/test_cert.sh"   # we change folder below; the script resolves $0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cd "$T" || exit 1
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
FAILED=0

check() { # <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$2], got [$3]"; FAILED=1; fi
}

# <name> <domain> <validity options>   certificate signed by a test CA, so it is not self-signed
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -subj /CN=TestCA -days 400 2>/dev/null
mkcert() {
  openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$2" 2>/dev/null
  printf 'subjectAltName=DNS:%s\n' "$2" >"$1.ext"
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -set_serial "$RANDOM" "${@:3}" -extfile "$1.ext" -out "$1.crt" 2>/dev/null
}
mkcert old unifi.example.com -days 5
mkcert new unifi.example.com -days 90
mkcert expired unifi.example.com -not_before 20260101000000Z -not_after 20260201000000Z   # needs OpenSSL 3.4+
mkcert other other.example.com -days 90

reset() { # <served cert>   fresh fake system
  rm -rf le state conf calls; mkdir -p le/live/unifi.example.com state conf
  cp "$1.crt" conf/unifi-core.crt; cp "$1.key" conf/unifi-core.key
  cp conf/unifi-core.crt served.crt
}
certbot_has() { cp "$1.crt" le/live/unifi.example.com/fullchain.pem; cp "$1.key" le/live/unifi.example.com/privkey.pem; }

run() ( # <function> args...   each call in its own shell, as the script would run
  # shellcheck source=/dev/null
  source "$ROOT/uos-guest-update.sh"
  PATH="$ORIG_PATH"
  LE_DIR=le STATE_DIR=state LOG=log LOCK=lock
  uos_config_dir() { echo conf; }
  served_cert() { cat served.crt; }
  chown() { :; }
  sleep() { :; }
  flock() { :; }
  load() { [[ -n "${NO_RELOAD:-}" ]] || cp conf/unifi-core.crt served.crt; }
  # Regression 2026-12-26: uosserver 5.1.42 has no start/stop subcommands
  uosserver() { echo "uosserver $1" >>calls; echo "error: unrecognized subcommand '$1'" >&2; return 2; }
  uos_podman() { echo "podman $*" >>calls; [[ -z "${NO_EXEC:-}" ]] || return 1; [[ "$*" != *"restart unifi-core" ]] || load; }
  systemctl() { echo "systemctl $*" >>calls; [[ "$*" != "restart uosserver.service" ]] || load; }
  wait_healthy() { [[ -z "${UNHEALTHY:-}" ]]; }
  "$@"
)
status() { run cert_status | sed -n 's/^CERT_STATUS=//p'; }
same() { cmp -s "$1" "$2" && echo same || echo different; }

reset new; check "valid certificate" ok "$(status)"
reset old; check "expires soon" expiring "$(status)"
reset expired; check "expired" expired "$(status)"
reset ca; check "self-signed default" default "$(status)"
reset new; : >served.crt; check "UniFi unreachable" unknown "$(status)"

# Regression 2026-12-26: certbot had renewed, UniFi OS still served the old certificate
reset expired; certbot_has new; check "renewed but not imported" not-imported "$(status)"
reset expired; certbot_has expired; check "certbot expired too" expired "$(status)"
reset other; certbot_has new; check "certbot domain unrelated to UniFi" ok "$(status)"

reset expired; certbot_has new; echo unifi.example.com >state/cert-domain
run do_import_cert >/dev/null; check "import succeeds" 0 $?
check "new certificate in place" same "$(same conf/unifi-core.crt new.crt)"
check "new key in place" same "$(same conf/unifi-core.key new.key)"
check "status after import" ok "$(status)"
check "removed uosserver subcommands not used" 0 "$(grep -c '^uosserver' calls)"
check "only unifi-core restarted" 0 "$(grep -c 'restart uosserver.service' calls)"
rm -f calls; run do_import_cert >/dev/null; check "second import does not restart" no "$([[ -e calls ]] && echo yes || echo no)"

reset old; certbot_has new; echo unifi.example.com >state/cert-domain
UNHEALTHY=1 run do_import_cert >/dev/null; check "unhealthy import fails" 1 $?
check "old certificate restored" same "$(same conf/unifi-core.crt old.crt)"
check "old key restored" same "$(same conf/unifi-core.key old.key)"
check "unifi-core restarted again after restore" 2 "$(grep -c 'restart unifi-core' calls)"
check "UniFi serves the old certificate again" same "$(same served.crt old.crt)"

reset old; certbot_has new; echo unifi.example.com >state/cert-domain
NO_EXEC=1 run do_import_cert >/dev/null; check "falls back to restarting the service" 0 $?
check "fallback serves the new certificate" same "$(same served.crt new.crt)"

reset old; certbot_has new; echo unifi.example.com >state/cert-domain
NO_RELOAD=1 run do_import_cert >/dev/null; check "certificate not served fails" 1 $?
check "restored when not served" same "$(same conf/unifi-core.crt old.crt)"

reset old; certbot_has new; cp other.key le/live/unifi.example.com/privkey.pem; echo unifi.example.com >state/cert-domain
run do_import_cert >/dev/null; check "mismatched key refused" 1 $?
check "UniFi untouched on mismatch" no "$([[ -e calls ]] && echo yes || echo no)"

reset old; certbot_has new; echo unifi.example.com >state/cert-domain
RENEWED_LINEAGE=/etc/letsencrypt/live/other.example.com run do_import_cert >/dev/null
check "hook for another domain ignored" no "$([[ -e calls ]] && echo yes || echo no)"

for d in 'a;reboot.dk' '../x.dk' 'a..dk' 'nodot'; do
  CERT_DOMAIN_T="$d"; t() { CERT_DOMAIN="$CERT_DOMAIN_T"; do_setup_cert; }
  check "domain '$d' refused" 1 "$(run t >/dev/null; echo $?)"
done

reset new
CF='CF_TOKEN_FILE=le/cf.ini; do_save_token'
echo 'abcdefghij_KLMNOPQRST-12345' | run eval "$CF" >/dev/null
check "token stored" 'dns_cloudflare_api_token = abcdefghij_KLMNOPQRST-12345' "$(cat le/cf.ini)"
check "bad token refused" 1 "$(echo 'short' | run eval "$CF" >/dev/null; echo $?)"

exit $FAILED

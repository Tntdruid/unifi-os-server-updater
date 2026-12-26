#!/usr/bin/env bash
# Host script tests against a fake pct. Run: bash tests/test_host.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export T PATH="$T/bin:$PATH"
mkdir "$T/bin"
cat >"$T/bin/pct" <<'PCT'
#!/usr/bin/env bash
echo "$*" >>"$T/calls"
case "$1" in
config | push) exit 0 ;;
status) echo "status: running" ;;
exec)
  shift 3
  case "$*" in
  true) ;;
  "test -e "*) [[ -e "$T/has-cert" ]] ;;
  "test -s "*) exit 1 ;;
  *--check) cat "$T/check" ;;
  *--setup-cert*) exit "$(cat "$T/setup-rc")" ;;
  *) exit 1 ;;
  esac ;;
*) exit 1 ;;
esac
PCT
chmod +x "$T/bin/pct"
FAILED=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$out"; FAILED=1; fi; }
host() { : >"$T/calls"; out="$(bash "$ROOT/uos-host-update.sh" "$@" 2>&1 </dev/null)"; rc=$?; }
answer() { printf 'INSTALLED=5.1.42\nLATEST=5.1.42\nUPDATE_AVAILABLE=no\nCERT_STATUS=%s\nCERT_EXPIRES=Dec 18 09:06:37 2026 GMT\nCERT_DAYS=%s\n' "$1" "$2" >"$T/check"; }

answer ok 80;           host 113 --check; ok "ok certificate" '[[ $rc == 0 && $out == *"Certificate: OK"*"80 days"* ]]'
answer expired -8;      host 113 --check; ok "expired warns" '[[ $rc == 0 && $out == *"WARNING"*"EXPIRED on Dec 18"* ]]'
answer expiring 9;      host 113;         ok "warns in a normal (cron) run" '[[ $rc == 0 && $out == *"expires in 9 days"*"Nothing to do"* ]]'
answer not-imported -8; host 113 --check; ok "not imported warns" '[[ $rc == 0 && $out == *"does not use"* ]]'

echo 0 >"$T/setup-rc"
host 113 --setup-cert unifi.example.com; ok "no token without a terminal" '[[ $rc == 1 && $out == *"in a terminal"* ]]'
touch "$T/has-cert"
host 113 --setup-cert unifi.example.com --email me@example.com
ok "existing certificate needs no token" '[[ $rc == 0 && $out == *SUCCESS* ]]'
ok "domain and email passed on" 'grep -q -- "--setup-cert unifi.example.com --email me@example.com" "$T/calls"'
echo 1 >"$T/setup-rc"
host 113 --setup-cert unifi.example.com; ok "failed setup is reported" '[[ $rc == 1 && $out != *SUCCESS* ]]'
host 113 --setup-cert 'a;b.dk'; ok "bad domain never reaches the guest" '[[ $rc == 1 && ! -s $T/calls ]]'
exit $FAILED

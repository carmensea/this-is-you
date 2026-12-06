#!/bin/bash
# Self-test for the pure helpers in lib.sh and the release verifier in install-production.sh. Needs no root, no docker, no network.
#   deploy/test/test-helpers.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY="$(cd "$HERE/.." && pwd)"
# shellcheck source=deploy/lib.sh
. "$DEPLOY/lib.sh"
# Extract the verifier exactly as the installer carries it.
eval "$(sed -n '/^# BEGIN verify-tree/,/^# END verify-tree/p' "$DEPLOY/install-production.sh")"
pass=0 fail=0
t() { # NAME EXPECTED-RC cmd...
  local name="$1" want="$2" rc; shift 2
  "$@" >/dev/null 2>&1; rc=$?
  if [ "$rc" = "$want" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $name (rc $rc, wanted $want)"; fi
}
eq() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1 (got '$2', wanted '$3')"; fi; }

# --- allowlist validation (finding 3)
t "empty"            1 tiy_validate_logins ""
t "only commas"      1 tiy_validate_logins ",,,"
t "commas and space" 1 tiy_validate_logins " , ,  "
t "no domain"        1 tiy_validate_logins "alice"
t "glob"             1 tiy_validate_logins "*"
t "one bad of two"   1 tiy_validate_logins "a@example.com,nope"
t "pipe injection"   1 tiy_validate_logins "a@example.com|b"
t "good"             0 tiy_validate_logins "a@example.com"
t "github style"     0 tiy_validate_logins "a@github"
eq "normalized"      "$(tiy_validate_logins ' A@Example.com, b@example.com  a@example.com,')" "a@example.com,b@example.com"

# --- effective ports (finding 7)
tiy_configure staging >/dev/null; eq "ports default staging" "$(tiy_ports)" "8450 8451"
eq "ports override" "$(TIY_PORT=9000 bash -c '. "$0"; tiy_configure production; tiy_ports' "$DEPLOY/lib.sh")" "8450 8451 9000"
t "port non-numeric" 1 bash -c '. "$0"; TIY_PORT=80a tiy_configure production' "$DEPLOY/lib.sh"
t "port too low"     1 bash -c '. "$0"; TIY_PORT=80 tiy_configure production' "$DEPLOY/lib.sh"

# --- serve status parsing and port state (finding 6)
tmp="$(mktemp -d)"; trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
printf '{}' >"$tmp/empty.json"; printf 'error: not logged in' >"$tmp/junk.txt"; : >"$tmp/zero.json"; printf '[1]' >"$tmp/list.json"
t "serve {} ok"        0 tiy_serve_json_ok "$tmp/empty.json"
t "serve junk"         1 tiy_serve_json_ok "$tmp/junk.txt"
t "serve empty file"   1 tiy_serve_json_ok "$tmp/zero.json"
t "serve list"         1 tiy_serve_json_ok "$tmp/list.json"
t "serve missing"      1 tiy_serve_json_ok "$tmp/none.json"
eq "port free"     "$(tiy_port_state "$tmp/empty.json" 8450 /s/app.sock)" free
printf '{"TCP":{"8450":{"HTTPS":true}},"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}}}' >"$tmp/ours.json"
eq "port ours"     "$(tiy_port_state "$tmp/ours.json" 8450 /s/app.sock)" ours
eq "port other sock" "$(tiy_port_state "$tmp/ours.json" 8450 /x.sock)" conflict
eq "port junk"     "$(tiy_port_state "$tmp/junk.txt" 8450 /s/app.sock)" conflict

# --- release verification (finding 1). The ceiling stops the parent walk at the test directory, whose own parents are not ours.
me="$(id -u)"
mkdir -p "$tmp/rel/deploy" "$tmp/other"; echo x >"$tmp/rel/deploy/lib.sh"; chmod 755 "$tmp/rel" "$tmp/rel/deploy" "$tmp"; chmod 644 "$tmp/rel/deploy/lib.sh"
t "good tree"            0 tiy_verify_tree "$tmp/rel" "$me" "$tmp"
t "wrong allowed uid"    1 tiy_verify_tree "$tmp/rel" 4242 "$tmp"
chmod 664 "$tmp/rel/deploy/lib.sh"
t "group-writable file"  1 tiy_verify_tree "$tmp/rel" "$me" "$tmp"
chmod 644 "$tmp/rel/deploy/lib.sh"; chmod 757 "$tmp/rel/deploy"
t "other-writable dir"   1 tiy_verify_tree "$tmp/rel" "$me" "$tmp"
chmod 755 "$tmp/rel/deploy"; ln -s "$tmp/other" "$tmp/rel/deploy/link"
t "symlink inside"       1 tiy_verify_tree "$tmp/rel" "$me" "$tmp"
rm "$tmp/rel/deploy/link"; ln -s "$tmp/rel" "$tmp/relink"
t "symlinked root"       1 tiy_verify_tree "$tmp/relink" "$me" "$tmp"
mkdir -p "$tmp/wide/rel"; chmod 777 "$tmp/wide"; chmod 755 "$tmp/wide/rel"
t "writable parent"      1 tiy_verify_tree "$tmp/wide/rel" "$me" "$tmp"
t "world-writable / chain" 1 tiy_verify_tree "$tmp/rel" "$me"   # no ceiling: /tmp is world-writable, so this must refuse
mkfifo "$tmp/rel/deploy/fifo"
t "special file"         1 tiy_verify_tree "$tmp/rel" "$me" "$tmp"

echo "test-helpers: $pass passed, $fail failed"
[ "$fail" = 0 ]

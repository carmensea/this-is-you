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

# --- path canonicalization and disjointness (round two, destination trust)
eq "canon dot"      "$(tiy_canon /srv/this-is-you/.)" /srv/this-is-you
eq "canon dotdot"   "$(tiy_canon /srv/x/../this-is-you//)" /srv/this-is-you
t "canon relative"  1 tiy_canon srv/x
t "disjoint ok"     0 tiy_disjoint /srv/this-is-you /srv/this-is-you-staging
t "disjoint equal"  1 tiy_disjoint /srv/this-is-you /srv/this-is-you
t "disjoint parent" 1 tiy_disjoint /srv /srv/this-is-you
t "disjoint child"  1 tiy_disjoint /srv/this-is-you/staging /srv/this-is-you
t "disjoint dot"    1 tiy_disjoint /srv/this-is-you/. /srv/this-is-you-staging
t "staging dot-root refused" 1 bash -c '. "$0"; TIY_ROOT=/srv/this-is-you/. tiy_configure staging' "$DEPLOY/lib.sh"
t "staging prod root refused" 1 bash -c '. "$0"; TIY_ROOT=/srv/this-is-you tiy_configure staging' "$DEPLOY/lib.sh"
t "staging inside prod refused" 1 bash -c '. "$0"; TIY_ROOT=/srv/this-is-you/staging tiy_configure staging' "$DEPLOY/lib.sh"
t "staging backups at prod parent refused" 1 bash -c '. "$0"; TIY_BACKUP_PARENT=/mnt/this-is-you tiy_configure staging' "$DEPLOY/lib.sh"
t "prod inside staging refused" 1 bash -c '. "$0"; TIY_ROOT=/srv/this-is-you-staging/p tiy_configure production' "$DEPLOY/lib.sh"
t "prod trailing slash refused" 1 bash -c '. "$0"; TIY_ROOT=/srv/p/ tiy_configure production' "$DEPLOY/lib.sh"
t "prod defaults ok" 0 bash -c '. "$0"; tiy_configure production' "$DEPLOY/lib.sh"
t "staging defaults ok" 0 bash -c '. "$0"; tiy_configure staging' "$DEPLOY/lib.sh"
mkdir -p "$tmp/anc/a/b"; chmod 755 "$tmp/anc" "$tmp/anc/a" "$tmp/anc/a/b"
t "ancestors: world-writable chain without ceiling" 1 tiy_verify_ancestors "$tmp/anc/a/b/new" "$me"
t "ancestors ok (dest not yet existing)" 0 tiy_verify_ancestors "$tmp/anc/a/b/new/deeper" "$me" "$tmp"
t "ancestors wrong uid" 1 tiy_verify_ancestors "$tmp/anc/a/b/new" 4242 "$tmp"
chmod 775 "$tmp/anc/a"
t "ancestors group-writable parent" 1 tiy_verify_ancestors "$tmp/anc/a/b/new" "$me" "$tmp"
chmod 755 "$tmp/anc/a"; ln -s "$tmp/anc/a" "$tmp/anc/lnk"
t "ancestors symlinked parent" 1 tiy_verify_ancestors "$tmp/anc/lnk/b" "$me" "$tmp"

# --- serve foreground, hostname and funnel (round two)
K=h.ts.net:8450
printf '{"TCP":{"8450":{"HTTPS":true}},"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}}}' >"$tmp/ours.json"
eq "ours with key"        "$(tiy_port_state "$tmp/ours.json" 8450 /s/app.sock $K)" ours
eq "ours wrong host"      "$(tiy_port_state "$tmp/ours.json" 8450 /s/app.sock other.ts.net:8450)" conflict
printf '{"TCP":{"8450":{"TCPForward":"x:1"}},"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}}}' >"$tmp/nohttps.json"
eq "not https listener"   "$(tiy_port_state "$tmp/nohttps.json" 8450 /s/app.sock $K)" conflict
printf '{"Foreground":{"sess1":{"TCP":{"8450":{"HTTPS":true}},"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:1"}}}}}}}' >"$tmp/fg.json"
eq "foreground on port, otherwise free" "$(tiy_port_state "$tmp/fg.json" 8450 /s/app.sock $K)" conflict
printf '{"TCP":{"8450":{"HTTPS":true}},"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}},"Foreground":{"s":{"Web":{"h.ts.net:8450":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:1"}}}}}}}' >"$tmp/both.json"
eq "background ours but foreground shadows" "$(tiy_port_state "$tmp/both.json" 8450 /s/app.sock $K)" conflict
printf '{"Foreground":{"sess1":{"TCP":{"8443":{"HTTPS":true}}}}}' >"$tmp/fgother.json"
eq "foreground on another port"  "$(tiy_port_state "$tmp/fgother.json" 8450 /s/app.sock $K)" free
printf '{"Foreground":{"s":{"AllowFunnel":{"h.ts.net:8450":true}}}}' >"$tmp/fgfunnel.json"
eq "foreground funnel on" "$(tiy_funnel_state "$tmp/fgfunnel.json" 8450)" on
eq "funnel off"           "$(tiy_funnel_state "$tmp/ours.json" 8450)" off

# --- legacy services in a compose project
eq "legacy proxy and net found" "$(printf 'a1 app\nb2 reader\nc3 proxy\nd4 net\n' | tiy_unexpected_services | tr '\n' ' ')" "c3 d4 "
eq "clean project" "$(printf 'a1 app\nb2 reader\n' | tiy_unexpected_services | wc -l)" 0

# --- firewall rules: only ports recorded by installed archive deployments (round three)
r="$(printf '9001 9000\n' | tiy_nft_render 100.64.0.1 fd7a::1)"
eq "nft single table replacement" "$(printf '%s\n' "$r" | grep -c '^delete table inet tiy$')" 1
eq "nft custom port only, no defaults" "$(printf '%s\n' "$r" | grep -c 'tcp dport { 9000 }')" 2
eq "nft default ports not reserved" "$(printf '%s\n' "$r" | grep -cE '845[01]')" 0
r2="$(printf '1001 9000\n1001 8451\n' | tiy_nft_render 100.64.0.1 "")"
eq "nft both installed" "$(printf '%s\n' "$r2" | grep -c 'skuid 1001 ip daddr 100.64.0.1 tcp dport { 9000, 8451 }')" 1
eq "nft no ip6 rule without ip6" "$(printf '%s\n' "$r2" | grep -c ip6)" 0
eq "nft no duplicate ports" "$(printf '1001 8450\n1001 8450\n' | tiy_nft_render 100.64.0.1 "" | grep -o 8450 | wc -l)" 1
# production on a custom port; staging port 8451 belongs to another service and has no record, so it is not blocked
mkdir -p "$tmp/dd"
( . "$DEPLOY/lib.sh"; TIY_ROOT=/srv/x-prod TIY_BACKUP_PARENT=/mnt/x-prod TIY_PORT=9000 tiy_configure production; tiy_record_render 1001 >"$tmp/dd/this-is-you" )
eq "record port" "$(tiy_record_get "$tmp/dd/this-is-you" port)" 9000
eq "record root" "$(tiy_record_get "$tmp/dd/this-is-you" root)" /srv/x-prod
eq "nft lines from records" "$(tiy_nft_lines "$tmp/dd")" "1001 9000"
eq "nft only production on custom port" "$(tiy_nft_lines "$tmp/dd" | tiy_nft_render 100.64.0.1 "" | grep -c '8451')" 0
printf '1001 8450\n' >"$tmp/dd/legacy"
eq "legacy record read" "$(tiy_nft_lines "$tmp/dd" | sort | tr '\n' ' ')" "1001 8450 1001 9000 "

# --- overlap with ANY recorded deployment, with custom roots (round three)
ov() { # MODE NAME ENV... : tiy_configure then tiy_check_overlap against $tmp/dd
  local mode="$1" name="$2"; shift 2
  env "$@" bash -c '. "$0"; tiy_configure "$1" && tiy_check_overlap "$2" "$3"' "$DEPLOY/lib.sh" "$mode" "$tmp/dd" "$name"
}
rm -f "$tmp/dd/legacy"
t "overlap: same root as production"          1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod
t "overlap: nested in production root"        1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod/stg TIY_BACKUP_PARENT=/mnt/s
t "overlap: root contains production root"    1 ov staging this-is-you-staging TIY_ROOT=/srv TIY_BACKUP_PARENT=/mnt/s
t "overlap: backup parent equals production's" 1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/x-prod
t "overlap: staging data inside prod root"    1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod/data/z TIY_BACKUP_PARENT=/mnt/s
t "overlap: same port"                        1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_PORT=9000
t "overlap: disjoint root, parent and port"   0 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_PORT=9100
t "overlap: own earlier record is skipped"    0 ov production this-is-you TIY_ROOT=/srv/x-prod TIY_BACKUP_PARENT=/mnt/x-prod TIY_PORT=9000
printf "1001 9100\n" >"$tmp/dd/old"
t "overlap: legacy record, same port"         1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_PORT=9100
rm -f "$tmp/dd/old"

# --- serve equality (rollback comparison)
printf '{"TCP":{"443":{"HTTPS":true}}}' >"$tmp/a.json"; printf '{ "TCP": {"443": {"HTTPS": true}} }' >"$tmp/b.json"
t "serve equal"     0 tiy_serve_equal "$tmp/a.json" "$tmp/b.json"
t "serve not equal" 1 tiy_serve_equal "$tmp/a.json" "$tmp/ours.json"

# --- real_code and /api/status with a fake curl on PATH (round three)
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'FAKE'
#!/bin/bash
# FAKE_CODE, FAKE_BODY, FAKE_EXIT control the answer; -o FILE receives the body, -w prints the code.
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; esac; shift; done
[ -n "$out" ] && [ "$out" != /dev/null ] && printf '%s' "${FAKE_BODY:-}" >"$out"
[ "${FAKE_EXIT:-0}" = 0 ] && printf '%s' "${FAKE_CODE:-200}"
exit "${FAKE_EXIT:-0}"
FAKE
chmod +x "$tmp/bin/curl"
GOOD='{"status":"ok","max_upload_bytes":1000,"passphrase_set":false,"connectors_enabled":false}'
fc() { PATH="$tmp/bin:$PATH" FAKE_CODE="$1" FAKE_BODY="$2" FAKE_EXIT="${3:-0}" "${@:4}"; }
set -u   # the old bug aborted here: an unset variable under set -u
rcode="$(PATH="$tmp/bin:$PATH" FAKE_CODE=401 tiy_real_code https://h:8450 h 8450 100.64.0.1 /api/documents "$tmp/o")"; rrc=$?
eq "real_code prints the code" "$rcode" 401
eq "real_code status is curl's (0)" "$rrc" 0
rcode="$(PATH="$tmp/bin:$PATH" FAKE_EXIT=7 tiy_real_code https://h:8450 h 8450 100.64.0.1 / "$tmp/o")"; rrc=$?
eq "real_code status is curl's (7)" "$rrc" 7
t "status 200 good JSON passes"      0 fc 200 "$GOOD" 0 tiy_status_probe https://h:8450 "$tmp/s"
t "status 502 is refused"            1 fc 502 "$GOOD" 0 tiy_status_probe https://h:8450 "$tmp/s"
t "status 403 is refused"            1 fc 403 "$GOOD" 0 tiy_status_probe https://h:8450 "$tmp/s"
t "status 200 wrong JSON is refused" 1 fc 200 '{"status":"nope"}' 0 tiy_status_probe https://h:8450 "$tmp/s"
t "status 200 HTML is refused"       1 fc 200 '<html></html>' 0 tiy_status_probe https://h:8450 "$tmp/s"
t "status curl failure is refused"   1 fc 200 "$GOOD" 7 tiy_status_probe https://h:8450 "$tmp/s"

echo "test-helpers: $pass passed, $fail failed"
[ "$fail" = 0 ]

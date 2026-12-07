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

TMPD0="$(mktemp -d)"   # an empty records directory
# --- hostnames and the node's own settings
t "hostname ok"            0 tiy_hostname_valid archive
t "hostname with hyphen"   0 tiy_hostname_valid archive-staging
t "hostname upper refused" 1 tiy_hostname_valid Archive
t "hostname dot refused"   1 tiy_hostname_valid archive.example
t "hostname leading hyphen refused" 1 tiy_hostname_valid -archive
t "hostname empty refused" 1 tiy_hostname_valid ""
tiy_configure production >/dev/null; eq "production hostname default" "$TS_HOST" archive
eq "production unit name" "$TS_UNIT" tiy-tailscaled-this-is-you
eq "production node dir under the root" "$TS_DIR" /srv/this-is-you/tailscale
tiy_configure staging >/dev/null; eq "staging hostname default" "$TS_HOST" archive-staging
eq "staging socket under the staging root" "$TS_SOCK" /srv/this-is-you-staging/tailscale/tailscaled.sock
eq "hostname override" "$(TIY_TS_HOSTNAME=vault bash -c '. "$0"; tiy_configure production; echo $TS_HOST' "$DEPLOY/lib.sh")" vault
t "bad hostname override refused" 1 bash -c '. "$0"; TIY_TS_HOSTNAME=Bad.Name tiy_configure production' "$DEPLOY/lib.sh"

# --- UDP port choice: never the host node's 41641, never another deployment's, never one in use, stable on re-run
mkdir -p "$TMPD0/rec"; : >"$TMPD0/used"
eq "udp: first free" "$(tiy_pick_udp_port "$TMPD0/rec" this-is-you "$TMPD0/used")" 41642
printf '41642\n41643\n' >"$TMPD0/used"
eq "udp: skips ports in use" "$(tiy_pick_udp_port "$TMPD0/rec" this-is-you "$TMPD0/used")" 41644
printf 'ts_udp_port=41644\nroot=/x\n' >"$TMPD0/rec/other"
eq "udp: skips another deployment's recorded port" "$(tiy_pick_udp_port "$TMPD0/rec" this-is-you "$TMPD0/used")" 41645
printf 'ts_udp_port=41700\n' >"$TMPD0/rec/this-is-you"
eq "udp: own recorded port is kept" "$(tiy_pick_udp_port "$TMPD0/rec" this-is-you "$TMPD0/used")" 41700
t "udp: the host node's port is refused" 1 tiy_pick_udp_port "$TMPD0/rec" new "$TMPD0/used" 41641
t "udp: a requested port in use is refused" 1 tiy_pick_udp_port "$TMPD0/rec" new "$TMPD0/used" 41643
t "udp: a requested port recorded by another deployment is refused" 1 tiy_pick_udp_port "$TMPD0/rec" new "$TMPD0/used" 41644
eq "udp: a free requested port is used" "$(tiy_pick_udp_port "$TMPD0/rec" new "$TMPD0/used" 41800)" 41800
t "udp: non-numeric request refused" 1 tiy_pick_udp_port "$TMPD0/rec" new "$TMPD0/used" 41x

# --- loopback listener classification (device lo counts as loopback; anything else does not)
for a in 0.0.0.0%lo:48172 '[::]%lo:1' 127.0.0.1:80 '[::1]:80' 127.0.0.53%lo:53; do t "loopback listener: $a" 0 tiy_is_loopback_listener "$a"; done
for a in 192.0.2.10:22 0.0.0.0:48172 '[::]:48172' '[::]:1' 0.0.0.0%eth0:80 0.0.0.0%tailscale0:80 '[2001:db8::1]:80' 0.0.0.0%lo0:80; do t "not loopback listener: $a" 1 tiy_is_loopback_listener "$a"; done

# --- UDP port: the installer passes TIY_TS_UDP_PORT before any record exists; standalone runs fall back to the record; neither means empty
eq "udp: env wins with no record" "$(TIY_DEPLOY_D="$TMPD0/none" TIY_TS_UDP_PORT=41650 bash -c '. "$0"; tiy_configure staging; echo "$TS_UDP"' "$DEPLOY/lib.sh")" 41650
eq "udp: record used when no env" "$(TIY_DEPLOY_D="$TMPD0/rec" bash -c '. "$0"; tiy_configure production; echo "$TS_UDP"' "$DEPLOY/lib.sh")" 41700
eq "udp: neither is empty" "$(TIY_DEPLOY_D="$TMPD0/none" bash -c '. "$0"; tiy_configure production; echo "$TS_UDP"' "$DEPLOY/lib.sh")" ""
t "installer passes TS_UDP to verify-readiness" 0 grep -q 'TIY_TS_UDP_PORT="\$TS_UDP".*verify-readiness.sh' "$DEPLOY/install-production.sh"

# --- hostname and origin come from the node's own status JSON, never guessed
tmp="$(mktemp -d)"; trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
cat >"$tmp/run.json" <<'J'
{"BackendState":"Running","AuthURL":"","TUN":false,"Self":{"DNSName":"archive.tail-example.ts.net.","TailscaleIPs":["100.64.0.9","fd7a:115c:a1e0::9"],"Tags":["tag:archive"]}}
J
cat >"$tmp/login.json" <<'J'
{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/abc123XYZ","Self":{"DNSName":"","TailscaleIPs":[]}}
J
cat >"$tmp/clash.json" <<'J'
{"BackendState":"Running","Self":{"DNSName":"archive-1.tail-example.ts.net.","TailscaleIPs":["100.64.0.9"],"Tags":["tag:archive"]}}
J
cat >"$tmp/notag.json" <<'J'
{"BackendState":"Running","Self":{"DNSName":"archive.tail-example.ts.net.","TailscaleIPs":["100.64.0.9"]}}
J
eq "origin: bare https name, no port" "$(tiy_origin_from_status "$tmp/run.json" archive tail-example.ts.net)" "https://archive.tail-example.ts.net"
t "origin: not Running refused" 1 tiy_origin_from_status "$tmp/login.json" archive tail-example.ts.net
t "origin: name clash (-1) refused" 1 tiy_origin_from_status "$tmp/clash.json" archive tail-example.ts.net
t "origin: other hostname refused" 1 tiy_origin_from_status "$tmp/run.json" archive-staging tail-example.ts.net
t "origin: prefix is not a label match" 1 tiy_origin_from_status "$tmp/run.json" arch tail-example.ts.net
t "origin: junk status refused" 1 tiy_origin_from_status "$tmp/junk-none.json" archive tail-example.ts.net
cat >"$tmp/other.json" <<'J'
{"BackendState":"Running","Self":{"DNSName":"archive.other-tailnet.ts.net.","TailscaleIPs":["100.64.0.9"],"Tags":["tag:archive"]}}
J
cat >"$tmp/badchars.json" <<'J'
{"BackendState":"Running","Self":{"DNSName":"archive.tail-example.ts.net.evil_x.ts.net.","TailscaleIPs":["100.64.0.9"]}}
J
cat >"$tmp/main.json" <<'J'
{"BackendState":"Running","MagicDNSSuffix":"tail-example.ts.net","Self":{"DNSName":"voyager.tail-example.ts.net.","TailscaleIPs":["100.64.0.10"]}}
J
cat >"$tmp/main-bad.json" <<'J'
{"BackendState":"Running","MagicDNSSuffix":"other-tailnet.ts.net","Self":{"DNSName":"voyager.tail-example.ts.net.","TailscaleIPs":["100.64.0.10"]}}
J
cat >"$tmp/main-down.json" <<'J'
{"BackendState":"Stopped","Self":{"DNSName":"voyager.tail-example.ts.net.","TailscaleIPs":[]}}
J
eq "suffix: read from the main node" "$(tiy_tailnet_suffix_from_status "$tmp/main.json")" tail-example.ts.net
t "suffix: MagicDNSSuffix disagreement refused" 1 tiy_tailnet_suffix_from_status "$tmp/main-bad.json"
t "suffix: main node not running refused" 1 tiy_tailnet_suffix_from_status "$tmp/main-down.json"
t "origin: node of another tailnet refused" 1 tiy_origin_from_status "$tmp/other.json" archive tail-example.ts.net
t "origin: same name, expected suffix of the other tailnet, accepted only there" 0 tiy_origin_from_status "$tmp/other.json" archive other-tailnet.ts.net
t "origin: no expected suffix refused" 1 tiy_origin_from_status "$tmp/run.json" archive
t "origin: invalid FQDN charset refused" 1 tiy_origin_from_status "$tmp/badchars.json" archive tail-example.ts.net
t "origin: suffix is not a prefix match (evil.tail-example.ts.net)" 1 tiy_origin_from_status "$tmp/run.json" archive evil.tail-example.ts.net
t "fqdn: ok" 0 tiy_fqdn_valid archive.tail-example.ts.net
t "fqdn: underscore refused" 1 tiy_fqdn_valid arch_ive.tail-example.ts.net
t "fqdn: single label refused" 1 tiy_fqdn_valid archive
t "fqdn: empty label refused" 1 tiy_fqdn_valid archive..ts.net
eq "origin: has no port suffix" "$(tiy_origin_from_status "$tmp/run.json" archive tail-example.ts.net | grep -c ':[0-9]*$' )" 0
eq "status ip4" "$(tiy_status_ip4 "$tmp/run.json")" 100.64.0.9
eq "status state" "$(tiy_status_state "$tmp/login.json")" NeedsLogin
eq "status auth url" "$(tiy_status_authurl "$tmp/login.json")" "https://login.tailscale.com/a/abc123XYZ"
t "status: no auth url when running" 1 tiy_status_authurl "$tmp/run.json"
t "tag present" 0 tiy_status_has_tag "$tmp/run.json" tag:archive
t "tag absent" 1 tiy_status_has_tag "$tmp/notag.json" tag:archive
printf 'To authenticate, visit:\n\n\thttps://login.tailscale.com/a/abc123XYZ\n\nmore\n' >"$tmp/up.txt"
eq "login url found in up output" "$(tiy_login_url_from_text "$tmp/up.txt")" "https://login.tailscale.com/a/abc123XYZ"
printf 'nothing here https://example.org/x\n' >"$tmp/up2.txt"
t "login url absent" 1 bash -c '. "$0"; [ -n "$(tiy_login_url_from_text "$1")" ]' "$DEPLOY/lib.sh" "$tmp/up2.txt"

# --- unit file: hardening lines present, no secret, only this deployment's paths
tiy_configure production >/dev/null
unit="$(tiy_ts_unit_render /usr/sbin/tailscaled 41642)"
for line in NoNewPrivileges=yes ProtectHome=yes PrivateTmp=yes ProtectSystem=strict "ReadWritePaths=/srv/this-is-you/tailscale" \
            "--tun=userspace-networking" "--no-logs-no-support" "--port=41642" "--socket=/srv/this-is-you/tailscale/tailscaled.sock" "--statedir=/srv/this-is-you/tailscale/state"; do
  eq "unit has $line" "$(printf '%s\n' "$unit" | grep -cF -- "$line")" 1
done
eq "unit has no auth key words" "$(printf '%s\n' "$unit" | grep -ciE 'auth-?key|tskey')" 0
eq "unit says why it runs as root" "$(printf '%s\n' "$unit" | grep -c 'Runs as root on purpose')" 1
eq "unit has no User= line (root)" "$(printf '%s\n' "$unit" | grep -c '^User=')" 0
eq "unit never mentions the host node's port" "$(printf '%s\n' "$unit" | grep -c '41641')" 0

# --- auth key file rules (the key itself is never read here)
: >"$tmp/key-empty"; echo secret >"$tmp/key-ok"; chmod 600 "$tmp/key-ok" "$tmp/key-empty"; echo secret >"$tmp/key-open"; chmod 644 "$tmp/key-open"
ln -s "$tmp/key-ok" "$tmp/key-link"
ceil="$(dirname "$tmp")"   # the test directory is 0700 and ours; /tmp above it is not, so checking stops below it
mkdir -p "$tmp/open-dir" "$tmp/real-dir"; chmod 777 "$tmp/open-dir"; chmod 700 "$tmp/real-dir"
echo secret >"$tmp/open-dir/key"; chmod 600 "$tmp/open-dir/key"; echo secret >"$tmp/real-dir/key"; chmod 600 "$tmp/real-dir/key"
ln -s "$tmp/real-dir" "$tmp/link-dir"
t "authkey: good file" 0 tiy_authkey_file_ok "$tmp/key-ok" "$(id -u)" "$ceil"
t "authkey: key in a group/other-writable directory refused" 1 tiy_authkey_file_ok "$tmp/open-dir/key" "$(id -u)" "$ceil"
t "authkey: key reached through a symlinked directory refused" 1 tiy_authkey_file_ok "$tmp/link-dir/key" "$(id -u)" "$ceil"
t "authkey: key in a private directory accepted" 0 tiy_authkey_file_ok "$tmp/real-dir/key" "$(id -u)" "$ceil"
t "authkey: empty refused" 1 tiy_authkey_file_ok "$tmp/key-empty" "$(id -u)" "$ceil"
t "authkey: group/other readable refused" 1 tiy_authkey_file_ok "$tmp/key-open" "$(id -u)" "$ceil"
t "authkey: symlink refused" 1 tiy_authkey_file_ok "$tmp/key-link" "$(id -u)" "$ceil"
t "authkey: wrong owner refused" 1 tiy_authkey_file_ok "$tmp/key-ok" 4242 "$ceil"
t "authkey: relative refused" 1 tiy_authkey_file_ok key-ok "$(id -u)" "$ceil"
eq "authkey: content never printed" "$(tiy_authkey_file_ok "$tmp/key-open" "$(id -u)" "$ceil" 2>&1 | grep -c secret)" 0

# --- legacy firewall: the LIVE table must equal what the old installer rendered
mkdir -p "$tmp/nft"
printf '1001 8451\n' | tiy_nft_render 100.64.0.10 fd7a:115c:a1e0::a >"$tmp/nft/file.nft"
cat >"$tmp/nft/live-ok.txt" <<'J'
table inet tiy {
	chain output {
		type filter hook output priority filter; policy accept;
		meta skuid 1001 ip daddr 100.64.0.10 tcp dport 8451 counter packets 3 bytes 180 drop comment "no development-agent access to the app"
		meta skuid 1001 ip6 daddr fd7a:115c:a1e0::a tcp dport 8451 counter packets 0 bytes 0 drop comment "no development-agent access to the app"
	}
}
J
sed '/ip6 daddr/d' "$tmp/nft/live-ok.txt" >"$tmp/nft/live-v4.txt"
sed 's|^\t\tmeta skuid 1001 ip daddr.*|&\n\t\ttcp dport 22 drop|' "$tmp/nft/live-ok.txt" >"$tmp/nft/live-extra.txt"
sed 's/8451/8452/' "$tmp/nft/live-ok.txt" >"$tmp/nft/live-port.txt"
: >"$tmp/nft/live-empty.txt"
t "nft live: identical (counters differ) accepted" 0 tiy_legacy_nft_live_matches "$tmp/nft/live-ok.txt" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a
t "nft live: IPv4-only form accepted" 0 tiy_legacy_nft_live_matches "$tmp/nft/live-v4.txt" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a
t "nft live: an extra hand-added rule refused" 1 tiy_legacy_nft_live_matches "$tmp/nft/live-extra.txt" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a
t "nft live: another port refused" 1 tiy_legacy_nft_live_matches "$tmp/nft/live-port.txt" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a
t "nft live: empty listing refused" 1 tiy_legacy_nft_live_matches "$tmp/nft/live-empty.txt" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a
eq "nft canon: rendered file equals the live form" "$(tiy_nft_canon <"$tmp/nft/file.nft")" "$(tiy_nft_canon <"$tmp/nft/live-ok.txt")"
printf 'Error: No such file or directory\nlist table inet tiy\n           ^^^^^^^^^^^^^^^\n' >"$tmp/nft/err-absent.txt"
printf 'Error: Operation not permitted\nlist table inet tiy\n' >"$tmp/nft/err-perm.txt"
printf 'Error: No such file or directory\nlist table inet tiy\n' >"$tmp/nft/err-mixed.txt"; echo "netlink: busy" >>"$tmp/nft/err-mixed.txt"
: >"$tmp/nft/err-none.txt"
st() { tiy_nft_live_state "$1" "$2" "$3" 1001 8451 100.64.0.10 fd7a:115c:a1e0::a; }
eq "nft state: exact match" "$(st 0 "$tmp/nft/err-none.txt" "$tmp/nft/live-ok.txt")" match
eq "nft state: extra admin rule differs" "$(st 0 "$tmp/nft/err-none.txt" "$tmp/nft/live-extra.txt")" differs
eq "nft state: list failure (permission) is error" "$(st 1 "$tmp/nft/err-perm.txt" "$tmp/nft/live-empty.txt")" error
eq "nft state: list failure with no message is error" "$(st 1 "$tmp/nft/err-none.txt" "$tmp/nft/live-empty.txt")" error
eq "nft state: table does not exist is absent" "$(st 1 "$tmp/nft/err-absent.txt" "$tmp/nft/live-empty.txt")" absent
eq "nft state: not-found plus other error is error" "$(st 1 "$tmp/nft/err-mixed.txt" "$tmp/nft/live-empty.txt")" error
eq "nft state: success with empty listing is error" "$(st 0 "$tmp/nft/err-none.txt" "$tmp/nft/live-empty.txt")" error

# --- timer decision and the verdict words (backups pending, ACL-dependent checks)
eq "timer: production with drive enables" "$(tiy_timer_decision production 1)" enable
eq "timer: production without drive is pending" "$(tiy_timer_decision production 0)" pending
eq "timer: staging never enabled" "$(tiy_timer_decision staging 1)" staging
eq "backup verdict: no drive is PENDING-OWNER" "$(tiy_backup_verdict production 0 0)" PENDING-OWNER
eq "backup verdict: drive and timer is PASS" "$(tiy_backup_verdict production 1 1)" PASS
eq "backup verdict: drive but no timer is FAIL" "$(tiy_backup_verdict production 1 0)" FAIL
eq "backup verdict: staging is a note" "$(tiy_backup_verdict staging 0 0)" NOTE
eq "agent over tailnet: blocked is PASS" "$(tiy_agent_tailnet_verdict 000)" PASS
eq "agent over tailnet: answered is PENDING-OWNER, never FAIL" "$(tiy_agent_tailnet_verdict 401)" PENDING-OWNER
eq "agent over tailnet: 403 is PENDING-OWNER" "$(tiy_agent_tailnet_verdict 403)" PENDING-OWNER
eq "e2e: 200 html + 401 is PASS" "$(tiy_e2e_verdict 200 0 401 0 1)" PASS
eq "e2e: 200 without html is FAIL" "$(tiy_e2e_verdict 200 0 401 0 0)" FAIL
eq "e2e: 403 is PENDING-OWNER" "$(tiy_e2e_verdict 403 0 403 0 0)" PENDING-OWNER
eq "e2e: connection failure is PENDING-OWNER" "$(tiy_e2e_verdict 000 28 000 28 0)" PENDING-OWNER
eq "e2e: 502 is FAIL (a real fault)" "$(tiy_e2e_verdict 502 0 502 0 0)" FAIL
eq "e2e: 200 html but api 200 is FAIL" "$(tiy_e2e_verdict 200 0 200 0 1)" FAIL

# --- serve status parsing and port state (legacy host-node mapping)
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

# --- deployment records and overlap with ANY recorded deployment, with custom roots
mkdir -p "$tmp/dd"
( . "$DEPLOY/lib.sh"; TIY_ROOT=/srv/x-prod TIY_BACKUP_PARENT=/mnt/x-prod TIY_TS_UDP_PORT=41650 tiy_configure production; tiy_record_render >"$tmp/dd/this-is-you" )
eq "record project" "$(tiy_record_get "$tmp/dd/this-is-you" project)" this-is-you
eq "record hostname" "$(tiy_record_get "$tmp/dd/this-is-you" ts_hostname)" archive
eq "record udp port" "$(tiy_record_get "$tmp/dd/this-is-you" ts_udp_port)" 41650
eq "record root" "$(tiy_record_get "$tmp/dd/this-is-you" root)" /srv/x-prod
eq "record node dir" "$(tiy_record_get "$tmp/dd/this-is-you" ts_dir)" /srv/x-prod/tailscale
t "record: absent key fails" 1 tiy_record_get "$tmp/dd/this-is-you" uid
eq "record: udp port read back by tiy_configure" "$(TIY_DEPLOY_D="$tmp/dd" bash -c '. "$0"; TIY_ROOT=/srv/x-prod TIY_BACKUP_PARENT=/mnt/x-prod tiy_configure production; echo $TS_UDP' "$DEPLOY/lib.sh")" 41650
ov() { # MODE NAME ENV... : tiy_configure then tiy_check_overlap against $tmp/dd
  local mode="$1" name="$2"; shift 2
  env "$@" bash -c '. "$0"; tiy_configure "$1" && tiy_check_overlap "$2" "$3"' "$DEPLOY/lib.sh" "$mode" "$tmp/dd" "$name"
}
t "overlap: same root as production"          1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod
t "overlap: nested in production root"        1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod/stg TIY_BACKUP_PARENT=/mnt/s
t "overlap: root contains production root"    1 ov staging this-is-you-staging TIY_ROOT=/srv TIY_BACKUP_PARENT=/mnt/s
t "overlap: backup parent equals production's" 1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/x-prod
t "overlap: staging data inside prod root"    1 ov staging this-is-you-staging TIY_ROOT=/srv/x-prod/data/z TIY_BACKUP_PARENT=/mnt/s
t "overlap: same UDP port"                    1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_UDP_PORT=41650
t "overlap: same tailscale hostname"          1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_HOSTNAME=archive TIY_TS_UDP_PORT=41651
t "overlap: disjoint root, parent, name and port" 0 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_UDP_PORT=41651
t "overlap: own earlier record is skipped"    0 ov production this-is-you TIY_ROOT=/srv/x-prod TIY_BACKUP_PARENT=/mnt/x-prod TIY_TS_UDP_PORT=41650
printf "1001 9100\n" >"$tmp/dd/old"
t "overlap: legacy UID PORT record refused" 1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_UDP_PORT=41651
eq "overlap: legacy message names file and example" "$(ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_UDP_PORT=41651 2>&1 | grep -c "$tmp/dd/old\|cat $tmp/dd/old\|socket=/srv/this-is-you/run/app.sock")" 3
printf 'uid=1001\nport=9100\n' >"$tmp/dd/old"
t "overlap: partial record refused"           1 ov staging this-is-you-staging TIY_ROOT=/srv/x-stg TIY_BACKUP_PARENT=/mnt/s TIY_TS_UDP_PORT=41651
rm -f "$tmp/dd/old"

# --- legacy design: recognised, and retired only on an exact match
mkdir -p "$tmp/lg"
cat >"$tmp/lg/this-is-you-staging" <<'R'
uid=1001
port=8451
root=/srv/this-is-you-staging
data=/srv/this-is-you-staging/data
run=/srv/this-is-you-staging/run
socket=/srv/this-is-you-staging/run/app.sock
parent=/srv/this-is-you-staging/backups
R
t "legacy record recognised" 0 tiy_record_is_legacy "$tmp/lg/this-is-you-staging"
t "new record is not legacy" 1 tiy_record_is_legacy "$tmp/dd/this-is-you"
t "legacy: no other legacy records" 1 tiy_legacy_others_present "$tmp/lg" this-is-you-staging
t "legacy: new-design records do not count as others" 1 tiy_legacy_others_present "$tmp/dd" nothing-else-of-ours-x
cp "$tmp/lg/this-is-you-staging" "$tmp/lg/this-is-you"
t "legacy: another legacy record shares the table" 0 tiy_legacy_others_present "$tmp/lg" this-is-you-staging
rm "$tmp/lg/this-is-you"
LS=/srv/this-is-you-staging/run/app.sock; LK=h.ts.net:8451
printf '{"TCP":{"8451":{"HTTPS":true}},"Web":{"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"unix:%s"}}}}}' "$LS" >"$tmp/l-ok.json"
eq "legacy mapping: exact match" "$(tiy_legacy_mapping_check "$tmp/l-ok.json" 8451 "$LS" "$LK")" match
t "legacy mapping: exact match rc" 0 tiy_legacy_mapping_check "$tmp/l-ok.json" 8451 "$LS" "$LK"
t "legacy mapping: other socket" 1 tiy_legacy_mapping_check "$tmp/l-ok.json" 8451 /x.sock "$LK"
t "legacy mapping: other host" 1 tiy_legacy_mapping_check "$tmp/l-ok.json" 8451 "$LS" other.ts.net:8451
t "legacy mapping: other port" 1 tiy_legacy_mapping_check "$tmp/l-ok.json" 8450 "$LS" h.ts.net:8450
printf '{"TCP":{"8451":{"HTTPS":true}},"Web":{"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"unix:%s"},"/x":{"Proxy":"http://127.0.0.1:1"}}}}}' "$LS" >"$tmp/l-extra.json"
t "legacy mapping: extra handler refused" 1 tiy_legacy_mapping_check "$tmp/l-extra.json" 8451 "$LS" "$LK"
printf '{"TCP":{"8451":{"HTTPS":true}},"Web":{"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"unix:%s"}}}},"AllowFunnel":{"h.ts.net:8451":true}}' "$LS" >"$tmp/l-funnel.json"
t "legacy mapping: funnel on refused" 1 tiy_legacy_mapping_check "$tmp/l-funnel.json" 8451 "$LS" "$LK"
printf '{"TCP":{"8451":{"HTTPS":true}},"Web":{"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"unix:%s"}}}},"Foreground":{"s":{"Web":{"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:1"}}}}}}}' "$LS" >"$tmp/l-fg.json"
t "legacy mapping: foreground shadow refused" 1 tiy_legacy_mapping_check "$tmp/l-fg.json" 8451 "$LS" "$LK"
printf '{"TCP":{"443":{"HTTPS":true},"8451":{"HTTPS":true}},"Web":{"h.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}},"h.ts.net:8451":{"Handlers":{"/":{"Proxy":"unix:%s"}}}}}' "$LS" >"$tmp/l-two.json"
t "legacy mapping: matches next to other apps' mappings" 0 tiy_legacy_mapping_check "$tmp/l-two.json" 8451 "$LS" "$LK"
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"h.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}' >"$tmp/l-after.json"
eq "legacy retire: only our port leaves" "$(tiy_serve_without_port "$tmp/l-two.json" 8451)" "$(tiy_serve_without_port "$tmp/l-after.json" 0)"
t "legacy retire: a changed neighbour is detected" 1 bash -c '[ "$(. "$0"; tiy_serve_without_port "$1" 8451)" = "$(. "$0"; tiy_serve_without_port "$2" 0)" ]' "$DEPLOY/lib.sh" "$tmp/l-two.json" "$tmp/l-ok.json"
# the old firewall file and unit must be exactly what the old installer wrote for this one deployment
( . "$DEPLOY/lib.sh"; printf '1001 8451\n' | tiy_nft_render 100.64.0.1 fd7a::1 >"$tmp/nft6"; printf '1001 8451\n' | tiy_nft_render 100.64.0.1 "" >"$tmp/nft4"; printf '1001 8451\n1001 8450\n' | tiy_nft_render 100.64.0.1 "" >"$tmp/nft-two" )
t "legacy nft: exact (with ip6)" 0 tiy_legacy_nft_matches "$tmp/nft6" 1001 8451 100.64.0.1 fd7a::1
t "legacy nft: exact (without ip6)" 0 tiy_legacy_nft_matches "$tmp/nft4" 1001 8451 100.64.0.1 ""
t "legacy nft: also holds another port, refused" 1 tiy_legacy_nft_matches "$tmp/nft-two" 1001 8451 100.64.0.1 ""
t "legacy nft: other uid refused" 1 tiy_legacy_nft_matches "$tmp/nft4" 1002 8451 100.64.0.1 ""
t "legacy nft: other address refused" 1 tiy_legacy_nft_matches "$tmp/nft4" 1001 8451 100.64.0.2 ""
echo "# hand edit" >>"$tmp/nft4"
t "legacy nft: hand-edited file refused" 1 tiy_legacy_nft_matches "$tmp/nft4" 1001 8451 100.64.0.1 ""
tiy_legacy_nft_unit_render >"$tmp/unit-old"
eq "legacy unit: delete table only on stop" "$(grep -c 'ExecStop=/usr/sbin/nft delete table inet tiy' "$tmp/unit-old")" 1
tiy_legacy_nft_unit_render | cmp -s - "$tmp/unit-old"; eq "legacy unit: renders identically" "$?" 0

# --- firewall renderer (kept for comparing legacy installs only)
r="$(printf '9001 9000\n' | tiy_nft_render 100.64.0.1 fd7a::1)"
eq "nft single table replacement" "$(printf '%s\n' "$r" | grep -c '^delete table inet tiy$')" 1
eq "nft custom port only" "$(printf '%s\n' "$r" | grep -c 'tcp dport { 9000 }')" 2
eq "nft no duplicate ports" "$(printf '1001 8450\n1001 8450\n' | tiy_nft_render 100.64.0.1 "" | grep -o 8450 | wc -l)" 1

# --- the isolation script has no port checks any more, and checks the node's control socket
iso() { TIY_TS_SOCK="$1" bash "$DEPLOY/check-isolation.sh" /nonexistent/root /nonexistent/drive 2>&1; }
eq "isolation: names the node's control socket" "$(iso /nonexistent/x/tailscaled.sock | grep -c 'tailscaled control socket /nonexistent/x/tailscaled.sock')" 1
eq "isolation: asserts no tailnet port" "$(iso /nonexistent/x/tailscaled.sock | grep -c 'connect to .*:[0-9]')" 0
eq "isolation: a reachable socket is a FAIL" "$(python3 -I -c '
import socket, sys, os, subprocess
p = sys.argv[1] + "/s.sock"
s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(1)
out = subprocess.run(["bash", sys.argv[2], "/nonexistent/root", "/nonexistent/d"], env=dict(os.environ, TIY_TS_SOCK=p), capture_output=True, text=True).stdout
print(sum(1 for l in out.splitlines() if l.startswith("FAIL can connect to the tailscaled control socket")))' "$tmp" "$DEPLOY/check-isolation.sh")" 1

# --- this node's own serve config: exactly one mapping to our socket, nothing else, funnel off
SK=archive.tail-example.ts.net:443
printf '{}' >"$tmp/n-free.json"
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"archive.tail-example.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}}}' >"$tmp/n-ours.json"
eq "node serve: empty is free" "$(tiy_single_mapping_state "$tmp/n-free.json" /s/app.sock $SK)" free
eq "node serve: exactly ours" "$(tiy_single_mapping_state "$tmp/n-ours.json" /s/app.sock $SK)" ours
eq "node serve: other socket" "$(tiy_single_mapping_state "$tmp/n-ours.json" /x.sock $SK)" conflict
eq "node serve: other host key" "$(tiy_single_mapping_state "$tmp/n-ours.json" /s/app.sock other.ts.net:443)" conflict
printf '{"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true}},"Web":{"archive.tail-example.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}},"archive.tail-example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:1"}}}}}' >"$tmp/n-two.json"
eq "node serve: a second mapping is a conflict" "$(tiy_single_mapping_state "$tmp/n-two.json" /s/app.sock $SK)" conflict
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"archive.tail-example.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"},"/x":{"Proxy":"http://127.0.0.1:1"}}}}}' >"$tmp/n-h2.json"
eq "node serve: a second handler is a conflict" "$(tiy_single_mapping_state "$tmp/n-h2.json" /s/app.sock $SK)" conflict
printf '{"TCP":{"8450":{"HTTPS":true}},"Web":{"archive.tail-example.ts.net:8450":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}}}' >"$tmp/n-port.json"
eq "node serve: a port suffix is a conflict" "$(tiy_single_mapping_state "$tmp/n-port.json" /s/app.sock $SK)" conflict
eq "node serve: junk is a conflict" "$(tiy_single_mapping_state "$tmp/junk.txt" /s/app.sock $SK)" conflict
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"archive.tail-example.ts.net:443":{"Handlers":{"/":{"Proxy":"unix:/s/app.sock"}}}},"Foreground":{"s":{"TCP":{"443":{"HTTPS":true}}}}}' >"$tmp/n-fg.json"
eq "node serve: a foreground session is a conflict" "$(tiy_single_mapping_state "$tmp/n-fg.json" /s/app.sock $SK)" conflict
eq "node funnel: off" "$(tiy_funnel_any "$tmp/n-ours.json")" off
printf '{"AllowFunnel":{"archive.tail-example.ts.net:443":true}}' >"$tmp/n-funnel.json"
eq "node funnel: on" "$(tiy_funnel_any "$tmp/n-funnel.json")" on
printf '{"Foreground":{"s":{"AllowFunnel":{"x:443":true}}}}' >"$tmp/n-ffunnel.json"
eq "node funnel: foreground on" "$(tiy_funnel_any "$tmp/n-ffunnel.json")" on

# --- serve equality (rollback comparison)
printf '{"TCP":{"443":{"HTTPS":true}}}' >"$tmp/a.json"; printf '{ "TCP": {"443": {"HTTPS": true}} }' >"$tmp/b.json"
t "serve equal"     0 tiy_serve_equal "$tmp/a.json" "$tmp/b.json"
t "serve not equal" 1 tiy_serve_equal "$tmp/a.json" "$tmp/ours.json"

# --- real_code and /api/status with a fake curl on PATH (round three)
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'FAKE'
#!/bin/bash
# FAKE_CODE, FAKE_BODY, FAKE_EXIT control the answer; -o FILE receives the body, -w prints the code.
# A call with --unix-socket answers from FAKE_SOCK_CODE, FAKE_SOCK_BODY, FAKE_SOCK_EXIT. Every call's arguments go to FAKE_LOG.
out=""; sock=0; [ -z "${FAKE_LOG:-}" ] || echo "$*" >>"$FAKE_LOG"
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; --unix-socket) sock=1 ;; esac; shift; done
if [ "$sock" = 1 ]; then c="${FAKE_SOCK_CODE:-200}"; b="${FAKE_SOCK_BODY:-}"; e="${FAKE_SOCK_EXIT:-0}"; else c="${FAKE_CODE:-200}"; b="${FAKE_BODY:-}"; e="${FAKE_EXIT:-0}"; fi
[ -n "$out" ] && [ "$out" != /dev/null ] && printf '%s' "$b" >"$out"
[ "$e" = 0 ] && printf '%s' "$c"
exit "$e"
FAKE
chmod +x "$tmp/bin/curl"
GOOD='{"status":"ok","max_upload_bytes":1000,"passphrase_set":false,"connectors_enabled":false}'
fc() { PATH="$tmp/bin:$PATH" FAKE_CODE="$1" FAKE_BODY="$2" FAKE_EXIT="${3:-0}" "${@:4}"; }
set -u   # the old bug aborted here: an unset variable under set -u
rcode="$(PATH="$tmp/bin:$PATH" FAKE_CODE=401 tiy_real_code https://h h 443 100.64.0.1 /api/documents "$tmp/o")"; rrc=$?
eq "real_code prints the code" "$rcode" 401
eq "real_code status is curl's (0)" "$rrc" 0
rcode="$(PATH="$tmp/bin:$PATH" FAKE_EXIT=7 tiy_real_code https://h h 443 100.64.0.1 / "$tmp/o")"; rrc=$?
eq "real_code status is curl's (7)" "$rrc" 7
t "status 200 good JSON passes"      0 fc 200 "$GOOD" 0 tiy_status_probe https://h "$tmp/s"
t "status 502 is refused"            1 fc 502 "$GOOD" 0 tiy_status_probe https://h "$tmp/s"
t "status 403 is refused"            1 fc 403 "$GOOD" 0 tiy_status_probe https://h "$tmp/s"
t "status 200 wrong JSON is refused" 1 fc 200 '{"status":"nope"}' 0 tiy_status_probe https://h "$tmp/s"
t "status 200 HTML is refused"       1 fc 200 '<html></html>' 0 tiy_status_probe https://h "$tmp/s"
t "status curl failure is refused"   1 fc 200 "$GOOD" 7 tiy_status_probe https://h "$tmp/s"

# --- post-publish status verdict: expected identity denial needs a healthy local socket check (finding 2)
vd() { # URLCODE URLBODY SOCKCODE SOCKBODY: prints the verdict word
  PATH="$tmp/bin:$PATH" FAKE_CODE="$1" FAKE_BODY="$2" FAKE_SOCK_CODE="$3" FAKE_SOCK_BODY="$4" tiy_status_verdict https://h /s/app.sock "$tmp/v" | cut -d' ' -f1
}
eq "verdict: 200 good is PASS"                       "$(vd 200 "$GOOD" 200 "$GOOD")" PASS
eq "verdict: 403 plus healthy socket is PENDING"     "$(vd 403 x 200 "$GOOD")" PENDING
eq "verdict: 403 plus socket 502 is FAIL"            "$(vd 403 x 502 "$GOOD")" FAIL
eq "verdict: 403 plus socket malformed 200 is FAIL"  "$(vd 403 x 200 '{"status":"nope"}')" FAIL
eq "verdict: 403 plus socket 403 is FAIL"            "$(vd 403 x 403 "$GOOD")" FAIL
eq "verdict: 502 is FAIL even with healthy socket"   "$(vd 502 x 200 "$GOOD")" FAIL
eq "verdict: 200 wrong shape is FAIL"                "$(vd 200 '{"status":"nope"}' 200 "$GOOD")" FAIL
eq "verdict: 200 HTML is FAIL"                       "$(vd 200 '<html></html>' 200 "$GOOD")" FAIL
eq "verdict: no answer plus healthy socket is PENDING (the ACL decides)" "$(PATH="$tmp/bin:$PATH" FAKE_EXIT=7 FAKE_SOCK_CODE=200 FAKE_SOCK_BODY="$GOOD" tiy_status_verdict https://h /s/app.sock "$tmp/v" | cut -d' ' -f1)" PENDING
eq "verdict: no answer plus unhealthy socket is FAIL" "$(PATH="$tmp/bin:$PATH" FAKE_EXIT=7 FAKE_SOCK_CODE=502 FAKE_SOCK_BODY="$GOOD" tiy_status_verdict https://h /s/app.sock "$tmp/v" | cut -d' ' -f1)" FAIL
eq "verdict: socket curl failure is FAIL"            "$(PATH="$tmp/bin:$PATH" FAKE_CODE=403 FAKE_SOCK_EXIT=7 tiy_status_verdict https://h /s/app.sock "$tmp/v" | cut -d' ' -f1)" FAIL
rm -f "$tmp/curl.log"; vd 403 x 200 "$GOOD" >/dev/null; FAKE_LOG="$tmp/curl.log" PATH="$tmp/bin:$PATH" FAKE_CODE=403 FAKE_SOCK_BODY="$GOOD" tiy_status_verdict https://h /s/app.sock "$tmp/v" >/dev/null
eq "local check: Host localhost via the socket" "$(grep -c -- '--unix-socket /s/app.sock.*Host: localhost.*http://app/api/status' "$tmp/curl.log")" 1
eq "local check: never sends X-Forwarded-Host" "$(grep -c 'X-Forwarded-Host' "$tmp/curl.log")" 0

echo "test-helpers: $pass passed, $fail failed"
[ "$fail" = 0 ]

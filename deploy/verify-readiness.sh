#!/bin/bash
# Read-only verification of the private deployment. Run by the admin with sudo. It changes nothing.
#   sudo deploy/verify-readiness.sh [--production|--staging] [--agent-user NAME] [--report FILE] [--port N] [--stage pre|post|all]
# The installer runs "pre" before it publishes (local isolation, containers, outbound denial) and "post" afterwards.
#   deploy/verify-readiness.sh --dry-run          # lists what it checks, needs no privileges
# Prints PASS/FAIL lines and a RESULT. The output is sanitized: no record data, no secrets, no document names. It only
# ever asks for HTTP status codes, counts and settings, so it is safe to save and share. The agent-side half runs as the
# development account through `sudo -u`, using deploy/check-isolation.sh.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"
mode=production agent_user=agent report="" dry=0 stage=all
while [ $# -gt 0 ]; do
  case "$1" in
    --production) mode=production ;; --staging) mode=staging ;; --dry-run) dry=1 ;;
    --agent-user) agent_user="${2:?}"; shift ;; --port) export TIY_PORT="${2:?}"; shift ;;
    --stage) stage="${2:?}"; shift ;; --report) report="${2:?}"; shift ;;
    -h|--help) sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
case "$stage" in pre|post|all) ;; *) echo "--stage must be pre, post or all" >&2; exit 2 ;; esac
tiy_configure "$mode"
PORTS="$(tiy_ports)"; PORTS_RE="$(printf '%s' "$PORTS" | tr ' ' '|')"
want_pre=0; want_post=0
[ "$stage" != post ] && want_pre=1
[ "$stage" != pre ] && want_post=1

if [ "$dry" = 1 ]; then
  cat <<LIST
DRY RUN: would check ($mode, root $ROOT, port $PORT):
 a. development account isolation: files, socket, docker, sudo, groups, tailnet port, tailscale operator (check-isolation.sh as $agent_user; ports asserted unreachable: only those recorded for archive deployments: $PORTS)
 b. containers app and reader: NetworkMode none, read-only rootfs, cap_drop ALL, no-new-privileges, no published ports, not privileged
 c. outbound denial from inside each container: TCP 1.1.1.1:443, DNS, UDP, abstract and unix tricks, only the lo interface
 d. tailscale: port $PORT mapped to $SOCKET (HTTPS, expected host, no foreground mapping), funnel off, prior mappings unchanged versus $SERVE_BEFORE
 e. inbound: no new non-loopback listeners versus $SS_BEFORE, host LAN addresses refuse port $PORT
 f. app: direct socket probes shaped like tailscaled (Host localhost, X-Forwarded-Host/Proto, login): GET / 200 HTML, signed-out 401; missing/wrong X-Forwarded-Host, wrong Host, disallowed login 403.
    Then a real probe through the published https URL as root (/ 200 HTML, /api/documents 401): PASS only if both match, PENDING-OWNER (browser check) if it cannot run or gets 403.
    /api/status over the URL: 200 with the expected JSON is PASS; 403 (this host's identity not on the allowlist) is accepted only with a 200 local socket health check (Host localhost, no X-Forwarded-Host) and leaves the browser sign-in check PENDING-OWNER; 502, no answer or a malformed 200 FAIL
 h. owner-only steps (ACL deny tests, an unapproved device) are listed as PENDING-OWNER, never PASS
 (stage: $stage. pre = a b c (b includes the effective mounts and the project container inventory), post = a-HTTP d e f g h)
 g. no Cloudflare tunnel, no extra tailscale or proxy container
LIST
  exit 0
fi
[ "$(id -u)" = 0 ] || { echo "Run this with sudo." >&2; exit 1; }
if [ -n "$report" ]; then exec > >(tee "$report") 2>&1; fi

pass=0 fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
note() { echo "NOTE $1"; }
check() { if [ "$2" = 0 ]; then ok "$1"; else bad "$1${3:+ ($3)}"; fi; }
section() { printf '\n== %s\n' "$1"; }
pending=0
pend() { pending=$((pending+1)); echo "PENDING-OWNER $1"; }
tmp="$(mktemp -d)"; lpid=""; trap '[ -z "$lpid" ] || kill "$lpid" 2>/dev/null; rm -rf "$tmp"' EXIT

echo "This Is You readiness check: mode=$mode root=$ROOT port=$PORT at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
origin="$(sed -n 's/^TIY_PUBLIC_ORIGIN=//p' "$ENVFILE" 2>/dev/null | head -n1)"
host="${origin#https://}"
ts_ip="$(tailscale ip -4 2>/dev/null | head -n1)"
# The configured root and drive are checked, plus the other deployment's default root.
if [ "$mode" = production ]; then other_root="$TIY_STAGING_ROOT"; else other_root="$TIY_PROD_ROOT"; fi
login="$(sed -n 's/^TIY_ALLOWED_LOGINS=//p' "$ENVFILE" 2>/dev/null | head -n1 | cut -d, -f1)"

if [ "$want_pre" = 1 ]; then
section "a. Development account isolation ($agent_user)"
if id -u "$agent_user" >/dev/null 2>&1; then
  # The script is fed on stdin, so the account never needs to read this repository.
  out="$(sudo -u "$agent_user" env TIY_TS_IP="$ts_ip" TIY_PORTS="$PORTS" TIY_STAGING_ROOT="$other_root" HOME="$(getent passwd "$agent_user" | cut -d: -f6)" \
    bash -s -- "$ROOT" "$DRIVE" <"$HERE/check-isolation.sh" 2>&1)"; rc=$?
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL|NOTE)' | sed 's/^/  /'
  check "check-isolation.sh passes as $agent_user" "$rc"
else
  bad "no account named $agent_user to test"
fi
fi
if [ "$want_post" = 1 ]; then
section "a2. Development account over the tailnet URL ($agent_user)"
agent_http="$(sudo -u "$agent_user" curl -sk --max-time 4 -o /dev/null -w '%{http_code}' "https://$host/api/status" 2>/dev/null)"
[ "${agent_http:-000}" = 000 ] && ok "$agent_user cannot reach the app over the tailnet URL" || bad "$agent_user got HTTP $agent_http from the tailnet URL"
fi
if [ "$want_pre" = 1 ]; then

section "b. Containers: kernel-enforced settings"
for svc in app reader; do
  cid="$(dc ps -q "$svc" 2>/dev/null | head -n1)"
  if [ -z "$cid" ]; then bad "$svc is not running"; continue; fi
  res="$(docker inspect "$cid" 2>/dev/null | python3 -I -c '
import json, sys
c = json.load(sys.stdin)[0]; h = c["HostConfig"]
svc, data, run, parent = sys.argv[1:5]
mounts = [(m.get("Type"), m.get("Source", ""), m.get("Destination", "")) for m in c.get("Mounts", [])]
if svc == "app":
    # Exactly these host folders, at these places, and nothing else bind-mounted (the data folder, the socket folder, the backup parent).
    binds = sorted((s_, d_) for t, s_, d_ in mounts if t == "bind")
    want_binds = sorted([(data, "/data"), (run, "/run/app"), (parent, "/mnt/backups")])
    mount_ok = binds == want_binds and all(t in ("bind", "volume") for t, _, _ in mounts)
else:
    # The reader gets no host folder at all: only the in-memory socket volume.
    mount_ok = all(t == "volume" and d_ == "/run/reader" for t, _, d_ in mounts) and len(mounts) == 1
checks = {
 "NetworkMode none": h["NetworkMode"] == "none",
 "read-only root filesystem": h["ReadonlyRootfs"] is True,
 "cap_drop ALL": "ALL" in (h.get("CapDrop") or []),
 "no-new-privileges": any(o.startswith("no-new-privileges") for o in (h.get("SecurityOpt") or [])),
 "no published ports": not (h.get("PortBindings") or {}) and all(not v for v in (c["NetworkSettings"].get("Ports") or {}).values()),
 "not privileged": h.get("Privileged") is False,
 "no Docker socket mounted": not any("docker.sock" in s_ for _, s_, _ in mounts),
 "no added capabilities": not (h.get("CapAdd") or []),
 "not the host PID or IPC namespace": h.get("PidMode") != "host" and h.get("IpcMode") != "host",
 "mounts are exactly the configured paths": mount_ok,
}
for k, v in checks.items(): print(("PASS " if v else "FAIL ") + k)
' "$svc" "$DATA" "$RUN" "$PARENT" 2>/dev/null)"; irc=$?
  if [ "$irc" != 0 ] || [ "$(printf '%s\n' "$res" | grep -c '^\(PASS\|FAIL\) ')" != 10 ]; then bad "$svc: docker inspect failed or could not be parsed (status $irc)"; continue; fi
  while IFS= read -r line; do
    case "$line" in PASS*) ok "$svc: ${line#PASS }" ;; FAIL*) bad "$svc: ${line#FAIL }" ;; esac
  done <<<"$res"
done
services="$(dc config --services 2>/dev/null | sort | tr '\n' ' ')"
[ "$services" = "app reader " ] && ok "the project has only the app and reader services" || bad "unexpected services: $services"
# The running inventory, not just the config: an upgraded project can still hold the old proxy and net containers.
if inv="$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT" --format '{{.ID}} {{.Label "com.docker.compose.service"}}' 2>/dev/null)"; then
  extra="$(printf '%s\n' "$inv" | tiy_unexpected_services | wc -l)"
  [ "$extra" = 0 ] && ok "no container of project $PROJECT besides app and reader (running or stopped)" || bad "$extra leftover container(s) in project $PROJECT (legacy proxy or net?): docker ps -a --filter label=com.docker.compose.project=$PROJECT"
else bad "could not list the containers of project $PROJECT"; fi

section "c. Outbound traffic actually denied, from inside each container"
probe='
import socket, sys
def blocked(f):
    try: f()
    except OSError: return True
    return False
def tcp(): s = socket.socket(); s.settimeout(3); s.connect(("1.1.1.1", 443))
def udp():
    # A UDP send that succeeds proves nothing about being blocked, and a missing reply proves even less. Only an explicit
    # network-denial error from connect or send counts. Any other outcome (including a clean send) is a FAIL.
    import errno
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
    try:
        s.connect(("1.1.1.1", 53)); s.send(b"x")
    except OSError as e:
        if e.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH, errno.EPERM, errno.EACCES, errno.EADDRNOTAVAIL): raise
        return
    return
def dns(): socket.getaddrinfo("example.com", 443)
def dns_ip6(): s = socket.socket(socket.AF_INET6); s.settimeout(3); s.connect(("2606:4700:4700::1111", 443))
def abstract():
    # A listener really exists on the host under this name. The container must not see it: it has its own network namespace.
    s = socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(b"\0" + sys.argv[1].encode())
def host_docker(): s = socket.socket(socket.AF_UNIX); s.connect("/var/run/docker.sock")
def host_tailscale(): s = socket.socket(socket.AF_UNIX); s.connect("/var/run/tailscale/tailscaled.sock")
def host_gateway(): s = socket.socket(); s.settimeout(3); s.connect(("172.17.0.1", 80))
for name, f in [("TCP to 1.1.1.1:443", tcp), ("UDP to 1.1.1.1:53", udp), ("DNS lookup", dns), ("IPv6 TCP", dns_ip6),
                ("abstract unix socket", abstract), ("host Docker socket", host_docker), ("host Tailscale socket", host_tailscale), ("Docker bridge gateway", host_gateway)]:
    print(("PASS " if blocked(f) else "FAIL ") + name + " is refused")
names = [l.split(":")[0].strip() for l in open("/proc/net/dev").read().splitlines()[2:]]
print(("PASS " if names == ["lo"] else "FAIL ") + "the only network interface is lo (" + ",".join(names) + ")")
'
probe_expected=9
# A real listener in the host's network namespace, with a random abstract name. It is checked from the host first, so
# a missing listener cannot make the container's refusal look like isolation.
lname="tiy-probe-$$-$RANDOM"
python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_UNIX); s.bind("\0" + sys.argv[1]); s.listen(5)
print("ready", flush=True)
s.settimeout(300)
try:
    while True: s.accept()[0].close()
except OSError: pass' "$lname" >"$tmp/listener.out" 2>&1 &
lpid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q ready "$tmp/listener.out" 2>/dev/null && break; sleep 0.5; done
if python3 -I -c 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(b"\0" + sys.argv[1].encode())' "$lname" 2>/dev/null; then ok "the host-side abstract listener used by the probe accepts connections"; else bad "the host-side abstract listener did not start, so the abstract-socket probe proves nothing"; fi
# run_probe SERVICE LABEL CMD...: needs exit 0 and exactly probe_expected results, all PASS.
run_probe() {
  local svc="$1" label="$2" res rc line n=0; shift 2
  res="$(printf '%s' "$probe" | "$@" python -I - "$lname" 2>&1)"; rc=$?
  if [ "$rc" != 0 ]; then bad "$svc: $label did not run (exit $rc)"; fi
  while IFS= read -r line; do
    case "$line" in PASS*) n=$((n+1)); [ "$label" = "docker exec" ] && ok "$svc: ${line#PASS }" ;; FAIL*) n=$((n+1)); bad "$svc: $label: ${line#FAIL }" ;; "") ;; *) bad "$svc: $label: probe error (see logs)" ;; esac
  done <<<"$res"
  if [ "$rc" = 0 ] && [ "$n" != "$probe_expected" ]; then bad "$svc: $label gave $n probe results, wanted $probe_expected"
  elif [ "$rc" = 0 ] && [ "$label" != "docker exec" ] && ! grep -q '^FAIL' <<<"$res"; then ok "$svc: $label ran all $probe_expected probes and showed no leak"; fi
}
for svc in app reader; do
  cid="$(dc ps -q "$svc" 2>/dev/null | head -n1)"; [ -n "$cid" ] || { bad "$svc: not running, cannot probe"; continue; }
  run_probe "$svc" "docker exec" docker exec -i "$cid"
done
run_probe app "compose exec" dc exec -T app
kill "$lpid" 2>/dev/null; lpid=""
fi

if [ "$want_post" = 1 ]; then
section "d. Tailscale: allocation, funnel, other mappings"
if ! { tailscale serve status --json >"$tmp/serve-now.json" 2>/dev/null && tiy_serve_json_ok "$tmp/serve-now.json"; }; then
  bad "could not read 'tailscale serve status --json', so the mapping, funnel and unchanged-mapping checks cannot run"
else
[ "$(tiy_port_state "$tmp/serve-now.json" "$PORT" "$SOCKET" "$host")" = ours ] && ok "port $PORT serves only the app's socket over HTTPS on $host, with no foreground override" || bad "port $PORT is not mapped to $SOCKET"
[ "$(tiy_funnel_state "$tmp/serve-now.json" "$PORT")" = off ] && ok "funnel is off for port $PORT (serve config)" || bad "funnel is ON for port $PORT"
if tailscale funnel status 2>/dev/null | grep -E "(:|\s)$PORT\b" | grep -qi "funnel on"; then bad "tailscale funnel status lists port $PORT as public"; else ok "tailscale funnel status does not list port $PORT as public"; fi
if [ -r "$SERVE_BEFORE" ]; then
  diffs="$(tiy_serve_unchanged "$SERVE_BEFORE" "$tmp/serve-now.json" $PORTS)"; rc=$?
  check "every mapping that existed before the install is unchanged" "$rc" "$(printf '%s' "$diffs" | tr '\n' ';')"
else
  bad "no pre-install snapshot at $SERVE_BEFORE, so unchanged mappings cannot be proven"
fi
fi

section "e. Inbound exposure"
ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u >"$tmp/ss-now"
if [ -r "$SS_BEFORE" ]; then
  comm -13 <(sort -u "$SS_BEFORE") "$tmp/ss-now" >"$tmp/ss-new"
  # New listeners on the tailscale address for our own ports are expected. New loopback ones are other local processes.
  unexpected="$(grep -vE '^(127\.|\[::1\]|::1)' "$tmp/ss-new" | grep -vE "^${ts_ip//./\\.}%tailscale0:($PORTS_RE)$" | grep -vE "^\[?fd7a:[0-9a-f:]+\]?(%tailscale0)?:($PORTS_RE)$" | wc -l)"
  [ "$unexpected" = 0 ] && ok "no new listener on any non-tailscale, non-loopback address" || bad "$unexpected new listener(s) on other addresses: $(grep -vE '^(127\.|\[::1\]|::1)' "$tmp/ss-new" | tr '\n' ' ')"
  note "$(grep -cE '^(127\.|\[::1\]|::1)' "$tmp/ss-new") new loopback listener(s) since the baseline (other local processes, not ours)"
else
  bad "no listening-socket baseline at $SS_BEFORE"
fi
grep -E ":($PORTS_RE)$" "$tmp/ss-now" | grep -vE "%tailscale0:|^\[?fd7a:" >"$tmp/ss-ours" || true
[ -s "$tmp/ss-ours" ] && bad "port $PORT is listening on a non-tailscale address: $(tr '\n' ' ' <"$tmp/ss-ours")" || ok "ports $PORTS listen only on the tailscale address, if at all"
lan="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' | grep -vE '^(tailscale0|docker|br-|veth)' | awk '{print $2}' | cut -d/ -f1)"
for addr in $lan; do
  for p in $PORTS; do
    if timeout 3 bash -c "exec 3<>/dev/tcp/$addr/$p" 2>/dev/null; then bad "host address $addr answers on port $p"; else ok "host address $addr refuses port $p"; fi
  done
done
[ -n "$lan" ] || note "no LAN address found to test"
note "also run from another LAN device: nmap -p ${PORTS// /,} <this machine's LAN address> (expect closed or filtered)"

section "f. The app"
# For a unix-socket backend, tailscaled sets Host: localhost and puts the real authority in X-Forwarded-Host, plus
# X-Forwarded-Proto: https and Tailscale-User-Login. The direct socket probes imitate exactly that. Exact codes are
# required, and a curl failure is a FAIL.
probe_code() { # WANT LABEL CURL-ARGS...
  local want="$1" label="$2" got rc; shift 2
  got="$(curl -s --max-time 6 -o /dev/null -w '%{http_code}' --unix-socket "$SOCKET" "$@")"; rc=$?
  if [ "$rc" != 0 ] || [ "${got:-000}" = 000 ]; then bad "$label: curl failed (exit $rc), no HTTP answer"
  elif [ "$got" = "$want" ]; then ok "$label ($got)"; else bad "$label: got $got, wanted $want"; fi
}
if [ ! -S "$SOCKET" ]; then bad "no socket at $SOCKET"
elif [ -z "$login" ] || [ -z "$host" ]; then bad "could not read an allowed login and the public host from $ENVFILE, so the identity-based probes cannot run"
else
  ts_h=(-H "Host: localhost" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login")
  body_ok() { # the page itself: HTTP 200 and HTML
    local got rc
    got="$(curl -s --max-time 6 -o "$tmp/sock-root.html" -w '%{http_code}' --unix-socket "$SOCKET" "${ts_h[@]}" http://app/)"; rc=$?
    if [ "$rc" = 0 ] && [ "$got" = 200 ] && grep -qiE '<!doctype html|<html' "$tmp/sock-root.html"; then ok "socket as tailscaled would send it: GET / is 200 and HTML"; else bad "socket as tailscaled would send it: GET / gave $got (curl exit $rc), wanted 200 and HTML"; fi
  }
  body_ok
  probe_code 401 "tailscaled-style headers, no session: a protected API route needs sign-in" "${ts_h[@]}" http://app/api/documents
  probe_code 403 "missing X-Forwarded-Host is refused" -H "Host: localhost" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "wrong X-Forwarded-Host is refused" -H "Host: localhost" -H "X-Forwarded-Host: evil.example:$PORT" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "right X-Forwarded-Host but without the port is refused" -H "Host: localhost" -H "X-Forwarded-Host: ${host%:*}" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "Host other than localhost is refused" -H "Host: $host" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "a login that is not on the allow list is refused" -H "Host: localhost" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: intruder@example.invalid" http://app/api/documents
  probe_code 403 "no identity header at all is refused" -H "Host: localhost" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" http://app/api/documents
fi
# The real path, through tailscaled and the published URL, from this host as root (nft drops only the development uid).
# The page needs an allowed identity, and tailscaled attributes this host's own connections to this node's own identity,
# which may not be on the allow list. So a 403 or a connection failure here cannot be told from a real fault: it is
# PENDING-OWNER with the exact browser check, never PASS. Only a 200 HTML page plus a 401 is a PASS; other codes FAIL.
hostname="${host%:*}"
real_code() { tiy_real_code "$origin" "$hostname" "$PORT" "$ts_ip" "$1" "$2"; }   # prints the code; its status is curl's
if [ -z "$ts_ip" ] || [ -z "$hostname" ]; then
  pend "real end-to-end: no tailnet address or name here. In a browser on an approved device open $origin/ and expect the sign-in page, then a signed-out $origin/api/documents must show 401."
else
  rc1="$(real_code / "$tmp/real-root.html")"; r1=$?
  rc2="$(real_code /api/documents "$tmp/real-api.out")"; r2=$?
  if [ "$r1" = 0 ] && [ "$rc1" = 200 ] && grep -qiE '<!doctype html|<html' "$tmp/real-root.html" && [ "$r2" = 0 ] && [ "$rc2" = 401 ]; then
    ok "real end-to-end through $origin from this host: GET / is 200 HTML, signed-out /api/documents is 401"
  elif [ "$r1" != 0 ] || [ "$rc1" = 403 ] || [ "$r2" != 0 ] || [ "$rc2" = 403 ]; then
    pend "real end-to-end through $origin could not be confirmed from this host (/ gave ${rc1:-none}, /api/documents gave ${rc2:-none}; curl exits $r1/$r2; a 403 usually means this host's own tailnet identity is not on the allow list). Do it in a browser on an approved device: open $origin/ and expect the sign-in page (not 'Forbidden'), and the page must show the sign-in form."
  else
    bad "real end-to-end through $origin: GET / gave $rc1 (wanted 200 HTML), /api/documents gave $rc2 (wanted 401)"
  fi
fi
sv="$(tiy_status_verdict "$origin" "$SOCKET" "$tmp/status.json")"; src=$?
case "$sv" in
  PASS*) ok "the tailnet URL answers /api/status (the exempt route) from this host: ${sv#PASS }" ;;
  PENDING*) ok "local socket health check: GET /api/status as root with Host localhost and no X-Forwarded-Host gave 200 with the expected JSON"
    pend "identity denial expected over serve (this host's tailnet identity is not on the login allowlist). In a browser or phone signed in to an approved tailnet identity, open $origin/ and expect the sign-in page, not 'Forbidden'." ;;
  *) bad "/api/status: ${sv#FAIL } (exit $src)" ;;
esac

section "g. No tunnels"
pgrep -x cloudflared >/dev/null && bad "a cloudflared process is running" || ok "no cloudflared process"
systemctl list-units --all --no-legend 2>/dev/null | grep -qi cloudflared && bad "a cloudflared service exists" || ok "no cloudflared service"
docker ps --format '{{.Image}}' 2>/dev/null | grep -qiE 'cloudflared|tailscale/tailscale' && bad "a tunnel or tailscale container is running" || ok "no tunnel or tailscale container"
tailscale funnel status 2>/dev/null | grep -qi "funnel on" && bad "tailscale funnel is on for something on this host" || ok "tailscale funnel is off everywhere on this host"

section "h. Owner-only checks (the installer cannot do these; each is PENDING-OWNER until you do it, never PASS)"
pend "ACL: the policy from deploy/tailscale-acl-snippet.json (with its deny tests) is saved in the Tailscale admin console. Nothing on this host can read the ACL."
pend "ACL: from a device that is NOT approved, a connection to $host:${PORTS// /, } must time out or be refused. Test: curl -sk --max-time 8 $origin/ ; expect curl exit 28 or 7 and no page, for every port in: $PORTS."
pend "ACL: the owner's login on a third, unapproved device is refused too (the ACL, not the login allowlist, must be what stops it). Same test from that device."
fi

printf '\nRESULT: %s (%d passed, %d failed, %d PENDING-OWNER, stage %s)\n' "$([ "$fail" = 0 ] && echo PASS || echo FAIL)" "$pass" "$fail" "$pending" "$stage"
[ "$pending" = 0 ] || echo "Automated checks only. PENDING-OWNER items are NOT passes: do them and record the outcome yourself."
[ "$fail" = 0 ]

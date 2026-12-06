#!/bin/bash
# Read-only verification of the private deployment. Run by the admin with sudo. It changes nothing.
#   sudo deploy/verify-readiness.sh [--production|--staging] [--agent-user NAME] [--report FILE]
#   deploy/verify-readiness.sh --dry-run          # lists what it checks, needs no privileges
# Prints PASS/FAIL lines and a RESULT. The output is sanitized: no record data, no secrets, no document names. It only
# ever asks for HTTP status codes, counts and settings, so it is safe to save and share. The agent-side half runs as the
# development account through `sudo -u`, using deploy/check-isolation.sh.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"
mode=production agent_user=agent report="" dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --production) mode=production ;; --staging) mode=staging ;; --dry-run) dry=1 ;;
    --agent-user) agent_user="${2:?}"; shift ;; --report) report="${2:?}"; shift ;;
    -h|--help) sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
tiy_configure "$mode"

if [ "$dry" = 1 ]; then
  cat <<LIST
DRY RUN: would check ($mode, root $ROOT, port $PORT):
 a. development account isolation: files, socket, docker, sudo, groups, tailnet port, tailscale operator (check-isolation.sh as $agent_user)
 b. containers app and reader: NetworkMode none, read-only rootfs, cap_drop ALL, no-new-privileges, no published ports, not privileged
 c. outbound denial from inside each container: TCP 1.1.1.1:443, DNS, UDP, abstract and unix tricks, only the lo interface
 d. tailscale: port $PORT mapped to $SOCKET, funnel off, prior mappings unchanged versus $SERVE_BEFORE
 e. inbound: no new non-loopback listeners versus $SS_BEFORE, host LAN addresses refuse port $PORT
 f. app: sign-in required, tailnet URL reachable from here, development account blocked, wrong Host refused over the socket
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
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

echo "This Is You readiness check: mode=$mode root=$ROOT port=$PORT at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
origin="$(sed -n 's/^TIY_PUBLIC_ORIGIN=//p' "$ENVFILE" 2>/dev/null | head -n1)"
host="${origin#https://}"
ts_ip="$(tailscale ip -4 2>/dev/null | head -n1)"

section "a. Development account isolation ($agent_user)"
if id -u "$agent_user" >/dev/null 2>&1; then
  # The script is fed on stdin, so the account never needs to read this repository.
  out="$(sudo -u "$agent_user" env TIY_TS_IP="$ts_ip" TIY_PORTS="$TIY_PROD_PORT $TIY_STAGING_PORT" TIY_STAGING_ROOT="$TIY_STAGING_ROOT" HOME="$(getent passwd "$agent_user" | cut -d: -f6)" \
    bash -s -- "$TIY_PROD_ROOT" "$PARENT/backup-drive" <"$HERE/check-isolation.sh" 2>&1)"; rc=$?
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL|NOTE)' | sed 's/^/  /'
  check "check-isolation.sh passes as $agent_user" "$rc"
else
  bad "no account named $agent_user to test"
fi
agent_http="$(sudo -u "$agent_user" curl -sk --max-time 4 -o /dev/null -w '%{http_code}' "https://$host/api/status" 2>/dev/null)"
[ "${agent_http:-000}" = 000 ] && ok "$agent_user cannot reach the app over the tailnet URL" || bad "$agent_user got HTTP $agent_http from the tailnet URL"

section "b. Containers: kernel-enforced settings"
for svc in app reader; do
  cid="$(dc ps -q "$svc" 2>/dev/null | head -n1)"
  if [ -z "$cid" ]; then bad "$svc is not running"; continue; fi
  res="$(docker inspect "$cid" | python3 -I -c '
import json, sys
c = json.load(sys.stdin)[0]; h = c["HostConfig"]
checks = {
 "NetworkMode none": h["NetworkMode"] == "none",
 "read-only root filesystem": h["ReadonlyRootfs"] is True,
 "cap_drop ALL": "ALL" in (h.get("CapDrop") or []),
 "no-new-privileges": any(o.startswith("no-new-privileges") for o in (h.get("SecurityOpt") or [])),
 "no published ports": not (h.get("PortBindings") or {}) and all(not v for v in (c["NetworkSettings"].get("Ports") or {}).values()),
 "not privileged": h.get("Privileged") is False,
 "no Docker socket mounted": not any("docker.sock" in m.get("Source", "") for m in c.get("Mounts", [])),
 "no added capabilities": not (h.get("CapAdd") or []),
 "not the host PID or IPC namespace": h.get("PidMode") != "host" and h.get("IpcMode") != "host",
}
for k, v in checks.items(): print(("PASS " if v else "FAIL ") + k)
')"
  while IFS= read -r line; do
    case "$line" in PASS*) ok "$svc: ${line#PASS }" ;; FAIL*) bad "$svc: ${line#FAIL }" ;; esac
  done <<<"$res"
done
services="$(dc config --services 2>/dev/null | sort | tr '\n' ' ')"
[ "$services" = "app reader " ] && ok "the project has only the app and reader services" || bad "unexpected services: $services"

section "c. Outbound traffic actually denied, from inside each container"
probe='
import socket
def blocked(f):
    try: f()
    except OSError: return True
    return False
def tcp(): s = socket.socket(); s.settimeout(3); s.connect(("1.1.1.1", 443))
def udp(): s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.connect(("1.1.1.1", 53)); s.send(b"x"); s.recv(10)
def dns(): socket.getaddrinfo("example.com", 443)
def dns_ip6(): s = socket.socket(socket.AF_INET6); s.settimeout(3); s.connect(("2606:4700:4700::1111", 443))
def abstract():
    s = socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(b"\0tiy-probe")
def host_docker(): s = socket.socket(socket.AF_UNIX); s.connect("/var/run/docker.sock")
def host_tailscale(): s = socket.socket(socket.AF_UNIX); s.connect("/var/run/tailscale/tailscaled.sock")
def host_gateway(): s = socket.socket(); s.settimeout(3); s.connect(("172.17.0.1", 80))
for name, f in [("TCP to 1.1.1.1:443", tcp), ("UDP to 1.1.1.1:53", udp), ("DNS lookup", dns), ("IPv6 TCP", dns_ip6),
                ("abstract unix socket", abstract), ("host Docker socket", host_docker), ("host Tailscale socket", host_tailscale), ("Docker bridge gateway", host_gateway)]:
    print(("PASS " if blocked(f) else "FAIL ") + name + " is refused")
names = [l.split(":")[0].strip() for l in open("/proc/net/dev").read().splitlines()[2:]]
print(("PASS " if names == ["lo"] else "FAIL ") + "the only network interface is lo (" + ",".join(names) + ")")
'
for svc in app reader; do
  cid="$(dc ps -q "$svc" 2>/dev/null | head -n1)"; [ -n "$cid" ] || { bad "$svc: not running, cannot probe"; continue; }
  # Same probe through docker exec and, for the app, through compose exec.
  res="$(printf '%s' "$probe" | docker exec -i "$cid" python -I - 2>&1)"
  [ -n "$res" ] || res="FAIL probe produced no output"
  while IFS= read -r line; do
    case "$line" in PASS*) ok "$svc: ${line#PASS }" ;; FAIL*) bad "$svc: ${line#FAIL }" ;; *) bad "$svc: probe error (see logs)" ;; esac
  done <<<"$res"
done
res="$(printf '%s' "$probe" | dc exec -T app python -I - 2>&1 | grep -c '^FAIL')"
[ "$res" = 0 ] && ok "app: the same probe through docker compose exec shows no leak" || bad "app: compose exec probe found $res leak(s)"

section "d. Tailscale: allocation, funnel, other mappings"
tailscale serve status --json >"$tmp/serve-now.json" 2>/dev/null || echo '{}' >"$tmp/serve-now.json"
[ "$(tiy_port_state "$tmp/serve-now.json" "$PORT" "$SOCKET")" = ours ] && ok "port $PORT serves only the app's socket" || bad "port $PORT is not mapped to $SOCKET"
[ "$(tiy_funnel_state "$tmp/serve-now.json" "$PORT")" = off ] && ok "funnel is off for port $PORT (serve config)" || bad "funnel is ON for port $PORT"
if tailscale funnel status 2>/dev/null | grep -E "(:|\s)$PORT\b" | grep -qi "funnel on"; then bad "tailscale funnel status lists port $PORT as public"; else ok "tailscale funnel status does not list port $PORT as public"; fi
if [ -r "$SERVE_BEFORE" ]; then
  diffs="$(tiy_serve_unchanged "$SERVE_BEFORE" "$tmp/serve-now.json" "$TIY_PROD_PORT" "$TIY_STAGING_PORT")"; rc=$?
  check "every mapping that existed before the install is unchanged" "$rc" "$(printf '%s' "$diffs" | tr '\n' ';')"
else
  bad "no pre-install snapshot at $SERVE_BEFORE, so unchanged mappings cannot be proven"
fi

section "e. Inbound exposure"
ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u >"$tmp/ss-now"
if [ -r "$SS_BEFORE" ]; then
  comm -13 <(sort -u "$SS_BEFORE") "$tmp/ss-now" >"$tmp/ss-new"
  # New listeners on the tailscale address for our own ports are expected. New loopback ones are other local processes.
  unexpected="$(grep -vE '^(127\.|\[::1\]|::1)' "$tmp/ss-new" | grep -vE "^${ts_ip//./\\.}%tailscale0:($TIY_PROD_PORT|$TIY_STAGING_PORT)$" | grep -vE "^\[?fd7a:[0-9a-f:]+\]?(%tailscale0)?:($TIY_PROD_PORT|$TIY_STAGING_PORT)$" | wc -l)"
  [ "$unexpected" = 0 ] && ok "no new listener on any non-tailscale, non-loopback address" || bad "$unexpected new listener(s) on other addresses: $(grep -vE '^(127\.|\[::1\]|::1)' "$tmp/ss-new" | tr '\n' ' ')"
  note "$(grep -cE '^(127\.|\[::1\]|::1)' "$tmp/ss-new") new loopback listener(s) since the baseline (other local processes, not ours)"
else
  bad "no listening-socket baseline at $SS_BEFORE"
fi
grep -E ":($TIY_PROD_PORT|$TIY_STAGING_PORT)$" "$tmp/ss-now" | grep -vE "%tailscale0:|^\[?fd7a:" >"$tmp/ss-ours" || true
[ -s "$tmp/ss-ours" ] && bad "port $PORT is listening on a non-tailscale address: $(tr '\n' ' ' <"$tmp/ss-ours")" || ok "ports $TIY_PROD_PORT and $TIY_STAGING_PORT listen only on the tailscale address, if at all"
lan="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2, $4}' | grep -vE '^(tailscale0|docker|br-|veth)' | awk '{print $2}' | cut -d/ -f1)"
for addr in $lan; do
  for p in "$TIY_PROD_PORT" "$TIY_STAGING_PORT"; do
    if timeout 3 bash -c "exec 3<>/dev/tcp/$addr/$p" 2>/dev/null; then bad "host address $addr answers on port $p"; else ok "host address $addr refuses port $p"; fi
  done
done
[ -n "$lan" ] || note "no LAN address found to test"
note "also run from another LAN device: nmap -p $TIY_PROD_PORT,$TIY_STAGING_PORT <this machine's LAN address> (expect closed or filtered)"

section "f. The app"
if [ -S "$SOCKET" ]; then
  code() { curl -s --max-time 6 -o /dev/null -w '%{http_code}' --unix-socket "$SOCKET" "$@"; }
  c1="$(code -H "Host: $host" http://app/api/documents)"
  case "$c1" in 401|403) ok "sign-in required: the archive refuses an unauthenticated request ($c1)" ;; *) bad "unauthenticated request got $c1, wanted 401 or 403" ;; esac
  c2="$(code -H "Host: evil.example" http://app/api/documents)"
  case "$c2" in 400|403|404|421) ok "a wrong Host header over the socket is refused ($c2)" ;; *) bad "a wrong Host header got $c2, wanted a refusal" ;; esac
  c3="$(code -H "Host: $host" -H "Tailscale-User-Login: intruder@example.invalid" http://app/api/status)"
  case "$c3" in 2*) bad "a login that is not on the allow list got $c3 from /api/status" ;; *) ok "a login not on the allow list is refused ($c3)" ;; esac
else
  bad "no socket at $SOCKET"
fi
tcode="$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "$origin/api/status" 2>/dev/null)"
case "${tcode:-000}" in 000) bad "the tailnet URL did not answer from this host (as root)" ;; *) ok "the tailnet URL answers from this host, as root (HTTP $tcode)" ;; esac
note "from macbook-air-2 or iphone193: open $origin and sign in. From any other device the connection must fail."

section "g. No tunnels"
pgrep -x cloudflared >/dev/null && bad "a cloudflared process is running" || ok "no cloudflared process"
systemctl list-units --all --no-legend 2>/dev/null | grep -qi cloudflared && bad "a cloudflared service exists" || ok "no cloudflared service"
docker ps --format '{{.Image}}' 2>/dev/null | grep -qiE 'cloudflared|tailscale/tailscale' && bad "a tunnel or tailscale container is running" || ok "no tunnel or tailscale container"
tailscale funnel status 2>/dev/null | grep -qi "funnel on" && bad "tailscale funnel is on for something on this host" || ok "tailscale funnel is off everywhere on this host"

printf '\nRESULT: %s (%d passed, %d failed)\n' "$([ "$fail" = 0 ] && echo PASS || echo FAIL)" "$pass" "$fail"
[ "$fail" = 0 ]

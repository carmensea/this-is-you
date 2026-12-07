#!/bin/bash
# Read-only verification of the private deployment. Run by the admin with sudo. It changes nothing.
#   sudo deploy/verify-readiness.sh [--production|--staging] [--agent-user NAME] [--report FILE] [--stage pre|post|all]
# The installer runs "pre" before it publishes (local isolation, containers, outbound denial) and "post" afterwards.
#   deploy/verify-readiness.sh --dry-run          # lists what it checks, needs no privileges
# Prints PASS/FAIL lines and a RESULT. The output is sanitized: no record data, no secrets, no document names. It only
# ever asks for HTTP status codes, counts and settings, so it is safe to save and share. The agent-side half runs as the
# development account through `sudo -u`, using deploy/check-isolation.sh.
# Anything only the owner's Tailscale ACL (or an unmounted backup drive) decides is PENDING-OWNER with the exact check to do:
# never PASS, and never FAIL. Environment: TIY_ROOT, TIY_BACKUP_PARENT, TIY_TS_HOSTNAME select the deployment (the installer sets them),
# TIY_MAIN_SERVE_BEFORE is the installer's snapshot of the host node's serve config (compared when set).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"
mode=production agent_user=agent report="" dry=0 stage=all
while [ $# -gt 0 ]; do
  case "$1" in
    --production) mode=production ;; --staging) mode=staging ;; --dry-run) dry=1 ;;
    --agent-user) agent_user="${2:?}"; shift ;;
    --stage) stage="${2:?}"; shift ;; --report) report="${2:?}"; shift ;;
    -h|--help) sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
case "$stage" in pre|post|all) ;; *) echo "--stage must be pre, post or all" >&2; exit 2 ;; esac
tiy_configure "$mode"
want_pre=0; want_post=0
[ "$stage" != post ] && want_pre=1
[ "$stage" != pre ] && want_post=1

if [ "$dry" = 1 ]; then
  cat <<LIST
DRY RUN: would check ($mode, root $ROOT, node $TS_HOST, unit $TS_UNIT):
 a. development account isolation: files (including $TS_DIR), the app socket, the node's own control socket, docker, sudo, groups, tailscale operator (check-isolation.sh as $agent_user)
 a3. the node's directory is root-only (0700, owned by root) and its control socket is not reachable by $agent_user
 b. containers app and reader: NetworkMode none, read-only rootfs, cap_drop ALL, no-new-privileges, no published ports, not privileged
 c. outbound denial from inside each container: TCP 1.1.1.1:443, DNS, UDP, abstract and unix tricks, only the lo interface
 d. the node's own tailscaled: unit active and enabled, hardening lines (NoNewPrivileges, ProtectHome, PrivateTmp, ProtectSystem=strict), userspace networking (no tun device), runs with --no-logs-no-support, joined with tag $TIY_TAG, serve = exactly one mapping $TS_HOST:443 -> $SOCKET (HTTPS, no foreground), funnel off for the node,
    the host's main node serve config unchanged versus the installer's snapshot (TIY_MAIN_SERVE_BEFORE, when given)
 e. inbound: no new non-loopback listeners versus $SS_BEFORE, the node's UDP port is listening
 f. app: direct socket probes shaped like tailscaled (Host localhost, X-Forwarded-Host WITHOUT a port, X-Forwarded-Proto, login): GET / 200 HTML, signed-out 401; missing/wrong/wrong-port X-Forwarded-Host, wrong Host, disallowed or missing login 403.
    Then a real probe through https://$TS_HOST.<tailnet>.ts.net as root (/ 200 HTML, /api/documents 401): PASS only if both match, PENDING-OWNER (browser check) if it cannot connect or gets 403 (the ACL decides), FAIL for any other answer.
    /api/status over the URL: 200 with the expected JSON is PASS; no answer or 403 is accepted only with a 200 local socket health check and leaves the browser check PENDING-OWNER; 502 or a malformed 200 FAIL
 g. no Cloudflare tunnel, no tailscale container, funnel off on the node
 h. $agent_user cannot reach the archive over the tailnet URL: PASS when blocked, PENDING-OWNER (with the ACL step) when it gets any answer, never FAIL. Owner-only ACL checks from other devices are PENDING-OWNER, never PASS
 i. Samba (deploy/check-samba.sh --archive-root $ROOT --backup-parent $PARENT): its PASS/FAIL lines are included; PENDING-OWNER if the script is missing or cannot run
 j. backups: production with no drive mounted is PENDING-OWNER (never PASS, never FAIL); with a drive the timer must be enabled
 (stage: $stage. pre = a a3 b c, post = d e f g h i j)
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

echo "This Is You readiness check: mode=$mode root=$ROOT node=$TS_HOST at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
origin="$(sed -n 's/^TIY_PUBLIC_ORIGIN=//p' "$ENVFILE" 2>/dev/null | head -n1)"
host="${origin#https://}"
ts_ip=""
if [ -S "$TS_SOCK" ] && tsc status --json >"$tmp/ts-status.json" 2>/dev/null; then ts_ip="$(tiy_status_ip4 "$tmp/ts-status.json" 2>/dev/null)"; fi
# The configured root and drive are checked, plus the other deployment's default root.
if [ "$mode" = production ]; then other_root="$TIY_STAGING_ROOT"; else other_root="$TIY_PROD_ROOT"; fi
login="$(sed -n 's/^TIY_ALLOWED_LOGINS=//p' "$ENVFILE" 2>/dev/null | head -n1 | cut -d, -f1)"

if [ "$want_pre" = 1 ]; then
section "a. Development account isolation ($agent_user)"
if id -u "$agent_user" >/dev/null 2>&1; then
  # The script is fed on stdin, so the account never needs to read this repository.
  out="$(sudo -u "$agent_user" env TIY_TS_SOCK="$TS_SOCK" TIY_STAGING_ROOT="$other_root" HOME="$(getent passwd "$agent_user" | cut -d: -f6)" \
    bash -s -- "$ROOT" "$DRIVE" <"$HERE/check-isolation.sh" 2>&1)"; rc=$?
  printf '%s\n' "$out" | grep -E '^(PASS|FAIL|NOTE)' | sed 's/^/  /'
  check "check-isolation.sh passes as $agent_user" "$rc"
else
  bad "no account named $agent_user to test"
fi
fi
if [ "$want_pre" = 1 ]; then
section "a3. The node's own files"
read -r tu tm < <(stat -c '%u %a' "$TS_DIR" 2>/dev/null || echo "x x")
[ "$tu" = 0 ] && [ "$tm" = 700 ] && ok "$TS_DIR is owned by root with mode 0700" || bad "$TS_DIR is not root-owned mode 0700 (owner $tu, mode $tm)"
if [ -e "$TS_STATE" ]; then read -r tu tm < <(stat -c '%u %a' "$TS_STATE"); [ "$tu" = 0 ] && [ "$tm" = 700 ] && ok "$TS_STATE is owned by root with mode 0700" || bad "$TS_STATE is not root-owned mode 0700 (owner $tu, mode $tm)"; fi
if id -u "$agent_user" >/dev/null 2>&1; then
  if sudo -u "$agent_user" test -r "$TS_DIR/tailscaled.sock" 2>/dev/null || sudo -u "$agent_user" python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(sys.argv[1])' "$TS_SOCK" 2>/dev/null; then bad "$agent_user can reach the node's control socket"; else ok "$agent_user cannot reach the node's control socket"; fi
  if sudo -u "$agent_user" ls "$TS_STATE" >/dev/null 2>&1 || sudo -u "$agent_user" test -r "$TS_STATE/tailscaled.state" 2>/dev/null; then bad "$agent_user can read the node's state"; else ok "$agent_user cannot read the node's state"; fi
fi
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
section "d. This deployment's own Tailscale node ($TS_HOST)"
unit="$TS_UNIT.service"
systemctl is-active --quiet "$unit" && ok "$unit is active" || bad "$unit is not active"
systemctl is-enabled --quiet "$unit" && ok "$unit is enabled at boot" || bad "$unit is not enabled"
for want in NoNewPrivileges=yes ProtectHome=yes PrivateTmp=yes ProtectSystem=strict; do
  got="$(systemctl show -p "${want%%=*}" "$unit" 2>/dev/null)"
  [ "$got" = "$want" ] && ok "$unit hardening: $want" || bad "$unit hardening: wanted $want, got '${got:-nothing}'"
done
execs="$(systemctl show -p ExecStart "$unit" 2>/dev/null)"
case "$execs" in *--tun=userspace-networking*) ok "$unit runs in userspace networking (no host interface)" ;; *) bad "$unit does not run with --tun=userspace-networking" ;; esac
case "$execs" in *--no-logs-no-support*) ok "$unit runs with --no-logs-no-support" ;; *) bad "$unit does not run with --no-logs-no-support" ;; esac
case "$execs" in *"--socket=$TS_SOCK"*) ok "$unit uses its own control socket $TS_SOCK" ;; *) bad "$unit does not use $TS_SOCK" ;; esac
if [ -n "$TS_UDP" ]; then
  if ss -lunH 2>/dev/null | awk '{print $4}' | grep -qE ":$TS_UDP\$"; then ok "the node's UDP port $TS_UDP is listening"; else bad "nothing listens on the node's UDP port $TS_UDP"; fi
else bad "no UDP port recorded for this deployment"; fi
if [ -n "$ts_ip" ] && [ "$(tiy_status_state "$tmp/ts-status.json")" = Running ]; then ok "the node is Running (own tailnet address $ts_ip)"; else bad "the node is not Running (join it: sudo deploy/install-production.sh ...)"; fi
tiy_status_has_tag "$tmp/ts-status.json" "$TIY_TAG" && ok "the node carries $TIY_TAG" || bad "the node does not carry $TIY_TAG"
[ "$(tiy_status_field "$tmp/ts-status.json" 'd.get("TUN")' 2>/dev/null)" = False ] && ok "the node reports no tun device (userspace)" || bad "the node reports a tun device"
dnsname="$(tiy_status_dns "$tmp/ts-status.json" 2>/dev/null)"
[ "https://$dnsname" = "$origin" ] && ok "the configured origin $origin is the node's own name (port 443, no suffix)" || bad "the configured origin '$origin' is not the node's own name 'https://$dnsname'"
if ! { tsc serve status --json >"$tmp/serve-now.json" 2>/dev/null && tiy_serve_json_ok "$tmp/serve-now.json"; }; then
  bad "could not read this node's 'serve status --json', so the mapping and funnel checks cannot run"
else
  [ "$(tiy_single_mapping_state "$tmp/serve-now.json" "$SOCKET" "$host:443")" = ours ] && ok "the node serves exactly one mapping: $host:443 -> $SOCKET over HTTPS, no foreground override" || bad "the node's serve config is not exactly $host:443 -> $SOCKET"
  [ "$(tiy_funnel_any "$tmp/serve-now.json")" = off ] && ok "funnel is off (serve config)" || bad "funnel is ON for this node"
fi
if tsc funnel status 2>/dev/null | grep -qi "funnel on"; then bad "funnel status lists something as public on this node"; else ok "funnel status lists nothing public on this node"; fi
if [ -n "${TIY_MAIN_SERVE_BEFORE:-}" ] && [ -r "${TIY_MAIN_SERVE_BEFORE}" ]; then
  if tailscale serve status --json >"$tmp/main-now.json" 2>/dev/null && tiy_serve_equal "$TIY_MAIN_SERVE_BEFORE" "$tmp/main-now.json"; then ok "the host's main node serve config is unchanged since before the install"; else bad "the host's main node serve config differs from the installer's snapshot (or cannot be read)"; fi
else note "no snapshot of the host's main node serve config was given (TIY_MAIN_SERVE_BEFORE), so 'unchanged' is proven only by the installer run itself"; fi

section "e. Inbound exposure"
ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u >"$tmp/ss-now"
if [ -r "$SS_BEFORE" ]; then
  comm -13 <(sort -u "$SS_BEFORE") "$tmp/ss-now" >"$tmp/ss-new"
  # New loopback listeners are other local processes. The host's own tailnet interface belongs to the host node, not to us:
  # this node is userspace and opens no TCP listener at all.
  : >"$tmp/ss-loop"; : >"$tmp/ss-other"
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    if tiy_is_loopback_listener "$a"; then printf '%s\n' "$a" >>"$tmp/ss-loop"; else printf '%s\n' "$a" >>"$tmp/ss-other"; fi
  done <"$tmp/ss-new"
  grep -vE '%tailscale0:|^\[?fd7a:' "$tmp/ss-other" >"$tmp/ss-unexpected"
  unexpected="$(wc -l <"$tmp/ss-unexpected")"
  [ "$unexpected" = 0 ] && ok "no new TCP listener on any non-tailscale, non-loopback address" || bad "$unexpected new listener(s) on other addresses: $(tr '\n' ' ' <"$tmp/ss-unexpected")"
  note "$(wc -l <"$tmp/ss-loop") new loopback listener(s) since the baseline (other local processes, not ours)"
  # Name the owning process (name only) so the owner can see whether it is the node's tailscaled. ss -p needs root, which this script has.
  if [ -s "$tmp/ss-loop" ]; then
    ss -ltnpH 2>/dev/null >"$tmp/ss-procs" || true
    while IFS= read -r a; do
      pn="$(awk -v a="$a" '$4==a {print}' "$tmp/ss-procs" | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -n1)"
      note "new loopback listener $a is owned by process: ${pn:-unknown (not visible)}"
    done <"$tmp/ss-loop"
  fi
else
  bad "no listening-socket baseline at $SS_BEFORE"
fi
note "also run from another LAN device: nmap -sU -p $TS_UDP <this machine's LAN address> (UDP, expect open|filtered: that is the node's WireGuard port); nothing of ours listens on TCP"

section "f. The app"
# For a unix-socket backend, tailscaled sets Host: localhost and puts the real authority in X-Forwarded-Host (the bare
# hostname: the node serves port 443), plus X-Forwarded-Proto: https and Tailscale-User-Login. The direct socket probes
# imitate exactly that. Exact codes are required, and a curl failure is a FAIL.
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
  probe_code 403 "wrong X-Forwarded-Host is refused" -H "Host: localhost" -H "X-Forwarded-Host: evil.example" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "right X-Forwarded-Host with a port other than 443 is refused" -H "Host: localhost" -H "X-Forwarded-Host: $host:8450" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "Host other than localhost is refused" -H "Host: $host" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: $login" http://app/api/documents
  probe_code 403 "a login that is not on the allow list is refused" -H "Host: localhost" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" -H "Tailscale-User-Login: intruder@example.invalid" http://app/api/documents
  probe_code 403 "no identity header at all is refused" -H "Host: localhost" -H "X-Forwarded-Host: $host" -H "X-Forwarded-Proto: https" http://app/api/documents
fi
# The real path, through this node and the public URL, from this host as root. The connection goes through the host's main
# node, and the page needs an allowed identity, so the owner's ACL and login allowlist decide whether this host is let in. A
# refusal, a timeout or a 403 here cannot be told from a real fault and is PENDING-OWNER with the exact browser check, never
# PASS and never FAIL. Only a 200 HTML page plus a 401 is a PASS; any other answer (for example 502) is a FAIL.
real_code() { tiy_real_code "$origin" "$host" 443 "$ts_ip" "$1" "$2"; }   # prints the code; its status is curl's
if [ -z "$ts_ip" ] || [ -z "$host" ]; then
  pend "real end-to-end: no tailnet address or name for the node. In a browser on an approved device open $origin/ and expect the sign-in page, then a signed-out $origin/api/documents must show 401."
else
  rc1="$(real_code / "$tmp/real-root.html")"; r1=$?
  rc2="$(real_code /api/documents "$tmp/real-api.out")"; r2=$?
  html=0; grep -qiE '<!doctype html|<html' "$tmp/real-root.html" 2>/dev/null && html=1
  case "$(tiy_e2e_verdict "${rc1:-000}" "$r1" "${rc2:-000}" "$r2" "$html")" in
    PASS) ok "real end-to-end through $origin from this host: GET / is 200 HTML, signed-out /api/documents is 401" ;;
    PENDING-OWNER) pend "real end-to-end through $origin could not be confirmed from this host (/ gave ${rc1:-none}, /api/documents gave ${rc2:-none}; curl exits $r1/$r2; this depends on your ACL letting this host reach $TS_HOST and on this host's own identity being on the login allowlist). Do it in a browser on an approved device: open $origin/ and expect the sign-in page (not 'Forbidden'). Or from this host: curl -sk --resolve $host:443:$ts_ip $origin/api/status ; expect {\"status\":\"ok\",...}." ;;
    *) bad "real end-to-end through $origin: GET / gave $rc1 (wanted 200 HTML), /api/documents gave $rc2 (wanted 401)" ;;
  esac
fi
sv="$(tiy_status_verdict "$origin" "$SOCKET" "$tmp/status.json" "$ts_ip")"; src=$?
case "$sv" in
  PASS*) ok "the tailnet URL answers /api/status (the exempt route) from this host: ${sv#PASS }" ;;
  PENDING*) ok "local socket health check: GET /api/status as root with Host localhost and no X-Forwarded-Host gave 200 with the expected JSON"
    pend "/api/status over $origin was not answered with 200 from this host (${sv#PENDING }). In a browser or phone signed in to an approved tailnet identity, open $origin/ and expect the sign-in page, not 'Forbidden'." ;;
  *) bad "/api/status: ${sv#FAIL } (exit $src)" ;;
esac

section "g. No tunnels"
pgrep -x cloudflared >/dev/null && bad "a cloudflared process is running" || ok "no cloudflared process"
systemctl list-units --all --no-legend 2>/dev/null | grep -qi cloudflared && bad "a cloudflared service exists" || ok "no cloudflared service"
docker ps --format '{{.Image}}' 2>/dev/null | grep -qiE 'cloudflared|tailscale/tailscale' && bad "a tunnel or tailscale container is running" || ok "no tunnel or tailscale container"

section "h. What the owner's ACL decides (PENDING-OWNER when it cannot be proven from here, never FAIL)"
if id -u "$agent_user" >/dev/null 2>&1; then
  agent_http="$(sudo -u "$agent_user" curl -sk --max-time 4 -o /dev/null -w '%{http_code}' "$origin/api/status" 2>/dev/null)"
  case "$(tiy_agent_tailnet_verdict "${agent_http:-000}")" in
    PASS) ok "$agent_user cannot reach the archive over the tailnet URL (no answer)" ;;
    *) pend "$agent_user got HTTP $agent_http from $origin: the host's own tailnet identity can reach the archive, so the ACL (docs/tailscale-acl.md) is not applied yet or allows this host. Apply it, then run: sudo -u $agent_user curl -sk --max-time 8 $origin/api/status ; expect no answer (curl exit 28 or 7)." ;;
  esac
else pend "no account $agent_user to test the tailnet URL as"; fi
pend "ACL: the policy from docs/tailscale-acl.md (with its tests) is saved in the Tailscale admin console. Nothing on this host can read the ACL."
pend "ACL: from a device that is NOT approved, $host must time out or be refused. Test: curl -sk --max-time 8 $origin/ ; expect curl exit 28 or 7 and no page."
pend "ACL: the owner's login on a third, unapproved device is refused too (the ACL, not the login allowlist, must be what stops it). Same test from that device."

section "i. Samba (deploy/check-samba.sh)"
samba_args=(--archive-root "$ROOT" --backup-parent "$PARENT")
[ "$mode" = production ] && samba_args+=(--staging-root "$other_root")
if [ -f "$HERE/check-samba.sh" ]; then
  samba_out="$(bash "$HERE/check-samba.sh" "${samba_args[@]}" 2>&1)"; samba_rc=$?
  nfail=0
  while IFS= read -r line; do
    case "$line" in PASS*) ok "samba: ${line#PASS }" ;; FAIL*) bad "samba: ${line#FAIL }"; nfail=$((nfail+1)) ;; NOTE*) note "samba: ${line#NOTE }" ;; PENDING-OWNER*) pend "samba: ${line#PENDING-OWNER }" ;; esac
  done <<<"$samba_out"
  if [ "$samba_rc" != 0 ] && [ "$nfail" = 0 ]; then pend "check-samba.sh exited $samba_rc without a FAIL line, so it did not complete. Run it yourself: sudo deploy/check-samba.sh ${samba_args[*]}"; fi
else pend "deploy/check-samba.sh is not present in this checkout. Run it when it is: sudo deploy/check-samba.sh ${samba_args[*]}"; fi

section "j. Backups"
drive_up=0; mountpoint -q "$DRIVE" 2>/dev/null && drive_up=1
timer_on=0; systemctl is-enabled --quiet "$UNIT.timer" 2>/dev/null && timer_on=1
case "$(tiy_backup_verdict "$mode" "$drive_up" "$timer_on")" in
  PASS) ok "the backup drive is mounted at $DRIVE and $UNIT.timer is enabled" ;;
  FAIL) bad "the backup drive is mounted but $UNIT.timer is not enabled (run the installer again)" ;;
  PENDING-OWNER) pend "BACKUPS ARE OFF: no drive is mounted at $DRIVE, so $UNIT.timer is not enabled. Mount the backup drive there and run the installer again; then check: systemctl list-timers $UNIT.timer" ;;
  *) note "staging: the backup timer is not enabled by design; test-restore.sh makes its own backup" ;;
esac
fi

printf '\nRESULT: %s (%d passed, %d failed, %d PENDING-OWNER, stage %s)\n' "$([ "$fail" = 0 ] && echo PASS || echo FAIL)" "$pass" "$fail" "$pending" "$stage"
[ "$pending" = 0 ] || echo "Automated checks only. PENDING-OWNER items are NOT passes: do them and record the outcome yourself."
[ "$fail" = 0 ]

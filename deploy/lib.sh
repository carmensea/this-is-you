#!/bin/bash
# Shared names and helpers, sourced by install-production.sh, verify-readiness.sh and test-restore.sh. Not run directly.
# Everything that differs between production and the staging copy lives in tiy_configure, and nowhere else.
# Design: each deployment runs its OWN tailscaled (userspace networking, its own node and hostname) and publishes the app
# on that node at https://HOSTNAME.TAILNET.ts.net (port 443). The host's main Tailscale node is never modified.

TIY_PROD_ROOT=/srv/this-is-you
TIY_STAGING_ROOT=/srv/this-is-you-staging
TIY_PROD_TS_HOST=archive
TIY_STAGING_TS_HOST=archive-staging
TIY_HOST_UDP_PORT=41641   # the host's main node; never reused
TIY_TAG=tag:archive

# tiy_canon PATH: prints the canonical absolute form (no ".", "..", doubled or trailing slashes, symlinks resolved, the
# path need not exist). Fails for a relative or empty path.
tiy_canon() {
  case "${1:-}" in /*) ;; *) return 1 ;; esac
  realpath -m -- "$1"
}

# tiy_disjoint A B: succeeds only if both are canonical absolute paths and neither equals or contains the other.
tiy_disjoint() {
  local a b
  a="$(tiy_canon "$1")" && b="$(tiy_canon "$2")" || return 1
  [ "$a" = "$1" ] && [ "$b" = "$2" ] || return 1
  case "$a/" in "$b"/*) return 1 ;; esac
  case "$b/" in "$a"/*) return 1 ;; esac
  return 0
}

# tiy_verify_ancestors DIR OK_UID [CEILING]: succeeds only if every existing ancestor of DIR (and DIR itself, if it exists) is a real
# directory (no symlink), owned by root or OK_UID, and not writable by group or others (checking stops below CEILING, for tests). Prints each problem. A parent
# that others can write lets them swap DIR's entry, so the root-run backup unit would follow their substitute.
tiy_verify_ancestors() {
  local p="$1" ok_uid="$2" ceiling="${3:-}" u m bad=0
  while [ ! -e "$p" ] && [ ! -L "$p" ] && [ "$p" != / ]; do p="$(dirname "$p")"; done
  while :; do
    [ -n "$ceiling" ] && [ "$p" = "$ceiling" ] && break
    if [ -L "$p" ] || [ ! -d "$p" ]; then echo "not a real directory: $p" >&2; bad=1; fi
    read -r u m < <(stat -c '%u %a' "$p")
    if [ "$u" != 0 ] && [ "$u" != "$ok_uid" ]; then echo "owned by uid $u: $p" >&2; bad=1; fi
    if [ $(( 8#$m & 8#022 )) != 0 ]; then echo "writable by group or others (mode $m): $p" >&2; bad=1; fi
    [ "$p" = / ] && break
    p="$(dirname "$p")"
  done
  return "$bad"
}

# tiy_hostname_valid NAME: a single DNS label (lower-case letters, digits, hyphens; not starting or ending with a hyphen).
tiy_hostname_valid() {
  [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

# tiy_configure production|staging
tiy_configure() {
  MODE="$1"
  local def_host
  case "$MODE" in
    production)
      ROOT="${TIY_ROOT:-$TIY_PROD_ROOT}"; PROJECT=this-is-you; def_host="$TIY_PROD_TS_HOST"
      PARENT="${TIY_BACKUP_PARENT:-/mnt/this-is-you}" ;;
    staging)
      ROOT="${TIY_ROOT:-$TIY_STAGING_ROOT}"; PROJECT=this-is-you-staging; def_host="$TIY_STAGING_TS_HOST"
      PARENT="${TIY_BACKUP_PARENT:-$ROOT/backups}" ;;
    *) echo "unknown mode: $MODE" >&2; return 1 ;;
  esac
  TS_HOST="${TIY_TS_HOSTNAME:-$def_host}"
  tiy_hostname_valid "$TS_HOST" || { echo "tailscale hostname must be one DNS label (a-z, 0-9, hyphen), got: $TS_HOST" >&2; return 1; }
  # Destinations must already be canonical and the two deployments must not overlap (a "/srv/this-is-you/." or a symlink
  # would otherwise make staging write into production).
  local c
  for c in "$ROOT" "$PARENT"; do
    [ "$(tiy_canon "$c" 2>/dev/null)" = "$c" ] || { echo "path must be absolute and canonical (no ., .., //, trailing slash or symlink), got: $c" >&2; return 1; }
  done
  if [ "$MODE" = staging ]; then
    tiy_disjoint "$ROOT" "$TIY_PROD_ROOT" && tiy_disjoint "$ROOT" /mnt/this-is-you && tiy_disjoint "$PARENT" "$TIY_PROD_ROOT" \
      && tiy_disjoint "$PARENT" /mnt/this-is-you || { echo "staging paths must be disjoint from the production root and backup parent" >&2; return 1; }
  else
    tiy_disjoint "$ROOT" "$TIY_STAGING_ROOT" && tiy_disjoint "$PARENT" "$TIY_STAGING_ROOT" && tiy_disjoint "$ROOT" "$PARENT" \
      || { echo "production root and backup parent must be disjoint from each other and from the staging root" >&2; return 1; }
  fi
  DATA="$ROOT/data"; RUN="$ROOT/run"; SECRETS="$ROOT/secrets"; REPORTS="$ROOT/reports"
  ENVFILE="$ROOT/compose.env"; RELEASE="$ROOT/release/current"; SOCKET="$RUN/app.sock"
  DRIVE="$PARENT/backup-drive"; UNIT="$PROJECT-backup"
  SS_BEFORE="$SECRETS/ss-before.txt"
  # This deployment's own Tailscale node: state, socket and unit all live under the root, root-only.
  TS_DIR="$ROOT/tailscale"; TS_SOCK="$TS_DIR/tailscaled.sock"; TS_STATE="$TS_DIR/state"; TS_UNIT="tiy-tailscaled-$PROJECT"
  TS_UDP="${TIY_TS_UDP_PORT:-}"
  if [ -z "$TS_UDP" ] && [ -f "$TIY_DEPLOY_D/$PROJECT" ]; then TS_UDP="$(tiy_record_get "$TIY_DEPLOY_D/$PROJECT" ts_udp_port 2>/dev/null || true)"; fi
  # Legacy design only (see --retire-legacy-host-mapping): the shared firewall table and its unit.
  NFT_FILE="${TIY_NFT_FILE:-/etc/tiy/tiy.nft}"; NFT_UNIT=tiy-nft.service
}

# The three paths below can be redirected (TIY_DEPLOY_D, TIY_NFT_FILE, TIY_SYSTEMD_DIR) so the helper tests and --dry-run can use fixtures.
TIY_DEPLOY_D="${TIY_DEPLOY_D:-/etc/tiy/deployments.d}"
TIY_SYSTEMD_DIR="${TIY_SYSTEMD_DIR:-/etc/systemd/system}"

# tiy_authkey_file_ok FILE OWNER_UID [CEILING]: the unattended-join key file must be an absolute path to a non-empty regular file (not a
# symlink), owned by OWNER_UID (root) and with no group or other permission bits, AND every ancestor directory must be a real
# directory owned by OWNER_UID or root and not writable by group or others (tiy_verify_ancestors; CEILING is for tests). Otherwise
# the development account could swap a directory entry between this check and the moment tailscale reopens the path.
# Says why on stderr. Never prints its content.
tiy_authkey_file_ok() {
  local f="$1" u m
  case "$f" in /*) ;; *) echo "TIY_TS_AUTHKEY_FILE must be an absolute path" >&2; return 1 ;; esac
  if [ -L "$f" ] || [ ! -f "$f" ]; then echo "TIY_TS_AUTHKEY_FILE is not a regular file (or is a symlink): $f" >&2; return 1; fi
  [ -s "$f" ] || { echo "TIY_TS_AUTHKEY_FILE is empty: $f" >&2; return 1; }
  read -r u m < <(stat -c '%u %a' "$f")
  [ "$u" = "$2" ] || { echo "TIY_TS_AUTHKEY_FILE must be owned by uid $2 (it is owned by $u): $f" >&2; return 1; }
  [ $(( 8#$m & 8#077 )) = 0 ] || { echo "TIY_TS_AUTHKEY_FILE must not be readable by group or others (mode $m): $f" >&2; return 1; }
  tiy_verify_ancestors "$(dirname "$f")" "$2" "${3:-}" || { echo "TIY_TS_AUTHKEY_FILE has an untrusted directory above it (see above). Keep the key under the root-only secrets directory of the deployment." >&2; return 1; }
}

# tsc ARGS: the tailscale CLI aimed at THIS deployment's own node (never the host's main node).
tsc() { tailscale --socket="$TS_SOCK" "$@"; }

# tiy_pick_udp_port DIR NAME USEDFILE [REQUESTED]: prints the UDP port for this deployment's own tailscaled. A port already
# recorded for NAME is reused (so a re-run keeps it). Otherwise REQUESTED, or the first of 41642..41741, that is not the
# host node's 41641, not recorded by another deployment in DIR, and not listed (one port per line) in USEDFILE.
tiy_pick_udp_port() {
  local dir="$1" name="$2" used="$3" want="${4:-}" f own p cand clash
  if [ -f "$dir/$name" ] && own="$(tiy_record_get "$dir/$name" ts_udp_port 2>/dev/null)" && [ -n "$own" ]; then printf '%s\n' "$own"; return 0; fi
  if [ -n "$want" ]; then cand="$want"; else cand="$(seq 41642 41741)"; fi
  for p in $cand; do
    case "$p" in ""|*[!0-9]*) echo "UDP port must be a number, got: $p" >&2; return 1 ;; esac
    { [ "$p" -ge 1024 ] && [ "$p" -le 65535 ] && [ "$p" != "$TIY_HOST_UDP_PORT" ]; } || continue
    if [ -f "$used" ] && grep -qx "$p" "$used"; then continue; fi
    clash=0
    for f in "$dir"/*; do
      { [ -f "$f" ] && [ "$(basename "$f")" != "$name" ]; } || continue
      [ "$(tiy_record_get "$f" ts_udp_port 2>/dev/null || true)" != "$p" ] || clash=1
    done
    [ "$clash" = 0 ] || continue
    printf '%s\n' "$p"; return 0
  done
  echo "no free UDP port for the deployment's tailscaled" >&2; return 1
}

# --- the deployment's own tailscaled: status parsing (pure, on a saved `tailscale status --json`)

# tiy_status_field FILE EXPR: evaluates a small python expression on the status dict "d"; prints the result, fails on error.
tiy_status_field() {
  python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = eval(sys.argv[2], {"__builtins__": {}}, {"d": d})
except Exception:
    sys.exit(1)
if v is None: sys.exit(1)
print(v)' "$1" "$2"
}
tiy_status_state() { tiy_status_field "$1" 'd["BackendState"]'; }
tiy_status_authurl() { tiy_status_field "$1" '(d.get("AuthURL") or None)'; }
tiy_status_ip4() { tiy_status_field "$1" '[a for a in d["Self"]["TailscaleIPs"] if "." in a][0]'; }
tiy_status_dns() { tiy_status_field "$1" 'd["Self"]["DNSName"].rstrip(".")'; }
# Succeeds when the node carries TAG (nodes that joined with --advertise-tags list their tags under Self).
tiy_status_has_tag() { tiy_status_field "$1" '("yes" if "'"$2"'" in (d["Self"].get("Tags") or []) else None)' >/dev/null; }

# tiy_fqdn_valid NAME: a lower-case DNS name of two or more labels (letters, digits, hyphens), at most 253 characters.
tiy_fqdn_valid() {
  [ "${#1}" -le 253 ] && [[ "${1:-}" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

# tiy_tailnet_suffix_from_status FILE: prints the tailnet DNS suffix (for example tail-example.ts.net) of the node that wrote FILE
# (the host's main node, read-only): Self.DNSName minus its first label. If the status also carries MagicDNSSuffix it must agree.
# Fails unless the node is Running, the suffix is a valid name ending in .ts.net.
tiy_tailnet_suffix_from_status() {
  local state dns suf magic
  state="$(tiy_status_state "$1")" && [ "$state" = Running ] || { echo "the host's main node is not Running, so its tailnet cannot be read" >&2; return 1; }
  dns="$(tiy_status_dns "$1")" || { echo "the host's main node has no DNS name" >&2; return 1; }
  suf="${dns#*.}"
  [ "$suf" != "$dns" ] && tiy_fqdn_valid "$suf" && case "$suf" in *.ts.net) ;; *) false ;; esac || { echo "unusable tailnet suffix '$suf'" >&2; return 1; }
  magic="$(tiy_status_field "$1" 'd.get("MagicDNSSuffix") or None' 2>/dev/null || true)"
  magic="${magic%.}"
  if [ -n "$magic" ] && [ "$magic" != "$suf" ]; then echo "the host node's MagicDNSSuffix '$magic' disagrees with its DNS name suffix '$suf'" >&2; return 1; fi
  printf '%s\n' "$suf"
}

# tiy_origin_from_status FILE HOSTNAME SUFFIX: prints https://DNSNAME for the node's own name, port 443 (no port suffix). Fails, saying
# why on stderr, unless the node is Running and its name is EXACTLY HOSTNAME.SUFFIX (SUFFIX is the expected tailnet suffix read from
# the host's main node; a node that joined another tailnet, or that Tailscale renamed with -1, is refused) and the whole name is
# a valid lower-case FQDN ending in .ts.net. SUFFIX is required: without it nothing is accepted.
tiy_origin_from_status() {
  local state dns want="$2.${3:-}"
  [ -n "${3:-}" ] || { echo "no expected tailnet suffix given" >&2; return 1; }
  state="$(tiy_status_state "$1")" || { echo "cannot read the node status" >&2; return 1; }
  [ "$state" = Running ] || { echo "the node is not Running (state: $state)" >&2; return 1; }
  dns="$(tiy_status_dns "$1")" || { echo "the node status has no DNS name (is MagicDNS on for the tailnet?)" >&2; return 1; }
  tiy_fqdn_valid "$dns" || { echo "the node's name is not a valid DNS name" >&2; return 1; }
  case "$dns" in *.ts.net) ;; *) echo "the node's name '$dns' does not end in .ts.net" >&2; return 1 ;; esac
  [ "$dns" = "$want" ] || { echo "the node's name is '$dns', not $want. Either it joined a different tailnet than this host's (check the auth key or the account you approved with), or another device holds the name '$2' (remove it in the admin console, or choose another with --ts-hostname)." >&2; return 1; }
  printf 'https://%s\n' "$dns"
}

# tiy_login_url_from_text FILE: prints the first Tailscale login URL found in the text of `tailscale up` (the one-time sign-in link).
tiy_login_url_from_text() {
  grep -oE 'https://[A-Za-z0-9./_?=&%-]+' "$1" 2>/dev/null | grep -E '/a/[A-Za-z0-9]+' | head -n1
}

# tiy_timer_decision MODE MOUNTED(0|1): what to do with the backup timer. enable | pending (production, no drive mounted) | staging.
tiy_timer_decision() {   # (a pending or staging result also means: disable a timer an earlier run enabled)
  case "$1:$2" in production:1) echo enable ;; production:*) echo pending ;; *) echo staging ;; esac
}

# tiy_backup_verdict MODE MOUNTED TIMER_ENABLED(0|1): the readiness word for backups. PENDING-OWNER is never a PASS and never a FAIL.
tiy_backup_verdict() {
  case "$1:$2:$3" in
    production:1:1) echo PASS ;;
    production:1:*) echo FAIL ;;
    production:*) echo PENDING-OWNER ;;
    *) echo NOTE ;;
  esac
}

# tiy_agent_tailnet_verdict HTTPCODE: the development account tries the archive's tailnet URL. Blocked (no answer, 000) is a PASS.
# Any answer means the owner's ACL does not stop this host's node from reaching the archive yet: PENDING-OWNER, never a FAIL
# (an ACL decides it, not this script) and never a PASS.
tiy_agent_tailnet_verdict() { if [ "${1:-000}" = 000 ]; then echo PASS; else echo PENDING-OWNER; fi; }

# tiy_e2e_verdict CODE1 RC1 CODE2 RC2 HTML(0|1): GET / (want 200 and HTML) and signed-out /api/documents (want 401) over the real
# URL from this host. PASS when both are as wanted. PENDING-OWNER when the connection failed or got 403 (the ACL or the login
# allowlist decides that, and only a browser on an approved device can tell). FAIL for any other answer (a real fault, e.g. 502).
tiy_e2e_verdict() {
  if [ "$2" = 0 ] && [ "$1" = 200 ] && [ "$5" = 1 ] && [ "$4" = 0 ] && [ "$3" = 401 ]; then echo PASS
  elif [ "$2" != 0 ] || [ "$4" != 0 ] || [ "$1" = 403 ] || [ "$3" = 403 ]; then echo PENDING-OWNER
  else echo FAIL; fi
}

# tiy_ts_unit_render TAILSCALED_BIN UDP_PORT: the systemd unit for this deployment's own tailscaled. Needs tiy_configure first.
# Holds no secret: an auth key (if any) is read from a root-only file by `tailscale up` and never reaches this unit.
tiy_ts_unit_render() {
  cat <<UNIT
[Unit]
Description=This Is You ($MODE): its own private Tailscale node ($TS_HOST), userspace networking
After=network-online.target
Wants=network-online.target

[Service]
# Userspace networking: no tun device and no host network interface, so no local process (the development account included)
# can dial this node. It only forwards tailnet connections to the app's unix socket, through "tailscale serve".
# Runs as root on purpose: the app's socket sits in a 0700 directory owned by uid 10001, and only root (through
# CAP_DAC_OVERRIDE) can connect to it. Its own state and control socket live in a 0700 root-only directory.
Type=simple
ExecStart=$1 --tun=userspace-networking --state=$TS_STATE/tailscaled.state --statedir=$TS_STATE --socket=$TS_SOCK --port=$2 --no-logs-no-support
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=$TS_DIR
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK

[Install]
WantedBy=multi-user.target
UNIT
}

# tiy_single_mapping_state JSONFILE SOCKET WANTKEY: the state of THIS node's serve config (it has no other mappings).
#   free      nothing at all is configured
#   ours      exactly one HTTPS listener, on 443, one Web entry WANTKEY ("name:443") with only a "/" handler proxying to unix:SOCKET,
#             no foreground session
#   conflict  anything else
tiy_single_mapping_state() {
  python3 -I -c '
import json, sys
path, sock, want = sys.argv[1:4]
try:
    cfg = json.load(open(path)) or {}
except ValueError:
    print("conflict"); sys.exit(0)
if not isinstance(cfg, dict) or cfg.get("Foreground"): print("conflict"); sys.exit(0)
tcp = cfg.get("TCP") or {}; web = cfg.get("Web") or {}
if not tcp and not web: print("free"); sys.exit(0)
ok = (list(tcp) == ["443"] and tcp["443"].get("HTTPS") is True and list(web) == [want]
      and list(web[want].get("Handlers", {})) == ["/"] and web[want]["Handlers"]["/"].get("Proxy") == "unix:" + sock)
print("ours" if ok else "conflict")' "$@"
}

# tiy_funnel_any JSONFILE: prints "on" if ANY Funnel entry is enabled in this node's serve config (background or foreground).
tiy_funnel_any() {
  python3 -I -c '
import json, sys
cfg = json.load(open(sys.argv[1])) or {}
confs = [cfg] + [v for v in (cfg.get("Foreground") or {}).values() if isinstance(v, dict)]
print("on" if any(v for c in confs for v in (c.get("AllowFunnel") or {}).values()) else "off")' "$1"
}

# Splits an allowlist on commas and whitespace, requires at least one entry, and requires every entry to look like
# an email-style login (name@domain, as Tailscale shows it). Prints the clean comma-joined, lower-cased list.
# Returns 1 and says why on stderr otherwise. An allowlist that parses to nothing would switch the identity check off.
# usage: tiy_validate_logins STRING
tiy_validate_logins() {
  local raw="$1" entry out="" re='^[A-Za-z0-9._+-]+@[A-Za-z0-9][A-Za-z0-9.-]*$'
  local -a items
  read -ra items <<<"${raw//,/ }"
  if [ "${#items[@]}" = 0 ]; then echo "the allowed logins list is empty" >&2; return 1; fi
  for entry in "${items[@]}"; do
    if ! [[ "$entry" =~ $re ]]; then echo "not a login (want name@domain): $entry" >&2; return 1; fi
    entry="$(printf '%s' "$entry" | tr 'A-Z' 'a-z')"
    case ",$out," in *",$entry,"*) ;; *) out="${out:+$out,}$entry" ;; esac
  done
  printf '%s\n' "$out"
}

# Succeeds when FILE holds a JSON object, which is what `tailscale serve status --json` prints (`{}` when empty).
# Anything else means the query failed, and it must never be treated as "nothing is served".
tiy_serve_json_ok() {
  python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit(1)
sys.exit(0 if isinstance(d, dict) else 1)' "$1"
}

# dc ARGS: docker compose for this mode's project. Needs tiy_configure first.
dc() { docker compose -p "$PROJECT" --env-file "$ENVFILE" -f "$RELEASE/compose.yaml" --project-directory "$RELEASE" "$@"; }

# LEGACY (host-node mapping, see --retire-legacy-host-mapping). Prints the port state from a saved `tailscale serve status --json` file. Foreground (session) configs are read too:
# Tailscale gives them precedence over the background one, so a foreground mapping on our port is a conflict.
#   free     nothing uses the port
#   ours     the port serves exactly our socket over HTTPS (on WANTKEY, "host:port", when given); safe to run again
#   conflict something else uses the port, or the mapping is not exactly what we expect
# usage: tiy_port_state JSONFILE PORT SOCKET [WANTKEY]
tiy_port_state() {
  python3 -I -c '
import json, sys
path, port, sock = sys.argv[1], sys.argv[2], sys.argv[3]
want = sys.argv[4] if len(sys.argv) > 4 else ""
try:
    cfg = json.load(open(path)) or {}
except ValueError:
    print("conflict"); sys.exit(0)
fg = cfg.get("Foreground") or {}
if not isinstance(fg, dict): print("conflict"); sys.exit(0)
for sess in fg.values():
    if port in (sess.get("TCP") or {}) or any(k.rsplit(":", 1)[-1] == port for k in (sess.get("Web") or {})):
        print("conflict"); sys.exit(0)
tcp = cfg.get("TCP") or {}
web = {k: v for k, v in (cfg.get("Web") or {}).items() if k.rsplit(":", 1)[-1] == port}
if port not in tcp and not web:
    print("free")
elif (port in tcp and tcp[port].get("HTTPS") is True and len(web) == 1
      and (not want or list(web) == [want])
      and all(list(v.get("Handlers", {}).keys()) == ["/"] and v["Handlers"]["/"].get("Proxy") == "unix:" + sock for v in web.values())):
    print("ours")
else:
    print("conflict")
' "$@"
}

# LEGACY. Prints "on" if Funnel is enabled for the port in the saved serve config (background or foreground), else "off".
# usage: tiy_funnel_state JSONFILE PORT
tiy_funnel_state() {
  python3 -I -c '
import json, sys
cfg = json.load(open(sys.argv[1])) or {}
confs = [cfg] + [v for v in (cfg.get("Foreground") or {}).values() if isinstance(v, dict)]
on = any(v and k.rsplit(":", 1)[-1] == sys.argv[2] for c in confs for k, v in (c.get("AllowFunnel") or {}).items())
print("on" if on else "off")
' "$1" "$2"
}

# Reads "ID SERVICE" lines on stdin (docker ps -a of one compose project) and prints the IDs of every service that is not
# app or reader: leftovers such as the old proxy and net containers, which may still hold tailnet state or credentials.
tiy_unexpected_services() { awk 'NF >= 2 && $2 != "app" && $2 != "reader" { print $1 }'; }

# LEGACY (old design only; new installs have no firewall rule). Reads "UID PORT" lines on stdin and prints the nftables file
# the old installer wrote, so a retire can prove the installed file is exactly that. It is a complete nftables file for table inet tiy: one drop rule per development uid covering exactly those ports, in one
# transaction (the leading "table" makes the following "delete table" safe on first run). Default ports that no archive
# deployment owns are never listed, so another service on 8450 or 8451 is not blocked.
# usage: tiy_nft_render IP4 IP6   (IP6 may be empty)
tiy_nft_render() {
  local ip4="$1" ip6="$2"
  cat | awk -v ip4="$ip4" -v ip6="$ip6" '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { if (!seen[$1 " " $2]++) { ports[$1] = ports[$1] (ports[$1] == "" ? "" : ", ") $2; if (!($1 in order)) { order[$1] = ++n; uids[n] = $1 } } }
    END {
      print "# Managed by deploy/install-production.sh. Own table only: other rules are never flushed or touched."
      print "table inet tiy"; print "delete table inet tiy"; print "table inet tiy {"; print "  chain output {"
      print "    type filter hook output priority 0; policy accept;"
      for (i = 1; i <= n; i++) { u = uids[i]
        printf "    meta skuid %s ip daddr %s tcp dport { %s } counter drop comment \"no development-agent access to the app\"\n", u, ip4, ports[u]
        if (ip6 != "") printf "    meta skuid %s ip6 daddr %s tcp dport { %s } counter drop comment \"no development-agent access to the app\"\n", u, ip6, ports[u] }
      print "  }"; print "}" }'
}

# LEGACY. Prints the saved serve config with every TCP/Web/AllowFunnel entry for PORT removed (what the host node's config must
# equal after retiring that one old mapping). Does not touch other keys.
# usage: tiy_serve_without_port FILE PORT
tiy_serve_without_port() {
  python3 -I -c '
import json, sys
cfg = json.load(open(sys.argv[1])) or {}
port = sys.argv[2]
for section in ("TCP", "Web", "AllowFunnel"):
    if isinstance(cfg.get(section), dict):
        cfg[section] = {k: v for k, v in cfg[section].items() if k.rsplit(":", 1)[-1] != port}
        if not cfg[section]: del cfg[section]
print(json.dumps(cfg, sort_keys=True))' "$1" "$2"
}

# --- deployment records (/etc/tiy/deployments.d/NAME): what each installed deployment owns, so a later install can refuse
# any overlap whatever the defaults are. Plain "key=value" lines; never sourced.

# tiy_record_render: prints this deployment's record. Needs tiy_configure first and TS_UDP set.
tiy_record_render() {
  printf 'project=%s\nts_hostname=%s\nts_udp_port=%s\nroot=%s\ndata=%s\nrun=%s\nsocket=%s\nparent=%s\nts_dir=%s\n' \
    "$PROJECT" "$TS_HOST" "$TS_UDP" "$ROOT" "$DATA" "$RUN" "$SOCKET" "$PARENT" "$TS_DIR"
}

# tiy_is_loopback_listener ADDR: succeeds for an `ss -ltn` local address that is loopback only: 127.0.0.0/8, ::1, or any address
# bound to the loopback DEVICE (0.0.0.0%lo:PORT, [::]%lo:PORT). A bare 0.0.0.0:PORT or [::]:PORT is NOT loopback.
tiy_is_loopback_listener() {
  case "$1" in
    127.*|\[::1\]*|::1*|\[127.*) return 0 ;;
    *%lo:*|*%lo\]:*) return 0 ;;
  esac
  return 1
}

# tiy_record_get FILE KEY: prints the value of KEY from a key=value record; fails if absent.
# Legacy two-number "UID PORT" records are NOT read: they carry no paths, so nothing could be checked against them, and
# tiy_check_overlap refuses them with rewrite instructions. Records of the old host-node design (uid, port, paths) are read.
tiy_record_get() {
  local line
  while IFS= read -r line; do
    case "$line" in "$2="*) printf '%s\n' "${line#*=}"; return 0 ;; esac
  done <"$1"
  return 1
}

# tiy_nft_lines DIR: LEGACY. Prints "UID PORT" for every record in DIR that has both.
tiy_nft_lines() {
  local f u p
  for f in "$1"/*; do
    [ -f "$f" ] || continue
    u="$(tiy_record_get "$f" uid)" && p="$(tiy_record_get "$f" port)" && printf '%s %s\n' "$u" "$p"
  done
  return 0
}

# tiy_check_overlap DIR NAME: compares this deployment (ROOT, DATA, RUN, SOCKET, PARENT, TS_HOST, TS_UDP after tiy_configure) with
# every OTHER record in DIR (the file called NAME is this deployment's own earlier record and is skipped). Refuses, printing
# each clash, when a root or backup parent equals or nests with the other's root or backup parent, the socket is the same,
# the Tailscale hostname is the same, or the UDP port is the same. Fails closed: a record without every path key (a legacy
# "UID PORT" file, or a damaged one) cannot be compared, so it is refused with the file name and an explicit rewrite example.
tiy_check_overlap() {
  local dir="$1" name="$2" f o bad=0 mine other k v missing
  for f in "$dir"/*; do
    [ -f "$f" ] && [ "$(basename "$f")" != "$name" ] || continue
    o="$(basename "$f")"
    missing=""
    for k in root data run socket parent; do v="$(tiy_record_get "$f" "$k" 2>/dev/null)" && [ -n "$v" ] || missing="$missing $k"; done
    if [ -n "$missing" ]; then
      echo "deployment record $f lacks:$missing (an old 'UID PORT' record has no paths, so overlap cannot be checked)." >&2
      echo "  Inspect it with: cat $f" >&2
      echo "  Then rewrite it by hand with the real paths of that deployment, one key=value per line, for example:" >&2
      printf '    root=/srv/this-is-you\n    data=/srv/this-is-you/data\n    run=/srv/this-is-you/run\n    socket=/srv/this-is-you/run/app.sock\n    parent=/mnt/this-is-you\n' >&2
      bad=1; continue
    fi
    [ "$(tiy_record_get "$f" socket)" != "$SOCKET" ] || { echo "socket $SOCKET is already used by deployment $o" >&2; bad=1; }
    v="$(tiy_record_get "$f" ts_hostname 2>/dev/null || true)"
    [ -z "$v" ] || [ "$v" != "$TS_HOST" ] || { echo "tailscale hostname $TS_HOST is already recorded for deployment $o" >&2; bad=1; }
    v="$(tiy_record_get "$f" ts_udp_port 2>/dev/null || true)"
    [ -z "$v" ] || [ -z "$TS_UDP" ] || [ "$v" != "$TS_UDP" ] || { echo "UDP port $TS_UDP is already recorded for deployment $o" >&2; bad=1; }
    for mine in "$ROOT" "$DATA" "$RUN" "$PARENT"; do
      for other in root data run parent; do
        other="$(tiy_record_get "$f" "$other")"
        tiy_disjoint "$mine" "$other" || { echo "$mine overlaps $other, recorded for deployment $o" >&2; bad=1; }
      done
    done
  done
  return "$bad"
}

# --- legacy design (host node publishing :PORT, uid drop rule): recognising it and proving an exact match before retiring it

# tiy_record_is_legacy FILE: succeeds for a record written by the old installer (has uid and port, no ts_hostname).
tiy_record_is_legacy() {
  tiy_record_get "$1" uid >/dev/null 2>&1 && tiy_record_get "$1" port >/dev/null 2>&1 && ! tiy_record_get "$1" ts_hostname >/dev/null 2>&1
}

# tiy_legacy_others_present DIR NAME: succeeds if ANOTHER record in DIR (not NAME) has a uid and port, i.e. would share the old
# firewall table. Then the table cannot be removed as "ours".
tiy_legacy_others_present() {
  local f
  for f in "$1"/*; do
    { [ -f "$f" ] && [ "$(basename "$f")" != "$2" ]; } || continue
    if tiy_record_get "$f" uid >/dev/null 2>&1 && tiy_record_get "$f" port >/dev/null 2>&1; then return 0; fi
  done
  return 1
}

# tiy_legacy_mapping_check JSONFILE PORT SOCKET HOSTKEY: succeeds (prints "match") only if the host node's serve config has, for
# PORT, exactly the old mapping of this deployment: one HTTPS listener, the one Web entry HOSTKEY ("host:port"), a "/" handler
# only, proxying to unix:SOCKET, no foreground override, and Funnel off. Otherwise prints why not and fails.
tiy_legacy_mapping_check() {
  local st
  st="$(tiy_port_state "$1" "$2" "$3" "$4")"
  [ "$st" = ours ] || { echo "the mapping on port $2 is '$st', not exactly host $4, handler /, proxy unix:$3"; return 1; }
  [ "$(tiy_funnel_state "$1" "$2")" = off ] || { echo "Funnel is on for port $2"; return 1; }
  echo match
}

# tiy_legacy_nft_unit_render: the unit text the old installer wrote (NFT_FILE and NFT_UNIT after tiy_configure).
tiy_legacy_nft_unit_render() {
  cat <<UNIT
[Unit]
Description=This Is You: keep the development account away from the app's tailnet ports
After=nftables.service network-pre.target
Before=tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_FILE
ExecReload=/usr/sbin/nft -f $NFT_FILE
ExecStop=/usr/sbin/nft delete table inet tiy

[Install]
WantedBy=multi-user.target
UNIT
}

# tiy_legacy_nft_matches FILE UID PORT IP4 IP6: succeeds only if FILE is byte-for-byte what the old installer renders for this one
# deployment (with or without the IPv6 rule). Anything else (another deployment's ports, a hand edit) is not ours to remove.
tiy_legacy_nft_matches() {
  local f="$1" u="$2" p="$3" ip4="$4" ip6="$5" cand
  for cand in "$ip6" ""; do
    if printf '%s %s\n' "$u" "$p" | tiy_nft_render "$ip4" "$cand" | cmp -s - "$f"; then return 0; fi
  done
  return 1
}

# tiy_nft_canon: stdin is either an nft file as the old installer rendered it or `nft list table inet tiy` output; stdout is one
# normalized line, so the two can be compared. Counter values, whitespace, the "table"/"delete table" preamble lines, comments,
# "priority 0" versus "priority filter" and one-element port sets are normalized; nothing else is.
tiy_nft_canon() {
  python3 -I -c '
import re, sys
lines = [l for l in sys.stdin.read().splitlines() if l.strip() and not l.lstrip().startswith("#")
         and l.strip() not in ("table inet tiy", "delete table inet tiy")]
t = " ".join(lines)
t = re.sub(r"([{};,])", r" \1 ", t)
t = re.sub(r"\s+", " ", t).strip()
t = re.sub(r"packets \d+ bytes \d+", "", t)
t = re.sub(r"priority (0|filter)", "priority filter", t)
t = re.sub(r"dport \{ (\d+) \}", r"dport \1", t)
print(re.sub(r"\s+", " ", t).strip())'
}

# tiy_legacy_nft_live_matches LIVEFILE UID PORT IP4 IP6: succeeds only if LIVEFILE (saved `nft list table inet tiy`) holds exactly the
# rules the old installer would have rendered for this one deployment (with or without the IPv6 rule), and nothing else: an extra
# rule an administrator added live, or a missing one, makes it fail.
tiy_legacy_nft_live_matches() {
  local live="$1" u="$2" p="$3" ip4="$4" ip6="$5" cand want have
  have="$(tiy_nft_canon <"$live")" || return 1
  [ -n "$have" ] || return 1
  for cand in "$ip6" ""; do
    want="$(printf '%s %s\n' "$u" "$p" | tiy_nft_render "$ip4" "$cand" | tiy_nft_canon)"
    [ "$have" != "$want" ] || return 0
  done
  return 1
}

# tiy_nft_live_state RC ERRFILE LIVEFILE UID PORT IP4 IP6: classifies one `nft list table inet tiy` attempt (RC = its exit code,
# ERRFILE = its stderr, LIVEFILE = its stdout). Prints exactly one word: "match" (listed, and exactly the rendered rules), "differs"
# (listed, something else is in it), "absent" (failed with nft's specific "No such file or directory" error for the table, nothing
# else) or "error" (any other failure, including an empty listing). Only "match" ever allows a delete; "error" is never "absent".
tiy_nft_live_state() {
  local rc="$1" err="$2" live="$3"; shift 3
  if [ "$rc" = 0 ]; then
    if [ ! -s "$live" ]; then echo error; elif tiy_legacy_nft_live_matches "$live" "$@"; then echo match; else echo differs; fi
  elif [ "$rc" != 0 ] && [ ! -s "$live" ] && grep -q 'No such file or directory' "$err" 2>/dev/null && ! grep -qiv 'No such file or directory\|^list table inet tiy\|^[ ^]*$\|^Error:' "$err" 2>/dev/null; then echo absent
  else echo error; fi
}

# Succeeds when two saved serve configs are identical as JSON.
tiy_serve_equal() {
  python3 -I -c '
import json, sys
a = json.load(open(sys.argv[1])) or {}
b = json.load(open(sys.argv[2])) or {}
sys.exit(0 if a == b else 1)' "$1" "$2"
}

# tiy_real_code ORIGIN HOSTNAME PORT IP PATH OUTFILE: GETs ORIGIN+PATH through the deployment's own node (HOSTNAME resolved to its
# tailnet IP), printing the HTTP code. The exit status is curl's. Callers capture it on the line right after the substitution:
# code="$(tiy_real_code ...)"; rc=$?
tiy_real_code() {
  curl -s --max-time 8 --resolve "$2:$3:$4" -o "$6" -w '%{http_code}' "$1$5" 2>/dev/null
}

# tiy_status_shape FILE: succeeds when FILE holds the expected /api/status JSON (status "ok", a boolean passphrase_set,
# an integer max_upload_bytes).
tiy_status_shape() {
  python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit(1)
ok = (isinstance(d, dict) and d.get("status") == "ok" and isinstance(d.get("passphrase_set"), bool)
      and isinstance(d.get("max_upload_bytes"), int) and not isinstance(d.get("max_upload_bytes"), bool))
sys.exit(0 if ok else 1)' "$1"
}

# tiy_status_probe ORIGIN OUTFILE [IP]: GET /api/status over the URL (resolved to IP, the node's tailnet address, when given). Succeeds
# only for curl success, HTTP 200 and the expected JSON shape. Prints the HTTP code. 502 or anything else fails.
tiy_status_probe() {
  local code rc res=()
  [ -z "${3:-}" ] || res=(--resolve "${1#https://}:443:$3")
  code="$(curl -sk --max-time 8 "${res[@]}" -o "$2" -w '%{http_code}' "$1/api/status" 2>/dev/null)"; rc=$?
  printf '%s\n' "${code:-000}"
  [ "$rc" = 0 ] && [ "$code" = 200 ] || return 1
  tiy_status_shape "$2"
}

# tiy_socket_status SOCKET OUTFILE: the local health check, as root, straight at the app's unix socket with Host: localhost
# and no X-Forwarded-Host (the exempt health-check shape). Succeeds only for HTTP 200 and the expected JSON.
tiy_socket_status() {
  local code rc
  code="$(curl -s --max-time 8 -o "$2" -w '%{http_code}' --unix-socket "$1" -H "Host: localhost" http://app/api/status 2>/dev/null)"; rc=$?
  [ "$rc" = 0 ] && [ "$code" = 200 ] && tiy_status_shape "$2"
}

# tiy_status_verdict ORIGIN SOCKET OUTFILE [IP]: the post-publish /api/status decision. Prints one word and a reason.
#   PASS     the URL answered 200 with the expected JSON.
#   PENDING  the URL did not answer from this host (no connection: the owner's ACL may not let this host reach the node yet) or
#            answered 403 (this host's own tailnet identity is not on the login allowlist) AND the local socket health check
#            succeeded: the browser or phone check is the owner's. This is never a FAIL: an ACL decides it.
#   FAIL     anything else: 502, a malformed or unexpected 200, or no answer / 403 without a healthy local socket.
# Returns 0 for PASS and PENDING, 1 for FAIL.
tiy_status_verdict() {
  local code
  if code="$(tiy_status_probe "$1" "$3" "${4:-}")"; then echo "PASS the URL gave 200 with the expected JSON"; return 0; fi
  if [ "$code" = 403 ] || [ "$code" = 000 ]; then
    if tiy_socket_status "$2" "$3"; then echo "PENDING the URL gave ${code/000/no answer} from this host (the owner's ACL or login allowlist decides this) and the local socket health check gave 200 with the expected JSON"; return 0; fi
    echo "FAIL the URL gave ${code/000/no answer} and the local socket health check did not give 200 with the expected JSON"; return 1
  fi
  echo "FAIL the URL gave HTTP ${code:-none} or a malformed body (wanted 200 with status ok, or no answer/403 plus a healthy local socket)"; return 1
}

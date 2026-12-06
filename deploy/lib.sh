#!/bin/bash
# Shared names and helpers, sourced by install-production.sh, verify-readiness.sh and test-restore.sh. Not run directly.
# Everything that differs between production and the staging copy lives in tiy_configure, and nowhere else.

TIY_PROD_ROOT=/srv/this-is-you
TIY_STAGING_ROOT=/srv/this-is-you-staging
TIY_PROD_PORT=8450
TIY_STAGING_PORT=8451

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

# tiy_configure production|staging
tiy_configure() {
  MODE="$1"
  case "$MODE" in
    production)
      ROOT="${TIY_ROOT:-$TIY_PROD_ROOT}"; PORT="${TIY_PORT:-$TIY_PROD_PORT}"; PROJECT=this-is-you
      PARENT="${TIY_BACKUP_PARENT:-/mnt/this-is-you}" ;;
    staging)
      ROOT="${TIY_ROOT:-$TIY_STAGING_ROOT}"; PORT="${TIY_PORT:-$TIY_STAGING_PORT}"; PROJECT=this-is-you-staging
      PARENT="${TIY_BACKUP_PARENT:-$ROOT/backups}" ;;
    *) echo "unknown mode: $MODE" >&2; return 1 ;;
  esac
  case "$PORT" in ""|*[!0-9]*) echo "port must be a number, got: $PORT" >&2; return 1 ;; esac
  if [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then echo "port must be between 1024 and 65535, got: $PORT" >&2; return 1; fi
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
  SERVE_BEFORE="$SECRETS/serve-before.json"; SS_BEFORE="$SECRETS/ss-before.txt"
  NFT_FILE=/etc/tiy/tiy.nft; NFT_UNIT=tiy-nft.service
  if [ "$MODE" = staging ] && [ "$PORT" = "$TIY_PROD_PORT" ]; then echo "staging must not use the production port" >&2; return 1; fi
}

# Prints every port this deployment family uses, space separated and without repeats: the two defaults plus the
# effective PORT (they differ only when TIY_PORT overrides). The firewall, the isolation checks and the readiness
# checks all use this one list, so a changed port is covered everywhere. Needs tiy_configure first.
tiy_ports() {
  local out="" p
  for p in "$TIY_PROD_PORT" "$TIY_STAGING_PORT" "$PORT"; do
    case " $out " in *" $p "*) ;; *) out="${out:+$out }$p" ;; esac
  done
  printf '%s\n' "$out"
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

# Prints the port state from a saved `tailscale serve status --json` file. Foreground (session) configs are read too:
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

# Prints "on" if Funnel is enabled for the port in the saved serve config (background or foreground), else "off".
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

# Reads "UID PORT" lines on stdin (one per installed deployment) plus the default ports, and prints a complete nftables
# file for table inet tiy: one drop rule per development uid covering the union of ports, applied in one transaction
# (the leading "table" makes the following "delete table" safe on first run).
# usage: tiy_nft_render IP4 IP6 DEFAULT_UID   (IP6 may be empty; DEFAULT_PORTS comes from TIY_PROD_PORT, TIY_STAGING_PORT)
tiy_nft_render() {
  local ip4="$1" ip6="$2" duid="$3"
  { printf '%s %s\n%s %s\n' "$duid" "$TIY_PROD_PORT" "$duid" "$TIY_STAGING_PORT"; cat; } | awk -v ip4="$ip4" -v ip6="$ip6" '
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

# Succeeds when every key and value in BEFORE is unchanged in AFTER, and the only additions are for the given ports.
# Prints what differs, naming keys only (they are ports and host names, never record data).
# usage: tiy_serve_unchanged BEFORE AFTER PORT...
tiy_serve_unchanged() {
  python3 -I -c '
import json, sys
before = json.load(open(sys.argv[1])) or {}
after = json.load(open(sys.argv[2])) or {}
ours = set(sys.argv[3:])
bad = []
for section, old in before.items():
    new = after.get(section)
    if isinstance(old, dict):
        for k, v in old.items():
            if not isinstance(new, dict) or new.get(k) != v:
                bad.append("changed or removed: %s/%s" % (section, k))
    elif new != old:
        bad.append("changed: " + section)
for section, new in after.items():
    if isinstance(new, dict):
        for k in new:
            if k.rsplit(":", 1)[-1] not in ours and k not in (before.get(section) or {}):
                bad.append("unexpected addition: %s/%s" % (section, k))
for line in bad:
    print(line)
sys.exit(1 if bad else 0)
' "$@"
}

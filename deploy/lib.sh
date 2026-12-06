#!/bin/bash
# Shared names and helpers, sourced by install-production.sh, verify-readiness.sh and test-restore.sh. Not run directly.
# Everything that differs between production and the staging copy lives in tiy_configure, and nowhere else.

TIY_PROD_ROOT=/srv/this-is-you
TIY_STAGING_ROOT=/srv/this-is-you-staging
TIY_PROD_PORT=8450
TIY_STAGING_PORT=8451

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
  DATA="$ROOT/data"; RUN="$ROOT/run"; SECRETS="$ROOT/secrets"; REPORTS="$ROOT/reports"
  ENVFILE="$ROOT/compose.env"; RELEASE="$ROOT/release/current"; SOCKET="$RUN/app.sock"
  DRIVE="$PARENT/backup-drive"; UNIT="$PROJECT-backup"
  SERVE_BEFORE="$SECRETS/serve-before.json"; SS_BEFORE="$SECRETS/ss-before.txt"
  NFT_FILE=/etc/tiy/tiy.nft; NFT_UNIT=tiy-nft.service
  if [ "$MODE" = staging ] && [ "$ROOT" = "$TIY_PROD_ROOT" ]; then echo "staging must not use the production root" >&2; return 1; fi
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

# Prints the port state from a saved `tailscale serve status --json` file.
#   free     nothing uses the port
#   ours     the port already serves exactly our socket (safe to run again)
#   conflict something else uses the port
# usage: tiy_port_state JSONFILE PORT SOCKET
tiy_port_state() {
  python3 -I -c '
import json, sys
path, port, sock = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    cfg = json.load(open(path)) or {}
except ValueError:
    print("conflict"); sys.exit(0)
tcp = cfg.get("TCP") or {}
web = {k: v for k, v in (cfg.get("Web") or {}).items() if k.rsplit(":", 1)[-1] == port}
if port not in tcp and not web:
    print("free")
elif port in tcp and len(web) == 1 and all(
        list(v.get("Handlers", {}).keys()) == ["/"] and v["Handlers"]["/"].get("Proxy") == "unix:" + sock for v in web.values()):
    print("ours")
else:
    print("conflict")
' "$1" "$2" "$3"
}

# Prints "on" if Funnel is enabled for the port in the saved serve config, else "off".
# usage: tiy_funnel_state JSONFILE PORT
tiy_funnel_state() {
  python3 -I -c '
import json, sys
cfg = json.load(open(sys.argv[1])) or {}
on = any(v and k.rsplit(":", 1)[-1] == sys.argv[2] for k, v in (cfg.get("AllowFunnel") or {}).items())
print("on" if on else "off")
' "$1" "$2"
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

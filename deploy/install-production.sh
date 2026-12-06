#!/bin/bash
# The one privileged entry point. Run once by the admin with sudo. Safe to run again.
#
#   sudo deploy/install-production.sh --allowed-logins you@example.com            # production: /srv/this-is-you, port 8450
#   sudo deploy/install-production.sh --staging --allowed-logins you@example.com  # staging copy: /srv/this-is-you-staging, port 8451
#   deploy/install-production.sh --dry-run [--staging] --allowed-logins ...       # prints every action, changes nothing
#
# It never reads, prints or logs a passphrase or any record. It only ADDS one tailscale serve mapping and never resets
# or replaces the others. Staging uses its own root, env file, port, project name and units, so production stays untouched.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"

mode=production dry=0 logins="${TIY_ALLOWED_LOGINS:-}" agent_user=agent origin="" ref=HEAD skip_verify=0
usage() { sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --staging) mode=staging ;;
    --production) mode=production ;;
    --dry-run) dry=1 ;;
    --allowed-logins) logins="${2:?--allowed-logins needs a value}"; shift ;;
    --agent-user) agent_user="${2:?}"; shift ;;
    --origin) origin="${2:?}"; shift ;;
    --source-ref) ref="${2:?}"; shift ;;
    --skip-verify) skip_verify=1 ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown option: $1" >&2; usage 2 >&2 ;;
  esac
  shift
done
tiy_configure "$mode"

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die() { printf 'ABORT: %s\n' "$*" >&2; exit 1; }
# Every change goes through run, so --dry-run shows all of them and performs none.
run() { if [ "$dry" = 1 ]; then printf 'DRY-RUN would run:'; printf ' %q' "$@"; printf '\n'; else "$@"; fi; }
# write_file PATH MODE OWNER:GROUP, content on stdin. Never used for secrets.
write_file() {
  local path="$1" fmode="$2" owner="$3" tmp
  if [ "$dry" = 1 ]; then printf 'DRY-RUN would write %s (mode %s, owner %s):\n' "$path" "$fmode" "$owner"; sed 's/^/    | /'; return 0; fi
  tmp="$(mktemp "$path.XXXXXX")"
  cat >"$tmp"; chmod "$fmode" "$tmp"; chown "$owner" "$tmp"; mv -f "$tmp" "$path"
}
have() { command -v "$1" >/dev/null 2>&1; }

if [ "$dry" = 0 ] && [ "$(id -u)" != 0 ]; then die "run this with sudo (or use --dry-run to look first)."; fi
[ "$dry" = 1 ] && say "DRY RUN: nothing below is changed. Read-only probes still run."
[ -n "$logins" ] || die "give --allowed-logins (comma-separated tailnet logins allowed to sign in)."
case "$logins" in *[!A-Za-z0-9@._,+-]*) die "--allowed-logins has characters that cannot be in a login." ;; esac
say "Mode: $mode  root: $ROOT  port: $PORT  project: $PROJECT"

# ---------------------------------------------------------------- 0. preflight (read-only)
step "0. Preflight"
for tool in docker tailscale nft python3 git systemctl; do
  if have "$tool"; then say "found $tool"; elif [ "$dry" = 1 ]; then say "NOTE $tool not found here (needed for a real run)"; else die "$tool is required."; fi
done
agent_uid=""
if id -u "$agent_user" >/dev/null 2>&1; then agent_uid="$(id -u "$agent_user")"; say "development account: $agent_user (uid $agent_uid)"
elif [ "$dry" = 1 ]; then agent_uid=1001; say "NOTE no account $agent_user here, using uid 1001 for the dry run"
else die "no account named $agent_user. Pass --agent-user NAME for the account the development agents use."; fi
[ "$agent_uid" != 0 ] || die "the development account cannot be root."

ts_ip4="" ts_ip6="" ts_dns=""
if have tailscale; then
  ts_ip4="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  ts_ip6="$(tailscale ip -6 2>/dev/null | head -n1 || true)"
  ts_dns="$(tailscale status --json 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)"
fi
[ -n "$ts_ip4" ] || { [ "$dry" = 1 ] && ts_ip4=100.64.0.1 && say "NOTE no tailscale IP here, using a placeholder"; } || true
[ -n "$ts_ip4" ] || die "tailscale has no IPv4 address. Is it up?"
if [ -z "$origin" ]; then
  [ -n "$ts_dns" ] || { [ "$dry" = 1 ] && ts_dns=this-machine.example.ts.net && say "NOTE no tailnet name here, using a placeholder"; } || true
  [ -n "$ts_dns" ] || die "could not read this machine's tailnet name. Pass --origin https://NAME:$PORT."
  origin="https://$ts_dns:$PORT"
fi
case "$origin" in https://*:"$PORT") ;; *) die "origin must be https://HOST:$PORT, got: $origin" ;; esac
say "tailnet address $ts_ip4${ts_ip6:+ and $ts_ip6}; the app will answer on $origin"

# The port check happens now, before anything is changed, and again just before publishing.
serve_now="$(mktemp)"; trap 'rm -f "$serve_now"' EXIT
current_serve() { if have tailscale && tailscale serve status --json >"$serve_now" 2>/dev/null; then :; else echo '{}' >"$serve_now"; fi; }
current_serve
state="$(tiy_port_state "$serve_now" "$PORT" "$SOCKET")"
say "tailscale port $PORT: $state"
[ "$state" != conflict ] || die "tailscale already uses port $PORT for something else. Nothing was changed. Choose another port with TIY_PORT, or look with: tailscale serve status"
for p in "$TIY_PROD_PORT" "$TIY_STAGING_PORT"; do
  [ "$p" = "$PORT" ] && continue
  [ "$(tiy_funnel_state "$serve_now" "$p")" = off ] || die "Funnel is on for port $p. Turn it off first: tailscale funnel --https=$p off"
done
[ "$(tiy_funnel_state "$serve_now" "$PORT")" = off ] || die "Funnel is on for port $PORT. Turn it off first: tailscale funnel --https=$PORT off"

# ---------------------------------------------------------------- 1. accounts
step "1. Service accounts (no login, no home)"
add_account() { # name uid
  if getent passwd "$2" >/dev/null && [ "$(getent passwd "$2" | cut -d: -f1)" != "$1" ]; then die "uid $2 belongs to another account. Nothing else may use it."; fi
  getent group "$2" >/dev/null || run groupadd --system --gid "$2" "$1"
  id -u "$1" >/dev/null 2>&1 || run useradd --system --uid "$2" --gid "$2" --no-create-home --shell /usr/sbin/nologin "$1"
}
add_account this-is-you 10001
add_account this-is-you-reader 10002
# 10004 is only a group, shared by the app and the reader for the reader's socket.
getent group 10004 >/dev/null || run groupadd --system --gid 10004 this-is-you-shared
if getent passwd 10003 >/dev/null; then say "NOTE: an old proxy account (uid 10003) exists. It is no longer used. Remove it when you like: userdel $(getent passwd 10003 | cut -d: -f1)"; fi

# ---------------------------------------------------------------- 2. directories
step "2. Directories"
run install -d -m 0711 -o root -g root "$ROOT"
run install -d -m 0700 -o 10001 -g 10001 "$DATA"
run install -d -m 0700 -o 10001 -g 10001 "$RUN"
run install -d -m 0700 -o root -g root "$SECRETS" "$REPORTS"
run install -d -m 0755 -o root -g root "$ROOT/release"
# 0711: the app must pass through this folder to reach the drive, but nothing can list it. The drive itself is 0700.
if [ "$mode" = production ]; then
  run install -d -m 0711 -o root -g root "$PARENT"
  if mountpoint -q "$DRIVE" 2>/dev/null; then
    run touch "$DRIVE/.this-is-you-backups"
    run chown 10001:10001 "$DRIVE" "$DRIVE/.this-is-you-backups"
    run chmod 0700 "$DRIVE"
    say "backup drive ready at $DRIVE"
  else
    run install -d -m 0700 -o root -g root "$DRIVE"
    say "NOTE: nothing is mounted at $DRIVE, so backups stay off until a drive is. Mount it, then run this again."
  fi
else
  run install -d -m 0711 -o root -g root "$PARENT"
  run install -d -m 0700 -o 10001 -g 10001 "$DRIVE"
  run install -m 0600 -o 10001 -g 10001 /dev/null "$DRIVE/.this-is-you-backups"
  say "staging backups go to $DRIVE, on the system disk, because staging holds only synthetic data"
fi

# ---------------------------------------------------------------- 3. baselines for the verification
step "3. Baselines (kept root-only, only if not already taken)"
if [ -e "$SERVE_BEFORE" ]; then say "keeping the earlier tailscale serve snapshot"; else
  # Our own port is removed so the snapshot is "everything that was here before us" even on a re-run.
  snapshot="$(python3 -I -c '
import json, sys
cfg = json.load(open(sys.argv[1])) or {}
port = sys.argv[2]
for section in ("TCP", "Web", "AllowFunnel"):
    if isinstance(cfg.get(section), dict):
        cfg[section] = {k: v for k, v in cfg[section].items() if k.rsplit(":", 1)[-1] != port}
        if not cfg[section]: del cfg[section]
print(json.dumps(cfg, indent=1, sort_keys=True))' "$serve_now" "$PORT")"
  printf '%s\n' "$snapshot" | write_file "$SERVE_BEFORE" 0600 root:root
fi
if [ -e "$SS_BEFORE" ]; then say "keeping the earlier listening-socket snapshot"; else
  { have ss && ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u || true; } | write_file "$SS_BEFORE" 0600 root:root
fi

# ---------------------------------------------------------------- 4. release copy
step "4. Root-owned copy of the code"
# The stack is built and run from a copy only root can change, never from a folder another account can write to.
# Only committed files are used, so what runs is what was reviewed.
sha="$(git -c safe.directory="$REPO" -C "$REPO" rev-parse --short=12 "$ref")"
if [ -n "$(git -c safe.directory="$REPO" -C "$REPO" status --porcelain 2>/dev/null)" ]; then say "NOTE: uncommitted changes in $REPO are NOT included. Only $ref ($sha) is."; fi
rel="$ROOT/release/$sha"
if [ -d "$rel" ] && [ -f "$rel/.complete" ]; then say "release $sha already in place"; else
  run rm -rf "$rel"
  run install -d -m 0755 -o root -g root "$rel"
  if [ "$dry" = 1 ]; then say "DRY-RUN would run: git archive $ref | tar -x -C $rel, then chown -R root:root"; else
    git -c safe.directory="$REPO" -C "$REPO" archive "$ref" | tar -x --no-same-owner -C "$rel"
    chown -R root:root "$rel"; touch "$rel/.complete"
  fi
fi
run ln -sfn "$rel" "$RELEASE"

# ---------------------------------------------------------------- 5. env file
step "5. Environment file (no secrets in it)"
render_env() {
  # Rendered from deploy/example.env, so the template is the one reference for what exists.
  sed -e "s|^TIY_VERSION=.*|TIY_VERSION=$sha|" \
      -e "s|^TIY_PUBLIC_ORIGIN=.*|TIY_PUBLIC_ORIGIN=$origin|" \
      -e "s|^TIY_ALLOWED_LOGINS=.*|TIY_ALLOWED_LOGINS=$logins|" \
      -e "s|^TIY_DATA_DIR=.*|TIY_DATA_DIR=$DATA|" \
      -e "s|^TIY_RUN_DIR=.*|TIY_RUN_DIR=$RUN|" \
      -e "s|^TIY_BACKUP_PARENT=.*|TIY_BACKUP_PARENT=$PARENT|" \
      "$REPO/deploy/example.env" | grep -v '^#' | grep -v '^$'
  echo "TIY_MODE=$mode"
}
render_env | write_file "$ENVFILE" 0600 root:root

# ---------------------------------------------------------------- 6. build and start
step "6. Build and start (neither container gets a network)"
if [ "$dry" = 1 ]; then
  say "DRY-RUN would run: docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml build"
  say "DRY-RUN would run: docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml up -d --wait --wait-timeout 300"
else
  dc build
  dc up -d --wait --wait-timeout 300 || { dc ps; die "the stack did not become healthy. See: docker compose -p $PROJECT logs"; }
  say "healthy"
fi

# ---------------------------------------------------------------- 7. nftables
step "7. Firewall rule: the development account cannot connect to the app over the tailnet interface"
nft_content() {
  local v6=""
  if [ -n "$ts_ip6" ]; then
    v6="    meta skuid $agent_uid ip6 daddr $ts_ip6 tcp dport { $TIY_PROD_PORT, $TIY_STAGING_PORT } counter drop comment \"no development-agent access to the app\""
  fi
  cat <<NFT
# Managed by deploy/install-production.sh. Own table only: other rules are never flushed or touched.
table inet tiy
delete table inet tiy
table inet tiy {
  chain output {
    type filter hook output priority 0; policy accept;
    meta skuid $agent_uid ip daddr $ts_ip4 tcp dport { $TIY_PROD_PORT, $TIY_STAGING_PORT } counter drop comment "no development-agent access to the app"
$v6
  }
}
NFT
}
unit_nft() {
  cat <<UNIT
[Unit]
Description=This Is You: keep the development account away from the app's tailnet ports
After=nftables.service network-pre.target
Before=tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_FILE
ExecStop=/usr/sbin/nft delete table inet tiy

[Install]
WantedBy=multi-user.target
UNIT
}
run install -d -m 0755 -o root -g root /etc/tiy
nft_content | write_file "$NFT_FILE" 0644 root:root
unit_nft | write_file "/etc/systemd/system/$NFT_UNIT" 0644 root:root
if [ "$dry" = 1 ]; then say "DRY-RUN would run: nft -c -f $NFT_FILE (syntax check), systemctl daemon-reload, systemctl enable $NFT_UNIT, systemctl restart $NFT_UNIT"; else
  nft -c -f "$NFT_FILE" || die "the nftables rule did not pass its syntax check. Nothing was applied."
  systemctl daemon-reload; systemctl enable "$NFT_UNIT" >/dev/null; systemctl restart "$NFT_UNIT"
fi

# ---------------------------------------------------------------- 8. publish
step "8. Publish on the tailnet, port $PORT only"
current_serve
state="$(tiy_port_state "$serve_now" "$PORT" "$SOCKET")"
case "$state" in
  conflict) die "tailscale started using port $PORT while this ran. Nothing was published." ;;
  ours) say "already published: $origin" ;;
  free)
    # --bg adds this one mapping. No reset, no replacement of any other mapping, and never funnel.
    if [ "$dry" = 1 ]; then say "DRY-RUN would run: tailscale serve --bg --https=$PORT unix:$SOCKET"; else tailscale serve --bg --https="$PORT" "unix:$SOCKET"; fi ;;
esac
if [ "$dry" = 0 ]; then
  current_serve
  [ "$(tiy_funnel_state "$serve_now" "$PORT")" = off ] || die "Funnel is on for port $PORT. Run: tailscale funnel --https=$PORT off"
  say "funnel is off for port $PORT"
fi

# ---------------------------------------------------------------- 9. backup timer
step "9. Daily encrypted backup timer ($UNIT)"
write_file "/etc/systemd/system/$UNIT.service" 0644 root:root <<UNIT
[Unit]
Description=This Is You ($mode): encrypted backup to the backup drive
After=docker.service

[Service]
Type=oneshot
# Fails, and shows in systemctl status, when the drive is not connected. Nothing is written elsewhere.
ExecStart=/usr/bin/docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml --project-directory $RELEASE exec -T app python -m this_is_you backup
UNIT
write_file "/etc/systemd/system/$UNIT.timer" 0644 root:root <<UNIT
[Unit]
Description=Daily encrypted backup of This Is You ($mode)

[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
# Runs at the next start if the machine was off when it was due.
Persistent=true

[Install]
WantedBy=timers.target
UNIT
run systemctl daemon-reload
if [ "$mode" = production ]; then run systemctl enable --now "$UNIT.timer"; else say "staging timer installed but not enabled. test-restore.sh makes its own backup."; fi

# ---------------------------------------------------------------- 10. verification
step "10. Verification"
report="$REPORTS/readiness-$(date -u +%Y%m%dT%H%M%SZ).txt"
if [ "$skip_verify" = 1 ]; then say "skipped (--skip-verify)"
elif [ "$dry" = 1 ]; then say "DRY-RUN would run: $HERE/verify-readiness.sh --$mode --agent-user $agent_user, saving its sanitized output to $report"
else
  if "$HERE/verify-readiness.sh" "--$mode" --agent-user "$agent_user" | tee "$report"; then rc=0; else rc=$?; fi
  chmod 0600 "$report"; say "report saved: $report"
  [ "$rc" = 0 ] || say "Some checks FAILED. Read the report. Nothing has been imported, so nothing is at risk yet."
fi

# ---------------------------------------------------------------- next steps
step "Next steps (you do these; the passphrase is typed by you and is never seen by this script)"
cat <<NEXT
  1. Set the sign-in passphrase:
       sudo docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml exec app python -m this_is_you set-passphrase
  2. Set the backup passphrase (write it down somewhere that is not this machine):
       sudo docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml exec app python -m this_is_you backup-key set
  3. Paste deploy/tailscale-acl-snippet.json into the Tailscale admin console (only the owner can). See docs/deployment.md.
  4. Open $origin from the authorized devices.
NEXT
[ "$dry" = 1 ] && say "Dry run finished. Nothing was changed."
exit 0

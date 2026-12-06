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
# Nothing from the checkout is sourced or run as root until it has been verified (section "Trust" in docs/deployment.md).
# Plan: verify this checkout, stage the exact HEAD commit into a root-only directory, then re-run this script from there.
# Every later step (lib.sh, the env template, verify-readiness.sh) comes from that staged, root-owned copy.
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -P "$HERE/.." && pwd)"

# BEGIN verify-tree (the self-test in deploy/test/ extracts this function, so keep the markers)
# tiy_verify_tree DIR OK_UID [CEILING]: succeeds only if everything under DIR is a plain file or directory (no symlinks),
# owned by root or OK_UID, and not writable by group or others, and every parent directory of DIR up to / (or up to,
# not including, CEILING) is owned by root or OK_UID and not writable by group or others. Prints each problem.
tiy_verify_tree() {
  local dir="$1" ok_uid="$2" ceiling="${3:-}" bad=0 rec u m y p
  if [ -L "$dir" ] || [ ! -d "$dir" ]; then echo "not a real directory: $dir" >&2; return 1; fi
  dir="$(cd -P "$dir" && pwd)"
  while IFS= read -r -d '' rec; do
    IFS=' ' read -r u m y p <<<"$rec"
    case "$y" in f|d) ;; *) echo "not a plain file or directory (type $y): $p" >&2; bad=1; continue ;; esac
    if [ "$u" != 0 ] && [ "$u" != "$ok_uid" ]; then echo "owned by uid $u: $p" >&2; bad=1; fi
    if [ $(( 8#$m & 8#022 )) != 0 ]; then echo "writable by group or others (mode $m): $p" >&2; bad=1; fi
  done < <(find "$dir" -printf '%U %m %y %p\0')
  p="$dir"
  while [ "$p" != / ]; do
    p="$(dirname "$p")"
    if [ -n "$ceiling" ] && [ "$p" = "$ceiling" ]; then break; fi
    read -r u m < <(stat -c '%u %a' "$p")
    if [ "$u" != 0 ] && [ "$u" != "$ok_uid" ]; then echo "parent directory owned by uid $u: $p" >&2; bad=1; fi
    if [ $(( 8#$m & 8#022 )) != 0 ]; then echo "parent directory writable by group or others (mode $m): $p" >&2; bad=1; fi
  done
  return "$bad"
}
# END verify-tree

mode=production dry=0 logins="${TIY_ALLOWED_LOGINS:-}" agent_user=agent origin="" ref=HEAD skip_verify=0 staged=""
orig_args=("$@")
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
    --staged) staged="${2:?}"; shift ;;   # internal: set by the first stage when it re-runs itself from the staged copy
    -h|--help) usage 0 ;;
    *) echo "Unknown option: $1" >&2; usage 2 >&2 ;;
  esac
  shift
done
boot_die() { printf 'ABORT: %s\n' "$*" >&2; exit 1; }
if [ "$(id -u)" = 0 ]; then enforce=1; else enforce=0; fi
if [ "$dry" = 0 ] && [ "$enforce" = 0 ]; then boot_die "run this with sudo (or use --dry-run to look first)."; fi

# Who may own the code that runs as root: root, and the person who ran sudo. Never the development account.
ok_uid="${SUDO_UID:-0}"
case "$ok_uid" in ""|*[!0-9]*) boot_die "SUDO_UID is not a number." ;; esac
if [ -n "$staged" ]; then ok_uid=0; fi
if id -u "$agent_user" >/dev/null 2>&1 && [ "$(id -u "$agent_user")" = "$ok_uid" ] && [ "$ok_uid" != 0 ]; then
  boot_die "this was started through sudo by the development account ($agent_user). Run it as the admin."
fi

bootstrap_check() { # DIR...: verify trees, abort (as root) or just warn (not root, dry run only)
  local d problems
  for d in "$@"; do
    if problems="$(tiy_verify_tree "$d" "$ok_uid" 2>&1)"; then continue; fi
    if [ "$enforce" = 1 ]; then printf '%s\n' "$problems" >&2; boot_die "$d is not safe to run as root (see above). Run the installer from a checkout that only root or you can write, in directories only root or you can write. Nothing was changed."; fi
    printf '%s\n' "$problems" | head -n 3 >&2
    echo "NOTE dry run as a normal user: $d would be REFUSED when run with sudo ($(printf '%s\n' "$problems" | wc -l) problems, first few above)." >&2
  done
}
if [ -n "$staged" ]; then
  bootstrap_check "$HERE"     # the staged copy: everything root-owned
else
  gd="$REPO/.git"; gd_dirs=()
  if [ -f "$gd" ]; then gd="$(sed -n 's/^gitdir: //p' "$gd")"; fi   # a linked worktree keeps its git data elsewhere
  [ -d "$gd" ] || boot_die "no git data found for $REPO. The installer needs a git checkout."
  gd_dirs+=("$gd")
  if [ -f "$gd/commondir" ]; then gd_dirs+=("$(cd -P "$gd" && cd -P "$(cat commondir)" && pwd)"); fi
  bootstrap_check "$HERE" "${gd_dirs[@]}"
  # Stage the exact commit. The tree must be clean, so what runs is what is committed.
  git_safe() { GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c safe.directory="$REPO" -C "$REPO" "$@"; }
  if [ -n "$(git_safe status --porcelain --untracked-files=no)" ]; then
    if [ "$dry" = 1 ]; then echo "NOTE the tree has uncommitted changes. A real run would refuse until they are committed."; else boot_die "uncommitted changes in $REPO. Commit them first: only a committed tree is installed."; fi
  fi
  full_sha="$(git_safe rev-parse --verify "$ref^{commit}")" || boot_die "cannot resolve $ref"
  if [ "$dry" = 1 ]; then
    echo "DRY-RUN would stage commit $full_sha with git archive into a root-only temp directory, then re-run $HERE/install-production.sh from there."
    staged_dir="" # the rest of the dry run reads this checkout, which is harmless without root
  else
    staged_dir="$(mktemp -d /run/tiy-stage.XXXXXX)"; chmod 0755 "$staged_dir"
    git_safe archive "$full_sha" | tar -x --no-same-owner --no-same-permissions -C "$staged_dir"
    chown -R root:root "$staged_dir"; chmod -R go-w "$staged_dir"
    printf '%s\n' "$full_sha" >"$staged_dir/.tiy-sha"; chmod 0644 "$staged_dir/.tiy-sha"
    exec "$staged_dir/deploy/install-production.sh" --staged "$staged_dir" "${orig_args[@]}"
  fi
fi
# From here on the code comes from a verified location (or this is a harmless non-root dry run).
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"
sha=""
if [ -n "$staged" ]; then
  [ "$staged" = "$REPO" ] || boot_die "staged directory mismatch."
  sha="$(cut -c1-12 "$REPO/.tiy-sha")"
else
  sha="$(printf '%s' "$full_sha" | cut -c1-12)"
fi

tiy_configure "$mode" || boot_die "unusable paths or port (see above)."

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

[ "$dry" = 1 ] && say "DRY RUN: nothing below is changed. Read-only probes still run."
# Destination trust: every existing ancestor of the root and of the backup parent must be a real directory that only root
# (or the admin who ran sudo) can write, otherwise the agent could swap a directory entry that root-run units later follow.
for d in "$ROOT" "$PARENT"; do
  if problems="$(tiy_verify_ancestors "$d" "$ok_uid" 2>&1)"; then continue; fi
  if [ "$enforce" = 1 ]; then printf '%s\n' "$problems" >&2; die "$d has an untrusted ancestor (see above). Nothing was changed."; fi
  printf '%s\n' "$problems" | head -n 3 >&2
  say "NOTE dry run as a normal user: a real run would REFUSE $d (untrusted ancestor, first few problems above)."
done
# Every installed deployment records its own paths and port here. Whatever the defaults, a new install must not equal or nest
# with another recorded deployment (it would rewrite that one's env, release and socket), nor reuse its port.
DEPLOY_D="$TIY_DEPLOY_D"
tiy_check_overlap "$DEPLOY_D" "$PROJECT" || die "this deployment overlaps another installed one (see above). Nothing was changed. Choose other TIY_ROOT, TIY_BACKUP_PARENT or TIY_PORT values."
[ -n "$logins" ] || die "give --allowed-logins (comma-separated tailnet logins allowed to sign in)."
# An empty parsed list would switch the app's identity check off, so it is refused, as is any entry that is not name@domain.
logins="$(tiy_validate_logins "$logins")" || die "--allowed-logins must be one or more logins like name@example.com, separated by commas."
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
serve_now="$(mktemp)"; before_pub="$(mktemp)"
created=0 publish_done=0   # created=1 only after our serve command succeeded AND the read-back showed exactly our mapping (host:port, "/" handler, our socket)
manual_off() { say "To remove it yourself, first look: tailscale serve status. If port $PORT is ours (host $pubkey, path /, proxy unix:$SOCKET), run: tailscale serve --https=$PORT off (this removes only that one port's mapping; never use 'tailscale serve reset')."; }
# Removes only the mapping this run created, and only if a fresh read still shows exactly that mapping. When ownership is
# uncertain it leaves everything alone and prints what to do. A mapping that existed before this run is never touched.
rollback_publish() {
  [ "$created" = 1 ] || { say "this run did not confirm creating a mapping on port $PORT, so nothing is removed (a mapping already there is left exactly as it was)"; return 0; }
  created=0
  if ! { tailscale serve status --json >"$serve_now" 2>/dev/null && tiy_serve_json_ok "$serve_now"; }; then
    say "WARNING: could not re-read the serve config, so ownership of port $PORT is uncertain and it is left in place."; manual_off; return 0
  fi
  if [ "$(tiy_port_state "$serve_now" "$PORT" "$SOCKET" "$pubkey")" != ours ]; then
    say "WARNING: port $PORT no longer matches exactly our mapping (another change happened, or it is not ours). Left in place."; manual_off; return 0
  fi
  say "ROLLBACK: removing only the mapping this run created on port $PORT"
  tailscale serve --https="$PORT" off || { say "WARNING: 'tailscale serve --https=$PORT off' failed."; manual_off; }
  if tailscale serve status --json >"$serve_now" 2>/dev/null && tiy_serve_equal "$before_pub" "$serve_now"; then say "the serve config is identical to the snapshot taken before publishing"
  else say "WARNING: the serve config differs from the snapshot taken before publishing, or could not be read. Check: tailscale serve status"; fi
}
cleanup() {
  if [ "$created" = 1 ] && [ "$publish_done" = 0 ]; then rollback_publish || true; fi   # any unexpected exit after publishing
  rm -f "$serve_now" "$before_pub"; if [ -n "$staged" ]; then rm -rf "$staged"; fi
}
trap cleanup EXIT
# A failed or unreadable query is never treated as an empty config: that could hide a mapping on our port.
# Only a machine without tailscale (dry run) gets an empty one.
current_serve() {
  if have tailscale; then
    if tailscale serve status --json >"$serve_now" 2>/dev/null && tiy_serve_json_ok "$serve_now"; then return 0; fi
    if [ "$dry" = 1 ]; then echo "NOTE could not read tailscale serve status here; a real run would abort. Using an empty config for this dry run."; echo '{}' >"$serve_now"; return 0; fi
    die "could not read 'tailscale serve status --json' (or it was not valid). Nothing was changed. Check that tailscaled is running and that you are root."
  fi
  echo '{}' >"$serve_now"
}
current_serve
pubkey="${origin#https://}"   # host:port, the key Tailscale uses for the Web mapping
state="$(tiy_port_state "$serve_now" "$PORT" "$SOCKET" "$pubkey")"
say "tailscale port $PORT: $state"
[ "$state" != conflict ] || die "tailscale already uses port $PORT for something else. Nothing was changed. Choose another port with TIY_PORT, or look with: tailscale serve status"
for p in $(tiy_ports "$DEPLOY_D"); do   # archive ports only: another app's port is none of our business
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

# The marker lives on a drive the app can write, so root never creates or changes it. It is created by the service
# account (so a planted symlink can only point where that account could already write), and an existing symlink or
# non-regular file is refused without being followed.
ensure_marker() {
  local marker="$DRIVE/.this-is-you-backups"
  if [ -L "$marker" ]; then die "$marker is a symlink. Remove it yourself; it was not followed."; fi
  if [ -e "$marker" ] && [ ! -f "$marker" ]; then die "$marker exists but is not a regular file. Refusing to use it."; fi
  have setpriv || [ "$dry" = 1 ] || die "setpriv (util-linux) is required."
  run setpriv --reuid=10001 --regid=10001 --clear-groups sh -c 'set -C; [ -f "$1" ] || : >"$1"' sh "$marker"
}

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
    [ ! -L "$DRIVE" ] || die "$DRIVE is a symlink. Refusing to touch it."
    run chown -h 10001:10001 "$DRIVE"
    run chmod 0700 "$DRIVE"
    ensure_marker
    say "backup drive ready at $DRIVE"
  else
    run install -d -m 0700 -o root -g root "$DRIVE"
    say "NOTE: nothing is mounted at $DRIVE, so backups stay off until a drive is. Mount it, then run this again."
  fi
else
  run install -d -m 0711 -o root -g root "$PARENT"
  run install -d -m 0700 -o 10001 -g 10001 "$DRIVE"
  ensure_marker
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
rel="$ROOT/release/$sha"
if [ -d "$rel" ] && [ -f "$rel/.complete" ]; then say "release $sha already in place"; else
  run rm -rf "$rel"
  run install -d -m 0755 -o root -g root "$rel"
  if [ "$dry" = 1 ]; then say "DRY-RUN would run: copy the staged, verified tree of commit $sha into $rel, then chown -R root:root"; else
    # $REPO is the staged copy made from the exact commit, so this is the same tree that was verified.
    cp -a "$REPO/." "$rel/"; rm -f "$rel/.tiy-sha"
    chown -R root:root "$rel"; touch "$rel/.complete"
  fi
fi
run ln -sfn "$rel" "$RELEASE"

# ---------------------------------------------------------------- 5. env file
step "5. Environment file (no secrets in it)"
render_env() {
  # Rendered from the staged deploy/example.env, so the template is the one reference for what exists.
  sed -e "s|^TIY_VERSION=.*|TIY_VERSION=$sha|" \
      -e "s|^TIY_PUBLIC_ORIGIN=.*|TIY_PUBLIC_ORIGIN=$origin|" \
      -e "s|^TIY_ALLOWED_LOGINS=.*|TIY_ALLOWED_LOGINS=$logins|" \
      -e "s|^TIY_DATA_DIR=.*|TIY_DATA_DIR=$DATA|" \
      -e "s|^TIY_RUN_DIR=.*|TIY_RUN_DIR=$RUN|" \
      -e "s|^TIY_BACKUP_PARENT=.*|TIY_BACKUP_PARENT=$PARENT|" \
      "$HERE/example.env" | grep -v '^#' | grep -v '^$'
  echo "TIY_MODE=$mode"
}
render_env | write_file "$ENVFILE" 0600 root:root

# ---------------------------------------------------------------- 6. build and start
step "6. Build and start (neither container gets a network)"
# An earlier version of this project also ran "proxy" and "net" containers (a Tailscale proxy with its state and key). The
# new compose file no longer has them, so compose would leave them running as orphans. Retire every container of this
# project that is not app or reader. Volumes are kept (they may hold the old node's state); the node itself must be
# removed in the Tailscale admin console.
if [ "$dry" = 1 ]; then
  say "DRY-RUN would run: docker ps -a --filter label=com.docker.compose.project=$PROJECT, then docker rm -f every container whose service is not app or reader (legacy proxy, net)"
elif have docker; then
  legacy="$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT" --format '{{.ID}} {{.Label "com.docker.compose.service"}}' | tiy_unexpected_services)" || die "could not list the containers of project $PROJECT."
  if [ -n "$legacy" ]; then
    say "retiring legacy containers of project $PROJECT: $(echo $legacy)"
    # shellcheck disable=SC2086
    docker rm -f $legacy >/dev/null || die "could not remove the legacy containers."
    say "NOTE the old proxy may still be listed as a device in the Tailscale admin console and its state volume may remain: remove the device there, and review with: docker volume ls --filter label=com.docker.compose.project=$PROJECT"
  fi
fi
if [ "$dry" = 1 ]; then
  say "DRY-RUN would run: docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml build"
  say "DRY-RUN would run: docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml up -d --remove-orphans --wait --wait-timeout 300"
else
  dc build
  dc up -d --remove-orphans --wait --wait-timeout 300 || { dc ps; die "the stack did not become healthy. See: docker compose -p $PROJECT logs"; }
  say "healthy"
fi

# ---------------------------------------------------------------- 7. nftables
step "7. Firewall rule: the development account cannot connect to the app over the tailnet interface"
# One table, rendered from every installed deployment (a record per project in /etc/tiy/deployments.d) plus this run's,
# so installing one deployment never removes the other's rule and never blocks a port no archive deployment owns. The file is applied
# by a single nft -f, which is one atomic transaction (the old table is replaced, never absent in between).
nft_content() { # only ports recorded by installed archive deployments, plus this one
  { tiy_nft_lines "$DEPLOY_D"; echo "$agent_uid $PORT"; } | tiy_nft_render "$ts_ip4" "$ts_ip6"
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
ExecReload=/usr/sbin/nft -f $NFT_FILE
ExecStop=/usr/sbin/nft delete table inet tiy

[Install]
WantedBy=multi-user.target
UNIT
}
run install -d -m 0755 -o root -g root /etc/tiy "$DEPLOY_D"
tiy_record_render "$agent_uid" | write_file "$DEPLOY_D/$PROJECT" 0644 root:root
nft_content | write_file "$NFT_FILE" 0644 root:root
unit_nft | write_file "/etc/systemd/system/$NFT_UNIT" 0644 root:root
if [ "$dry" = 1 ]; then say "DRY-RUN would run: nft -c -f $NFT_FILE (syntax check), systemctl daemon-reload, systemctl enable $NFT_UNIT, systemctl reload-or-restart $NFT_UNIT"; else
  nft -c -f "$NFT_FILE" || die "the nftables rule did not pass its syntax check. Nothing was applied."
  systemctl daemon-reload; systemctl enable "$NFT_UNIT" >/dev/null
  # reload-or-restart: an active unit re-applies the file in place (atomic); only a stopped one is started.
  systemctl reload-or-restart "$NFT_UNIT"
fi

# ---------------------------------------------------------------- 7a. backup timer (before publishing)
step "7a. Daily encrypted backup timer ($UNIT)"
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
run systemctl daemon-reload || die "systemctl daemon-reload failed. Nothing was published."
if [ "$mode" = production ]; then run systemctl enable --now "$UNIT.timer" || die "could not enable the backup timer. Nothing was published."; else say "staging timer installed but not enabled. test-restore.sh makes its own backup."; fi

# ---------------------------------------------------------------- 7b. local checks, BEFORE anything is published
step "7b. Local isolation checks before publishing (agent account, containers, outbound denial)"
report="$REPORTS/readiness-$(date -u +%Y%m%dT%H%M%SZ).txt"
# One call, so the same environment (root, backup parent, effective port) reaches the checker in every stage.
verify() { # STAGE: pre or post
  env TIY_ROOT="$ROOT" TIY_PORT="$PORT" TIY_BACKUP_PARENT="$PARENT" "$HERE/verify-readiness.sh" "--$mode" --agent-user "$agent_user" --stage "$1"
}
if [ "$skip_verify" = 1 ]; then say "SKIPPED (--skip-verify). Publishing without the pre-publish checks; the final exit status will be non-zero."
elif [ "$dry" = 1 ]; then say "DRY-RUN would run: $HERE/verify-readiness.sh --$mode --agent-user $agent_user --stage pre (aborts before publishing if any check fails), saving to $report"; "$HERE/verify-readiness.sh" "--$mode" --stage pre --dry-run | sed 's/^/    | /'
else
  if verify pre | tee "$report"; then pre_rc=0; else pre_rc=${PIPESTATUS[0]}; fi
  chmod 0600 "$report"
  [ "$pre_rc" = 0 ] || die "local checks FAILED (listed above as FAIL lines; report $report). Nothing was published to the tailnet. Fix them and run this again."
fi

# ---------------------------------------------------------------- 8. publish
step "8. Publish on the tailnet, port $PORT only (last step that changes state and can fail)"
fail_published() { # MSG: undo what this run published if it provably is ours (only that), then stop
  rollback_publish; die "$* Only a mapping this run provably created was removed (see above); anything else was left as it was."
}
current_serve
cp "$serve_now" "$before_pub"
state="$(tiy_port_state "$serve_now" "$PORT" "$SOCKET" "$pubkey")"
case "$state" in
  conflict) die "tailscale started using port $PORT while this ran. Nothing was published." ;;
  ours) say "already published: $origin (it existed before this run, so a failure below will leave it in place)" ;;
  free)
    # --bg adds this one mapping. No reset, no replacement of any other mapping, and never funnel.
    if [ "$dry" = 1 ]; then say "DRY-RUN would run: tailscale serve --bg --https=$PORT unix:$SOCKET"; else
      tailscale serve --bg --https="$PORT" "unix:$SOCKET" || { manual_off; fail_published "tailscale serve failed, so ownership of port $PORT is uncertain and it was not touched."; }
      # Ownership is confirmed only by a read-back that shows exactly our host:port, "/" route and socket.
      if current_serve && [ "$(tiy_port_state "$serve_now" "$PORT" "$SOCKET" "$pubkey")" = ours ]; then created=1
      else manual_off; fail_published "tailscale serve returned success but the read-back does not show exactly our mapping on port $PORT."; fi
    fi ;;
esac
if [ "$dry" = 0 ]; then
  # Read it back: exactly our one mapping on this port, nothing else changed, and Funnel off.
  current_serve
  cp "$serve_now" "$REPORTS/serve-after-publish.json"; cp "$before_pub" "$REPORTS/serve-before-publish.json"; chmod 0600 "$REPORTS"/serve-*-publish.json
  [ "$(tiy_port_state "$serve_now" "$PORT" "$SOCKET" "$pubkey")" = ours ] || fail_published "after publishing, port $PORT is not mapped (HTTPS, on $pubkey, no foreground override) to exactly $SOCKET (check failed: serve read-back)."
  say "port $PORT maps to exactly $SOCKET on $pubkey over HTTPS"
  if [ "$state" = free ] && ! changes="$(tiy_serve_unchanged "$before_pub" "$serve_now" "$PORT")"; then fail_published "publishing changed other mappings (check failed: serve unchanged): $(echo $changes)."; fi
  [ "$(tiy_funnel_state "$serve_now" "$PORT")" = off ] || fail_published "Funnel is on for port $PORT (check failed: funnel off)."
  say "funnel is off for port $PORT"
else
  say "DRY-RUN would then read tailscale serve status again and require exactly one mapping $PORT -> $SOCKET with Funnel off, with every earlier mapping unchanged (before/after JSON saved under $REPORTS)"
fi

# ---------------------------------------------------------------- 10. verification
step "10. Verification after publishing (mapping, listeners, the app's own probes)"
exit_code=0
if [ "$skip_verify" = 1 ]; then say "skipped (--skip-verify)"; exit_code=4; publish_done=1
elif [ "$dry" = 1 ]; then say "DRY-RUN would run: $HERE/verify-readiness.sh --$mode --agent-user $agent_user --stage post, appending to $report. If it fails, roll back only a mapping created by this run and exit non-zero naming the failed checks."; "$HERE/verify-readiness.sh" "--$mode" --stage post --dry-run | sed 's/^/    | /'
else
  if verify post | tee -a "$report"; then rc=0; else rc=${PIPESTATUS[0]}; fi
  chmod 0600 "$report"; say "report saved: $report"
  if [ "$rc" != 0 ]; then
    exit_code=1
    say "READINESS FAILED. These checks failed (names only):"; grep '^FAIL' "$report" | sed 's/^/  /' || true
    rollback_publish
    say "Fix the failures and run this again."
  else publish_done=1; fi
fi
if [ "$dry" = 1 ]; then
  say ""
  say "DRY-RUN order: accounts, directories, baselines, release, env file, compose build and up, firewall record and rules, backup timer, pre-publish readiness, THEN tailscale serve, read-back, post-publish readiness (rollback of this run's own mapping on failure)."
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
[ "$exit_code" = 0 ] || say "EXIT $exit_code: the installation is not verified."
exit "$exit_code"

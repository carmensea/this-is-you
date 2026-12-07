#!/bin/bash
# The one privileged entry point. Run once by the admin with sudo. Safe to run again.
#
#   sudo deploy/install-production.sh --allowed-logins you@example.com            # production: /srv/this-is-you, https://archive.<tailnet>.ts.net
#   sudo deploy/install-production.sh --staging --allowed-logins you@example.com  # staging copy: /srv/this-is-you-staging, https://archive-staging.<tailnet>.ts.net
#   deploy/install-production.sh --dry-run [--staging] --allowed-logins ...       # prints every action, changes nothing
#   Options: --ts-hostname NAME, --retire-legacy-host-mapping (staging installs made by the older design), TIY_TS_AUTHKEY_FILE=FILE (unattended join).
#
# Each deployment gets its OWN tailscaled (a systemd unit, userspace networking, its own private Tailscale node) and publishes
# the app on that node only. It never reads, prints or logs a passphrase, a record or an auth key, and never changes the host's
# main Tailscale node or its serve config.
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

mode=production dry=0 logins="${TIY_ALLOWED_LOGINS:-}" agent_user=agent ref=HEAD skip_verify=0 staged="" retire_legacy=0 ts_hostname_arg=""
orig_args=("$@")
usage() { sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --staging) mode=staging ;;
    --production) mode=production ;;
    --dry-run) dry=1 ;;
    --allowed-logins) logins="${2:?--allowed-logins needs a value}"; shift ;;
    --agent-user) agent_user="${2:?}"; shift ;;
    --ts-hostname) ts_hostname_arg="${2:?--ts-hostname needs a value}"; shift ;;
    --retire-legacy-host-mapping) retire_legacy=1 ;;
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

[ -z "$ts_hostname_arg" ] || export TIY_TS_HOSTNAME="$ts_hostname_arg"
tiy_configure "$mode" || boot_die "unusable paths or hostname (see above)."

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
# Every installed deployment records its own paths, hostname and UDP port here. Whatever the defaults, a new install must not
# equal or nest with another recorded deployment (it would rewrite that one's env, release and socket), nor reuse its node name or port.
DEPLOY_D="$TIY_DEPLOY_D"
tiy_check_overlap "$DEPLOY_D" "$PROJECT" || die "this deployment overlaps another installed one (see above). Nothing was changed. Choose other TIY_ROOT, TIY_BACKUP_PARENT, --ts-hostname or TIY_TS_UDP_PORT values."
[ -n "$logins" ] || die "give --allowed-logins (comma-separated tailnet logins allowed to sign in)."
# An empty parsed list would switch the app's identity check off, so it is refused, as is any entry that is not name@domain.
logins="$(tiy_validate_logins "$logins")" || die "--allowed-logins must be one or more logins like name@example.com, separated by commas."
authkey_file="${TIY_TS_AUTHKEY_FILE:-}"
login_timeout="${TIY_TS_LOGIN_TIMEOUT:-600}"
case "$login_timeout" in ""|*[!0-9]*) die "TIY_TS_LOGIN_TIMEOUT must be a number of seconds." ;; esac
say "Mode: $mode  root: $ROOT  project: $PROJECT  tailscale node name: $TS_HOST"

# ---------------------------------------------------------------- 0. preflight (read-only)
step "0. Preflight"
for tool in docker tailscale tailscaled python3 git systemctl; do
  if have "$tool"; then say "found $tool"; elif [ "$dry" = 1 ]; then say "NOTE $tool not found here (needed for a real run)"; else die "$tool is required."; fi
done
if [ "$retire_legacy" = 1 ] && [ "$dry" = 0 ]; then have nft || die "nft is required to retire the old firewall table."; fi
agent_uid=""
if id -u "$agent_user" >/dev/null 2>&1; then agent_uid="$(id -u "$agent_user")"; say "development account: $agent_user (uid $agent_uid)"
elif [ "$dry" = 1 ]; then agent_uid=1001; say "NOTE no account $agent_user here, using uid 1001 for the dry run"
else die "no account named $agent_user. Pass --agent-user NAME for the account the development agents use."; fi
[ "$agent_uid" != 0 ] || die "the development account cannot be root."
tsd_bin="$(command -v tailscaled 2>/dev/null || true)"; [ -n "$tsd_bin" ] || tsd_bin=/usr/sbin/tailscaled

if [ -n "$authkey_file" ]; then
  if [ -e "$authkey_file" ] || [ "$dry" = 0 ]; then
    if problems="$(tiy_authkey_file_ok "$authkey_file" 0 2>&1)"; then :
    elif [ "$dry" = 1 ] && [ "$enforce" = 0 ]; then say "NOTE dry run as a normal user: a real run would REFUSE the key file: $problems"
    else printf '%s\n' "$problems" >&2; die "TIY_TS_AUTHKEY_FILE is not acceptable (see above). Nothing was changed."; fi
  else say "NOTE $authkey_file does not exist here; a real run would require it to be a root-owned file, mode 0600 or tighter."; fi
  say "unattended join: the auth key will be read from $authkey_file by tailscale itself and is never printed or logged"
else
  say "interactive join: a one-time login link will be printed; open it in a browser and approve the node (waits up to ${login_timeout}s)"
fi

# The host's MAIN node is only ever read. Its serve config is saved now and compared at the end: it must be unchanged.
tmpd="$(mktemp -d)"; chmod 0700 "$tmpd"
main_before="$tmpd/main-serve-before.json"; main_after="$tmpd/main-serve-after.json"; serve_now="$tmpd/serve-now.json"; used_udp="$tmpd/used-udp"
main_snap=0
if have tailscale && tailscale serve status --json >"$main_before" 2>/dev/null && tiy_serve_json_ok "$main_before"; then main_snap=1; say "saved the host node's serve config (read-only) to compare after the install"
else say "NOTE could not read the host node's serve config here, so 'unchanged' cannot be proven by this run."; fi

# The expected tailnet: the suffix of the host's MAIN node (read-only). The new node must join exactly this tailnet, or an auth key
# or login from another tailnet would register a name that looks right and the app would trust and publish it.
expected_suffix=""
if have tailscale && tailscale status --json >"$tmpd/main-status.json" 2>/dev/null && expected_suffix="$(tiy_tailnet_suffix_from_status "$tmpd/main-status.json" 2>"$tmpd/suffix.err")"; then
  say "expected tailnet (from the host's main node, read-only): $expected_suffix"
elif [ "$dry" = 1 ]; then expected_suffix="<tailnet>.ts.net"; say "NOTE the host's main node status could not be read here; a real run needs it (the new node's name must be $TS_HOST.<the host's tailnet suffix> exactly)."
else cat "$tmpd/suffix.err" >&2 2>/dev/null || true; die "cannot read the host's main Tailscale node (tailscale status --json, Running, with a MagicDNS name) to learn which tailnet this archive must join. Start the host's node and run this again. Nothing was changed."; fi

# Legacy design: an older install published on the host node (host:PORT -> our socket) with an nftables drop rule.
legacy_pending=0; legacy_port=""; legacy_uid=""; main_dns=""; main_ip4=""; main_ip6=""; out=""
legacy_rec="$DEPLOY_D/$PROJECT"
if [ -f "$legacy_rec" ] && tiy_record_is_legacy "$legacy_rec"; then
  if [ "$retire_legacy" = 0 ]; then
    die "$legacy_rec belongs to an install of the older design (published on the host's shared Tailscale node, port $(tiy_record_get "$legacy_rec" port)). Nothing was changed. Run again with --retire-legacy-host-mapping to replace it (it removes only that exact mapping, firewall table, unit and record), or remove them yourself first."
  fi
  legacy_pending=1; legacy_port="$(tiy_record_get "$legacy_rec" port)"; legacy_uid="$(tiy_record_get "$legacy_rec" uid)"
elif [ "$retire_legacy" = 1 ]; then say "NOTE --retire-legacy-host-mapping given but $legacy_rec is not an old-design record: nothing to retire."; fi
# The live table is compared too, not only the saved file: deleting a table that holds a rule added by hand would remove that rule.
# Prints match / differs / absent / error for the live table (see tiy_nft_live_state). A failed listing is never "absent".
legacy_live_nft_state() {
  local rc=0
  [ "$dry" = 1 ] && { echo match; return 0; }
  nft list table inet tiy >"$tmpd/nft-live.txt" 2>"$tmpd/nft-live.err" || rc=$?
  tiy_nft_live_state "$rc" "$tmpd/nft-live.err" "$tmpd/nft-live.txt" "$legacy_uid" "$legacy_port" "$main_ip4" "$main_ip6"
}
# Preflight: succeeds when the live table is exactly the old rules or provably absent; refuses on anything else.
legacy_live_nft_ok() { case "$(legacy_live_nft_state)" in match|absent) return 0;; *) return 1;; esac; }
legacy_manual() {
  cat >&2 <<MAN
Nothing was retired. The old install does not match exactly what this script would remove, so do it by hand if you want it gone:
  1. Look: tailscale serve status        (the old mapping is host:${legacy_port:-PORT} -> unix:$SOCKET; remove only that one: tailscale serve --https=${legacy_port:-PORT} off, never 'serve reset')
  2. Look: cat $NFT_FILE; sudo nft list table inet tiy; systemctl cat $NFT_UNIT    (remove only if they hold nothing but this deployment's rule)
  3. Then: sudo systemctl disable --now $NFT_UNIT; sudo rm -f $NFT_FILE $TIY_SYSTEMD_DIR/$NFT_UNIT; sudo systemctl daemon-reload; sudo rm $legacy_rec
MAN
}
if [ "$legacy_pending" = 1 ]; then
  say "old-design install found (port $legacy_port, uid $legacy_uid). Checking that it matches exactly what --retire-legacy-host-mapping removes:"
  why=""
  if [ "$main_snap" = 0 ]; then why="the host node's serve config could not be read"
  elif ! tailscale status --json >"$tmpd/main-status.json" 2>/dev/null || ! main_dns="$(tiy_status_dns "$tmpd/main-status.json")"; then why="the host node's own name could not be read"
  elif [ "$(tiy_record_get "$legacy_rec" root)" != "$ROOT" ] || [ "$(tiy_record_get "$legacy_rec" socket)" != "$SOCKET" ]; then why="the record's root or socket is not this deployment's"
  elif ! out="$(tiy_legacy_mapping_check "$main_before" "$legacy_port" "$SOCKET" "$main_dns:$legacy_port")"; then why="$out"
  elif tiy_legacy_others_present "$DEPLOY_D" "$PROJECT"; then why="another deployment record shares the old firewall table"
  else
    main_ip4="$(tailscale ip -4 2>/dev/null | head -n1 || true)"; main_ip6="$(tailscale ip -6 2>/dev/null | head -n1 || true)"
    if [ -z "$main_ip4" ]; then why="the host node has no IPv4 address to compare the firewall file with"
    elif ! tiy_legacy_nft_matches "$NFT_FILE" "$legacy_uid" "$legacy_port" "$main_ip4" "$main_ip6"; then why="$NFT_FILE is not exactly the old rule for this one deployment"
    elif ! tiy_legacy_nft_unit_render | cmp -s - "$TIY_SYSTEMD_DIR/$NFT_UNIT"; then why="$TIY_SYSTEMD_DIR/$NFT_UNIT is not exactly the old unit"
    elif ! legacy_live_nft_ok; then why="the LIVE firewall table inet tiy differs from what the old installer rendered for this deployment (something was added, changed or removed by hand)"; fi
  fi
  if [ -n "$why" ]; then printf 'REFUSED: %s\n' "$why" >&2; legacy_manual; die "the old-design install does not match exactly. Nothing was changed."; fi
  say "exact match: mapping host:$legacy_port '/' -> unix:$SOCKET (Funnel off), $NFT_FILE, $NFT_UNIT and the record. They will be removed AFTER the new node is published and verified."
fi

# The node's UDP port: not the host node's 41641, not another deployment's, not in use.
{ have ss && ss -lunH 2>/dev/null | awk '{n = split($4, a, ":"); print a[n]}' || true; } >"$used_udp"
TS_UDP="$(tiy_pick_udp_port "$DEPLOY_D" "$PROJECT" "$used_udp" "${TIY_TS_UDP_PORT:-}")" || die "could not choose a UDP port for this deployment's tailscaled."
say "own tailscaled: unit $TS_UNIT.service, UDP port $TS_UDP, state $TS_DIR (root only), node name $TS_HOST"
origin="https://$TS_HOST.<tailnet>.ts.net"   # a placeholder until the node has joined; the real name is read from the node itself

# State this run created, so a failure removes only that.
created=0 publish_done=0 ts_started=0 was_active=0 was_enabled=0
rollback_node() { # puts the unit back to the state it had before this run (active and enabled recorded separately); keeps state so a re-run does not need a new login
  [ "$ts_started" = 1 ] || return 0
  ts_started=0
  say "ROLLBACK: restoring $TS_UNIT.service to how it was before this run (was active: $was_active, was enabled: $was_enabled; its state under $TS_DIR is kept; if the node already joined, you can also delete the device '$TS_HOST' in the Tailscale admin console)"
  if [ "$was_active" = 0 ]; then systemctl stop "$TS_UNIT.service" >/dev/null 2>&1 || say "WARNING: could not stop $TS_UNIT.service. Run: sudo systemctl stop $TS_UNIT.service"; fi
  if [ "$was_active" = 1 ]; then systemctl start "$TS_UNIT.service" >/dev/null 2>&1 || say "WARNING: $TS_UNIT.service was running before this run and could not be started again. Run: sudo systemctl start $TS_UNIT.service (journalctl -u $TS_UNIT)"; fi
  if [ "$was_enabled" = 0 ]; then systemctl disable "$TS_UNIT.service" >/dev/null 2>&1 || say "WARNING: could not disable $TS_UNIT.service. Run: sudo systemctl disable $TS_UNIT.service"; fi
}
manual_off() { say "To remove the mapping yourself: tailscale --socket=$TS_SOCK serve status, then tailscale --socket=$TS_SOCK serve --https=443 off (this node only; never touch the host's main node)."; }
# Removes only the mapping this run created, and only if a fresh read still shows exactly that mapping.
rollback_publish() {
  [ "$created" = 1 ] || { say "this run did not confirm creating a mapping, so none is removed (a mapping already there is left exactly as it was)"; return 0; }
  created=0
  if ! { tsc serve status --json >"$serve_now" 2>/dev/null && tiy_serve_json_ok "$serve_now"; }; then
    say "WARNING: could not re-read this node's serve config, so ownership of the mapping is uncertain and it is left in place."; manual_off; return 0
  fi
  if [ "$(tiy_single_mapping_state "$serve_now" "$SOCKET" "${origin#https://}:443")" != ours ]; then
    say "WARNING: the node's mapping no longer matches exactly ours. Left in place."; manual_off; return 0
  fi
  say "ROLLBACK: removing only the mapping this run created on this deployment's own node"
  tsc serve --https=443 off || { say "WARNING: 'serve --https=443 off' failed."; manual_off; }
}
rollback_all() { rollback_publish || true; rollback_node || true; }
cleanup() {
  local rc=$?
  if [ "$rc" != 0 ] && [ "$publish_done" = 0 ]; then rollback_all; fi   # any unexpected exit before the install was verified
  rm -rf "${tmpd:?}"; if [ -n "$staged" ]; then rm -rf "${staged:?}"; fi
}
trap cleanup EXIT
# A failed or unreadable query is never treated as an empty config. Only a machine without a node socket (dry run) gets an empty one.
current_serve() { # reads THIS deployment's node
  if have tailscale && [ -S "$TS_SOCK" ]; then
    if tsc serve status --json >"$serve_now" 2>/dev/null && tiy_serve_json_ok "$serve_now"; then return 0; fi
    die "could not read this node's 'serve status --json' (or it was not valid). Check: systemctl status $TS_UNIT"
  fi
  [ "$dry" = 1 ] || die "this deployment's tailscaled socket $TS_SOCK is missing."
  echo '{}' >"$serve_now"
}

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
run install -d -m 0700 -o root -g root "$SECRETS" "$REPORTS" "$TS_DIR" "$TS_STATE"
run install -d -m 0755 -o root -g root "$ROOT/release"
# 0711: the app must pass through this folder to reach the drive, but nothing can list it. The drive itself is 0700.
drive_mounted=0
if [ "$mode" = production ]; then
  run install -d -m 0711 -o root -g root "$PARENT"
  if mountpoint -q "$DRIVE" 2>/dev/null; then
    drive_mounted=1
    [ ! -L "$DRIVE" ] || die "$DRIVE is a symlink. Refusing to touch it."
    run chown -h 10001:10001 "$DRIVE"
    run chmod 0700 "$DRIVE"
    ensure_marker
    say "backup drive ready at $DRIVE"
  else
    # 0711, not 0700: the app runs its own startup checks on this path and must be able to see that it is empty (a 0700 root folder
    # made it crash with "permission denied"). Nobody can list it and the app cannot write to it, so backups fail loudly, never silently.
    run install -d -m 0711 -o root -g root "$DRIVE"
    say "NOTE: nothing is mounted at $DRIVE. The install goes on, and BACKUPS ARE OFF until you mount a drive there and run this again."
  fi
else
  run install -d -m 0711 -o root -g root "$PARENT"
  run install -d -m 0700 -o 10001 -g 10001 "$DRIVE"
  ensure_marker
  say "staging backups go to $DRIVE, on the system disk, because staging holds only synthetic data"
fi
# The record protects this deployment's paths, node name and UDP port from every later install. With an old-design record present
# it is written only after that old install has been retired, so the old record is never lost half-way.
install_record() { run install -d -m 0755 -o root -g root /etc/tiy "$DEPLOY_D"; tiy_record_render | write_file "$DEPLOY_D/$PROJECT" 0644 root:root; }
[ "$legacy_pending" = 1 ] || install_record

# ---------------------------------------------------------------- 3. baselines for the verification
step "3. Baseline (kept root-only, only if not already taken)"
if [ -e "$SS_BEFORE" ]; then say "keeping the earlier listening-socket snapshot"; else
  { have ss && ss -ltnH 2>/dev/null | awk '{print $4}' | sort -u || true; } | write_file "$SS_BEFORE" 0600 root:root
fi

# ---------------------------------------------------------------- 4. this deployment's own tailscale node
step "4. Own Tailscale node '$TS_HOST' (userspace networking, root-only state, no host interface)"
ts_unit_file="$TIY_SYSTEMD_DIR/$TS_UNIT.service"
tiy_ts_unit_render "$tsd_bin" "$TS_UDP" | write_file "$ts_unit_file" 0644 root:root
{ [ "$dry" = 1 ] || ! systemctl is-active --quiet "$TS_UNIT.service" 2>/dev/null; } || was_active=1
{ [ "$dry" = 1 ] || ! systemctl is-enabled --quiet "$TS_UNIT.service" 2>/dev/null; } || was_enabled=1
run systemctl daemon-reload || die "systemctl daemon-reload failed."
if [ "$dry" = 1 ]; then say "DRY-RUN would run: systemctl enable $TS_UNIT.service; systemctl start $TS_UNIT.service (or try-restart it if it is already running, so a changed unit takes effect)"; else
  ts_started=1   # from here a failure restores the recorded active and enabled state
  systemctl enable "$TS_UNIT.service" >/dev/null 2>&1 || die "could not enable $TS_UNIT.service."
  if [ "$was_active" = 1 ]; then systemctl try-restart "$TS_UNIT.service" || die "could not restart $TS_UNIT.service."; else systemctl start "$TS_UNIT.service" || die "could not start $TS_UNIT.service (journalctl -u $TS_UNIT)."; fi
  for _ in $(seq 1 30); do [ -S "$TS_SOCK" ] && tsc status --json >"$tmpd/ts-status.json" 2>/dev/null && tiy_status_state "$tmpd/ts-status.json" >/dev/null && break; sleep 1; done
  [ -S "$TS_SOCK" ] || die "$TS_UNIT.service did not create its control socket $TS_SOCK (journalctl -u $TS_UNIT)."
fi
join_node() {
  local st state dns out pid=0 waited=0 url="" shown=0 up_args rc=0
  up_args=(up --hostname="$TS_HOST" --advertise-tags="$TIY_TAG" --accept-dns=false --accept-routes=false --timeout="${login_timeout}s")
  # No --shields-up: this node exists to receive tailnet connections ("serve"), and shields-up would block them. Exposure is
  # bounded by the ACL and by the fact that the only thing this node does is serve one unix socket.
  if [ "$dry" = 1 ]; then
    if [ -n "$authkey_file" ]; then say "DRY-RUN would run: tailscale --socket=$TS_SOCK ${up_args[*]} --auth-key=file:$authkey_file"
    else say "DRY-RUN would run: tailscale --socket=$TS_SOCK ${up_args[*]}  (prints the one-time login link once, then waits up to ${login_timeout}s while you open it in a browser)"; fi
    return 0
  fi
  st="$tmpd/ts-status.json"
  if tsc status --json >"$st" 2>/dev/null && state="$(tiy_status_state "$st")" && [ "$state" = Running ]; then
    dns="$(tiy_status_dns "$st" || true)"
    case "$dns" in "$TS_HOST".*) say "the node is already joined as $dns"; return 0 ;; esac
    die "this deployment's node is already joined as '$dns', not '$TS_HOST'. Nothing was changed. Remove $TS_STATE (after stopping $TS_UNIT) to start over, or use the existing name with --ts-hostname."
  fi
  out="$tmpd/up.out"; : >"$out"; chmod 0600 "$out"
  if [ -n "$authkey_file" ]; then
    say "joining with the key file (nothing is printed)"
    tiy_authkey_file_ok "$authkey_file" 0 || die "the key file or a directory above it changed since the preflight. Nothing was joined."
    timeout "$((login_timeout + 30))" tailscale --socket="$TS_SOCK" "${up_args[@]}" --auth-key="file:$authkey_file" >"$out" 2>&1 || rc=$?
  else
    timeout "$((login_timeout + 30))" tailscale --socket="$TS_SOCK" "${up_args[@]}" >"$out" 2>&1 &
    pid=$!
    say "waiting for you to approve the node (up to ${login_timeout}s)..."
    while kill -0 "$pid" 2>/dev/null; do
      if [ "$shown" = 0 ]; then
        url="$(tiy_login_url_from_text "$out" || true)"
        if [ -n "$url" ]; then
          printf '\n  Open this link ONCE in a browser, signed in as the tailnet owner, and approve the new device "%s":\n\n    %s\n\n' "$TS_HOST" "$url"; shown=1
        fi
      fi
      waited=$((waited + 2)); [ "$waited" -le "$((login_timeout + 20))" ] || break
      sleep 2
    done
    wait "$pid" || rc=$?
  fi
  if [ "$rc" != 0 ]; then
    say "tailscale up did not finish (exit $rc). Its output:"; sed 's/^/    | /' "$out"
    case "$(cat "$out")" in *tag*) say "If it mentions tags: apply the ACL first (docs/tailscale-acl.md), so $TIY_TAG exists and you own it, then run this again." ;; esac
    die "the node did not join within ${login_timeout}s or was refused. Nothing is published. Run this again to retry; the unit keeps its state."
  fi
  rm -f "${out:?}"
}
join_node
if [ "$dry" = 1 ]; then say "DRY-RUN would then read: tailscale --socket=$TS_SOCK status --json, require state Running, a DNS name of exactly $TS_HOST.$expected_suffix (the host's tailnet; anything else is logged out and refused before the origin is written), and the tag $TIY_TAG; the public origin is https://<that DNS name> (port 443, no suffix)"
else
  tsc status --json >"$tmpd/ts-status.json" || die "could not read this node's status."
  # The name must be exactly HOSTNAME.<the host's tailnet suffix>, before it is written anywhere or published.
  if ! origin="$(tiy_origin_from_status "$tmpd/ts-status.json" "$TS_HOST" "$expected_suffix")"; then
    tsc logout >/dev/null 2>&1 || say "WARNING: could not log the new node out. Delete the device '$TS_HOST' in the admin console of the tailnet it joined."
    die "the node joined but its name is not exactly $TS_HOST.$expected_suffix (see above). The node was logged out and stopped. Nothing is written or published."
  fi
  tiy_status_has_tag "$tmpd/ts-status.json" "$TIY_TAG" || die "the node does not carry $TIY_TAG, so the ACL cannot recognise it. Apply docs/tailscale-acl.md, remove the device '$TS_HOST' in the admin console and run this again."
  say "node '$TS_HOST' is Running with tag $TIY_TAG; the app will answer on $origin"
fi

# ---------------------------------------------------------------- 5. release copy
step "5. Root-owned copy of the code"
# The stack is built and run from a copy only root can change, never from a folder another account can write to.
# Only committed files are used, so what runs is what was reviewed.
rel="$ROOT/release/$sha"
if [ -d "$rel" ] && [ -f "$rel/.complete" ]; then say "release $sha already in place"; else
  run rm -rf "${rel:?}"
  run install -d -m 0755 -o root -g root "$rel"
  if [ "$dry" = 1 ]; then say "DRY-RUN would run: copy the staged, verified tree of commit $sha into $rel, then chown -R root:root"; else
    # $REPO is the staged copy made from the exact commit, so this is the same tree that was verified.
    cp -a "$REPO/." "$rel/"; rm -f "$rel/.tiy-sha"
    chown -R root:root "$rel"; touch "$rel/.complete"
  fi
fi
run ln -sfn "$rel" "$RELEASE"

# ---------------------------------------------------------------- 6. env file
step "6. Environment file (no secrets in it)"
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

# ---------------------------------------------------------------- 7. build and start
step "7. Build and start (neither container gets a network)"
# An earlier version of this project also ran "proxy" and "net" containers (a Tailscale proxy with its state and key). The
# compose file no longer has them, so compose would leave them running as orphans. Retire every container of this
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

# ---------------------------------------------------------------- 7a. backup timer (before publishing)
step "7a. Daily encrypted backup timer ($UNIT)"
write_file "$TIY_SYSTEMD_DIR/$UNIT.service" 0644 root:root <<UNIT
[Unit]
Description=This Is You ($mode): encrypted backup to the backup drive
After=docker.service

[Service]
Type=oneshot
# Fails, and shows in systemctl status, when the drive is not connected. Nothing is written elsewhere.
ExecStart=/usr/bin/docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml --project-directory $RELEASE exec -T app python -m this_is_you backup
UNIT
write_file "$TIY_SYSTEMD_DIR/$UNIT.timer" 0644 root:root <<UNIT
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
timer_off() { # a timer an earlier run enabled must be switched off too, so the reported state is the real one
  if [ "$dry" = 1 ]; then say "DRY-RUN would run: systemctl disable --now $UNIT.timer (only if an earlier run left it enabled or active)"; return 0; fi
  if systemctl is-enabled --quiet "$UNIT.timer" 2>/dev/null || systemctl is-active --quiet "$UNIT.timer" 2>/dev/null; then
    systemctl disable --now "$UNIT.timer" >/dev/null 2>&1 || die "could not disable $UNIT.timer, which an earlier run enabled. Nothing was published."
    say "disabled and stopped $UNIT.timer (an earlier run had enabled it)"
  fi
}
case "$(tiy_timer_decision "$mode" "$drive_mounted")" in
  enable) run systemctl enable --now "$UNIT.timer" || die "could not enable the backup timer. Nothing was published." ;;
  pending) timer_off; say "BACKUPS ARE OFF: the timer is installed but NOT enabled because no drive is mounted at $DRIVE. Mount the backup drive there, then run this installer again. (Readiness reports this as PENDING-OWNER.)" ;;
  staging) timer_off; say "staging timer installed but not enabled. test-restore.sh makes its own backup." ;;
esac

# ---------------------------------------------------------------- 7b. local checks, BEFORE anything is published
step "7b. Local isolation checks before publishing (agent account, containers, outbound denial)"
report="$REPORTS/readiness-$(date -u +%Y%m%dT%H%M%SZ).txt"
# One call, so the same environment (root, backup parent, node name) reaches the checker in every stage.
verify() { # STAGE: pre or post
  env TIY_ROOT="$ROOT" TIY_BACKUP_PARENT="$PARENT" TIY_TS_HOSTNAME="$TS_HOST" TIY_TS_UDP_PORT="$TS_UDP" TIY_MAIN_SERVE_BEFORE="$([ "$main_snap" = 1 ] && echo "$main_before")" "$HERE/verify-readiness.sh" "--$mode" --agent-user "$agent_user" --stage "$1"
}
if [ "$skip_verify" = 1 ]; then say "SKIPPED (--skip-verify). Publishing without the pre-publish checks; the final exit status will be non-zero."
elif [ "$dry" = 1 ]; then say "DRY-RUN would run: $HERE/verify-readiness.sh --$mode --agent-user $agent_user --stage pre (aborts before publishing if any check fails), saving to $report"; TIY_TS_HOSTNAME="$TS_HOST" "$HERE/verify-readiness.sh" "--$mode" --stage pre --dry-run | sed 's/^/    | /'
else
  if verify pre | tee "$report"; then pre_rc=0; else pre_rc=${PIPESTATUS[0]}; fi
  chmod 0600 "$report"
  [ "$pre_rc" = 0 ] || die "local checks FAILED (listed above as FAIL lines; report $report). Nothing was published to the tailnet. Fix them and run this again."
fi

# ---------------------------------------------------------------- 8. publish
step "8. Publish on this deployment's own node, HTTPS 443 only (last step that changes state and can fail)"
fail_published() { # MSG: undo what this run published if it provably is ours (only that), then stop
  rollback_all; die "$* Only what this run provably created was removed (see above); the host's main Tailscale node was not touched."
}
key="${origin#https://}:443"
current_serve
state="$(tiy_single_mapping_state "$serve_now" "$SOCKET" "$key")"
say "this node's serve config: $state"
case "$state" in
  conflict) die "this deployment's node already has a serve configuration that is not exactly ours. Nothing was published. Look with: tailscale --socket=$TS_SOCK serve status" ;;
  ours) say "already published: $origin (it existed before this run, so a failure below will leave it in place)" ;;
  free)
    # --bg adds this one mapping. This node has no other mappings, and Funnel is never enabled.
    if [ "$dry" = 1 ]; then say "DRY-RUN would run: tailscale --socket=$TS_SOCK serve --bg --https=443 unix:$SOCKET"; else
      tsc serve --bg --https=443 "unix:$SOCKET" || { manual_off; fail_published "serve failed, so ownership of the mapping is uncertain and it was not touched."; }
      # Ownership is confirmed only by a read-back that shows exactly our host:443, "/" route and socket.
      if current_serve && [ "$(tiy_single_mapping_state "$serve_now" "$SOCKET" "$key")" = ours ]; then created=1
      else manual_off; fail_published "serve returned success but the read-back does not show exactly our mapping."; fi
    fi ;;
esac
if [ "$dry" = 0 ]; then
  current_serve
  cp "$serve_now" "$REPORTS/serve-after-publish.json"; chmod 0600 "$REPORTS/serve-after-publish.json"
  [ "$(tiy_single_mapping_state "$serve_now" "$SOCKET" "$key")" = ours ] || fail_published "after publishing, the node does not map HTTPS 443 on $key to exactly $SOCKET (check failed: serve read-back)."
  say "$key maps to exactly $SOCKET over HTTPS, and nothing else is mapped on this node"
  [ "$(tiy_funnel_any "$serve_now")" = off ] || fail_published "Funnel is on for this node (check failed: funnel off)."
  say "funnel is off"
  if [ "$main_snap" = 1 ]; then
    if tailscale serve status --json >"$main_after" 2>/dev/null && tiy_serve_equal "$main_before" "$main_after"; then say "the host's main node serve config is identical to the snapshot taken before the install"
    else fail_published "the host's main node serve config differs from the snapshot taken before the install, or could not be read (check failed: main node unchanged)."; fi
  fi
else
  say "DRY-RUN would then read this node's serve status again and require exactly one mapping $key -> $SOCKET with Funnel off, and the host's main node serve config equal to its snapshot"
fi

# ---------------------------------------------------------------- 9. verification
step "9. Verification after publishing (mapping, listeners, the app's own probes)"
exit_code=0
if [ "$skip_verify" = 1 ]; then say "skipped (--skip-verify)"; exit_code=4; publish_done=1
elif [ "$dry" = 1 ]; then say "DRY-RUN would run: $HERE/verify-readiness.sh --$mode --agent-user $agent_user --stage post, appending to $report. If it fails, roll back only what this run created and exit non-zero naming the failed checks. Things only the owner's ACL decides are PENDING-OWNER, never FAIL."; TIY_TS_HOSTNAME="$TS_HOST" "$HERE/verify-readiness.sh" "--$mode" --stage post --dry-run | sed 's/^/    | /'
else
  if verify post | tee -a "$report"; then rc=0; else rc=${PIPESTATUS[0]}; fi
  chmod 0600 "$report"; say "report saved: $report"
  if [ "$rc" != 0 ]; then
    exit_code=1
    say "READINESS FAILED. These checks failed (names only):"; grep '^FAIL' "$report" | sed 's/^/  /' || true
    rollback_all
    say "Fix the failures and run this again."
  else publish_done=1; fi
fi

# ---------------------------------------------------------------- 10. retire the old design (only after the new one is verified)
if [ "$legacy_pending" = 1 ]; then
  step "10. Retire the old host-node publishing (exact match checked in preflight; checked again now)"
  if [ "$dry" = 1 ]; then
    say "DRY-RUN would run, after re-reading the host node's serve config and requiring the same exact match: tailscale serve --https=$legacy_port off (removes only that mapping); then require the host config to equal the snapshot minus that port;"
    say "DRY-RUN would run: systemctl disable --now $NFT_UNIT; nft delete table inet tiy; remove $NFT_FILE and $TIY_SYSTEMD_DIR/$NFT_UNIT; systemctl daemon-reload; rewrite $legacy_rec as the new record"
  elif [ "$exit_code" != 0 ]; then
    say "NOT retired: the new install is not verified. The old mapping, firewall rule and record are untouched. Fix the failures, then run again with --retire-legacy-host-mapping."
  else
    if tailscale serve status --json >"$main_after" 2>/dev/null && tiy_serve_json_ok "$main_after" && out="$(tiy_legacy_mapping_check "$main_after" "$legacy_port" "$SOCKET" "$main_dns:$legacy_port")" \
       && tiy_legacy_nft_matches "$NFT_FILE" "$legacy_uid" "$legacy_port" "$main_ip4" "$main_ip6" && legacy_live_nft_ok; then
      tailscale serve --https="$legacy_port" off || { legacy_manual; die "'tailscale serve --https=$legacy_port off' failed. Check: tailscale serve status"; }
      # The firewall is touched only if the read-back proves the exact mapping is gone and nothing else on the host node changed.
      if tailscale serve status --json >"$tmpd/main-final.json" 2>/dev/null && tiy_serve_json_ok "$tmpd/main-final.json" \
         && [ "$(tiy_serve_without_port "$main_before" "$legacy_port")" = "$(tiy_serve_without_port "$tmpd/main-final.json" 0)" ] \
         && [ "$(tiy_port_state "$tmpd/main-final.json" "$legacy_port" "$SOCKET")" = free ]; then
        say "removed host:$legacy_port; the host node's other serve config is unchanged"
        # The table is deleted only on a POSITIVE verification (listed and exactly the rendered rules), re-done right before each delete.
        # The unit's own ExecStop (nft delete table inet tiy) is switched off by a drop-in first, so stopping the unit cannot delete anything unverified.
        nft_dropin="$TIY_SYSTEMD_DIR/$NFT_UNIT.d"
        nft_ok=0
        if [ "$(legacy_live_nft_state)" = match ] || [ "$(legacy_live_nft_state)" = absent ]; then
          mkdir -p "$nft_dropin" && printf '[Service]\nExecStop=\n' >"$nft_dropin/10-no-stop-delete.conf" && systemctl daemon-reload && nft_ok=1
          if [ "$nft_ok" = 1 ]; then
            case "$(legacy_live_nft_state)" in
              match) nft delete table inet tiy || { say "WARNING: could not delete table inet tiy; do it by hand: nft delete table inet tiy"; nft_ok=0; } ;;
              absent) : ;;
              *) nft_ok=0 ;;
            esac
          fi
        fi
        if [ "$nft_ok" = 1 ]; then
          systemctl disable --now "$NFT_UNIT" >/dev/null 2>&1 || true
          rm -rf "${nft_dropin:?}"
          rm -f "${NFT_FILE:?}" "${TIY_SYSTEMD_DIR:?}/${NFT_UNIT:?}"; systemctl daemon-reload
          install_record
          say "retired the old mapping, the firewall table and unit, and replaced the old record"
        else
          rm -rf "${nft_dropin:?}"; systemctl daemon-reload || true
          echo "REFUSED: the live firewall table inet tiy changed and no longer matches what the old installer rendered. It, the unit and the file were left as they are." >&2; legacy_manual
          install_record; exit_code=1
        fi
      else
        say "WARNING: the read-back does not show the old mapping gone with the host node's other serve config unchanged. The firewall table, unit and file were NOT touched. Check: tailscale serve status"
        legacy_manual; install_record; exit_code=1
      fi
    else
      echo "REFUSED: the old design no longer matches exactly what would be removed (${out:-see the firewall file}). The new install is in place; the old parts were left as they are." >&2; legacy_manual
      install_record   # the new record is still needed to protect this deployment; the old facts stay in the files for manual cleanup
      exit_code=1
    fi
  fi
fi
if [ "$dry" = 1 ]; then
  say ""
  say "DRY-RUN order: accounts, directories, own tailscaled unit and join (login link or key file), release, env file, compose build and up, backup units (timer only if the drive is mounted), pre-publish readiness, THEN serve on the own node, read-back, post-publish readiness (rollback of only what this run created on failure), then the optional legacy retire."
fi

# ---------------------------------------------------------------- next steps
step "Next steps (you do these; the passphrase is typed by you and is never seen by this script)"
cat <<NEXT
  1. Set the sign-in passphrase:
       sudo docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml exec app python -m this_is_you set-passphrase
  2. Set the backup passphrase (write it down somewhere that is not this machine):
       sudo docker compose -p $PROJECT --env-file $ENVFILE -f $RELEASE/compose.yaml exec app python -m this_is_you backup-key set
  3. Make sure the ACL from docs/tailscale-acl.md is applied (it decides who can reach $TS_HOST).
  4. Open $origin from an authorized device, and sign in.
NEXT
if [ "$mode" = production ] && [ "$drive_mounted" = 0 ]; then say "  5. BACKUPS ARE OFF until you mount a drive at $DRIVE and run this installer again."; fi
[ "$dry" = 1 ] && say "Dry run finished. Nothing was changed."
[ "$exit_code" = 0 ] || say "EXIT $exit_code: the installation is not verified."
exit "$exit_code"

#!/bin/bash
# Run this AS the account you want to keep away from the archive: a Claude Code agent's account, or another app's.
# It only looks. It changes nothing, and prints FAIL for anything that account could reach.
#   sudo -u agent deploy/check-isolation.sh [ROOT] [BACKUP_DRIVE]
# It works on its own, before or after the deployment exists. It also checks the staging root beside ROOT, the app's
# unix socket, and the app's tailnet ports, given in TIY_PORTS (space separated; the installer derives them from the
# recorded archive deployments). Without TIY_PORTS no port is asserted, since an unrecorded port may belong to another app.
# Output holds no record data.
ROOT="${1:-/srv/this-is-you}"
BACKUPS="${2:-/mnt/this-is-you/backup-drive}"
STAGING="${TIY_STAGING_ROOT:-${ROOT}-staging}"
PORTS="${TIY_PORTS:-}"
failed=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; failed=1; }
# Can this account read PATH? A folder is readable if it can be listed. A file is readable only if its own permissions allow it.
# Plain `ls` is wrong for a file: it succeeds whenever the folder above can be walked through, even if the file cannot be opened.
can_read() { if [ -d "$1" ]; then ls "$1" >/dev/null 2>&1; else [ -r "$1" ]; fi; }

echo "Checking as: $(id -un) ($(id -Gn))"
[ "$(id -u)" != 0 ] && pass "not root" || fail "this is root, which reaches everything"
id -nG | tr ' ' '\n' | grep -qx docker && fail "in the docker group, which equals root: it can mount the archive" || pass "not in the docker group"
id -nG | tr ' ' '\n' | grep -qxE "sudo|wheel|admin|adm|lxd|libvirt" && fail "in a group that can become root or read logs" || pass "not in an admin group"
sudo -n true 2>/dev/null && fail "can use sudo without a password" || pass "no passwordless sudo"
docker ps >/dev/null 2>&1 && fail "can talk to Docker" || pass "cannot talk to Docker"

for base in "$ROOT" "$STAGING"; do
  for path in "$base/data" "$base/data/archive.sqlite3" "$base/data/originals" "$base/run" "$base/secrets" "$base/reports" "$base/compose.env" "$base/tailscale"; do
    if can_read "$path"; then fail "can read $path"; else pass "cannot read $path"; fi
  done
done
for path in "$BACKUPS" "${BACKUPS%/backup-drive}/backup-drive" "$STAGING/backups/backup-drive"; do
  if can_read "$path"; then fail "can read $path"; else pass "cannot read $path"; fi
done

# The app's unix socket. Permission denied is the wanted answer. "No such file" also means it cannot reach it.
for base in "$ROOT" "$STAGING"; do
  result="$(python3 -I -c '
import errno, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(3)
try:
    s.connect(sys.argv[1]); print("CONNECTED")
except OSError as e:
    print(errno.errorcode.get(e.errno, "OTHER"))
' "$base/run/app.sock" 2>/dev/null)"
  case "$result" in
    CONNECTED) fail "can connect to the app's unix socket in $base/run" ;;
    EACCES|EPERM) pass "unix socket in $base/run refused (permission denied)" ;;
    ENOENT) pass "unix socket in $base/run is not reachable (nothing there, or the folder is hidden)" ;;
    *) fail "unix socket in $base/run gave an unexpected answer: ${result:-none}" ;;
  esac
done

# The tailnet address of this very machine, on the app's ports. The firewall rule from install-production.sh drops these.
ts_ip="${TIY_TS_IP:-$(tailscale ip -4 2>/dev/null | head -n1)}"
if [ -n "$ts_ip" ]; then
  for port in $PORTS; do
    if timeout 4 bash -c "exec 3<>/dev/tcp/$ts_ip/$port" 2>/dev/null; then fail "can connect to $ts_ip:$port"; else pass "cannot connect to $ts_ip:$port"; fi
  done
else
  echo "NOTE no tailscale address found, so the tailnet port check was skipped."
fi
[ -n "$PORTS" ] || echo "NOTE no TIY_PORTS given, so no tailnet port was asserted unreachable."

# Can this account change what tailscale publishes? Read only: it looks at who the operator is. It changes nothing.
if command -v tailscale >/dev/null 2>&1; then
  operator="$(tailscale debug prefs 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("OperatorUser",""))' 2>/dev/null)"
  if [ -n "$operator" ] && [ "$operator" = "$(id -un)" ]; then fail "is the tailscale operator: it can change serve and funnel"; else pass "not the tailscale operator, so it cannot change serve or funnel"; fi
fi

for port in 8000 443 8443; do
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then echo "NOTE port $port answers on this machine's loopback. In production nothing of ours should."; fi
done 2>/dev/null
for name in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
  [ -r "$name" ] && echo "NOTE this account has an SSH key ($name). Make sure it opens nothing that holds the archive."
done
[ "$failed" = 0 ] && echo "This account cannot reach the archive through these paths." || echo "FIX the failures above before running anything untrusted on this account."
exit "$failed"

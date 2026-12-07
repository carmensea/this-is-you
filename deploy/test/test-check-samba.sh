#!/usr/bin/env bash
# Self-test for deploy/check-samba.sh using fake testparm output; needs no root, no Samba.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../check-samba.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/archive/data" "$T/backups" "$T/staging" "$T/ts" "$T/pub" "$T/pub/mnt"
RC=0
conf() {  # name, share-lines...: writes fixture dir $T/fx-name
  local d="$T/fx-$1"; shift; mkdir -p "$d"
  { printf '[global]\n\tmap to guest = Never\n\tusershare max shares = 0\n\twide links = No\n\tusershare path = \n\n'; printf '%b' "$1"; } > "$d/testparm.txt"
  : > "$d/mounts.txt"; echo alice > "$d/pdbedit.txt"; : > "$d/docker-group.txt"; : > "$d/readable.txt"
}
safe="[pub]\n\tpath = $T/pub\n\tguest ok = No\n\tread only = Yes\n\tforce user = \n\tfollow symlinks = No\n"
conf safe "$safe"
conf root "[pub]\n\tpath = $T/archive\n\tguest ok = No\n\tread only = Yes\n"
conf nested "[pub]\n\tpath = $T/archive/data\n\tguest ok = No\n\tread only = Yes\n"
conf parent "[pub]\n\tpath = $T\n\tguest ok = No\n\tread only = Yes\n"
conf guest "[pub]\n\tpath = $T/pub\n\tguest ok = Yes\n\tread only = Yes\n"
conf bind "$safe"; printf '%s\t%s\n' "$T/pub/mnt" "/dev/sda1[$T/archive]" | tr '\t' ' ' > "$T/fx-bind/mounts.txt"
conf forceroot "[pub]\n\tpath = $T/pub\n\tforce user = root\n\tread only = Yes\n"
conf wide "[pub]\n\tpath = $T/pub\n\twide links = Yes\n\tread only = Yes\n"
conf symlink "[pub]\n\tpath = $T/pub\n\tfollow symlinks = Yes\n\tread only = Yes\n"
conf readable "$safe"; echo alice > "$T/fx-readable/readable.txt"
# 0711 archive root and backup parent: Samba user may traverse them (intended) but reads no protected child -> PASS
conf parent0711 "$safe"; printf 'alice %s\nalice %s\n' "$T/archive" "$T/backups" > "$T/fx-parent0711/readable.txt"
# a Samba user that CAN read the data directory -> FAIL
conf readdata "$safe"; printf 'alice %s\n' "$T/archive/data" > "$T/fx-readdata/readable.txt"
conf subst "[pub]\n\tpath = $T/%%u\n\tguest ok = No\n\tread only = Yes\n"
conf nopaths "[pub]\n\tguest ok = No\n\tread only = Yes\n"
conf docker "[pub]\n\tpath = $T/pub\n\tread only = No\n"; echo alice > "$T/fx-docker/docker-group.txt"

run() {  # name expect(pass|fail) [grep-pattern]
  local out rc
  out="$(CHECK_SAMBA_FIXTURE="$T/fx-$1" bash "$SCRIPT" --archive-root "$T/archive" --backup-parent "$T/backups" --staging-root "$T/staging" --tailscale-state "$T/ts" 2>&1)"; rc=$?
  local want=0; [ "$2" = fail ] && want=1
  if [ "$rc" -ne "$want" ] || { [ -n "${3:-}" ] && ! printf '%s' "$out" | grep -q "$3"; }; then
    echo "not ok - $1 (rc=$rc, wanted $want, pattern '${3:-}')"; printf '%s\n' "$out" | sed 's/^/    /'; RC=1
  else echo "ok - $1"; fi
}
run safe pass "^PASS"
run root fail "equals, contains or is inside archive-root"
run nested fail "inside archive-root"
run parent fail "contains or is inside"
run guest fail "guest ok = Yes"
run bind fail "mount"
run forceroot fail "force user = root"
run wide fail "wide links = Yes"
run symlink pass "^WARN.*follow symlinks"
run readable fail "Samba user alice can read"
run parent0711 pass "^PASS.*protected children"
run readdata fail "Samba user alice can read, write or enter archive-data"
run subst fail "Samba substitution"
run nopaths pass "^PASS.*no Samba share paths"
run nopaths pass "RESULT"
run nopaths pass "^PASS.*protected children"
run docker pass "^NOTE.*docker-group member alice.*root-equivalent"
dout="$(CHECK_SAMBA_FIXTURE="$T/fx-docker" bash "$SCRIPT" --archive-root "$T/archive" --backup-parent "$T/backups" --staging-root "$T/staging" --tailscale-state "$T/ts" 2>&1)"
if printf '%s\n' "$dout" | grep -qE '^FAIL|^PASS.*docker-group'; then echo "not ok - docker case printed FAIL or PASS for the docker group"; RC=1; else echo "ok - docker case is a NOTE only"; fi

# Unprivileged, no Samba or no access: must exit 0 without PASS claims about unchecked things
out="$(PATH=/nonexistent:/usr/bin:/bin bash "$SCRIPT" --archive-root "$T/archive" --backup-parent "$T/backups" 2>&1)"; rc=$?
echo "info - real-host run rc=$rc"; printf '%s\n' "$out" | head -n 5 | sed 's/^/    /'
if [ "$(id -u)" -ne 0 ] && printf '%s' "$out" | grep -q '^PASS.*Samba user'; then echo "not ok - unprivileged run claimed user checks"; RC=1; fi
[ "$RC" -eq 0 ] && echo "ALL OK"
exit "$RC"

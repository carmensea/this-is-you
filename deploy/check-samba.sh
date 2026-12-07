#!/usr/bin/env bash
# Read-only check that Samba cannot reach the archive. Changes nothing, reads no file contents.
# Usage: deploy/check-samba.sh --archive-root DIR --backup-parent DIR [--staging-root DIR] [--tailscale-state DIR]
# Prints PASS / FAIL / WARN / NOTE lines; exit 0 iff there is no FAIL. Run as root for the full check;
# unprivileged runs report what they could not check as NOTE (never PASS).
# Test hook: CHECK_SAMBA_FIXTURE=DIR reads DIR/testparm.txt, mounts.txt, pdbedit.txt, docker-group.txt,
# readable.txt instead of running the real commands (see deploy/test/test-check-samba.sh).
set -u

ARCHIVE="" BACKUP="" STAGING="" TSSTATE="/var/lib/tailscale"
usage() { echo "usage: $0 --archive-root DIR --backup-parent DIR [--staging-root DIR] [--tailscale-state DIR]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --archive-root) ARCHIVE="${2:-}"; shift 2 ;;
    --backup-parent) BACKUP="${2:-}"; shift 2 ;;
    --staging-root) STAGING="${2:-}"; shift 2 ;;
    --tailscale-state) TSSTATE="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$ARCHIVE" ] && [ -n "$BACKUP" ] || usage

FIX="${CHECK_SAMBA_FIXTURE:-}"
FAILS=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; FAILS=$((FAILS + 1)); }
warn() { echo "WARN $*"; }
note() { echo "NOTE $*"; }
is_root() { [ -n "$FIX" ] && return 0; [ "$(id -u)" -eq 0 ]; }
istrue() { case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in yes|true|1|on) return 0 ;; *) return 1 ;; esac; }
rp() { realpath -m -- "$1" 2>/dev/null || echo "$1"; }
# overlap A B: equal, A inside B, or B inside A (both realpaths)
overlap() {
  local a="${1%/}" b="${2%/}"
  [ -z "$a" ] && a="/"; [ -z "$b" ] && b="/"
  [ "$a" = "$b" ] && return 0
  [ "$b" = "/" ] || [ "$a" = "/" ] && return 0
  case "$a/" in "$b"/*) return 0 ;; esac
  case "$b/" in "$a"/*) return 0 ;; esac
  return 1
}

PROT_NAMES=(archive-root backup-parent tailscale-state)
PROT_PATHS=("$(rp "$ARCHIVE")" "$(rp "$BACKUP")" "$(rp "$TSSTATE")")
if [ -n "$STAGING" ]; then PROT_NAMES+=(staging-root); PROT_PATHS+=("$(rp "$STAGING")"); fi
# Users are probed only on the PROTECTED CHILDREN. The archive root and the backup parent are mode 0711 on purpose (the app must be
# able to traverse them, nothing can list them), so being able to enter them is expected and not a finding.
PROBE_NAMES=(); PROBE_PATHS=()
probe_add() { PROBE_NAMES+=("$1"); PROBE_PATHS+=("$(rp "$2")"); }
for r in "archive:$ARCHIVE" ${STAGING:+"staging:$STAGING"}; do
  for c in data run secrets reports tailscale; do probe_add "${r%%:*}-$c" "${r#*:}/$c"; done
done
probe_add "backup-drive" "$BACKUP/backup-drive"
probe_add "tailscale-state" "$TSSTATE"

WORK="$(mktemp -d)" || exit 2
trap 'rm -rf "$WORK"' EXIT
CONF="$WORK/conf.tsv"   # section<TAB>key<TAB>value, keys lowercased

# ---- 1. Obtain the effective Samba configuration --------------------------------------------
normalize() {  # stdin: testparm -s -v style or raw smb.conf; stdout: TSV
  awk '
    /^[[:space:]]*[;#]/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*\[/ { s=$0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/,"",s); sec=tolower(s); next }
    { i=index($0,"="); if(!i) next
      k=substr($0,1,i-1); v=substr($0,i+1)
      gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); gsub(/^[[:space:]]+|[[:space:]]+$/,"",v)
      k=tolower(k); gsub(/[[:space:]_]+/," ",k)
      if(k=="public") k="guest ok"
      if(k=="writable"||k=="writeable"||k=="write ok"){ k="read only"; v=(tolower(v) ~ /^(yes|true|1|on)$/)?"No":"Yes" }
      printf "%s\t%s\t%s\n", sec, k, v }'
}
raw_conf() {  # smb.conf plus include= files (one level of recursion by loop)
  local f="${1:-/etc/samba/smb.conf}" depth="${2:-0}" line inc
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *include*=*) inc="${line#*=}"; inc="${inc//[[:space:]]/}"
        if [ "$depth" -lt 5 ] && [ -r "$inc" ]; then raw_conf "$inc" $((depth + 1)); fi ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$f"
}
SRC=""
if [ -n "$FIX" ]; then
  [ -r "$FIX/testparm.txt" ] || { echo "FAIL fixture has no testparm.txt"; exit 1; }
  normalize < "$FIX/testparm.txt" > "$CONF"; SRC="fixture"
elif command -v testparm >/dev/null 2>&1 && testparm -s -v 2>/dev/null > "$WORK/tp.txt" && [ -s "$WORK/tp.txt" ]; then
  normalize < "$WORK/tp.txt" > "$CONF"; SRC="testparm -s -v"
elif [ -r /etc/samba/smb.conf ]; then
  raw_conf /etc/samba/smb.conf | normalize > "$CONF"; SRC="/etc/samba/smb.conf (raw, defaults unknown)"
  note "testparm unavailable; parsed smb.conf and includes directly, Samba defaults are not applied"
else
  if command -v smbd >/dev/null 2>&1 || [ -d /etc/samba ]; then
    note "Samba configuration not readable by this user; run as root. Nothing checked."
  else
    pass "Samba is not installed (no smb.conf, no testparm): nothing can serve the archive"
  fi
  exit 0
fi
note "configuration source: $SRC"

val() { awk -F'\t' -v s="$1" -v k="$2" '$1==s && $2==k {v=$3} END{print v}' "$CONF"; }
gval() { val global "$1"; }
SHARES=$(awk -F'\t' '$1!="global" && !seen[$1]++ {print $1}' "$CONF")

# ---- 2. Mounts ------------------------------------------------------------------------------
MOUNTS="$WORK/mounts.txt"   # lines: target<TAB>source-subpath (bind/btrfs-subvol style only)
: > "$MOUNTS"
if [ -n "$FIX" ]; then
  [ -r "$FIX/mounts.txt" ] && cat "$FIX/mounts.txt" > "$WORK/mounts.raw" || : > "$WORK/mounts.raw"
elif command -v findmnt >/dev/null 2>&1; then
  findmnt -rn -o TARGET,SOURCE 2>/dev/null > "$WORK/mounts.raw" || : > "$WORK/mounts.raw"
else
  : > "$WORK/mounts.raw"; note "findmnt not available: bind mounts over archive paths are NOT checked"
fi
while read -r t s; do
  case "$s" in *\[*\]) sub="${s#*[}"; sub="${sub%]}"; printf '%s\t%s\n' "$(rp "$t")" "$(rp "$sub")" >> "$MOUNTS" ;; esac
done < "$WORK/mounts.raw"

# ---- 3. Share paths -------------------------------------------------------------------------
declare -A SPATH=()   # label -> realpath
NSPATH=0
add_path() {
  [ -n "$2" ] || return 0
  # Samba expands %u, %U, %S, %H, %m, %I, %a, %g, %G, %h, %L, %M, %R, %T, %v... per client, so the real directory can differ per
  # connection. The literal path cannot be proven disjoint from the archive, so this is a FAIL until the owner removes the substitution.
  case "$2" in *%*) fail "$1 path '$2' contains a Samba substitution (%...): it can expand to a different directory per client, so it cannot be proven disjoint from the archive. Use a fixed path."; return 0 ;; esac
  SPATH["$1"]="$(rp "$2")"; NSPATH=$((NSPATH + 1))
}
for s in $SHARES; do
  p="$(val "$s" path)"
  case "$s" in
    homes)
      if [ -n "$p" ]; then add_path "[homes]" "$p"; fi
      if is_root; then
        homes=""
        if [ -n "$FIX" ]; then [ -r "$FIX/homes.txt" ] && homes="$(cat "$FIX/homes.txt")"
        else homes="$(getent passwd 2>/dev/null | awk -F: '$3>=1000 && $3<65534 {print $6}')"; fi
        i=0; for h in $homes; do i=$((i + 1)); add_path "[homes]#$i" "$h"; done
      else
        note "[homes]: user home directories not enumerated without root"
      fi ;;
    *) if [ -n "$p" ]; then add_path "[$s]" "$p"; else note "[$s] has no path"; fi ;;
  esac
done
us_path="$(gval usershare path)"; us_max="$(gval usershare max shares)"
if [ -n "$us_path" ] && [ "${us_max:-0}" != "0" ] && [ -d "$us_path" ]; then
  for f in "$us_path"/*; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    up="$(sed -n 's/^path=//p' "$f" | head -n1)"
    add_path "[usershare:$(basename "$f")]" "$up"
  done
fi
[ -n "$us_path" ] && add_path "[usershare dir]" "$us_path"
[ -n "$(val printers path)" ] && add_path "[printers spool]" "$(val printers path)"

# ---- 4. Path overlap checks -----------------------------------------------------------------
for label in ${SPATH[@]+"${!SPATH[@]}"}; do
  sp="${SPATH[$label]}"; bad=0
  for i in ${PROT_PATHS[@]+"${!PROT_PATHS[@]}"}; do
    if overlap "$sp" "${PROT_PATHS[$i]}"; then
      fail "$label path $sp equals, contains or is inside ${PROT_NAMES[$i]} ${PROT_PATHS[$i]}"; bad=1
    fi
  done
  while IFS=$'\t' read -r mt ms; do
    [ -z "$mt" ] && continue
    for i in ${PROT_PATHS[@]+"${!PROT_PATHS[@]}"}; do
      pp="${PROT_PATHS[$i]}"
      # filesystem/subdir mounted inside the share that really is a protected directory
      if overlap "$mt" "$sp" && overlap "$ms" "$pp"; then
        fail "$label ($sp) has a mount at $mt whose source $ms overlaps ${PROT_NAMES[$i]} $pp"; bad=1
      fi
      # share directory bind-mounted over/into a protected path
      if overlap "$ms" "$sp" && overlap "$mt" "$pp"; then
        fail "$label ($sp) is mounted at $mt which overlaps ${PROT_NAMES[$i]} $pp"; bad=1
      fi
    done
  done < "$MOUNTS"
  [ "$bad" -eq 0 ] && pass "$label path $sp is disjoint from the archive, staging, backup and Tailscale state paths (mounts followed)"
done
[ "$NSPATH" -eq 0 ] && [ "$FAILS" -eq 0 ] && pass "no Samba share paths configured"
# a protected dir that is itself a mount target of something else is visible above; also note fs types
if [ -z "$FIX" ] && ! command -v findmnt >/dev/null 2>&1; then :; fi

# ---- 5. Dangerous settings ------------------------------------------------------------------
bad=0
for s in $SHARES; do
  v="$(val "$s" "guest ok")"
  if istrue "$v"; then fail "[$s] guest ok = Yes (anonymous access)"; bad=1; fi
  v="$(val "$s" "force user")"
  if [ "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" = "root" ]; then fail "[$s] force user = root"; bad=1; fi
  v="$(val "$s" "wide links")"
  if istrue "$v"; then fail "[$s] wide links = Yes (symlinks may leave the share)"; bad=1; fi
done
for k in "wide links" "allow insecure wide links"; do
  if istrue "$(gval "$k")"; then fail "[global] $k = Yes"; bad=1; fi
done
mtg="$(printf '%s' "$(gval 'map to guest')" | tr 'A-Z' 'a-z')"
guestshare=0; for s in $SHARES; do istrue "$(val "$s" "guest ok")" && guestshare=1; done
if [ -n "$mtg" ] && [ "$mtg" != "never" ] && [ "$guestshare" -eq 1 ]; then
  fail "[global] map to guest = $mtg together with a guest share"; bad=1
fi
if [ "${us_max:-0}" != "0" ] && istrue "$(gval 'usershare allow guests')"; then
  fail "usershare max shares = $us_max with usershare allow guests = Yes"; bad=1
fi
for s in $SHARES; do
  fs="$(val "$s" "follow symlinks")"; wl="$(val "$s" "wide links")"; gw="$(gval 'wide links')"
  if istrue "$fs" && ! istrue "$wl" && ! istrue "$gw"; then
    warn "[$s] follow symlinks = Yes with wide links off. NOTE: this is acceptable; Samba then refuses symlinks that leave the share, which is the protection. Keep wide links off."
    note "[$s] symlink behaviour reviewed (see WARN above)"
  fi
done
[ "$bad" -eq 0 ] && pass "no guest shares, force user = root, wide links or guest usershares"

# ---- 6. Users (root only) -------------------------------------------------------------------
if ! is_root; then
  note "not root: Samba user list, per-user readability of archive directories and docker-group write access NOT checked"
else
  if [ -n "$FIX" ]; then
    users="$(cat "$FIX/pdbedit.txt" 2>/dev/null)"
  elif command -v pdbedit >/dev/null 2>&1; then
    users="$(pdbedit -L 2>/dev/null | cut -d: -f1)"
  else users=""; note "pdbedit not available: Samba users not listed"; fi
  users="$(printf '%s\n' "$users" | sed '/^$/d')"
  if [ -n "$users" ]; then
    note "Samba users (names only): $(printf '%s' "$users" | tr '\n' ' ')"
    ok=1
    for u in $users; do
      for i in ${PROBE_PATHS[@]+"${!PROBE_PATHS[@]}"}; do
        d="${PROBE_PATHS[$i]}"
        [ -e "$d" ] || [ -n "$FIX" ] || continue
        rd=0
        # Fixture: a line "USER" means that user can reach every probed child; "USER PATH" only that exact path.
        if [ -n "$FIX" ]; then grep -qxE "$u|$u $d" "$FIX/readable.txt" 2>/dev/null && rd=1
        elif command -v runuser >/dev/null 2>&1; then
          runuser -u "$u" -- test -r "$d" 2>/dev/null && rd=1
          runuser -u "$u" -- test -w "$d" 2>/dev/null && rd=1
          # The backup mount point is 0711 while no drive is mounted (the app must see that it is empty): entering it is expected.
          [ "${PROBE_NAMES[$i]}" = "backup-drive" ] || { runuser -u "$u" -- test -x "$d" 2>/dev/null && rd=1; }
        else note "runuser not available: cannot test $u"; fi
        if [ "$rd" -eq 1 ]; then fail "Samba user $u can read, write or enter ${PROBE_NAMES[$i]} $d"; ok=0; fi
      done
    done
    [ "$ok" -eq 1 ] && pass "no listed Samba user can read, write or enter the protected children (data, run, secrets, reports, tailscale, backup drive, Tailscale state); the 0711 archive root and backup parent are not probed"
  else
    pass "no Samba users configured (pdbedit list empty)"
  fi
  if [ -n "$FIX" ]; then dock="$(cat "$FIX/docker-group.txt" 2>/dev/null)"
  else dock="$(getent group docker 2>/dev/null | cut -d: -f4 | tr ',' ' ')"; fi
  dock="$(printf '%s' "$dock" | tr ',' ' ')"
  dbad=0
  for s in $SHARES; do
    istrue "$(val "$s" "read only")" && continue
    [ -z "$(val "$s" "read only")" ] && continue
    cand="$users $(val "$s" "write list") $(val "$s" "valid users")"
    cand="$(printf '%s' "$cand" | tr ',' ' ')"
    for u in $dock; do
      case " $cand " in *" $u "*) note "[$s] is writable and docker-group member $u can use Samba. Docker group = root-equivalent for that account. This does not expose the archive through Samba, but anyone who obtains that Samba login can write this share; consider a Samba-only account that is not in the docker group"; dbad=1 ;; esac
    done
  done
  [ "$dbad" -eq 0 ] && pass "no writable share is usable by a docker-group member"
fi

echo "---"
if [ "$FAILS" -eq 0 ]; then echo "RESULT: no FAIL"; else echo "RESULT: $FAILS FAIL"; fi
[ "$FAILS" -eq 0 ]

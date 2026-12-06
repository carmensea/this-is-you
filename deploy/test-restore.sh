#!/bin/bash
# STAGING ONLY, SYNTHETIC DATA ONLY. Proves that an encrypted backup can be restored and that damage is caught:
#   1. seeds made-up documents, 2. sets a backup passphrase, 3. makes an encrypted backup, 4. restores it to a scratch
#   folder, 5. compares every original by hash and the document count, 6. flips one byte in a copy and checks that the
#   restore REFUSES it. Then it deletes the scratch files.
#   sudo deploy/test-restore.sh [--dry-run] [--passphrase-fd N]
# The passphrase is a made-up one used only here, or read from file descriptor N if given. It reaches the app on stdin,
# never in a command line. It is acceptable only because staging holds no real record. Never do this with a real
# passphrase: type that yourself, in the app container, on a machine you trust (docs/deployment.md, section 5).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/lib.sh
. "$HERE/lib.sh"
dry=0 fd=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1 ;; --passphrase-fd) fd="${2:?}"; shift ;;
    -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
tiy_configure staging
pass=0 fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
die() { echo "ABORT: $*" >&2; exit 1; }

if [ "$dry" = 0 ]; then
  [ "$(id -u)" = 0 ] || die "run this with sudo."
  grep -qx 'TIY_MODE=staging' "$ENVFILE" 2>/dev/null || die "$ENVFILE is not a staging env file. This test never runs against production."
fi
[ "$ROOT" != "$TIY_PROD_ROOT" ] || die "refusing to run on the production root."
PASSPHRASE="synthetic staging passphrase, made up for tests only"
if [ -n "$fd" ]; then read -r PASSPHRASE <&"$fd" || die "could not read a passphrase from fd $fd."; fi

# X runs inside the app container. In a dry run it only prints.
X() { if [ "$dry" = 1 ]; then echo "DRY-RUN would run: docker compose -p $PROJECT ... exec -T app $*"; else dc exec -T app "$@"; fi; }
feed() { # feed STDIN-TEXT -- command...  : the text goes in on stdin, never in argv
  local text="$1"; shift
  if [ "$dry" = 1 ]; then echo "DRY-RUN would run: (passphrase on stdin) docker compose -p $PROJECT ... exec -T app $*"; return 0; fi
  printf '%s\n' "$text" | dc exec -T app "$@"
}

clean() { X python -I -c 'import shutil, pathlib
for n in ("restore-test", "restore-tampered"): shutil.rmtree("/data/" + n, ignore_errors=True)
pathlib.Path("/data/tampered.tiyb").unlink(missing_ok=True)'; }
echo "Staging restore test (synthetic data). Project $PROJECT."
X python -I - 5 <"$HERE/test/seed-synthetic.py" || { bad "could not seed synthetic documents"; }
feed "$PASSPHRASE" python -m this_is_you backup-key set >/dev/null 2>&1 && ok "backup key set" || { [ "$dry" = 1 ] || bad "backup-key set failed"; }

if [ "$dry" = 1 ]; then out="Encrypted backup written and tested: /mnt/backups/backup-drive/example.tiyb"; else out="$(dc exec -T app python -m this_is_you backup 2>&1)"; fi
file="$(printf '%s\n' "$out" | sed -n 's/^Encrypted backup written and tested: //p' | head -n1)"
case "$file" in *.tiyb) ok "encrypted backup written" ;; *) bad "no encrypted backup was written"; echo "---- app said:"; printf '%s\n' "$out" | sed 's/^/    /'; file="" ;; esac

if [ -n "$file" ]; then
  clean
  feed "$PASSPHRASE" python -m this_is_you restore "$file" --to /data/restore-test >/dev/null 2>&1 && ok "restore to a scratch folder succeeded" || { [ "$dry" = 1 ] && echo "DRY-RUN restore" || bad "restore failed"; }
  if [ "$dry" = 1 ]; then X python -I - /data /data/restore-test; else
    cmp_out="$(dc exec -T app python -I - /data /data/restore-test <"$HERE/test/compare-restore.py" 2>&1)"; cmp_rc=$?
    # The comparison must run, exit 0, print exactly three PASS lines and its completion line. Anything else fails.
    while IFS= read -r line; do case "$line" in PASS*) ok "${line#PASS }" ;; FAIL*) bad "${line#FAIL }" ;; esac
    done <<<"$cmp_out"
    [ "$cmp_rc" = 0 ] || bad "the restore comparison exited with status $cmp_rc"
    [ "$(printf '%s\n' "$cmp_out" | grep -c '^PASS ')" = 3 ] || bad "the restore comparison did not report three passing checks"
    printf '%s\n' "$cmp_out" | grep -qx 'COMPARE-COMPLETE 3 checks' || bad "the restore comparison did not print its completion line"
  fi

  # Flip one byte in the middle of a copy. The mutation itself must succeed, and the restore must fail specifically on the
  # integrity check (not on a missing file or a wrong passphrase), otherwise this test proves nothing.
  if [ "$dry" = 1 ]; then X python -I -c 'tamper'; echo "DRY-RUN would require the copy to succeed and the restore to fail with an integrity error"; else
    if dc exec -T app python -I -c 'import shutil,sys; shutil.copyfile(sys.argv[1], "/data/tampered.tiyb"); f=open("/data/tampered.tiyb","r+b"); f.seek(f.seek(0,2)//2); b=f.read(1); f.seek(-1,1); f.write(bytes([b[0]^1])); f.close()' "$file" >/dev/null 2>&1 \
       && dc exec -T app python -I -c 'import os,sys; a=os.path.getsize(sys.argv[1]); b=os.path.getsize("/data/tampered.tiyb"); sys.exit(0 if a==b and a>0 and open(sys.argv[1],"rb").read()!=open("/data/tampered.tiyb","rb").read() else 1)' "$file" >/dev/null 2>&1; then
      ok "a tampered copy of the backup was created (same size, different bytes)"
      tout="$(printf '%s\n' "$PASSPHRASE" | dc exec -T app python -m this_is_you restore /data/tampered.tiyb --to /data/restore-tampered 2>&1)"; trc=$?
      if [ "$trc" = 0 ]; then bad "a tampered backup was ACCEPTED"
      elif printf '%s\n' "$tout" | grep -qiE 'could not be opened|damaged or changed'; then ok "a backup with one changed byte is refused as damaged or changed (the same passphrase restored the original)"
      else bad "the tampered restore failed, but not with an integrity error (so integrity checking is unproven): $(printf '%s' "$tout" | tail -n1 | cut -c1-120)"; fi
      left="$(dc exec -T app python -I -c 'import pathlib; p=pathlib.Path("/data/restore-tampered"); print(len(list(p.rglob("*"))) if p.exists() else 0)' 2>/dev/null)"
      [ "${left:-1}" = 0 ] && ok "nothing was restored from the tampered backup" || bad "the tampered restore left $left item(s) behind"
    else
      bad "could not create the tampered copy, so the integrity check was not exercised"
    fi
  fi
  clean
fi
[ "$dry" = 1 ] && echo "DRY RUN: nothing above was executed, so the PASS lines only show the script ran."
printf '\nRESULT: %s (%d passed, %d failed)\n' "$([ "$fail" = 0 ] && echo PASS || echo FAIL)" "$pass" "$fail"
[ "$fail" = 0 ]

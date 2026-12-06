"""Compares an archive folder with a restored copy of it, inside the app container:
    docker compose ... exec -T app python -I - /data /data/restore-test < deploy/test/compare-restore.py
Prints PASS or FAIL lines with counts and a combined hash only. No names, no contents."""
import hashlib
import sqlite3
import sys
from pathlib import Path

original, restored = Path(sys.argv[1]), Path(sys.argv[2])


def originals(root: Path) -> dict[str, str]:
    found = {}
    for path in sorted((root / "originals").rglob("*")):
        if path.is_file():
            found[path.relative_to(root / "originals").as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    return found


def documents(root: Path) -> int:
    with sqlite3.connect(f"file:{root / 'archive.sqlite3'}?mode=ro", uri=True) as connection:
        return connection.execute("SELECT COUNT(*) FROM documents").fetchone()[0]


failed = False
a, b = originals(original), originals(restored)
combined = lambda m: hashlib.sha256("".join(f"{k}{v}" for k, v in sorted(m.items())).encode()).hexdigest()[:16]
for label, good in (
    (f"original files: {len(a)} original, {len(b)} restored", len(a) == len(b) and len(a) > 0),
    (f"every original file hash matches (combined {combined(a)} vs {combined(b)})", a == b),
    (f"document rows: {documents(original)} original, {documents(restored)} restored", documents(original) == documents(restored)),
):
    print(("PASS " if good else "FAIL ") + label)
    failed |= not good
print("COMPARE-COMPLETE 3 checks")
sys.exit(1 if failed else 0)

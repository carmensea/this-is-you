"""Adds a few SYNTHETIC documents to a STAGING archive, run inside the app container on stdin:
    docker compose ... exec -T app python -I - 5 < deploy/test/seed-synthetic.py
Every byte is made up here: no real file is read. Prints only a count."""
import hashlib
import os
import sys
from pathlib import Path

from sqlalchemy.orm import sessionmaker

from this_is_you.db import make_engine, migrate
from this_is_you.models import Document

count = int(sys.argv[1]) if len(sys.argv) > 1 else 5
data = Path(os.environ["THIS_IS_YOU_DATA_DIR"])
data.mkdir(parents=True, exist_ok=True, mode=0o700)
engine = make_engine(data / "archive.sqlite3")
migrate(engine)
made = 0
with sessionmaker(engine)() as session:
    for n in range(1, count + 1):
        body = ("%PDF-1.4\n% SYNTHETIC TEST DOCUMENT NUMBER " + str(n) + "\n" + "synthetic filler line\n" * (50 * n) + "%%EOF\n").encode()
        digest = hashlib.sha256(body).hexdigest()
        key = f"{digest[:2]}/{digest[2:4]}/{digest}.pdf"
        target = data / "originals" / key
        if not target.exists():
            target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            target.write_bytes(body)
            target.chmod(0o400)
        if session.query(Document).filter_by(sha256=digest).first() is None:
            session.add(Document(sha256=digest, original_filename=f"synthetic-{n:02d}.pdf", media_type="application/pdf",
                                 byte_size=len(body), storage_key=key, imported_at="2000-01-01T00:00:00Z"))
            made += 1
    session.commit()
print(f"seeded {made} synthetic document(s)")

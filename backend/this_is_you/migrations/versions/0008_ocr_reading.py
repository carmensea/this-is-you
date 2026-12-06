"""Record which pages were read by text recognition, and why scanned pages were left unread. Nothing existing changes.

Revision ID: 0008
Revises: 0007
"""
from alembic import op
import sqlalchemy as sa

revision = "0008"
down_revision = "0007"
branch_labels = None
depends_on = None


def upgrade() -> None:
    with op.batch_alter_table("extraction_runs") as batch:
        # Zero on every earlier reading, none of which used text recognition.
        batch.add_column(sa.Column("pages_ocr", sa.Integer, nullable=False, server_default="0"))
        # Empty on earlier readings, which is how a scanned file read before this existed is found and read again.
        batch.add_column(sa.Column("ocr_note", sa.String(200)))


def downgrade() -> None:
    with op.batch_alter_table("extraction_runs") as batch:
        batch.drop_column("ocr_note")
        batch.drop_column("pages_ocr")

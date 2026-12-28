"""usenet: which protocol a release download uses, and the usenet results already tried

Revision ID: a4d8c6b2e913
Revises: f7c3a1e9b524
Create Date: 2026-12-28
"""

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op
from sqlalchemy.dialects import postgresql

revision: str = "a4d8c6b2e913"
down_revision: str | Sequence[str] | None = "f7c3a1e9b524"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("download_requests", sa.Column("protocol", sa.String(length=8), nullable=True))
    op.add_column(
        "download_requests",
        sa.Column("usenet_tried", postgresql.JSONB(astext_type=sa.Text()), server_default="[]", nullable=False),
    )
    op.add_column("book_requests", sa.Column("protocol", sa.String(length=8), nullable=True))


def downgrade() -> None:
    op.drop_column("book_requests", "protocol")
    op.drop_column("download_requests", "usenet_tried")
    op.drop_column("download_requests", "protocol")

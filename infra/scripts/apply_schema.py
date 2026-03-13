#!/usr/bin/env python3
"""
apply_schema.py — Apply (or update) the Spanner Graph DDL schema
=================================================================
Applies schema/spanner_ddl.sql to the target Spanner database using
the google-cloud-spanner Python client (no gcloud CLI dependency).

Safe to run repeatedly — Spanner DDL is idempotent for CREATE TABLE and
CREATE VECTOR INDEX (they fail silently if the object already exists).
CREATE OR REPLACE PROPERTY GRAPH is always idempotent.

Usage:
    python infra/scripts/apply_schema.py \\
        --project  mdepew-sandbox-488610 \\
        --instance clinical-graph-instance \\
        --database clinical-rag-spanner

    # Dry run (prints statements without applying):
    python infra/scripts/apply_schema.py --dry-run

Requirements:
    - google-cloud-spanner >= 3.44.0
    - Spanner database must already exist (created by terraform apply)
    - Caller must have roles/spanner.databaseAdmin on the database
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

from google.cloud import spanner


# ---------------------------------------------------------------------------
# Resolve defaults
# ---------------------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
DEFAULT_DDL_FILE = REPO_ROOT / "src" / "schema" / "spanner_ddl.sql"
BATCH_SIZE = 20  # well under the Spanner DDL-per-call limit


def _default_project() -> str:
    """Fall back to the active gcloud project if GOOGLE_CLOUD_PROJECT is unset."""
    project = os.getenv("GOOGLE_CLOUD_PROJECT", "")
    if project:
        return project
    try:
        result = subprocess.run(
            ["gcloud", "config", "get-value", "project"],
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout.strip()
    except (FileNotFoundError, subprocess.CalledProcessError):
        return ""


# ---------------------------------------------------------------------------
# DDL parsing
# ---------------------------------------------------------------------------

def parse_ddl(ddl_path: Path) -> list[str]:
    """
    Read a DDL file, strip single-line comments, split on semicolons,
    and return a list of non-empty statements.
    """
    raw = ddl_path.read_text()

    # Strip single-line comments (-- ...)
    raw = re.sub(r"--[^\n]*", "", raw)

    # Split on semicolons and drop empties
    statements = [s.strip() for s in raw.split(";")]
    statements = [s for s in statements if s and not s.isspace()]

    return statements


def batch_statements(statements: list[str], batch_size: int = BATCH_SIZE) -> list[list[str]]:
    """Group statements into batches of at most *batch_size*."""
    return [
        statements[i : i + batch_size]
        for i in range(0, len(statements), batch_size)
    ]


# ---------------------------------------------------------------------------
# Apply DDL
# ---------------------------------------------------------------------------

def apply_ddl(
    project: str,
    instance_id: str,
    database_id: str,
    ddl_path: Path,
    dry_run: bool = False,
) -> None:
    """Parse, batch, and apply (or dry-run print) DDL statements."""

    # --- Parse -----------------------------------------------------------------
    statements = parse_ddl(ddl_path)
    batches = batch_statements(statements)

    print()
    print("=" * 60)
    print(" Spanner Graph Schema Application")
    print("=" * 60)
    print(f" Project  : {project}")
    print(f" Instance : {instance_id}")
    print(f" Database : {database_id}")
    print(f" DDL file : {ddl_path}")
    print(f" Dry run  : {dry_run}")
    print(f" Statements : {len(statements)} across {len(batches)} batch(es)")
    print("=" * 60)
    print()

    # --- Connect ---------------------------------------------------------------
    if not dry_run:
        client = spanner.Client(project=project)
        instance = client.instance(instance_id)
        database = instance.database(database_id)

    # --- Apply batches ---------------------------------------------------------
    for batch_num, batch in enumerate(batches, start=1):
        print(f"--- Batch {batch_num} / {len(batches)} ---")

        if dry_run:
            print("[DRY RUN] Would apply:")
            for stmt in batch:
                print(f"  {stmt[:120]}{'…' if len(stmt) > 120 else ''}")
            print()
            continue

        operation = database.update_ddl(batch)
        print(f"  Waiting for {len(batch)} statement(s) to complete …")
        operation.result()  # blocks until the DDL op finishes
        print(f"  Batch {batch_num} applied successfully.")
        print()

    # --- Verify ----------------------------------------------------------------
    if not dry_run:
        print("=" * 60)
        print(" Verification")
        print("=" * 60)

        with database.snapshot() as snapshot:
            # Tables
            print()
            print(f"Tables in {database_id}:")
            rows = snapshot.execute_sql(
                "SELECT TABLE_NAME "
                "FROM INFORMATION_SCHEMA.TABLES "
                "WHERE TABLE_SCHEMA = '' "
                "ORDER BY TABLE_NAME"
            )
            for row in rows:
                print(f"  • {row[0]}")

            # Property graphs
            print()
            print(f"Property graphs in {database_id}:")
            rows = snapshot.execute_sql(
                "SELECT PROPERTY_GRAPH_NAME "
                "FROM INFORMATION_SCHEMA.PROPERTY_GRAPHS"
            )
            for row in rows:
                print(f"  • {row[0]}")

            # Vector indexes
            print()
            print(f"Vector indexes in {database_id}:")
            rows = snapshot.execute_sql(
                "SELECT INDEX_NAME, TABLE_NAME "
                "FROM INFORMATION_SCHEMA.INDEXES "
                "WHERE INDEX_TYPE = 'VECTOR'"
            )
            for row in rows:
                print(f"  • {row[0]}  (table: {row[1]})")

    # --- Done ------------------------------------------------------------------
    print()
    print("=" * 60)
    print(" Schema application complete.")
    print("=" * 60)
    print()
    print(" Next steps:")
    print("   • Run the ingestion pipeline:")
    print(f"       cd {REPO_ROOT} && python -m ingestion.ingestion")
    print("   • Test a GraphRAG query:")
    print(f"       cd {REPO_ROOT} && python -m rag.rag_engine")
    print()


# ---------------------------------------------------------------------------
# CLI entry point
# ---------------------------------------------------------------------------

def main() -> None:
    parser = argparse.ArgumentParser(
        description="Apply Spanner Graph DDL schema to a Cloud Spanner database.",
    )
    parser.add_argument(
        "--project", "--project-id",
        default=_default_project(),
        help="GCP project ID (default: gcloud config / GOOGLE_CLOUD_PROJECT env var)",
    )
    parser.add_argument(
        "--instance",
        default="clinical-graph-instance",
        help="Spanner instance ID (default: clinical-graph-instance)",
    )
    parser.add_argument(
        "--database",
        default="clinical-rag-spanner",
        help="Spanner database ID (default: clinical-rag-spanner)",
    )
    parser.add_argument(
        "--ddl-file",
        default=str(DEFAULT_DDL_FILE),
        help="Path to the DDL .sql file (default: src/schema/spanner_ddl.sql)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print statements without applying them",
    )

    args = parser.parse_args()

    # Validate
    if not args.project:
        print("ERROR: --project is required (set GOOGLE_CLOUD_PROJECT or pass explicitly)")
        sys.exit(1)

    ddl_path = Path(args.ddl_file)
    if not ddl_path.is_file():
        print(f"ERROR: DDL file not found: {ddl_path}")
        sys.exit(1)

    apply_ddl(
        project=args.project,
        instance_id=args.instance,
        database_id=args.database,
        ddl_path=ddl_path,
        dry_run=args.dry_run,
    )


if __name__ == "__main__":
    main()

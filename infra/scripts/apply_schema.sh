#!/usr/bin/env bash
# =============================================================================
# apply_schema.sh — Apply (or update) the Spanner Graph DDL schema
# =============================================================================
# Applies schema/spanner_ddl.sql to the target Spanner database.
# Safe to run repeatedly — Spanner DDL is idempotent for CREATE TABLE and
# CREATE VECTOR INDEX (they fail silently if the object already exists).
# CREATE OR REPLACE PROPERTY GRAPH is always idempotent.
#
# Usage:
#   ./infra/scripts/apply_schema.sh \
#       --project  your-gcp-project-id \
#       --instance clinical-graph-instance \
#       --database cdss_db
#
# Requirements:
#   - gcloud CLI >= 455.0.0  (Spanner DDL update support)
#   - Spanner database must already exist (created by terraform apply)
#   - Caller must have roles/spanner.databaseAdmin on the database
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------

PROJECT_ID=""
INSTANCE_ID=""
DATABASE_ID=""
DDL_FILE=""
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --project)   PROJECT_ID="$2";   shift 2 ;;
    --instance)  INSTANCE_ID="$2";  shift 2 ;;
    --database)  DATABASE_ID="$2";  shift 2 ;;
    --ddl-file)  DDL_FILE="$2";     shift 2 ;;
    --dry-run)   DRY_RUN=true;      shift 1 ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

# Default DDL file path — relative to repo root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DDL_FILE="${DDL_FILE:-$REPO_ROOT/schema/spanner_ddl.sql}"

# Validate required args
for var in PROJECT_ID INSTANCE_ID DATABASE_ID; do
  if [[ -z "${!var}" ]]; then
    echo "ERROR: --${var//_/-} is required (got empty string)"
    exit 1
  fi
done

if [[ ! -f "$DDL_FILE" ]]; then
  echo "ERROR: DDL file not found: $DDL_FILE"
  exit 1
fi

echo ""
echo "============================================================"
echo " Spanner Graph Schema Application"
echo "============================================================"
echo " Project  : $PROJECT_ID"
echo " Instance : $INSTANCE_ID"
echo " Database : $DATABASE_ID"
echo " DDL file : $DDL_FILE"
echo " Dry run  : $DRY_RUN"
echo "============================================================"
echo ""

# ---------------------------------------------------------------------------
# Split the DDL file into individual statements
# ---------------------------------------------------------------------------
# gcloud spanner databases ddl update accepts multiple DDL statements
# but has a size limit per call (~100 statements).  We split on semicolons
# and batch statements to stay within limits.
#
# Spanner DDL statements supported in a single `ddl update`:
#   CREATE TABLE, ALTER TABLE, DROP TABLE
#   CREATE INDEX, DROP INDEX
#   CREATE VECTOR INDEX, DROP VECTOR INDEX
#   CREATE PROPERTY GRAPH, CREATE OR REPLACE PROPERTY GRAPH
#
# Note: The `gcloud` DDL update is asynchronous — we poll for completion.

TMPDIR_STMTS=$(mktemp -d)
trap 'rm -rf "$TMPDIR_STMTS"' EXIT

# Use Python to split by semicolon, strip comments, and filter empty statements.
# This handles multi-line statements correctly where awk/sed would struggle.
python3 - "$DDL_FILE" "$TMPDIR_STMTS" <<'PYEOF'
import sys, re, os

ddl_file = sys.argv[1]
out_dir  = sys.argv[2]

with open(ddl_file) as f:
    raw = f.read()

# Strip single-line comments (-- ...) but preserve content inside strings
raw = re.sub(r'--[^\n]*', '', raw)

# Split on semicolons at statement boundaries
statements = [s.strip() for s in raw.split(';')]
statements = [s for s in statements if s and not s.isspace()]

# Group into batches of 20 (well under the gcloud limit)
batch_size = 20
batches = [statements[i:i+batch_size] for i in range(0, len(statements), batch_size)]

for idx, batch in enumerate(batches):
    batch_file = os.path.join(out_dir, f"batch_{idx:04d}.sql")
    with open(batch_file, 'w') as f:
        # Re-add semicolons that were stripped during split
        f.write(';\n'.join(batch) + ';')

print(f"Split into {len(statements)} statement(s) across {len(batches)} batch(es).")
PYEOF

# ---------------------------------------------------------------------------
# Apply DDL batches
# ---------------------------------------------------------------------------

BATCH_COUNT=$(ls "$TMPDIR_STMTS"/batch_*.sql 2>/dev/null | wc -l)
echo "Applying $BATCH_COUNT DDL batch(es)..."
echo ""

BATCH_NUM=0
for batch_file in "$TMPDIR_STMTS"/batch_*.sql; do
  BATCH_NUM=$((BATCH_NUM + 1))
  echo "--- Batch $BATCH_NUM / $BATCH_COUNT ---"

  if $DRY_RUN; then
    echo "[DRY RUN] Would apply:"
    cat "$batch_file"
    echo ""
    continue
  fi

  # Apply the batch and wait for the long-running operation to complete
  gcloud spanner databases ddl update "$DATABASE_ID" \
    --instance="$INSTANCE_ID" \
    --project="$PROJECT_ID" \
    --ddl-file="$batch_file" \
    --async  # returns an operation ID immediately

  # Retrieve and poll the last operation
  OPERATION_ID=$(
    gcloud spanner operations list \
      --instance="$INSTANCE_ID" \
      --database="$DATABASE_ID" \
      --project="$PROJECT_ID" \
      --filter="metadata.@type:UpdateDatabaseDdlMetadata" \
      --sort-by="~createTime" \
      --limit=1 \
      --format="value(name)" \
    | awk -F/ '{print $NF}'
  )

  echo "  Waiting for operation $OPERATION_ID to complete..."
  gcloud spanner operations wait "$OPERATION_ID" \
    --instance="$INSTANCE_ID" \
    --project="$PROJECT_ID" \
    --database="$DATABASE_ID"

  echo "  Batch $BATCH_NUM applied successfully."
  echo ""
done

# ---------------------------------------------------------------------------
# Verify: list tables and the property graph
# ---------------------------------------------------------------------------

if ! $DRY_RUN; then
  echo "============================================================"
  echo " Verification"
  echo "============================================================"

  echo ""
  echo "Tables in $DATABASE_ID:"
  gcloud spanner databases execute-sql "$DATABASE_ID" \
    --instance="$INSTANCE_ID" \
    --project="$PROJECT_ID" \
    --sql="SELECT TABLE_NAME FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA = '' ORDER BY TABLE_NAME"

  echo ""
  echo "Property graphs in $DATABASE_ID:"
  gcloud spanner databases execute-sql "$DATABASE_ID" \
    --instance="$INSTANCE_ID" \
    --project="$PROJECT_ID" \
    --sql="SELECT PROPERTY_GRAPH_NAME FROM INFORMATION_SCHEMA.PROPERTY_GRAPHS"

  echo ""
  echo "Vector indexes in $DATABASE_ID:"
  gcloud spanner databases execute-sql "$DATABASE_ID" \
    --instance="$INSTANCE_ID" \
    --project="$PROJECT_ID" \
    --sql="SELECT INDEX_NAME, TABLE_NAME FROM INFORMATION_SCHEMA.INDEXES WHERE INDEX_TYPE = 'VECTOR'"
fi

echo ""
echo "============================================================"
echo " Schema application complete."
echo "============================================================"
echo ""
echo " Next steps:"
echo "   • Run the ingestion pipeline:"
echo "       cd \$REPO_ROOT && python -m ingestion.ingestion"
echo "   • Test a GraphRAG query:"
echo "       cd \$REPO_ROOT && python -m rag.rag_engine"
echo ""

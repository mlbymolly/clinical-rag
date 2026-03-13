#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh — One-time project setup before `terraform init`
# =============================================================================
# Run this ONCE per environment to:
#   1. Authenticate with GCP.
#   2. Create the GCS bucket for Terraform remote state.
#   3. Enable the minimum APIs needed for Terraform to run.
#   4. Run terraform init pointing at the state bucket.
#
# Usage:
#   chmod +x infra/scripts/bootstrap.sh
#   ./infra/scripts/bootstrap.sh \
#       --project  mdepew-sandbox-488610 \
#       --region   us-central1 \
#       --env      dev
#
# Requirements:
#   - gcloud CLI installed and authenticated
#   - Terraform >= 1.7 installed
#   - Owner or Editor + Storage Admin on the target project
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------

PROJECT_ID="$(gcloud config get-value project)"
REGION="us-central1"
ENVIRONMENT="dev"

while [[ $# -gt 0 ]]; do
  case $1 in
    --project)  PROJECT_ID="$2";   shift 2 ;;
    --region)   REGION="$2";       shift 2 ;;
    --env)      ENVIRONMENT="$2";  shift 2 ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

if [[ -z "$PROJECT_ID" ]]; then
  echo "ERROR: --project is required"
  exit 1
fi

STATE_BUCKET="${PROJECT_ID}-cdss-tfstate-${ENVIRONMENT}"
TF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../terraform" && pwd)"

echo ""
echo "============================================================"
echo " CDSS Infrastructure Bootstrap"
echo "============================================================"
echo " Project    : $PROJECT_ID"
echo " Region     : $REGION"
echo " Environment: $ENVIRONMENT"
echo " State GCS  : gs://$STATE_BUCKET"
echo " Terraform  : $TF_DIR"
echo "============================================================"
echo ""

# ---------------------------------------------------------------------------
# Step 1: Set active project
# ---------------------------------------------------------------------------

echo "[1/5] Setting active GCP project..."
gcloud config set project "$PROJECT_ID"

# ---------------------------------------------------------------------------
# Step 2: Enable prerequisite APIs (Terraform needs these before it can
# manage APIs itself)
# ---------------------------------------------------------------------------

echo "[2/5] Enabling prerequisite APIs (this may take ~2 minutes)..."
gcloud services enable \
  cloudresourcemanager.googleapis.com \
  iam.googleapis.com \
  serviceusage.googleapis.com \
  storage.googleapis.com \
  --project "$PROJECT_ID"

echo "  APIs enabled."

# ---------------------------------------------------------------------------
# Step 3: Create the Terraform state bucket
# ---------------------------------------------------------------------------

echo "[3/5] Creating Terraform state bucket: gs://$STATE_BUCKET"

if gsutil ls -b "gs://$STATE_BUCKET" &>/dev/null; then
  echo "  Bucket already exists, skipping."
else
  gsutil mb \
    -p "$PROJECT_ID" \
    -l "$REGION" \
    -b on \
    "gs://$STATE_BUCKET"

  # Versioning on state bucket — allows recovery from corrupted state
  gsutil versioning set on "gs://$STATE_BUCKET"

  # Prevent public access
  gsutil pap set enforced "gs://$STATE_BUCKET"

  # 90-day lifecycle on non-current versions to control storage costs
  cat > /tmp/tfstate-lifecycle.json <<'EOF'
{
  "rule": [{
    "action": {"type": "Delete"},
    "condition": {
      "numNewerVersions": 5,
      "isLive": false,
      "age": 90
    }
  }]
}
EOF
  gsutil lifecycle set /tmp/tfstate-lifecycle.json "gs://$STATE_BUCKET"
  rm /tmp/tfstate-lifecycle.json

  echo "  State bucket created."
fi

# ---------------------------------------------------------------------------
# Step 4: Copy example tfvars if terraform.tfvars doesn't exist
# ---------------------------------------------------------------------------

echo "[4/5] Checking terraform.tfvars..."
if [[ ! -f "$TF_DIR/terraform.tfvars" ]]; then
  cp "$TF_DIR/terraform.tfvars.example" "$TF_DIR/terraform.tfvars"
  echo "  Copied terraform.tfvars.example → terraform.tfvars"
  echo "  IMPORTANT: Edit $TF_DIR/terraform.tfvars before running terraform apply."
  # Pre-fill project_id and region
  sed -i.bak \
    -e "s/mdepew-sandbox-488610/$PROJECT_ID/" \
    -e "s/us-central1/$REGION/" \
    -e "s/environment = \"dev\"/environment = \"$ENVIRONMENT\"/" \
    "$TF_DIR/terraform.tfvars"
  rm -f "$TF_DIR/terraform.tfvars.bak"
else
  echo "  terraform.tfvars already exists, skipping."
fi

# ---------------------------------------------------------------------------
# Step 5: Terraform init
# ---------------------------------------------------------------------------

echo "[5/5] Running terraform init..."
(
  cd "$TF_DIR"
  terraform init \
    -backend-config="bucket=$STATE_BUCKET" \
    -backend-config="prefix=cdss/terraform/state"
)

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

echo ""
echo "============================================================"
echo " Bootstrap complete!"
echo "============================================================"
echo ""
echo " Next steps:"
echo "   1. Review and edit: $TF_DIR/terraform.tfvars"
echo "   2. Preview changes:  cd $TF_DIR && terraform plan"
echo "   3. Apply:            cd $TF_DIR && terraform apply"
echo "   4. Apply DDL schema: ./infra/scripts/apply_schema.sh \\"
echo "        --project $PROJECT_ID \\"
echo "        --instance \$(terraform output -raw spanner_instance_id) \\"
echo "        --database \$(terraform output -raw spanner_database_id)"
echo ""

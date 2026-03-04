# =============================================================================
# Clinical Decision Support System — Terraform Root Module (CDSS)
# =============================================================================
# Prerequisites (run once before `terraform init`):
#   1. Create a GCS bucket for Terraform state (bootstrap.sh does this).
#   2. Authenticate: `gcloud auth application-default login`
#   3. Copy terraform.tfvars.example → terraform.tfvars and fill in values.
#
# Deployment order (Terraform handles automatically via dependency graph):
#   APIs → KMS → Networking → Spanner → IAM → Storage
# =============================================================================

terraform {
  required_version = ">= 1.7"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 6.0"
    }
  }

  # GCS backend — the bucket must exist before `terraform init`.
  # Override bucket with: terraform init -backend-config="bucket=YOUR_BUCKET"
  backend "gcs" {
    prefix = "cdss/terraform/state"
    # bucket is supplied via -backend-config or GOOGLE_BACKEND_BUCKET env var
  }
}

# ---------------------------------------------------------------------------
# Providers
# ---------------------------------------------------------------------------

provider "google" {
  project = var.project_id
  region  = var.region
}

# google-beta is required for some Spanner and VPC Service Controls resources
provider "google-beta" {
  project = var.project_id
  region  = var.region
}

# ---------------------------------------------------------------------------
# Project data source
# ---------------------------------------------------------------------------

data "google_project" "project" {
  project_id = var.project_id
}

# Convenience local: the numeric project number (needed for some IAM bindings)
locals {
  project_number = data.google_project.project.number
}

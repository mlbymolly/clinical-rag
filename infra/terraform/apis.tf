# =============================================================================
# GCP API enablement
# =============================================================================
# All APIs required by the CDSS system.
# Terraform enables them sequentially; some have inter-dependencies
# (e.g., secretmanager depends on serviceusage).
#
# Note: disabling an API will destroy dependent resources — set
# disable_on_destroy = false for safety in shared projects.
# =============================================================================

locals {
  required_apis = toset([
    # Core infrastructure
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "serviceusage.googleapis.com",

    # Spanner Graph
    "spanner.googleapis.com",

    # Vertex AI (embeddings + Gemini)
    "aiplatform.googleapis.com",

    # Cloud KMS (CMEK for PHI data)
    "cloudkms.googleapis.com",

    # Cloud Storage (raw document staging)
    "storage.googleapis.com",

    # Secret Manager (credentials, connection strings)
    "secretmanager.googleapis.com",

    # Pub/Sub (async ingestion trigger)
    "pubsub.googleapis.com",

    # Cloud Run (RAG API hosting)
    "run.googleapis.com",
    "artifactregistry.googleapis.com",   # container images for Cloud Run

    # Observability
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "cloudtrace.googleapis.com",

    # VPC / networking
    "compute.googleapis.com",
    "servicenetworking.googleapis.com",

    # Cloud Build (CI/CD, optional)
    "cloudbuild.googleapis.com",
  ])
}

resource "google_project_service" "apis" {
  for_each = local.required_apis

  project = var.project_id
  service = each.value

  # Do not disable the API if the resource is destroyed.
  # Other workloads in the project may depend on these APIs.
  disable_on_destroy         = false
  disable_dependent_services = false

  timeouts {
    create = "10m"
    update = "10m"
  }
}

# =============================================================================
# Cloud Run v2 — RAG API service
# =============================================================================
# Resources in this file:
#   google_artifact_registry_repository  — Docker image registry
#   google_cloud_run_v2_service          — The RAG API service
#   IAM bindings                         — Who can invoke / pull images
#
# Deployment flow:
#   1. `terraform apply` creates the registry and an initial Cloud Run service
#      using the placeholder image (gcr.io/cloudrun/placeholder).
#   2. Cloud Build (cloudbuild.yaml) builds the real image, pushes to the
#      registry, and deploys it with the commit SHA as the image tag.
#   3. Subsequent deploys are handled by Cloud Build, not Terraform — Terraform
#      manages infra lifecycle, Cloud Build manages the image tag.
#
# To prevent Terraform from reverting the image tag on every `terraform apply`,
# the image reference uses `ignore_changes` on the containers block.
# =============================================================================

# ---------------------------------------------------------------------------
# Artifact Registry — Docker repository
# ---------------------------------------------------------------------------

resource "google_artifact_registry_repository" "cdss" {
  location      = var.region
  repository_id = "cdss-images"
  description   = "CDSS container images (RAG API)"
  format        = "DOCKER"

  # Vulnerability scanning on every push
  docker_config {
    immutable_tags = false   # allow :latest re-tag from CI
  }

  # Cleanup: keep last 10 tagged images, delete untagged blobs after 7 days
  cleanup_policies {
    id     = "keep-minimum-versions"
    action = "KEEP"
    most_recent_versions {
      keep_count = 10
    }
  }

  cleanup_policies {
    id     = "delete-old-untagged"
    action = "DELETE"
    condition {
      tag_state  = "UNTAGGED"
      older_than = "604800s" # 7 days
    }
  }

  labels     = merge(var.common_labels, { purpose = "container-registry" })
  depends_on = [google_project_service.apis["artifactregistry.googleapis.com"]]
}

# ---------------------------------------------------------------------------
# Cloud Run v2 — RAG API service
# ---------------------------------------------------------------------------

locals {
  # Full image path — used here for the initial placeholder and in Cloud Build
  image_registry = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.cdss.repository_id}"
  image_name     = "rag-api"
  # Bootstrap with the Cloud Run placeholder; Cloud Build replaces this on first deploy
  initial_image  = "us-docker.pkg.dev/cloudrun/container/hello"
}

resource "google_cloud_run_v2_service" "rag_api" {
  name     = "cdss-rag-api-${var.environment}"
  location = var.region

  # Ingress control:
  #   INTERNAL_LOAD_BALANCER = reachable only via Internal ALB within the VPC.
  #   ALL                    = reachable from the internet (IAM auth still required).
  # Use ALL for dev (easier testing), INTERNAL_LOAD_BALANCER for prod.
  ingress = var.environment == "prod" ? "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER" : "INGRESS_TRAFFIC_ALL"

  deletion_protection = false  # allow terraform destroy in dev

  template {
    # Identity: all Spanner reads and Vertex AI calls run under this SA
    service_account = google_service_account.rag_api.email

    # Execution environment — gen2 supports Direct VPC and has better cold-start
    execution_environment = "EXECUTION_ENVIRONMENT_GEN2"

    # Annotation for maximum request timeout (max 3600s on Cloud Run)
    annotations = {
      "run.googleapis.com/startup-cpu-boost" = "true"
    }

    # Instance scaling
    scaling {
      # Scale to zero in dev (cost saving); keep ≥1 warm in prod to eliminate cold starts
      min_instance_count = var.cloudrun_min_instances
      max_instance_count = var.cloudrun_max_instances
    }

    # ---------------------------------------------------------------------------
    # Direct VPC Egress
    # ---------------------------------------------------------------------------
    # Routes all outbound traffic through the private VPC, which in turn uses
    # Private Google Access to reach Spanner and Vertex AI without hitting the
    # public internet.  Required when Spanner uses VPC Service Controls.
    vpc_access {
      network_interfaces {
        network    = google_compute_network.cdss.id
        subnetwork = google_compute_subnetwork.app.id
      }
      # ALL_TRAFFIC ensures even internet-bound traffic (e.g. dependency checks)
      # goes through the VPC/NAT rather than Cloud Run's default egress.
      egress = "ALL_TRAFFIC"
    }

    containers {
      # On first `terraform apply`, this uses the placeholder image.
      # Cloud Build updates the image on each deploy via `gcloud run deploy --image`.
      # `ignore_changes` below prevents Terraform from rolling back the image
      # to the placeholder on subsequent applies.
      image = local.initial_image

      # ---------------------------------------------------------------------------
      # Resource allocation
      # ---------------------------------------------------------------------------
      resources {
        limits = {
          cpu    = var.cloudrun_cpu
          memory = var.cloudrun_memory
        }
        # cpu_idle = true: CPU is throttled to near-zero between requests.
        # Set false if your app has background goroutines/threads that need CPU
        # (the Python app does not).
        cpu_idle          = true
        startup_cpu_boost = true  # full CPU during cold start for faster init
      }

      # ---------------------------------------------------------------------------
      # Port
      # ---------------------------------------------------------------------------
      ports {
        name           = "http1"
        container_port = 8080
      }

      # ---------------------------------------------------------------------------
      # Environment variables — sourced from Terraform outputs
      # ---------------------------------------------------------------------------
      env {
        name  = "GOOGLE_CLOUD_PROJECT"
        value = var.project_id
      }

      env {
        name  = "SPANNER_INSTANCE"
        value = var.spanner_instance_name
      }

      env {
        name  = "SPANNER_DATABASE"
        value = var.spanner_database_name
      }

      env {
        name  = "GCP_REGION"
        value = var.region
      }

      env {
        name  = "ENVIRONMENT"
        value = var.environment
      }

      env {
        name  = "GEMINI_MODEL"
        value = var.cloudrun_gemini_model
      }

      env {
        name  = "GEMINI_TEMPERATURE"
        value = tostring(var.cloudrun_gemini_temperature)
      }

      env {
        name  = "LOG_LEVEL"
        value = var.environment == "prod" ? "INFO" : "DEBUG"
      }

      # ---------------------------------------------------------------------------
      # Startup probe — Cloud Run won't route traffic until this passes
      # ---------------------------------------------------------------------------
      # initial_delay: give uvicorn + Spanner pre-warm time to complete
      # failure_threshold * period = 60 s max startup window
      startup_probe {
        http_get {
          path = "/health"
          port = 8080
        }
        initial_delay_seconds = 10
        period_seconds        = 10
        failure_threshold     = 6   # 60 s max startup budget
        timeout_seconds       = 5
      }

      # ---------------------------------------------------------------------------
      # Liveness probe — kill and restart if the process becomes unhealthy
      # ---------------------------------------------------------------------------
      liveness_probe {
        http_get {
          path = "/health"
          port = 8080
        }
        period_seconds    = 30
        failure_threshold = 3
        timeout_seconds   = 5
      }
    }
  }

  # Prevent Terraform from reverting the container image after Cloud Build
  # has deployed a newer tag.  Terraform manages infra; Cloud Build manages image.
  lifecycle {
    ignore_changes = [
      template[0].containers[0].image,
      template[0].revision,
      client,
      client_version,
    ]
  }

  depends_on = [
    google_project_service.apis["run.googleapis.com"],
    google_artifact_registry_repository.cdss,
    google_service_account.rag_api,
  ]
}

# ---------------------------------------------------------------------------
# IAM — who can invoke the Cloud Run service
# ---------------------------------------------------------------------------

# The RAG API requires IAM authentication on every request.
# No `allUsers` binding — unauthenticated access is always denied.
# Grant roles/run.invoker to specific identities:

# Internal callers: the ingestion service account (e.g., for feedback loops)
resource "google_cloud_run_v2_service_iam_member" "ingestion_invoker" {
  name     = google_cloud_run_v2_service.rag_api.name
  location = var.region
  role     = "roles/run.invoker"
  member   = google_service_account.ingestion.member
}

# Cloud Build service account (for integration tests during deploy pipeline)
resource "google_cloud_run_v2_service_iam_member" "cloudbuild_invoker" {
  name     = google_cloud_run_v2_service.rag_api.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "serviceAccount:${local.project_number}@cloudbuild.gserviceaccount.com"
}

# Add individual clinician / service principals here:
# resource "google_cloud_run_v2_service_iam_member" "clinician_group" {
#   name     = google_cloud_run_v2_service.rag_api.name
#   location = var.region
#   role     = "roles/run.invoker"
#   member   = "group:clinicians@your-org.com"
# }

# ---------------------------------------------------------------------------
# IAM — Artifact Registry pull access
# ---------------------------------------------------------------------------

# The Cloud Run service agent pulls the container image from Artifact Registry.
# Service agent identity: service-PROJECT_NUMBER@serverless-robot-prod.iam.gserviceaccount.com
resource "google_artifact_registry_repository_iam_member" "cloudrun_image_puller" {
  location   = var.region
  repository = google_artifact_registry_repository.cdss.repository_id
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:service-${local.project_number}@serverless-robot-prod.iam.gserviceaccount.com"

  depends_on = [google_project_service.apis["run.googleapis.com"]]
}

# Cloud Build pushes images to the registry
resource "google_artifact_registry_repository_iam_member" "cloudbuild_image_pusher" {
  location   = var.region
  repository = google_artifact_registry_repository.cdss.repository_id
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${local.project_number}@cloudbuild.gserviceaccount.com"

  depends_on = [google_project_service.apis["cloudbuild.googleapis.com"]]
}

# Cloud Build also needs permission to deploy to Cloud Run
resource "google_project_iam_member" "cloudbuild_run_admin" {
  project = var.project_id
  role    = "roles/run.admin"
  member  = "serviceAccount:${local.project_number}@cloudbuild.gserviceaccount.com"
}

# Cloud Build needs to impersonate the RAG API service account
# so the deployed Cloud Run service keeps the correct identity
resource "google_service_account_iam_member" "cloudbuild_act_as_rag_sa" {
  service_account_id = google_service_account.rag_api.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${local.project_number}@cloudbuild.gserviceaccount.com"
}

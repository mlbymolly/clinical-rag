# =============================================================================
# Outputs — values needed by application code and CI/CD pipelines
# =============================================================================

output "spanner_instance_id" {
  description = "Spanner instance ID (used in application config and apply_schema.sh)"
  value       = google_spanner_instance.cdss.name
}

output "spanner_database_id" {
  description = "Spanner database name"
  value       = google_spanner_database.cdss.name
}

output "spanner_connection_string" {
  description = "Full Spanner database path for the Python google-cloud-spanner client"
  value       = "projects/${var.project_id}/instances/${google_spanner_instance.cdss.name}/databases/${google_spanner_database.cdss.name}"
}

output "ingestion_service_account_email" {
  description = "Email of the ingestion pipeline service account"
  value       = google_service_account.ingestion.email
}

output "rag_api_service_account_email" {
  description = "Email of the RAG API service account"
  value       = google_service_account.rag_api.email
}

output "raw_documents_bucket" {
  description = "GCS bucket name for raw document uploads"
  value       = google_storage_bucket.raw_documents.name
}

output "audit_logs_bucket" {
  description = "GCS bucket name for long-term audit log archive"
  value       = google_storage_bucket.audit_logs.name
}

output "ingestion_pubsub_topic" {
  description = "Pub/Sub topic that triggers the ingestion pipeline"
  value       = google_pubsub_topic.ingestion_trigger.id
}

output "ingestion_pubsub_subscription" {
  description = "Pub/Sub subscription consumed by the ingestion worker"
  value       = google_pubsub_subscription.ingestion_worker.id
}

output "vpc_network_id" {
  description = "VPC network self-link"
  value       = google_compute_network.cdss.id
}

output "app_subnet_id" {
  description = "Application subnet self-link"
  value       = google_compute_subnetwork.app.id
}

output "kms_key_ring" {
  description = "KMS key ring name"
  value       = google_kms_key_ring.cdss.name
}

output "spanner_cmek_key" {
  description = "KMS crypto key used for Spanner CMEK encryption"
  value       = google_kms_crypto_key.spanner.id
}

# ---------------------------------------------------------------------------
# Convenience: environment variables block for local development
# ---------------------------------------------------------------------------
# Run:  eval "$(terraform output -raw env_exports)"
# to populate your shell with the correct environment variables.

output "env_exports" {
  description = "Shell export block for local development. Run: eval $(terraform output -raw env_exports)"
  sensitive   = false
  value       = <<-EOT
    export GOOGLE_CLOUD_PROJECT="${var.project_id}"
    export SPANNER_INSTANCE="${google_spanner_instance.cdss.name}"
    export SPANNER_DATABASE="${google_spanner_database.cdss.name}"
    export GCS_RAW_DOCS_BUCKET="${google_storage_bucket.raw_documents.name}"
    export PUBSUB_INGESTION_TOPIC="${google_pubsub_topic.ingestion_trigger.id}"
    export CLOUD_RUN_SERVICE_URL="${google_cloud_run_v2_service.rag_api.uri}"
  EOT
}

# ---------------------------------------------------------------------------
# Cloud Run outputs
# ---------------------------------------------------------------------------

output "cloud_run_service_name" {
  description = "Cloud Run service name (pass to Cloud Build trigger as _SERVICE substitution)"
  value       = google_cloud_run_v2_service.rag_api.name
}

output "cloud_run_service_url" {
  description = "HTTPS endpoint of the RAG API (requires Bearer token — see API auth docs)"
  value       = google_cloud_run_v2_service.rag_api.uri
}

output "artifact_registry_repo" {
  description = "Artifact Registry repository ID (pass to Cloud Build trigger as _REPO substitution)"
  value       = google_artifact_registry_repository.cdss.repository_id
}

output "artifact_registry_image_base" {
  description = "Full image path prefix — append :<tag> to form a complete image reference"
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.cdss.repository_id}/rag-api"
}

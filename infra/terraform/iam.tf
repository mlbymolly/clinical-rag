# =============================================================================
# IAM — Service Accounts and Role Bindings
# =============================================================================
# Two workload identities following least-privilege:
#
#   cdss-ingestion-sa  — runs the LLMGraphTransformer ingestion pipeline
#     Needs: Spanner write, Vertex AI (embeddings), GCS read, Secret Manager read
#
#   cdss-rag-api-sa    — runs the RAG engine / Cloud Run service
#     Needs: Spanner read, Vertex AI (embeddings + Gemini), Secret Manager read
#
# Separation of duties: the RAG API has no write access to Spanner.
# The ingestion SA has no access to Gemini (it only calls the embedding model).
#
# Audit logging is enabled at the project level for all Spanner data operations
# to maintain a complete access audit trail required by HIPAA.
# =============================================================================

# ---------------------------------------------------------------------------
# Service account — Ingestion pipeline
# ---------------------------------------------------------------------------

resource "google_service_account" "ingestion" {
  account_id   = "cdss-ingestion-sa"
  display_name = "CDSS Ingestion Pipeline Service Account"
  description  = "Used by the LLMGraphTransformer ingestion job to write to Spanner and call Vertex AI embedding model."
}

# ---------------------------------------------------------------------------
# Service account — RAG API (Cloud Run)
# ---------------------------------------------------------------------------

resource "google_service_account" "rag_api" {
  account_id   = "cdss-rag-api-sa"
  display_name = "CDSS RAG API Service Account"
  description  = "Used by the Cloud Run RAG service to read from Spanner and call Vertex AI (embeddings + Gemini)."
}

# ---------------------------------------------------------------------------
# IAM bindings — Ingestion SA
# ---------------------------------------------------------------------------

# Write graph data to Spanner
resource "google_spanner_database_iam_member" "ingestion_spanner_writer" {
  instance = google_spanner_instance.cdss.name
  database = google_spanner_database.cdss.name
  role     = "roles/spanner.databaseUser"
  member   = google_service_account.ingestion.member
}

# Call text-embedding-004 on Vertex AI
resource "google_project_iam_member" "ingestion_vertexai_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = google_service_account.ingestion.member
}

# Read raw documents from the staging bucket
resource "google_storage_bucket_iam_member" "ingestion_gcs_reader" {
  bucket = google_storage_bucket.raw_documents.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.ingestion.member
}

# Read secrets (DB connection strings, API keys)
resource "google_project_iam_member" "ingestion_secret_accessor" {
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = google_service_account.ingestion.member
}

# ---------------------------------------------------------------------------
# IAM bindings — RAG API SA
# ---------------------------------------------------------------------------

# Read-only access to Spanner (RAG never writes — defence in depth)
resource "google_spanner_database_iam_member" "rag_spanner_reader" {
  instance = google_spanner_instance.cdss.name
  database = google_spanner_database.cdss.name
  role     = "roles/spanner.databaseReader"
  member   = google_service_account.rag_api.member
}

# Call Vertex AI: embedding model + Gemini
resource "google_project_iam_member" "rag_vertexai_user" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = google_service_account.rag_api.member
}

# Read secrets
resource "google_project_iam_member" "rag_secret_accessor" {
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = google_service_account.rag_api.member
}

# Allow the RAG service to write structured logs and traces
resource "google_project_iam_member" "rag_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = google_service_account.rag_api.member
}

resource "google_project_iam_member" "rag_trace_agent" {
  project = var.project_id
  role    = "roles/cloudtrace.agent"
  member  = google_service_account.rag_api.member
}

# ---------------------------------------------------------------------------
# Project-level audit log configuration (HIPAA requirement)
# ---------------------------------------------------------------------------
# DATA_READ and DATA_WRITE audit logs for Spanner ensure every read of PHI
# is recorded in Cloud Audit Logs, satisfying HIPAA §164.312(b).
# Cloud Audit Logs are retained for 400 days by default; extend via
# a log sink to Cloud Storage for long-term retention (7 years recommended).

resource "google_project_iam_audit_config" "spanner_audit" {
  project = var.project_id
  service = "spanner.googleapis.com"

  audit_log_config {
    log_type = "DATA_READ"
  }

  audit_log_config {
    log_type = "DATA_WRITE"
  }

  audit_log_config {
    log_type = "ADMIN_READ"
  }
}

# Audit Vertex AI calls (captures which model was called and by whom)
resource "google_project_iam_audit_config" "vertexai_audit" {
  project = var.project_id
  service = "aiplatform.googleapis.com"

  audit_log_config {
    log_type = "DATA_READ"
  }

  audit_log_config {
    log_type = "DATA_WRITE"
  }
}

# ---------------------------------------------------------------------------
# Long-term audit log sink → Cloud Storage
# ---------------------------------------------------------------------------
# Routes all Spanner DATA_READ / DATA_WRITE audit logs to a dedicated GCS
# bucket for 7-year retention (HIPAA minimum).

resource "google_logging_project_sink" "audit_to_gcs" {
  name                   = "cdss-audit-log-sink-${var.environment}"
  destination            = "storage.googleapis.com/${google_storage_bucket.audit_logs.name}"
  filter                 = "protoPayload.serviceName=\"spanner.googleapis.com\" AND protoPayload.methodName!~\".*GetSession.*\""
  unique_writer_identity = true
}

# Grant the log sink's writer identity permission to write to the audit bucket
resource "google_storage_bucket_iam_member" "audit_sink_writer" {
  bucket = google_storage_bucket.audit_logs.name
  role   = "roles/storage.objectCreator"
  member = google_logging_project_sink.audit_to_gcs.writer_identity
}

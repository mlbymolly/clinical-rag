# =============================================================================
# Cloud Storage — document staging and audit log archival
# =============================================================================
# Two buckets:
#   raw-documents  — PHI landing zone for the ingestion pipeline.
#                    Documents are written here by upstream EHR/literature ETL
#                    and consumed by ingestion.py.
#   audit-logs     — Long-term archive of Cloud Audit Logs (7-year retention).
#
# Both buckets enforce:
#   - CMEK encryption (storage-key from kms.tf)
#   - Uniform bucket-level access (no per-object ACLs)
#   - Public access prevention (PHI must never be public)
#   - Retention policy (deletion prevention for compliance period)
# =============================================================================

# ---------------------------------------------------------------------------
# Raw documents bucket — PHI staging area
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "raw_documents" {
  name          = "${var.project_id}-${var.raw_docs_bucket_suffix}-${var.environment}"
  location      = var.region
  storage_class = "STANDARD"

  # CMEK — all objects encrypted with the KMS storage key
  encryption {
    default_kms_key_name = google_kms_crypto_key.storage.id
  }

  # No public access, ever
  public_access_prevention = "enforced"

  # Uniform ACLs — bucket-level IAM only, no per-object ACL overrides
  uniform_bucket_level_access = true

  # Soft delete policy: 7-day recovery window for accidental deletions
  soft_delete_policy {
    retention_duration_seconds = 604800 # 7 days
  }

  # HIPAA document retention: lock objects for 7 years
  # Objects cannot be deleted until the retention period expires.
  retention_policy {
    retention_period = var.raw_docs_retention_days * 86400 # seconds
    is_locked        = var.environment == "prod" ? true : false
    # Only lock in production — dev/staging allow deletion for testing
  }

  # Versioning: keep previous versions for recovery
  versioning {
    enabled = true
  }

  # Lifecycle: move to Nearline after 90 days, Coldline after 365 days
  lifecycle_rule {
    action {
      type          = "SetStorageClass"
      storage_class = "NEARLINE"
    }
    condition {
      age = 90
    }
  }

  lifecycle_rule {
    action {
      type          = "SetStorageClass"
      storage_class = "COLDLINE"
    }
    condition {
      age = 365
    }
  }

  labels = merge(var.common_labels, {
    purpose     = "raw-document-staging"
    environment = var.environment
  })

  depends_on = [
    google_kms_crypto_key_iam_member.storage_sa_kms,
    google_project_service.apis["storage.googleapis.com"],
  ]
}

# ---------------------------------------------------------------------------
# Audit logs archive bucket — long-term HIPAA audit trail
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "audit_logs" {
  name          = "${var.project_id}-cdss-audit-logs-${var.environment}"
  location      = var.region
  storage_class = "COLDLINE" # audit logs are rarely read; Coldline minimises cost

  encryption {
    default_kms_key_name = google_kms_crypto_key.storage.id
  }

  public_access_prevention    = "enforced"
  uniform_bucket_level_access = true

  # 7-year retention locked in production
  retention_policy {
    retention_period = 7 * 365 * 86400 # 7 years in seconds
    is_locked        = var.environment == "prod" ? true : false
  }

  versioning {
    enabled = false # immutable log sink objects; versioning not needed
  }

  labels = merge(var.common_labels, {
    purpose     = "audit-log-archive"
    environment = var.environment
  })

  depends_on = [
    google_kms_crypto_key_iam_member.storage_sa_kms,
    google_project_service.apis["storage.googleapis.com"],
  ]
}

# ---------------------------------------------------------------------------
# Pub/Sub topic + subscription — ingestion trigger
# ---------------------------------------------------------------------------
# When a new document lands in the raw_documents bucket, a GCS notification
# publishes a message to this topic.  The ingestion pipeline subscribes and
# processes new files asynchronously.

resource "google_pubsub_topic" "ingestion_trigger" {
  name = "cdss-ingestion-trigger-${var.environment}"

  # Pub/Sub messages are encrypted by Google-managed keys by default.
  # For CMEK on Pub/Sub, use message_storage_policy + kms_key_name (beta feature).

  labels     = merge(var.common_labels, { purpose = "ingestion-trigger" })
  depends_on = [google_project_service.apis["pubsub.googleapis.com"]]
}

resource "google_pubsub_subscription" "ingestion_worker" {
  name  = "cdss-ingestion-worker-${var.environment}"
  topic = google_pubsub_topic.ingestion_trigger.id

  # Allow up to 10 minutes for a single large document to be ingested
  ack_deadline_seconds = 600

  # Dead-letter after 5 delivery failures → prevents poison-pill documents
  # from blocking the queue indefinitely
  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.ingestion_dlq.id
    max_delivery_attempts = 5
  }

  labels = var.common_labels
}

resource "google_pubsub_topic" "ingestion_dlq" {
  name       = "cdss-ingestion-dlq-${var.environment}"
  labels     = merge(var.common_labels, { purpose = "dead-letter-queue" })
  depends_on = [google_project_service.apis["pubsub.googleapis.com"]]
}

# GCS → Pub/Sub notification: fires for every new object in the raw bucket
resource "google_storage_notification" "raw_docs_trigger" {
  bucket         = google_storage_bucket.raw_documents.name
  payload_format = "JSON_API_V1"
  topic          = google_pubsub_topic.ingestion_trigger.id
  event_types    = ["OBJECT_FINALIZE"]  # only trigger on successful upload

  depends_on = [
    google_pubsub_topic_iam_member.gcs_pubsub_publisher,
  ]
}

# GCS service account needs publish rights on the trigger topic
resource "google_pubsub_topic_iam_member" "gcs_pubsub_publisher" {
  topic  = google_pubsub_topic.ingestion_trigger.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:service-${local.project_number}@gs-project-accounts.iam.gserviceaccount.com"

  depends_on = [google_project_service.apis["storage.googleapis.com"]]
}

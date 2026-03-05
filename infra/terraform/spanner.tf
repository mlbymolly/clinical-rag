# =============================================================================
# Google Cloud Spanner Graph — instance and database
# =============================================================================
# The Spanner instance is encrypted with a CMEK key provisioned in kms.tf.
# The database shell is created here; DDL (schema) is applied separately
# via infra/scripts/apply_schema.sh to avoid Terraform's 10-DDL-statement limit
# and to allow schema evolution without re-creating the database.
# =============================================================================

# ---------------------------------------------------------------------------
# Spanner instance
# ---------------------------------------------------------------------------

resource "google_spanner_instance" "cdss" {
  name         = var.spanner_instance_name
  config       = "regional-${var.region}"
  display_name = "CDSS Clinical Graph (${var.environment})"

  # Processing units:
  #   100  = 0.1 node — adequate for dev/staging (no SLA)
  #   1000 = 1 node   — minimum for production SLA (99.99% availability)
  processing_units = var.spanner_processing_units
  edition          = var.spanner_edition

  labels = merge(var.common_labels, { environment = var.environment })

  # Terraform will wait for the KMS IAM binding to propagate before creating
  # the instance — avoids the race condition where Spanner can't access the key.
  depends_on = [
    google_kms_crypto_key_iam_member.spanner_sa_kms,
    google_project_service.apis["spanner.googleapis.com"],
  ]
}

# ---------------------------------------------------------------------------
# Spanner database shell
# ---------------------------------------------------------------------------
# An empty database is created here.
# The schema DDL is applied in a separate step (apply_schema.sh) because:
#   1. Terraform's google_spanner_database.ddl list is limited and fragile.
#   2. Schema updates after creation require ALTER statements, not resource replace.
#   3. Keeping schema management in a script enables safe iterative DDL updates.

resource "google_spanner_database" "cdss" {
  instance = google_spanner_instance.cdss.name
  name     = var.spanner_database_name

  # SQLite-style dialect is NOT supported for Spanner Graph — use GOOGLE_STANDARD_SQL
  database_dialect = "GOOGLE_STANDARD_SQL"

  # CMEK — use the same key as the instance
  encryption_config {
    kms_key_name = google_kms_crypto_key.spanner.id
  }

  # Protect from accidental deletion in staging/prod
  deletion_protection = var.spanner_deletion_protection

  # Enable data access audit logs for all Spanner operations
  # (critical for HIPAA compliance — who accessed what PHI and when)
  # Note: project-level audit config is set in iam.tf

  depends_on = [google_spanner_instance.cdss]
}

# ---------------------------------------------------------------------------
# Spanner backup schedule
# ---------------------------------------------------------------------------
# Automated full backups retained for 7 days.
# Increase retention for prod environments subject to HIPAA audit requirements.

resource "google_spanner_backup_schedule" "cdss_daily" {
  instance = google_spanner_instance.cdss.name
  database = google_spanner_database.cdss.name
  name     = "cdss-daily-backup"

  retention_duration = "604800s" # 7 days

  spec {
    cron_spec {
      text = "0 2 * * *"  # daily at 02:00 UTC
    }
  }

  full_backup_spec {}

  depends_on = [google_spanner_database.cdss]
}

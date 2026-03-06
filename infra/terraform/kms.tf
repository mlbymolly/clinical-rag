# =============================================================================
# Cloud KMS — Customer Managed Encryption Keys (CMEK)
# =============================================================================
# HIPAA requires encryption at rest with auditable key management.
# CMEK gives your organisation control over the encryption keys that protect
# Spanner data and Cloud Storage objects containing PHI.
#
# Architecture:
#   Key ring: cdss-keyring  (regional — must match Spanner instance region)
#   ├── crypto key: spanner-key   (protects Spanner database)
#   └── crypto key: storage-key   (protects Cloud Storage objects)
#
# The Spanner and Storage service agents are granted
# roles/cloudkms.cryptoKeyEncrypterDecrypter on their respective keys.
# =============================================================================

# ---------------------------------------------------------------------------
# Import blocks — KMS resources can never be deleted from GCP.
# If the key ring / crypto keys already exist (e.g., from a previous
# deployment), these import blocks adopt them into Terraform state
# instead of failing with a 409 "already exists" error.
# ---------------------------------------------------------------------------

import {
  to = google_kms_key_ring.cdss
  id = "projects/${var.project_id}/locations/${var.region}/keyRings/${var.kms_key_ring_name}-${var.environment}"
}

import {
  to = google_kms_crypto_key.spanner
  id = "projects/${var.project_id}/locations/${var.region}/keyRings/${var.kms_key_ring_name}-${var.environment}/cryptoKeys/spanner-cmek-key"
}

import {
  to = google_kms_crypto_key.storage
  id = "projects/${var.project_id}/locations/${var.region}/keyRings/${var.kms_key_ring_name}-${var.environment}/cryptoKeys/storage-cmek-key"
}

# ---------------------------------------------------------------------------
# Key ring (regional — must be in the same region as Spanner)
# ---------------------------------------------------------------------------

resource "google_kms_key_ring" "cdss" {
  name     = "${var.kms_key_ring_name}-${var.environment}"
  location = var.region

  depends_on = [google_project_service.apis["cloudkms.googleapis.com"]]
}

# ---------------------------------------------------------------------------
# Crypto key — Spanner database encryption
# ---------------------------------------------------------------------------

resource "google_kms_crypto_key" "spanner" {
  name            = "spanner-cmek-key"
  key_ring        = google_kms_key_ring.cdss.id
  rotation_period = var.kms_rotation_period

  # PROTECT prevents key destruction; use DESTROY only during decommission.
  lifecycle {
    prevent_destroy = true
  }

  labels = merge(var.common_labels, { purpose = "spanner-encryption" })
}

# ---------------------------------------------------------------------------
# Crypto key — Cloud Storage object encryption
# ---------------------------------------------------------------------------

resource "google_kms_crypto_key" "storage" {
  name            = "storage-cmek-key"
  key_ring        = google_kms_key_ring.cdss.id
  rotation_period = var.kms_rotation_period

  lifecycle {
    prevent_destroy = true
  }

  labels = merge(var.common_labels, { purpose = "storage-encryption" })
}

# ---------------------------------------------------------------------------
# Grant Spanner service agent permission to use the Spanner CMEK key
# ---------------------------------------------------------------------------
# The Spanner service agent is: service-PROJECT_NUMBER@gcp-sa-spanner.iam.gserviceaccount.com
# Spanner cannot encrypt/decrypt data without this binding.

# Force-create the Spanner service agent so it exists before we reference it in IAM
resource "google_project_service_identity" "spanner" {
  provider = google-beta
  project  = var.project_id
  service  = "spanner.googleapis.com"

  depends_on = [google_project_service.apis["spanner.googleapis.com"]]
}

resource "google_kms_crypto_key_iam_member" "spanner_sa_kms" {
  crypto_key_id = google_kms_crypto_key.spanner.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${google_project_service_identity.spanner.email}"

  depends_on = [google_project_service_identity.spanner]
}

# ---------------------------------------------------------------------------
# Grant Cloud Storage service agent permission to use the Storage CMEK key
# ---------------------------------------------------------------------------
# The Storage service agent is: service-PROJECT_NUMBER@gs-project-accounts.iam.gserviceaccount.com

# GCS service agent uses a different email pattern than other service identities.
# The google_project_service_identity for storage doesn't return an email,
# so we use the well-known format directly.
resource "google_kms_crypto_key_iam_member" "storage_sa_kms" {
  crypto_key_id = google_kms_crypto_key.storage.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:service-${local.project_number}@gs-project-accounts.iam.gserviceaccount.com"

  depends_on = [google_project_service.apis["storage.googleapis.com"]]
}

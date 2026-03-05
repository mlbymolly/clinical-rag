# =============================================================================
# Variables — all user-configurable inputs
# =============================================================================

# ---------------------------------------------------------------------------
# Project & region
# ---------------------------------------------------------------------------

variable "project_id" {
  description = "GCP project ID where all resources will be deployed."
  type        = string
}

variable "region" {
  description = "Primary GCP region. Must match the Spanner instance config region."
  type        = string
  default     = "us-central1"
}

variable "environment" {
  description = "Deployment environment label. Used in resource names and labels."
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

# ---------------------------------------------------------------------------
# Spanner
# ---------------------------------------------------------------------------

variable "spanner_instance_name" {
  description = "Spanner instance identifier (immutable after creation)."
  type        = string
  default     = "clinical-graph-instance"
}

variable "spanner_database_name" {
  description = "Spanner database name."
  type        = string
  default     = "cdss_db"
}

variable "spanner_processing_units" {
  description = <<EOT
    Spanner processing units (PUs). 100 PU = 1 node.
    - dev/staging:  100 PU  (lowest cost)
    - prod:        1000 PU  (1 full node, SLA-eligible)
    Must be a multiple of 100.
  EOT
  type        = number
  default     = 100

  validation {
    condition     = var.spanner_processing_units >= 100 && var.spanner_processing_units % 100 == 0
    error_message = "spanner_processing_units must be a multiple of 100 and at least 100."
  }
}

variable "spanner_deletion_protection" {
  description = "Prevent accidental Terraform deletion of the Spanner database. Set false only for dev teardown."
  type        = bool
  default     = true
}

variable "spanner_edition" {
  description = "Spanner edition. Vector Search requires ENTERPRISE or higher."
  type        = string
  default     = "ENTERPRISE"

  validation {
    condition     = contains(["STANDARD", "ENTERPRISE", "ENTERPRISE_PLUS"], var.spanner_edition)
    error_message = "spanner_edition must be one of: STANDARD, ENTERPRISE, ENTERPRISE_PLUS."
  }
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------

variable "vpc_name" {
  description = "Name for the VPC network."
  type        = string
  default     = "cdss-vpc"
}

variable "subnet_cidr" {
  description = "CIDR range for the primary application subnet."
  type        = string
  default     = "10.10.0.0/24"
}

variable "subnet_proxy_cidr" {
  description = "CIDR for the proxy-only subnet (required for Internal Application Load Balancer)."
  type        = string
  default     = "10.10.1.0/24"
}

# ---------------------------------------------------------------------------
# Cloud KMS (CMEK — Customer Managed Encryption Keys)
# ---------------------------------------------------------------------------

variable "kms_key_ring_name" {
  description = "KMS key ring name. Key ring region must match var.region."
  type        = string
  default     = "cdss-keyring"
}

variable "kms_rotation_period" {
  description = "Automatic rotation period for KMS keys (HIPAA recommends ≤1 year)."
  type        = string
  default     = "7776000s" # 90 days
}

# ---------------------------------------------------------------------------
# Cloud Storage
# ---------------------------------------------------------------------------

variable "raw_docs_bucket_suffix" {
  description = "Suffix appended to project_id to form the raw documents bucket name."
  type        = string
  default     = "cdss-raw-documents"
}

variable "raw_docs_retention_days" {
  description = "Retention policy for raw PHI documents in Cloud Storage (days)."
  type        = number
  default     = 2555 # 7 years — common HIPAA minimum
}

# ---------------------------------------------------------------------------
# Labels (applied to all resources for cost allocation and governance)
# ---------------------------------------------------------------------------

variable "common_labels" {
  description = "Labels applied to all resources."
  type        = map(string)
  default = {
    app        = "cdss"
    managed_by = "terraform"
    data_class = "phi" # Protected Health Information — triggers compliance controls
  }
}

# ---------------------------------------------------------------------------
# Cloud Run
# ---------------------------------------------------------------------------

variable "cloudrun_min_instances" {
  description = "Minimum warm instances. Set to 1+ in prod to eliminate cold starts on clinical queries."
  type        = number
  default     = 0
}

variable "cloudrun_max_instances" {
  description = "Maximum instances. Controls cost ceiling under traffic spikes."
  type        = number
  default     = 10
}

variable "cloudrun_cpu" {
  description = "vCPU per instance. '2' recommended — Gemini calls are CPU-light but benefit from concurrency headroom."
  type        = string
  default     = "2"
}

variable "cloudrun_memory" {
  description = "Memory per instance. LangChain + Vertex AI client libraries use ~800 MiB at idle."
  type        = string
  default     = "4Gi"
}

variable "cloudrun_gemini_model" {
  description = "Gemini model ID injected as an environment variable into the RAG API container."
  type        = string
  default     = "gemini-2.0-flash-001"
}

variable "cloudrun_gemini_temperature" {
  description = "Gemini sampling temperature for the RAG API. Lower = more deterministic clinical output."
  type        = number
  default     = 0.2
}

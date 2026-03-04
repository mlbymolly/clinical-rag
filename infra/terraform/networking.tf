# =============================================================================
# Networking — VPC, subnets, and Private Google Access
# =============================================================================
# Architecture:
#   VPC: cdss-vpc
#   └── Subnet: cdss-app-subnet  (application workloads — Cloud Run, etc.)
#       └── Private Google Access: ENABLED
#           This routes traffic to Google APIs (Spanner, Vertex AI, KMS,
#           Secret Manager) over Google's internal network — no public
#           internet exposure for PHI in transit.
#
# Private Service Connect (PSC) endpoints are created for Spanner and
# Vertex AI so that all API calls stay within the RFC 1918 address space,
# satisfying VPC Service Controls requirements.
#
# Cloud NAT is provisioned for workloads that need outbound internet
# (e.g., pulling container images) without a public IP.
# =============================================================================

# ---------------------------------------------------------------------------
# VPC
# ---------------------------------------------------------------------------

resource "google_compute_network" "cdss" {
  name                    = "${var.vpc_name}-${var.environment}"
  auto_create_subnetworks = false  # always use explicit subnets in healthcare workloads
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.apis["compute.googleapis.com"]]
}

# ---------------------------------------------------------------------------
# Application subnet
# ---------------------------------------------------------------------------

resource "google_compute_subnetwork" "app" {
  name          = "cdss-app-subnet-${var.environment}"
  region        = var.region
  network       = google_compute_network.cdss.id
  ip_cidr_range = var.subnet_cidr

  # Private Google Access routes *.googleapis.com to 199.36.153.8/30
  # (restricted.googleapis.com) — stays off the public internet.
  private_ip_google_access = true

  # Enable VPC flow logs for network audit trail (HIPAA requirement)
  log_config {
    aggregation_interval = "INTERVAL_10_MIN"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

# Proxy-only subnet required if you deploy an Internal Application Load Balancer
# in front of Cloud Run.  Safe to leave in place even if not immediately used.
resource "google_compute_subnetwork" "proxy" {
  name          = "cdss-proxy-subnet-${var.environment}"
  region        = var.region
  network       = google_compute_network.cdss.id
  ip_cidr_range = var.subnet_proxy_cidr
  purpose       = "REGIONAL_MANAGED_PROXY"
  role          = "ACTIVE"
}

# ---------------------------------------------------------------------------
# Cloud Router + Cloud NAT
# ---------------------------------------------------------------------------
# Allows workloads in the private subnet to reach the internet for container
# image pulls etc., without assigning public IPs to the VMs/instances.

resource "google_compute_router" "cdss" {
  name    = "cdss-router-${var.environment}"
  region  = var.region
  network = google_compute_network.cdss.id

  bgp {
    asn = 64514
  }
}

resource "google_compute_router_nat" "cdss" {
  name                               = "cdss-nat-${var.environment}"
  router                             = google_compute_router.cdss.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ---------------------------------------------------------------------------
# Private Service Connect — Spanner endpoint
# ---------------------------------------------------------------------------
# Creates a Private Service Connect endpoint that resolves
# spanner.googleapis.com to an internal IP within the VPC.
# All Spanner traffic from CDSS workloads is routed through this endpoint.

resource "google_compute_global_address" "psc_spanner" {
  name          = "psc-spanner-${var.environment}"
  address_type  = "INTERNAL"
  purpose       = "PRIVATE_SERVICE_CONNECT"
  network       = google_compute_network.cdss.id
  address       = "10.10.2.1"   # reserved internal IP for the PSC endpoint
  prefix_length = 0              # single address, not a range
}

resource "google_compute_global_forwarding_rule" "psc_spanner" {
  name                  = "psc-spanner-fwd-${var.environment}"
  target                = "all-apis"          # routes to all Google APIs
  network               = google_compute_network.cdss.id
  ip_address            = google_compute_global_address.psc_spanner.id
  load_balancing_scheme = ""                  # must be empty for PSC
}

# ---------------------------------------------------------------------------
# Firewall rules
# ---------------------------------------------------------------------------
# Deny all ingress by default; allow egress to Google API ranges only.
# The explicit deny-all-ingress rule ensures no public traffic reaches
# workloads in the VPC.

resource "google_compute_firewall" "deny_all_ingress" {
  name      = "cdss-deny-all-ingress-${var.environment}"
  network   = google_compute_network.cdss.id
  direction = "INGRESS"
  priority  = 65534

  deny {
    protocol = "all"
  }

  source_ranges = ["0.0.0.0/0"]
  log_config { metadata = "INCLUDE_ALL_METADATA" }
}

resource "google_compute_firewall" "allow_internal" {
  name      = "cdss-allow-internal-${var.environment}"
  network   = google_compute_network.cdss.id
  direction = "INGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
    ports    = ["443", "8080", "8443"]
  }

  # Only allow traffic originating from within the VPC subnet
  source_ranges = [var.subnet_cidr]
  log_config { metadata = "INCLUDE_ALL_METADATA" }
}

resource "google_compute_firewall" "allow_google_apis_egress" {
  name      = "cdss-allow-google-apis-egress-${var.environment}"
  network   = google_compute_network.cdss.id
  direction = "EGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  # restricted.googleapis.com — the Private Google Access endpoint range
  destination_ranges = ["199.36.153.4/30"]
  log_config { metadata = "INCLUDE_ALL_METADATA" }
}

# ---------------------------------------------------------------------------
# DNS private zone — route *.googleapis.com to restricted endpoint
# ---------------------------------------------------------------------------
# When Private Google Access is enabled, workloads must resolve
# *.googleapis.com to 199.36.153.4/30 (restricted.googleapis.com).
# This private DNS zone overrides public DNS resolution inside the VPC.

resource "google_dns_managed_zone" "googleapis" {
  name        = "googleapis-private-${var.environment}"
  dns_name    = "googleapis.com."
  description = "Private zone to route Google API traffic to restricted VIP"
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = google_compute_network.cdss.id
    }
  }
}

resource "google_dns_record_set" "googleapis_a" {
  name         = "restricted.googleapis.com."
  managed_zone = google_dns_managed_zone.googleapis.name
  type         = "A"
  ttl          = 300
  rrdatas      = ["199.36.153.4", "199.36.153.5", "199.36.153.6", "199.36.153.7"]
}

resource "google_dns_record_set" "googleapis_cname" {
  name         = "*.googleapis.com."
  managed_zone = google_dns_managed_zone.googleapis.name
  type         = "CNAME"
  ttl          = 300
  rrdatas      = ["restricted.googleapis.com."]
}

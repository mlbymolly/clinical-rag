# CDSS RAG API (clinical-graph-rag)

## Project Overview

Clinical Decision Support System (CDSS) built on **GraphRAG** — a hybrid retrieval-augmented generation architecture that combines vector (ANN) search with graph traversal over a medical knowledge graph stored in **Google Cloud Spanner Graph**.

The system ingests unstructured medical text (EHR notes, drug labels, journal articles), builds a labelled property graph, and exposes a FastAPI service that generates treatment recommendations using **Gemini** on Vertex AI.

## Quickstart

### Prerequisites

- Python 3.12+
- [uv](https://docs.astral.sh/uv/) (`curl -LsSf https://astral.sh/uv/install.sh | sh`)
- A GCP project with Spanner, Vertex AI, and Cloud Run APIs enabled
- `gcloud` CLI authenticated (`gcloud auth application-default login`)

### 1. Clone & install

```bash
git clone https://github.com/<your-org>/clinical-graph-rag.git
cd clinical-graph-rag
uv sync
```

### 2. Provision infrastructure (first time only)

```bash
# Bootstrap Terraform state bucket
bash infra/scripts/bootstrap.sh

# Deploy GCP resources (Spanner, VPC, KMS, Cloud Run, IAM, Storage)
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars   # ← fill in your project_id, region, etc.
terraform init -backend-config="bucket=YOUR_STATE_BUCKET"
terraform apply

# Apply the Spanner Graph schema
bash infra/scripts/apply_schema.sh
```

### 3. Ingest data into the knowledge graph

```bash
# Set required env vars
export GOOGLE_CLOUD_PROJECT=$(gcloud config get-value project)
export SPANNER_INSTANCE=clinical-graph-instance
export SPANNER_DATABASE=cdss_db

# Run the ingestion pipeline against your source documents
uv run python -m ingestion.ingestion
```

### 4. Run the API locally

```bash
export GOOGLE_CLOUD_PROJECT=$(gcloud config get-value project)
export SPANNER_INSTANCE=clinical-graph-instance
export SPANNER_DATABASE=cdss_db

uv run python src/api/main.py
# → http://localhost:8080/docs  (Swagger UI)
```

### 5. Test the recommendation endpoint

```bash
curl -X POST http://localhost:8080/v1/recommendations \
  -H "Content-Type: application/json" \
  -d '{
    "patient_id": "f47ac10b-58cc-4372-a567-0e02b2c3d479",
    "query": "Patient reports severe headaches and nausea while taking Warfarin. He was recently started on Amiodarone. What are the key risks?"
  }'
```

### 6. Deploy to Cloud Run

```bash
# Option A — Cloud Build (from repo root)
gcloud builds submit --config=cloudbuild.yaml

# Option B — Docker + gcloud
docker build -f src/api/Dockerfile -t cdss-rag-api .
gcloud run deploy cdss-rag-api-dev \
  --image cdss-rag-api \
  --region us-central1 \
  --platform managed
```

## Tech Stack

- **Language**: Python 3.12
- **Package manager**: uv (pyproject.toml + uv.lock)
- **Build backend**: hatchling
- **LLM / Embeddings**: Vertex AI — Gemini 2.0 Flash, text-embedding-004
- **Database**: Google Cloud Spanner Graph (property graph over GoogleSQL tables)
- **Framework**: FastAPI + Uvicorn
- **Orchestration**: LangChain (core, experimental, text-splitters, google-vertexai)
- **Infrastructure**: Terraform (GCP provider ~> 5.30)
- **CI/CD**: Cloud Build (`cloudbuild.yaml`) + GitHub Actions (`.github/workflows/deploy-cloudrun.yml`)
- **Runtime**: Cloud Run (managed, non-root container, UID 1001)

## Repository Structure

```
clinical-graph-rag/
├── src/
│   ├── api/                  # FastAPI service (Cloud Run entrypoint)
│   │   ├── main.py           # Endpoints: POST /v1/recommendations, GET /health, /readiness
│   │   └── Dockerfile        # Multi-stage build (builder → runtime), uses uv
│   ├── rag/
│   │   └── rag_engine.py     # Core GraphRAG loop: embed → hybrid retrieval → Gemini generation
│   ├── ingestion/
│   │   └── ingestion.py      # Data pipeline: chunk → embed → LLMGraphTransformer → Spanner upsert
│   └── schema/
│       └── spanner_ddl.sql   # Spanner Graph DDL: node tables, edge tables, vector indexes, PROPERTY GRAPH
├── infra/
│   ├── terraform/            # Full GCP infra: Spanner, Cloud Run, VPC, KMS (CMEK), IAM, Storage
│   │   ├── main.tf           # Root module, GCS backend for state
│   │   ├── variables.tf      # All configurable inputs (project_id, region, spanner PUs, etc.)
│   │   ├── cloudrun.tf       # Cloud Run service definition
│   │   ├── spanner.tf        # Spanner instance + database
│   │   ├── networking.tf     # VPC, subnets, proxy subnet for ILB
│   │   ├── kms.tf            # CMEK key ring + crypto keys (90-day rotation)
│   │   ├── iam.tf            # Service accounts + IAM bindings
│   │   ├── storage.tf        # GCS bucket for raw PHI docs (7-year retention)
│   │   ├── apis.tf           # Required GCP API enablement
│   │   └── outputs.tf        # Exported values (URLs, instance names)
│   └── scripts/
│       ├── bootstrap.sh      # One-time GCS state bucket + initial setup
│       └── apply_schema.sh   # Apply spanner_ddl.sql to the Spanner database
├── .github/workflows/
│   └── deploy-cloudrun.yml   # GitHub Actions: lint → test → build → deploy → smoke test
├── cloudbuild.yaml           # Cloud Build: lint → test → build → push → deploy → smoke test
├── pyproject.toml            # Project metadata + dependencies (hatchling build)
└── uv.lock                   # Locked dependency versions
```

## Key Architecture Decisions

- **GraphRAG hybrid retrieval**: ANN vector search (APPROX_COSINE_DISTANCE) + k-hop GQL graph traversal from the Patient node. Both result sets are merged into a single context window for Gemini.
- **Spanner Graph**: Every graph element (node/edge) is backed by a standard GoogleSQL table. The `PROPERTY GRAPH` DDL stitches them into a queryable graph.
- **Embedding column convention**: `ARRAY<FLOAT32>(vector_length=>768)` on the table column, vector index references that column. Nullable embeddings require `WHERE IS NOT NULL` on both index and query.
- **Domain-constrained extraction**: The ingestion pipeline uses `LLMGraphTransformer` with explicit `allowed_nodes` and `allowed_relationships` triples to prevent hallucinated cross-type edges.
- **Non-root container**: Cloud Run containers run as UID 1001 (appuser). Packages installed in builder stage, copied to runtime.

## Graph Schema (Node Types → Edge Types)

```
Patient ──HAS_SYMPTOM──► Symptom ──INDICATES_CONDITION──► Condition
Patient ──TAKES──► Medication ──INTERACTS_VIA──► Interaction ──AFFECTS──► Medication
Patient ──DIAGNOSED_WITH──► Condition ──TREATED_BY──► Medication
Patient ──HAS_GENETIC_PROFILE──► GeneticProfile
```

## Development

```bash
# Setup
uv sync                          # Install all dependencies
source .venv/bin/activate        # Activate virtualenv

# Run API locally
export GOOGLE_CLOUD_PROJECT=your-project
export SPANNER_INSTANCE=clinical-graph-instance
export SPANNER_DATABASE=cdss_db
python src/api/main.py           # Starts on :8080 with hot reload

# Docker build (from repo root)
docker build -f src/api/Dockerfile -t cdss-rag-api .
```

## Environment Variables

| Variable | Required | Description |
|---|---|---|
| `GOOGLE_CLOUD_PROJECT` | Yes | GCP project ID |
| `SPANNER_INSTANCE` | Yes | Spanner instance name |
| `SPANNER_DATABASE` | Yes | Spanner database name |
| `GCP_REGION` | No | GCP region (default: `us-central1`) |
| `GEMINI_MODEL` | No | Gemini model (default: `gemini-2.0-flash-001`) |
| `GEMINI_TEMPERATURE` | No | Generation temperature (default: `0.2`) |
| `ENVIRONMENT` | No | `dev` / `staging` / `prod` |
| `LOG_LEVEL` | No | `DEBUG` / `INFO` / `WARNING` (default: `INFO`) |
| `PORT` | No | Server port (default: `8080`, set by Cloud Run) |

## Infrastructure

```bash
# One-time bootstrap (creates GCS state bucket)
cd infra/scripts && bash bootstrap.sh

# Deploy infrastructure
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars  # Fill in values
terraform init -backend-config="bucket=YOUR_STATE_BUCKET"
terraform plan
terraform apply

# Apply Spanner schema
cd infra/scripts && bash apply_schema.sh
```

## CI/CD

Two pipelines are available — use whichever matches your Git hosting:

**Cloud Build** (`cloudbuild.yaml`): Triggered on push to `main`. Substitution variables: `_REGION`, `_REPO`, `_SERVICE`, `_ENV`.

**GitHub Actions** (`.github/workflows/deploy-cloudrun.yml`): Triggered on push to `main` or manual dispatch. Requires secrets: `GCP_PROJECT_ID`, `GCP_SA_KEY`, `GCP_REGION`, `CLOUD_RUN_SERVICE`, `ARTIFACT_REGISTRY_REPO`.

Both pipelines: lint (flake8 + bandit) → test (pytest) → Docker build → push to Artifact Registry → deploy to Cloud Run → smoke test (/health).

## Code Conventions

- **Structured JSON logging** — all log output is JSON lines for Cloud Logging ingestion.
- **Request ID tracing** — every HTTP request gets a UUID via `X-Request-ID` header (or auto-generated). Propagated through logs and response headers.
- **Dataclass configs** — `RAGConfig` and `IngestionConfig` are plain dataclasses. Override via environment variables or subclass.
- **Security** — bandit scans in CI, non-root containers, CMEK encryption, VPC networking, 7-year PHI retention policy.
- **HIPAA-aware defaults** — KMS key rotation every 90 days, deletion protection on Spanner, `data_class=phi` label on all resources.

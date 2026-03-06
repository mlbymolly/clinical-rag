# Quickstart — CDSS RAG API (clinical-graph-rag)

Get the Clinical Decision Support System running locally in **6 steps**.

> **TL;DR** — Install deps → provision GCP infra → apply Spanner schema → ingest sample data → start the API → query it.

---

## Prerequisites

| Tool | Minimum Version | Install |
|---|---|---|
| **Python** | 3.13 | [python.org](https://www.python.org/downloads/) or `pyenv install 3.13` |
| **uv** | latest | `curl -LsSf https://astral.sh/uv/install.sh \| sh` |
| **gcloud CLI** | latest | [cloud.google.com/sdk/docs/install](https://cloud.google.com/sdk/docs/install) |
| **Terraform** | ≥ 1.7 | [developer.hashicorp.com/terraform/install](https://developer.hashicorp.com/terraform/install) |
| **Docker** *(optional — for containerised runs)* | latest | [docs.docker.com/get-docker](https://docs.docker.com/get-docker/) |

**GCP project requirements:**
- A GCP project with billing enabled
- The following APIs will be enabled automatically by Terraform: Spanner, Vertex AI, Cloud Run, Cloud KMS, Artifact Registry, Pub/Sub, Compute Engine
- Your user account needs **Owner** or **Editor + Storage Admin** on the project

---

## Step 1 — Clone & install dependencies

```bash
git clone https://github.com/<your-org>/clinical-graph-rag.git
cd clinical-graph-rag
uv sync
```

This creates a `.venv/` virtual environment and installs all locked dependencies from `uv.lock`.

---

## Step 2 — Authenticate with GCP

```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project <YOUR_GCP_PROJECT_ID>
```

Verify:

```bash
gcloud config get-value project
# → your-gcp-project-id
```

---

## Step 3 — Provision GCP infrastructure

### Option A — Automated bootstrap (recommended for first-time setup)

```bash
bash infra/scripts/bootstrap.sh \
    --project <YOUR_GCP_PROJECT_ID> \
    --region  us-central1 \
    --env     dev
```

This script will:
1. Set the active GCP project
2. Enable prerequisite APIs (Resource Manager, IAM, Service Usage, Storage)
3. Create a GCS bucket for Terraform remote state
4. Copy `terraform.tfvars.example` → `terraform.tfvars` (pre-filled with your project/region)
5. Run `terraform init`

Then review and apply:

```bash
cd infra/terraform
# Review the auto-generated tfvars — edit if needed
nano terraform.tfvars

terraform plan     # preview what will be created
terraform apply    # provision everything (Spanner, VPC, KMS, Cloud Run, IAM, Storage)
```

### Option B — Interactive tfvars generator

If you prefer a guided setup:

```bash
bash infra/scripts/generate_tfvars.sh   # interactive prompts for all settings
cd infra/terraform
terraform init -backend-config="bucket=<YOUR_PROJECT_ID>-cdss-tfstate-dev"
terraform plan
terraform apply
```

### Option C — Fully manual

```bash
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars: set project_id, region, etc.

terraform init -backend-config="bucket=<YOUR_STATE_BUCKET>"
terraform plan
terraform apply
```

> **Tip:** After `terraform apply`, export environment variables for local development:
> ```bash
> eval "$(terraform output -raw env_exports)"
> ```

---

## Step 4 — Apply the Spanner Graph schema

The schema creates node tables (Patients, Symptoms, Medications, Conditions, GeneticProfiles, Interactions), edge tables, vector indexes, and the `ClinicalGraph` property graph.

```bash
bash infra/scripts/apply_schema.sh \
    --project  <YOUR_GCP_PROJECT_ID> \
    --instance clinical-graph-instance \
    --database cdss_db
```

Or, if you used Terraform outputs:

```bash
bash infra/scripts/apply_schema.sh \
    --project  <YOUR_GCP_PROJECT_ID> \
    --instance "$(cd infra/terraform && terraform output -raw spanner_instance_id)" \
    --database "$(cd infra/terraform && terraform output -raw spanner_database_id)"
```

> **Dry-run mode:** Add `--dry-run` to see the DDL statements without applying them.

---

## Step 5 — Ingest sample data into the knowledge graph

The ingestion pipeline chunks medical text, generates embeddings via Vertex AI (`text-embedding-004`), extracts a labelled property graph using Gemini (`LLMGraphTransformer`), and upserts everything into Spanner.

```bash
export GOOGLE_CLOUD_PROJECT=<YOUR_GCP_PROJECT_ID>
export SPANNER_INSTANCE=clinical-graph-instance
export SPANNER_DATABASE=cdss_db

uv run python -m ingestion.ingestion
```

This runs against built-in sample EHR notes and literature text. For custom documents, modify `SAMPLE_EHR_NOTE` and `SAMPLE_LITERATURE_PARAGRAPH` in `src/ingestion/ingestion.py` or extend the pipeline.

---

## Step 6 — Run the API locally

```bash
export GOOGLE_CLOUD_PROJECT=<YOUR_GCP_PROJECT_ID>
export SPANNER_INSTANCE=clinical-graph-instance
export SPANNER_DATABASE=cdss_db

uv run python src/api/main.py
```

The API starts on **http://localhost:8080**. Open the interactive docs at:

- **Swagger UI:** http://localhost:8080/docs
- **ReDoc:** http://localhost:8080/redoc
- **Health check:** http://localhost:8080/health
- **Readiness probe:** http://localhost:8080/readiness

### Test the recommendation endpoint

```bash
curl -X POST http://localhost:8080/v1/recommendations \
  -H "Content-Type: application/json" \
  -d '{
    "patient_id": "f47ac10b-58cc-4372-a567-0e02b2c3d479",
    "query": "Patient reports severe headaches and nausea while taking Warfarin. He was recently started on Amiodarone. What are the key risks?"
  }'
```

---

## Optional — Run with Docker

```bash
# Build (from repo root)
docker build -f src/api/Dockerfile -t cdss-rag-api .

# Run (mount your ADC credentials)
docker run --rm \
  -e GOOGLE_CLOUD_PROJECT=<YOUR_GCP_PROJECT_ID> \
  -e SPANNER_INSTANCE=clinical-graph-instance \
  -e SPANNER_DATABASE=cdss_db \
  -e GOOGLE_APPLICATION_CREDENTIALS=/tmp/key.json \
  -v ~/.config/gcloud/application_default_credentials.json:/tmp/key.json:ro \
  -p 8080:8080 \
  cdss-rag-api
```

---

## Optional — Deploy to Cloud Run

### Via Cloud Build

```bash
gcloud builds submit --config=cloudbuild.yaml
```

### Via Docker + gcloud

```bash
docker build -f src/api/Dockerfile -t cdss-rag-api .

# Tag for Artifact Registry
docker tag cdss-rag-api \
  us-central1-docker.pkg.dev/<YOUR_PROJECT_ID>/cdss-images/rag-api:latest

# Push
docker push us-central1-docker.pkg.dev/<YOUR_PROJECT_ID>/cdss-images/rag-api:latest

# Deploy
gcloud run deploy cdss-rag-api-dev \
  --image us-central1-docker.pkg.dev/<YOUR_PROJECT_ID>/cdss-images/rag-api:latest \
  --region us-central1 \
  --platform managed
```

### Via GitHub Actions

Push to `main` — the workflow at `.github/workflows/deploy-cloudrun.yml` handles lint → test → build → deploy → smoke test automatically.

**Required GitHub secrets:**

| Secret | Description |
|---|---|
| `GCP_PROJECT_ID` | GCP project ID |
| `GCP_SA_KEY` | Service account JSON key (base64-encoded) |
| `GCP_REGION` | e.g. `us-central1` |
| `CLOUD_RUN_SERVICE` | Cloud Run service name (e.g. `cdss-rag-api-dev`) |
| `ARTIFACT_REGISTRY_REPO` | Artifact Registry repo (e.g. `cdss-images`) |

---

## Environment Variables Reference

| Variable | Required | Default | Description |
|---|---|---|---|
| `GOOGLE_CLOUD_PROJECT` | **Yes** | — | GCP project ID |
| `SPANNER_INSTANCE` | **Yes** | — | Spanner instance name |
| `SPANNER_DATABASE` | **Yes** | — | Spanner database name |
| `GCP_REGION` | No | `us-central1` | GCP region |
| `GEMINI_MODEL` | No | `gemini-2.0-flash-001` | Gemini model for generation |
| `GEMINI_TEMPERATURE` | No | `0.2` | Sampling temperature (lower = more deterministic) |
| `ENVIRONMENT` | No | `dev` | `dev` / `staging` / `prod` |
| `LOG_LEVEL` | No | `INFO` | `DEBUG` / `INFO` / `WARNING` |
| `PORT` | No | `8080` | Server port (set automatically by Cloud Run) |

---

## Cleanup / Teardown

To remove all provisioned GCP resources:

```bash
cd infra/terraform
terraform destroy
```

> **Warning:** This destroys the Spanner database and all ingested data. Set `spanner_deletion_protection = true` in `terraform.tfvars` for non-dev environments.

---

## Troubleshooting

| Problem | Fix |
|---|---|
| `Missing required environment variables` at startup | Export `GOOGLE_CLOUD_PROJECT`, `SPANNER_INSTANCE`, `SPANNER_DATABASE` |
| `Spanner connectivity check failed` | Verify the Spanner instance and database exist: `gcloud spanner databases list --instance=clinical-graph-instance` |
| `PermissionDenied` on Vertex AI calls | Run `gcloud auth application-default login` and ensure the Vertex AI API is enabled |
| `uv sync` fails with Python version error | This project requires **Python 3.13**. Check with `python --version` |
| Docker build fails on `grpcio` | The builder stage needs gcc/g++ — these are already included in the Dockerfile |
| Terraform `backend` error | Run `bash infra/scripts/bootstrap.sh` first to create the state bucket |

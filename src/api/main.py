"""
Clinical Decision Support System — RAG API
==========================================
FastAPI service that wraps generate_treatment_recommendation() for HTTP consumption.

Endpoints
---------
POST /v1/recommendations   — Generate a treatment recommendation (main path)
GET  /health               — Liveness probe (Cloud Run / load balancer)
GET  /readiness            — Readiness probe (verifies Spanner connectivity)
GET  /                     — API metadata

Authentication
--------------
Cloud Run is deployed with --no-allow-unauthenticated.
Every request must carry a valid Google-signed Bearer token with
roles/run.invoker on this service.  Callers can obtain a token with:
    gcloud auth print-identity-token
or, from another GCP service, via the metadata server:
    curl -H "Metadata-Flavor: Google" \
         http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity?audience=<SERVICE_URL>

Environment variables (set by Cloud Run / Terraform)
-----------------------------------------------------
GOOGLE_CLOUD_PROJECT   GCP project ID
SPANNER_INSTANCE       Spanner instance name
SPANNER_DATABASE       Spanner database name
GCP_REGION             GCP region (default: us-central1)
ENVIRONMENT            dev | staging | prod
LOG_LEVEL              DEBUG | INFO | WARNING  (default: INFO)
"""

from __future__ import annotations

import logging
import os
import sys
import time
import uuid
from contextlib import asynccontextmanager
from typing import Any

import uvicorn
from fastapi import FastAPI, HTTPException, Request, status
from fastapi.responses import JSONResponse
from google.cloud import spanner
from pydantic import BaseModel, Field, field_validator

# ---------------------------------------------------------------------------
# Ensure the repo root is on sys.path so `from rag.rag_engine import ...` works
# whether the app is started from the repo root or from the api/ directory.
# ---------------------------------------------------------------------------
_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_THIS_DIR)
if _REPO_ROOT not in sys.path:
    sys.path.insert(0, _REPO_ROOT)

from rag.rag_engine import (  # noqa: E402 — must come after sys.path fix
    ClinicalRetrievalEngine,
    RAGConfig,
    generate_treatment_recommendation,
)

# ---------------------------------------------------------------------------
# Structured logging — JSON lines for Cloud Logging
# ---------------------------------------------------------------------------

LOG_LEVEL = os.environ.get("LOG_LEVEL", "INFO").upper()
logging.basicConfig(
    level=getattr(logging, LOG_LEVEL, logging.INFO),
    format='{"severity":"%(levelname)s","message":"%(message)s","logger":"%(name)s"}',
)
log = logging.getLogger("cdss.api")


# =============================================================================
# Application state — initialised once at startup, shared across all requests
# =============================================================================

class AppState:
    """
    Holds resources that are expensive to create and safe to reuse across
    concurrent requests:  RAGConfig, Spanner client for readiness probe.
    The Vertex AI clients inside RAGConfig are thread-safe (HTTP-based).
    """
    rag_config: RAGConfig
    spanner_db: Any  # google.cloud.spanner.Database


app_state = AppState()


# =============================================================================
# Application lifespan (startup / shutdown hooks)
# =============================================================================

@asynccontextmanager
async def lifespan(app: FastAPI):
    """
    Runs once when the Cloud Run container starts (before accepting traffic)
    and once at graceful shutdown.  Failures here abort the cold start and
    cause Cloud Run to report a startup probe failure — which is the correct
    behaviour if required config is missing.
    """
    log.info("Starting CDSS RAG API...")

    # --- Validate required environment variables ---
    required_env = ["GOOGLE_CLOUD_PROJECT", "SPANNER_INSTANCE", "SPANNER_DATABASE"]
    missing = [k for k in required_env if not os.environ.get(k)]
    if missing:
        raise RuntimeError(
            f"Missing required environment variables: {', '.join(missing)}"
        )

    # --- Build RAGConfig from environment ---
    app_state.rag_config = RAGConfig(
        gcp_project=os.environ["GOOGLE_CLOUD_PROJECT"],
        gcp_location=os.environ.get("GCP_REGION", "us-central1"),
        spanner_instance=os.environ["SPANNER_INSTANCE"],
        spanner_database=os.environ["SPANNER_DATABASE"],
        gemini_model=os.environ.get("GEMINI_MODEL", "gemini-2.0-flash-001"),
        gemini_temperature=float(os.environ.get("GEMINI_TEMPERATURE", "0.2")),
    )

    # --- Pre-warm the Spanner client (catches auth/networking issues early) ---
    try:
        spanner_client = spanner.Client(project=app_state.rag_config.gcp_project)
        instance = spanner_client.instance(app_state.rag_config.spanner_instance)
        app_state.spanner_db = instance.database(app_state.rag_config.spanner_database)

        # Lightweight connectivity check — fails fast if Spanner is unreachable
        with app_state.spanner_db.snapshot() as snap:
            list(snap.execute_sql("SELECT 1"))

        log.info(
            "Spanner connection verified: %s/%s",
            app_state.rag_config.spanner_instance,
            app_state.rag_config.spanner_database,
        )
    except Exception as exc:
        log.error("Spanner connectivity check failed at startup: %s", exc)
        raise  # abort startup — Cloud Run will not route traffic to this instance

    log.info("CDSS RAG API startup complete.")
    yield  # ← serve traffic

    # Graceful shutdown
    log.info("CDSS RAG API shutting down.")


# =============================================================================
# FastAPI application
# =============================================================================

app = FastAPI(
    title="CDSS RAG API",
    description="Clinical Decision Support System — GraphRAG Treatment Recommendation Engine",
    version="1.0.0",
    docs_url="/docs",       # Swagger UI (disable in prod if desired)
    redoc_url="/redoc",
    lifespan=lifespan,
)


# =============================================================================
# Request / Response schemas
# =============================================================================

class RecommendationRequest(BaseModel):
    patient_id: str = Field(
        ...,
        description="Patient UUID from the Spanner Patients table.",
        examples=["f47ac10b-58cc-4372-a567-0e02b2c3d479"],
    )
    query: str = Field(
        ...,
        min_length=10,
        max_length=2_000,
        description="Clinician's natural-language question about the patient.",
        examples=[
            "Patient reports severe headaches and nausea while taking Warfarin. "
            "He was recently started on Amiodarone. What are the key risks?"
        ],
    )

    @field_validator("patient_id")
    @classmethod
    def validate_uuid(cls, v: str) -> str:
        try:
            uuid.UUID(v)
        except ValueError:
            raise ValueError("patient_id must be a valid UUID v4 string")
        return v


class TokenUsage(BaseModel):
    input_tokens: int | str
    output_tokens: int | str


class RetrievedContextSummary(BaseModel):
    medication_risks_count: int
    semantic_matches_count: int
    conditions_count: int
    pgx_available: bool
    graph_paths: list[str]


class RecommendationResponse(BaseModel):
    request_id: str = Field(description="Unique ID for this request (use for audit trail).")
    patient_id: str
    query: str
    recommendation: str
    token_usage: TokenUsage
    retrieved_context_summary: RetrievedContextSummary
    latency_ms: int = Field(description="Total end-to-end latency in milliseconds.")


class ErrorResponse(BaseModel):
    request_id: str
    error: str
    detail: str | None = None


# =============================================================================
# Middleware — request ID injection and latency logging
# =============================================================================

@app.middleware("http")
async def request_id_middleware(request: Request, call_next):
    """
    Assigns a unique request_id to every inbound request.
    Logged at start and end — correlates frontend logs with Cloud Logging entries.
    Cloud Run injects the X-Cloud-Trace-Context header automatically.
    """
    request_id = request.headers.get("X-Request-ID", str(uuid.uuid4()))
    request.state.request_id = request_id
    request.state.start_time = time.monotonic()

    log.info(
        '{"request_id":"%s","method":"%s","path":"%s","event":"request_start"}',
        request_id, request.method, request.url.path,
    )

    response = await call_next(request)

    elapsed_ms = int((time.monotonic() - request.state.start_time) * 1000)
    response.headers["X-Request-ID"] = request_id
    response.headers["X-Latency-Ms"] = str(elapsed_ms)

    log.info(
        '{"request_id":"%s","status":%d,"latency_ms":%d,"event":"request_end"}',
        request_id, response.status_code, elapsed_ms,
    )

    return response


# =============================================================================
# Exception handlers
# =============================================================================

@app.exception_handler(Exception)
async def unhandled_exception_handler(request: Request, exc: Exception) -> JSONResponse:
    """
    Catch-all handler — ensures internal errors return a structured JSON body
    rather than a raw 500 traceback (which could leak implementation details).
    """
    request_id = getattr(request.state, "request_id", "unknown")
    log.error(
        '{"request_id":"%s","error":"%s","event":"unhandled_exception"}',
        request_id, type(exc).__name__,
        exc_info=True,
    )
    return JSONResponse(
        status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
        content=ErrorResponse(
            request_id=request_id,
            error="InternalServerError",
            detail="An unexpected error occurred. Check Cloud Logging for details.",
        ).model_dump(),
    )


# =============================================================================
# Routes
# =============================================================================

@app.get("/", include_in_schema=False)
async def root():
    """API metadata — useful for confirming the correct service is reachable."""
    return {
        "service": "cdss-rag-api",
        "version": "1.0.0",
        "environment": os.environ.get("ENVIRONMENT", "unknown"),
        "docs": "/docs",
    }


@app.get(
    "/health",
    tags=["Observability"],
    summary="Liveness probe",
    description="Returns 200 if the process is alive. Used by Cloud Run liveness probe.",
)
async def health():
    """Liveness probe — always returns 200 if the process is running."""
    return {"status": "ok"}


@app.get(
    "/readiness",
    tags=["Observability"],
    summary="Readiness probe",
    description=(
        "Returns 200 if the service can serve traffic: Spanner is reachable "
        "and the RAG config is initialised. Returns 503 otherwise."
    ),
)
async def readiness():
    """
    Readiness probe — verifies Spanner connectivity before Cloud Run routes
    traffic to this instance.  A 503 here causes Cloud Run to stop sending
    requests until connectivity is restored.
    """
    try:
        with app_state.spanner_db.snapshot() as snap:
            list(snap.execute_sql("SELECT 1"))
        return {"status": "ready", "spanner": "connected"}
    except Exception as exc:
        log.warning("Readiness probe failed: %s", exc)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail=f"Spanner unavailable: {exc}",
        )


@app.post(
    "/v1/recommendations",
    response_model=RecommendationResponse,
    status_code=status.HTTP_200_OK,
    tags=["Clinical Decision Support"],
    summary="Generate treatment recommendation",
    description="""
Execute the GraphRAG loop for a given patient and clinical query:

1. Embeds the query with Vertex AI `text-embedding-004`.
2. Runs a hybrid retrieval: ANN vector search over Spanner Graph nodes +
   k-hop graph traversal from the Patient node.
3. Constructs a structured evidence prompt and calls Gemini for generation.

**Requires** `roles/run.invoker` IAM on this Cloud Run service.
All requests are logged with a `request_id` for audit trail purposes.
    """,
    responses={
        400: {"model": ErrorResponse, "description": "Invalid request (bad patient_id, short query)"},
        404: {"model": ErrorResponse, "description": "Patient not found in Spanner"},
        503: {"model": ErrorResponse, "description": "Upstream service (Spanner/Vertex AI) unavailable"},
        500: {"model": ErrorResponse, "description": "Internal server error"},
    },
)
async def create_recommendation(
    body: RecommendationRequest,
    request: Request,
) -> RecommendationResponse:
    """
    Main clinical decision support endpoint.

    The response includes:
    - `recommendation` — Gemini's structured clinical text
    - `retrieved_context_summary` — what the retrieval engine found (audit trail)
    - `token_usage` — Gemini input/output tokens (for cost tracking)
    - `latency_ms` — end-to-end latency
    """
    request_id: str = request.state.request_id
    start = time.monotonic()

    log.info(
        '{"request_id":"%s","patient_id":"%s","event":"recommendation_start"}',
        request_id, body.patient_id,
    )

    try:
        result = generate_treatment_recommendation(
            patient_id=body.patient_id,
            natural_language_query=body.query,
            config=app_state.rag_config,
        )
    except Exception as exc:
        # Distinguish known error types for cleaner HTTP status codes
        exc_str = str(exc).lower()
        if "not found" in exc_str or "does not exist" in exc_str:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Patient '{body.patient_id}' not found in the knowledge graph.",
            )
        if "unavailable" in exc_str or "deadline" in exc_str or "timeout" in exc_str:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="An upstream service (Spanner or Vertex AI) is temporarily unavailable.",
            )
        # Re-raise as 500 — caught by unhandled_exception_handler above
        raise

    elapsed_ms = int((time.monotonic() - start) * 1000)
    ctx = result["retrieved_context"]

    log.info(
        '{"request_id":"%s","patient_id":"%s","latency_ms":%d,"event":"recommendation_complete"}',
        request_id, body.patient_id, elapsed_ms,
    )

    return RecommendationResponse(request_id=request_id,
        patient_id=result["patient_id"],
        query=result["query"],
        recommendation=result["recommendation"],
        token_usage=TokenUsage(**result["token_usage"]),
        retrieved_context_summary=RetrievedContextSummary(
            medication_risks_count=len(ctx.get("medication_risks", [])),
            semantic_matches_count=len(ctx.get("semantic_matches", [])),
            conditions_count=len(ctx.get("conditions", [])),
            pgx_available=ctx.get("pgx_available", False),
            graph_paths=ctx.get("graph_paths", []),
        ),
        latency_ms=elapsed_ms,
    )


# =============================================================================
# Local development entry point
# =============================================================================
# Cloud Run starts the container via: uvicorn api.main:app --host 0.0.0.0 --port 8080
# For local dev: python api/main.py  (sets dummy env vars automatically)

if __name__ == "__main__":
    # Inject defaults for local development (won't be used in Cloud Run)
    os.environ.setdefault("GOOGLE_CLOUD_PROJECT", "mdepew-sandbox-488610")
    os.environ.setdefault("SPANNER_INSTANCE", "clinical-graph-instance")
    os.environ.setdefault("SPANNER_DATABASE", "cdss_db")
    os.environ.setdefault("GCP_REGION", "us-central1")
    os.environ.setdefault("ENVIRONMENT", "dev")
    os.environ.setdefault("LOG_LEVEL", "DEBUG")
    # Disable Spanner metrics locally to avoid noisy PERMISSION_DENIED errors if local ADC lack Monitoring permissions
    os.environ.setdefault("GOOGLE_CLOUD_SPANNER_ENABLE_METRICS", "false")

    uvicorn.run(
        "api.main:app",
        host="0.0.0.0",
        port=int(os.environ.get("PORT", "8080")),
        reload=True,    # live reload for local dev only
        log_level="debug",
    )

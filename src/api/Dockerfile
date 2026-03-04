# =============================================================================
# CDSS RAG API — Multi-stage Docker build
# =============================================================================
# Stage 1 (builder): install all Python dependencies into a user site-packages
#                    directory, leaving no build tools in the final image.
# Stage 2 (runtime): copy only the installed packages and source code.
#                    Runs as a non-root user (UID 1001) per security best practice.
#
# Build from repo root:
#   docker build -f src/api/Dockerfile -t cdss-rag-api .
#
# Run locally (requires ADC credentials):
#   docker run --rm \
#     -e GOOGLE_CLOUD_PROJECT=your-project \
#     -e SPANNER_INSTANCE=clinical-graph-instance \
#     -e SPANNER_DATABASE=cdss_db \
#     -e GOOGLE_APPLICATION_CREDENTIALS=/tmp/key.json \
#     -v ~/.config/gcloud/application_default_credentials.json:/tmp/key.json:ro \
#     -p 8080:8080 \
#     cdss-rag-api
# =============================================================================

# ---------------------------------------------------------------------------
# Stage 1 — dependency builder
# ---------------------------------------------------------------------------
FROM python:3.12-slim AS builder

WORKDIR /build

# Install OS-level build deps needed by some Python packages (e.g., grpcio)
RUN apt-get update && apt-get install -y --no-install-recommends \
        gcc \
        g++ \
        libssl-dev \
        curl \
    && rm -rf /var/lib/apt/lists/*

# Install uv for fast, reproducible dependency resolution
COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv

# Copy project metadata and install dependencies into the user prefix.
COPY pyproject.toml uv.lock ./
RUN uv pip install --system --no-cache -r pyproject.toml


# ---------------------------------------------------------------------------
# Stage 2 — runtime image
# ---------------------------------------------------------------------------
FROM python:3.12-slim AS runtime

# --- Security: non-root user ---
# Cloud Run runs as UID 0 by default but best practice is to drop privileges.
# UID/GID 1001 avoids conflict with common system users.
RUN groupadd --gid 1001 appgroup \
 && useradd  --uid 1001 --gid appgroup --create-home --shell /bin/bash appuser

WORKDIR /app

# Copy installed packages from the builder stage
COPY --from=builder /root/.local /home/appuser/.local

# --- Source code ---
# Copy only the packages needed to run the API.
# The ingestion package is NOT included — defence in depth, and it has
# its own build path via Cloud Build.
COPY src/api/       ./api/
COPY src/rag/       ./rag/
COPY src/schema/    ./schema/

# --- Environment ---
# Make the user-local packages visible to Python
ENV PATH="/home/appuser/.local/bin:$PATH" \
    PYTHONPATH="/app" \
    UV_SYSTEM_PYTHON=1 \
    # Disable output buffering so logs appear immediately in Cloud Logging
    PYTHONUNBUFFERED=1 \
    # Disable .pyc file writing (not needed in containers)
    PYTHONDONTWRITEBYTECODE=1 \
    # Cloud Run sets PORT; default to 8080 as per convention
    PORT=8080

# Switch to non-root user before exposing the port
USER appuser

EXPOSE 8080

# ---------------------------------------------------------------------------
# Health check (used by Docker / local orchestrators; Cloud Run uses its own probes)
# ---------------------------------------------------------------------------
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:${PORT}/health')"

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
# --workers 1: Cloud Run scales horizontally (one container per instance);
#              multiple workers per container wastes memory and complicates
#              the shared AppState pattern.
# --timeout-graceful-shutdown: gives in-flight requests 30 s to complete
#              before the container is killed on scale-in.
CMD ["sh", "-c", \
     "uvicorn api.main:app \
        --host 0.0.0.0 \
        --port ${PORT} \
        --workers 1 \
        --timeout-graceful-shutdown 30 \
        --log-level info \
        --no-access-log"]
# access logs are handled by the FastAPI middleware (structured JSON)
# so uvicorn's own access log is disabled to avoid duplicate entries

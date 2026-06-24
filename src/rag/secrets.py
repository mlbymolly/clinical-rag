"""
Snowflake credential retrieval from Google Cloud Secret Manager.

Provides a helper to fetch Snowflake connection parameters stored as a
JSON-encoded secret in Secret Manager.  The expected secret payload is a
JSON object with keys such as ``account``, ``user``, ``password``,
``warehouse``, ``database``, ``schema``, and ``role``.

Usage
-----
::

    from rag.secrets import get_snowflake_secret

    creds = get_snowflake_secret(
        project_id="my-gcp-project",
        secret_id="snowflake-credentials",
    )
    # creds == {
    #     "account":   "xy12345.us-central1.gcp",
    #     "user":      "SVC_CDSS",
    #     "password":  "...",
    #     "warehouse": "CDSS_WH",
    #     "database":  "CLINICAL_DB",
    #     "schema":    "PUBLIC",
    #     "role":      "CDSS_ROLE",
    # }
"""

from __future__ import annotations

import json
import logging
from typing import Any

from google.cloud import secretmanager

log = logging.getLogger(__name__)

_EXPECTED_KEYS = frozenset({
    "account",
    "user",
    "password",
})


def get_snowflake_secret(
    project_id: str,
    secret_id: str,
    version: str = "latest",
) -> dict[str, Any]:
    """Retrieve Snowflake credentials from Google Cloud Secret Manager.

    Parameters
    ----------
    project_id:
        GCP project that owns the secret.
    secret_id:
        Secret Manager secret ID (e.g. ``"snowflake-credentials"``).
    version:
        Secret version to access.  Defaults to ``"latest"``.

    Returns
    -------
    dict[str, Any]
        Parsed JSON payload containing Snowflake connection parameters.

    Raises
    ------
    google.api_core.exceptions.NotFound
        If the secret or version does not exist.
    google.api_core.exceptions.PermissionDenied
        If the caller lacks ``roles/secretmanager.secretAccessor``.
    ValueError
        If the payload is not valid JSON or is missing required keys
        (``account``, ``user``, ``password``).
    """
    client = secretmanager.SecretManagerServiceClient()

    resource_name = client.secret_version_path(project_id, secret_id, version)

    log.info("Accessing secret '%s' (version=%s) in project '%s'.", secret_id, version, project_id)
    response = client.access_secret_version(request={"name": resource_name})

    payload = response.payload.data.decode("utf-8")
    try:
        credentials: dict[str, Any] = json.loads(payload)
    except json.JSONDecodeError as exc:
        raise ValueError(
            f"Secret '{secret_id}' payload is not valid JSON: {exc}"
        ) from exc

    missing = _EXPECTED_KEYS - credentials.keys()
    if missing:
        raise ValueError(
            f"Secret '{secret_id}' is missing required keys: {sorted(missing)}"
        )

    log.info(
        "Successfully retrieved Snowflake credentials for account '%s', user '%s'.",
        credentials.get("account"),
        credentials.get("user"),
    )
    return credentials

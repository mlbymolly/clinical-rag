"""
Clinical Decision Support System — GraphRAG Retrieval & Generation Engine
"""

from __future__ import annotations

import json
import logging
import textwrap
from dataclasses import dataclass, field
from typing import Any

from google.cloud import spanner
from google.cloud.spanner_v1 import param_types
from langchain_core.messages import HumanMessage, SystemMessage
from langchain_google_vertexai import ChatVertexAI, VertexAIEmbeddings

log = logging.getLogger(__name__)
logging.basicConfig(level=logging.INFO, format="%(levelname)s | %(name)s | %(message)s")


# =============================================================================
# CONFIGURATION
# =============================================================================

@dataclass
class RAGConfig:
    """Runtime configuration for the retrieval and generation engine."""

    # Google Cloud
    gcp_project: str = "mdepew-sandbox-488610"
    gcp_location: str = "us-central1"

    # Spanner
    spanner_instance: str = "clinical-graph-instance"
    spanner_database: str = "cdss_db"

    # Vertex AI — generation
    gemini_model: str = "gemini-2.0-flash-001"
    gemini_temperature: float = 0.2   # slight creativity for recommendation prose
    gemini_max_tokens: int = 2048

    # Vertex AI — embeddings
    embedding_model: str = "text-embedding-004"

    # Retrieval parameters
    ann_top_k: int = 5               # number of ANN results per table
    ann_num_leaves_to_search: int = 10  # ANN index scan width (tune for recall/latency)
    graph_hop_limit: int = 3         # maximum edge hops from Patient node
    interaction_severity_filter: list[str] = field(default_factory=lambda: [
        "contraindicated", "major", "moderate"
    ])


# =============================================================================
# DATA STRUCTURES FOR RETRIEVED CONTEXT
# =============================================================================

@dataclass
class MedicationRisk:
    """A medication the patient is taking plus any flagged interactions."""
    medication_name: str
    drug_class: str | None
    interaction_description: str | None
    interaction_severity: str | None
    evidence_level: str | None
    source_doi: str | None


@dataclass
class SemanticMatch:
    """A semantically similar entity found via ANN search."""
    entity_type: str          # 'Symptom' | 'Condition' | 'Interaction'
    name: str
    description: str | None
    similarity_score: float   # COSINE distance (lower = more similar)
    clinical_code: str | None # ICD-10 or SNOMED or RxNorm


@dataclass
class RetrievedContext:
    """Aggregated retrieval results passed to the generation prompt."""
    patient_id: str
    query: str
    current_medications: list[MedicationRisk]
    semantic_matches: list[SemanticMatch]
    related_conditions: list[dict]     # conditions linked via graph traversal
    raw_graph_paths: list[str]         # human-readable path summaries for the prompt


# =============================================================================
# RETRIEVAL ENGINE
# =============================================================================

class ClinicalRetrievalEngine:
    """
    Executes hybrid retrieval against Spanner Graph.

    Two retrieval strategies are combined:
    1. Vector (ANN) search over node embeddings — captures semantic similarity.
    2. Graph traversal (GQL MATCH) — captures structural medical knowledge.
    The union of both result sets forms the context window for generation.
    """

    def __init__(self, config: RAGConfig) -> None:
        self.config = config
        self.spanner_client = spanner.Client(project=config.gcp_project)
        self.instance = self.spanner_client.instance(config.spanner_instance)
        self.database = self.instance.database(config.spanner_database)

    # ------------------------------------------------------------------
    # Step A helper — returns a typed ARRAY<FLOAT32> parameter binding
    # ------------------------------------------------------------------

    @staticmethod
    def _as_float32_param(vector: list[float]) -> list[float]:
        """
        Spanner param_types.Array(param_types.FLOAT32) requires a Python list.
        The Spanner client serialises it correctly; no struct cast needed here.
        """
        return [float(v) for v in vector]

    # ------------------------------------------------------------------
    # Step B-i — Vector (ANN) search
    # ------------------------------------------------------------------

    def vector_search_symptoms(
        self, query_embedding: list[float]
    ) -> list[SemanticMatch]:
        """
        Find Symptom nodes semantically similar to the query.

        Uses APPROX_COSINE_DISTANCE with FORCE_INDEX to route the query through
        the SymptomEmbeddingIdx vector index.  LIMIT is mandatory for ANN queries.
        """
        gql = """
            GRAPH ClinicalGraph
            MATCH (@{FORCE_INDEX=SymptomEmbeddingIdx} s:Symptom)
            WHERE s.embedding IS NOT NULL
            RETURN
                s.symptom_id      AS symptom_id,
                s.name            AS name,
                s.description     AS description,
                s.snomed_code     AS clinical_code,
                APPROX_COSINE_DISTANCE(
                    s.embedding,
                    @query_embedding,
                    options => JSON '{"num_leaves_to_search": @num_leaves}'
                )                 AS distance
            ORDER BY distance
            LIMIT @top_k
        """
        params = {
            "query_embedding": self._as_float32_param(query_embedding),
            "num_leaves": self.config.ann_num_leaves_to_search,
            "top_k": self.config.ann_top_k,
        }
        param_types_map = {
            "query_embedding": param_types.Array(param_types.FLOAT32),
            "num_leaves":      param_types.INT64,
            "top_k":           param_types.INT64,
        }

        results: list[SemanticMatch] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                results.append(SemanticMatch(
                    entity_type="Symptom",
                    name=row[1],
                    description=row[2],
                    similarity_score=row[4],
                    clinical_code=row[3],
                ))
        log.info("Vector search: %d Symptom match(es).", len(results))
        return results

    def vector_search_conditions(
        self, query_embedding: list[float]
    ) -> list[SemanticMatch]:
        """Find Condition nodes semantically similar to the query."""
        gql = """
            GRAPH ClinicalGraph
            MATCH (@{FORCE_INDEX=ConditionEmbeddingIdx} c:Condition)
            WHERE c.embedding IS NOT NULL
            RETURN
                c.condition_id  AS condition_id,
                c.name          AS name,
                c.description   AS description,
                c.icd10_code    AS clinical_code,
                APPROX_COSINE_DISTANCE(
                    c.embedding,
                    @query_embedding,
                    options => JSON '{"num_leaves_to_search": @num_leaves}'
                )               AS distance
            ORDER BY distance
            LIMIT @top_k
        """
        params = {
            "query_embedding": self._as_float32_param(query_embedding),
            "num_leaves": self.config.ann_num_leaves_to_search,
            "top_k": self.config.ann_top_k,
        }
        param_types_map = {
            "query_embedding": param_types.Array(param_types.FLOAT32),
            "num_leaves":      param_types.INT64,
            "top_k":           param_types.INT64,
        }

        results: list[SemanticMatch] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                results.append(SemanticMatch(
                    entity_type="Condition",
                    name=row[1],
                    description=row[2],
                    similarity_score=row[4],
                    clinical_code=row[3],
                ))
        log.info("Vector search: %d Condition match(es).", len(results))
        return results

    def vector_search_interactions(
        self, query_embedding: list[float]
    ) -> list[SemanticMatch]:
        """Find Interaction nodes semantically similar to the query."""
        gql = """
            GRAPH ClinicalGraph
            MATCH (@{FORCE_INDEX=InteractionEmbeddingIdx} ix:Interaction)
            WHERE ix.embedding IS NOT NULL
            RETURN
                ix.interaction_id  AS interaction_id,
                ix.description     AS name,
                ix.description     AS description,
                ix.severity        AS clinical_code,
                APPROX_COSINE_DISTANCE(
                    ix.embedding,
                    @query_embedding,
                    options => JSON '{"num_leaves_to_search": @num_leaves}'
                )                  AS distance
            ORDER BY distance
            LIMIT @top_k
        """
        params = {
            "query_embedding": self._as_float32_param(query_embedding),
            "num_leaves": self.config.ann_num_leaves_to_search,
            "top_k": self.config.ann_top_k,
        }
        param_types_map = {
            "query_embedding": param_types.Array(param_types.FLOAT32),
            "num_leaves":      param_types.INT64,
            "top_k":           param_types.INT64,
        }

        results: list[SemanticMatch] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                results.append(SemanticMatch(
                    entity_type="Interaction",
                    name=row[1],
                    description=row[2],
                    similarity_score=row[4],
                    clinical_code=row[3],
                ))
        log.info("Vector search: %d Interaction match(es).", len(results))
        return results

    # ------------------------------------------------------------------
    # Step B-ii — Graph traversal (K-hop GQL MATCH)
    # ------------------------------------------------------------------

    def graph_traverse_medications_and_interactions(
        self, patient_id: str
    ) -> list[MedicationRisk]:
        """
        K-Hop graph traversal starting from a Patient node.

        Path:
            Patient -[:TAKES]-> Medication -[:INTERACTS_VIA]-> Interaction

        This 2-hop walk surfaces all known interactions for every medication
        the patient is currently taking.

        The severity IN filter restricts results to clinically significant
        interactions (contraindicated, major, moderate) and avoids flooding
        the context window with minor interaction noise.

        The @severity_filter parameter accepts an ARRAY<STRING>, which Spanner
        supports natively for IN expressions.
        """
        gql = """
            GRAPH ClinicalGraph
            MATCH
                (p:Patient {patient_id: @patient_id})
                -[:TAKES]->
                (m:Medication)
                -[iv:INTERACTS_VIA {role: 'precipitant'}]->
                (ix:Interaction)
            WHERE ix.severity IN UNNEST(@severity_filter)
            RETURN
                m.name                 AS medication_name,
                m.drug_class           AS drug_class,
                ix.description         AS interaction_description,
                ix.severity            AS interaction_severity,
                ix.evidence_level      AS evidence_level,
                ix.source_doi          AS source_doi
            ORDER BY
                CASE ix.severity
                    WHEN 'contraindicated' THEN 1
                    WHEN 'major'           THEN 2
                    WHEN 'moderate'        THEN 3
                    ELSE 4
                END,
                m.name
            LIMIT 20
        """
        params = {
            "patient_id":      patient_id,
            "severity_filter": self.config.interaction_severity_filter,
        }
        param_types_map = {
            "patient_id":      param_types.STRING,
            "severity_filter": param_types.Array(param_types.STRING),
        }

        risks: list[MedicationRisk] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                risks.append(MedicationRisk(
                    medication_name=row[0],
                    drug_class=row[1],
                    interaction_description=row[2],
                    interaction_severity=row[3],
                    evidence_level=row[4],
                    source_doi=row[5],
                ))
        log.info("Graph traversal: %d medication risk(s) found for patient '%s'.",
                 len(risks), patient_id)
        return risks

    def graph_traverse_related_conditions(self, patient_id: str) -> list[dict]:
        """
        3-Hop graph traversal to surface conditions related to the patient's symptoms.

        Path:
            Patient -[:HAS_SYMPTOM]-> Symptom -[:INDICATES_CONDITION]-> Condition

        Additionally traverses from Conditions to recommended treatments:
            Condition -[:TREATED_BY]-> Medication

        Returns a list of dicts with condition name, ICD code, and treatment options.
        This context helps Gemini reason about differential diagnoses and treatment
        alternatives in a single response.
        """
        gql = """
            GRAPH ClinicalGraph
            MATCH
                (p:Patient {patient_id: @patient_id})
                -[:HAS_SYMPTOM]->
                (s:Symptom)
                -[ic:INDICATES_CONDITION]->
                (c:Condition)
            OPTIONAL MATCH
                (c)-[tb:TREATED_BY]->(t:Medication)
            RETURN
                s.name                     AS symptom_name,
                c.name                     AS condition_name,
                c.icd10_code               AS icd10_code,
                ic.likelihood              AS likelihood,
                t.name                     AS treatment_name,
                tb.treatment_line          AS treatment_line,
                tb.evidence_grade          AS evidence_grade
            ORDER BY ic.likelihood DESC NULLS LAST
            LIMIT 15
        """
        params = {"patient_id": patient_id}
        param_types_map = {"patient_id": param_types.STRING}

        conditions: list[dict] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                conditions.append({
                    "symptom":         row[0],
                    "condition":       row[1],
                    "icd10_code":      row[2],
                    "likelihood":      row[3],
                    "treatment":       row[4],
                    "treatment_line":  row[5],
                    "evidence_grade":  row[6],
                })
        log.info("Graph traversal: %d condition link(s) found.", len(conditions))
        return conditions

    def graph_fetch_pharmacogenomics(self, patient_id: str) -> list[dict]:
        """
        1-Hop traversal to the patient's GeneticProfile.
        Pharmacogenomic data (e.g. CYP2C9 variant) is critical context for
        Gemini to generate personalised dosing recommendations.
        """
        gql = """
            GRAPH ClinicalGraph
            MATCH (p:Patient {patient_id: @patient_id})
                  -[:HAS_GENETIC_PROFILE]->
                  (gp:GeneticProfile)
            RETURN
                gp.gene_variants          AS gene_variants,
                gp.risk_factors           AS risk_factors,
                gp.pharmacogenomic_notes  AS pharmacogenomic_notes
            LIMIT 1
        """
        params = {"patient_id": patient_id}
        param_types_map = {"patient_id": param_types.STRING}

        profiles: list[dict] = []
        with self.database.snapshot() as snap:
            rows = snap.execute_sql(gql, params=params, param_types=param_types_map)
            for row in rows:
                profiles.append({
                    "gene_variants":         row[0],   # JSON object
                    "risk_factors":          row[1],   # JSON array
                    "pharmacogenomic_notes": row[2],
                })
        return profiles


# =============================================================================
# PROMPT CONSTRUCTION
# =============================================================================

SYSTEM_PROMPT = """\
You are a board-certified clinical pharmacist and internal medicine specialist AI.
Your role is to support human clinicians by synthesising patient-specific data and
medical knowledge into structured, evidence-based treatment recommendations.

IMPORTANT SAFETY GUIDELINES:
- You provide decision SUPPORT, not decisions. All recommendations require clinician review.
- Clearly flag contraindicated combinations and supratherapeutic risk.
- Cite evidence levels (A/B/C) and guidelines where available.
- Acknowledge uncertainty explicitly; do not extrapolate beyond the provided context.
- Recommend specialist consultation for complex interactions or uncertain diagnoses.
- Output must be structured: Findings → Risk Assessment → Recommendations → Monitoring.
"""


def _build_user_prompt(ctx: RetrievedContext, pgx_data: list[dict]) -> str:
    """
    Construct the user turn of the Gemini prompt.
    Sections are separated by clear headers so the model can reason over each
    evidence type independently before synthesising a recommendation.
    """

    # --- Section 1: Clinical Query ---
    query_section = f"CLINICAL QUERY:\n{ctx.query}\n"

    # --- Section 2: Current Medications + Interaction Risks ---
    if ctx.current_medications:
        med_lines = []
        for risk in ctx.current_medications:
            line = f"  • {risk.medication_name}"
            if risk.drug_class:
                line += f" ({risk.drug_class})"
            if risk.interaction_description:
                line += (
                    f"\n    ⚠ INTERACTION [{risk.interaction_severity.upper()}]: "
                    f"{risk.interaction_description}"
                )
                if risk.evidence_level:
                    line += f" [Evidence level: {risk.evidence_level}]"
                if risk.source_doi:
                    line += f" DOI: {risk.source_doi}"
            med_lines.append(line)
        med_section = "CURRENT MEDICATIONS & KNOWN INTERACTIONS:\n" + "\n".join(med_lines)
    else:
        med_section = "CURRENT MEDICATIONS & KNOWN INTERACTIONS:\n  (No active medication records found)"

    # --- Section 3: Semantically Similar Findings from Literature ---
    if ctx.semantic_matches:
        match_lines = []
        for match in ctx.semantic_matches[:8]:   # cap at 8 to control context length
            code_str = f" [{match.clinical_code}]" if match.clinical_code else ""
            score_str = f" (similarity: {1 - match.similarity_score:.2%})"
            desc_str = f"\n    {textwrap.shorten(match.description or '', 120)}" if match.description else ""
            match_lines.append(f"  • [{match.entity_type}] {match.name}{code_str}{score_str}{desc_str}")
        semantic_section = "SEMANTICALLY RELATED FINDINGS (from knowledge graph):\n" + "\n".join(match_lines)
    else:
        semantic_section = "SEMANTICALLY RELATED FINDINGS:\n  (No matches above threshold)"

    # --- Section 4: Differential Diagnoses via Graph Traversal ---
    if ctx.related_conditions:
        # Deduplicate by condition name, keeping highest likelihood
        seen: dict[str, dict] = {}
        for c in ctx.related_conditions:
            key = c["condition"] or "Unknown"
            if key not in seen or (c["likelihood"] or 0) > (seen[key]["likelihood"] or 0):
                seen[key] = c

        cond_lines = []
        for cond in list(seen.values())[:6]:
            like_str = f" (likelihood: {cond['likelihood']:.0%})" if cond["likelihood"] else ""
            icd_str = f" [{cond['icd10_code']}]" if cond["icd10_code"] else ""
            tx_str = ""
            if cond["treatment"]:
                line_str = f" ({cond['treatment_line']}-line)" if cond["treatment_line"] else ""
                grade_str = f" [Grade {cond['evidence_grade']}]" if cond["evidence_grade"] else ""
                tx_str = f"\n    Treatment: {cond['treatment']}{line_str}{grade_str}"
            cond_lines.append(
                f"  • {cond['condition']}{icd_str}{like_str}"
                f"\n    From symptom: {cond['symptom']}"
                f"{tx_str}"
            )
        condition_section = "POTENTIAL CONDITIONS (graph-derived differentials):\n" + "\n".join(cond_lines)
    else:
        condition_section = "POTENTIAL CONDITIONS:\n  (No symptom-condition links found)"

    # --- Section 5: Pharmacogenomics ---
    if pgx_data:
        pgx = pgx_data[0]
        variants_str = json.dumps(pgx.get("gene_variants", {}), indent=4) if pgx.get("gene_variants") else "Not available"
        risks_str = json.dumps(pgx.get("risk_factors", []), indent=4) if pgx.get("risk_factors") else "Not available"
        notes_str = pgx.get("pharmacogenomic_notes", "Not available")
        pgx_section = (
            "PHARMACOGENOMIC PROFILE:\n"
            f"  Gene variants:\n{textwrap.indent(variants_str, '    ')}\n"
            f"  Identified risk factors:\n{textwrap.indent(risks_str, '    ')}\n"
            f"  Clinical notes: {notes_str}"
        )
    else:
        pgx_section = "PHARMACOGENOMIC PROFILE:\n  (No genetic data on file)"

    # --- Final instruction ---
    instruction = textwrap.dedent("""
        Based on the above patient-specific data, please provide:

        1. FINDINGS SUMMARY
           Concisely summarise the key clinical findings, including confirmed
           drug-drug interactions and symptom patterns.

        2. RISK ASSESSMENT
           Rate the overall risk level (Critical / High / Moderate / Low) and
           explain the primary drivers, especially any contraindicated combinations
           or pharmacogenomic vulnerabilities.

        3. RECOMMENDED ACTIONS
           Provide specific, actionable recommendations (e.g., hold/adjust medication,
           monitoring parameters, alternative therapy options).  Reference specific
           evidence grades or guidelines where available.

        4. MONITORING PLAN
           Specify laboratory tests, vital signs, or clinical reassessments needed,
           with suggested timing.

        5. SPECIALIST REFERRALS
           Identify which specialist(s) should be involved and why.

        Begin your response with a one-sentence critical alert if any contraindicated
        combination is present.
    """).strip()

    return "\n\n".join([
        query_section,
        med_section,
        semantic_section,
        condition_section,
        pgx_section,
        instruction,
    ])


# =============================================================================
# MAIN GRAPHRAG FUNCTION
# =============================================================================

def generate_treatment_recommendation(
    patient_id: str,
    natural_language_query: str,
    config: RAGConfig | None = None,
) -> dict[str, Any]:
    """
    GraphRAG-powered clinical decision support.

    Parameters
    ----------
    patient_id            : Spanner Patient.patient_id (UUID string).
    natural_language_query: Clinician's free-text query, e.g.
                            "Patient reports severe headaches and nausea while
                             taking Warfarin. What are the risks?"
    config                : Optional RAGConfig; uses defaults if not provided.

    Returns
    -------
    dict with keys:
        'recommendation'      : str   — Gemini's clinical recommendation text.
        'retrieved_context'   : dict  — Structured retrieval results (for audit trail).
        'token_usage'         : dict  — Input/output token counts from Gemini.
        'patient_id'          : str
        'query'               : str
    """
    if config is None:
        config = RAGConfig()

    log.info("=== GraphRAG: patient='%s' ===", patient_id)
    log.info("Query: %s", natural_language_query)

    # -------------------------------------------------------------------------
    # STEP A — Embed the natural-language query
    # -------------------------------------------------------------------------
    # Critical: use RETRIEVAL_QUERY task type here (not RETRIEVAL_DOCUMENT).
    # text-embedding-004 uses different projection heads for the two task types;
    # mixing them degrades ANN recall significantly.
    # -------------------------------------------------------------------------

    log.info("Step A: Generating query embedding...")

    embedder = VertexAIEmbeddings(
        model_name=config.embedding_model,
        project=config.gcp_project,
        location=config.gcp_location,
    )

    # embed_query uses RETRIEVAL_QUERY task type by default
    query_embedding: list[float] = embedder.embed_query(natural_language_query)
    log.info("Query embedding generated (%d dimensions).", len(query_embedding))

    # -------------------------------------------------------------------------
    # STEP B — Hybrid retrieval: Vector Search + Graph Traversal
    # -------------------------------------------------------------------------

    retrieval_engine = ClinicalRetrievalEngine(config)

    # --- B-i: Vector (ANN) search over three node types ---
    log.info("Step B-i: Running parallel ANN searches...")

    symptom_matches = retrieval_engine.vector_search_symptoms(query_embedding)
    condition_matches = retrieval_engine.vector_search_conditions(query_embedding)
    interaction_matches = retrieval_engine.vector_search_interactions(query_embedding)

    # Merge and deduplicate semantic results (sort by similarity, best first)
    all_semantic: list[SemanticMatch] = sorted(
        symptom_matches + condition_matches + interaction_matches,
        key=lambda m: m.similarity_score,   # lower COSINE distance = better match
    )

    # --- B-ii: K-hop graph traversal from Patient node ---
    log.info("Step B-ii: Running graph traversals from Patient node...")

    medication_risks = retrieval_engine.graph_traverse_medications_and_interactions(patient_id)
    related_conditions = retrieval_engine.graph_traverse_related_conditions(patient_id)
    pgx_data = retrieval_engine.graph_fetch_pharmacogenomics(patient_id)

    # Build human-readable path summaries for the audit trail
    path_summaries: list[str] = []
    for risk in medication_risks:
        if risk.interaction_description:
            path_summaries.append(
                f"Patient -[TAKES]-> {risk.medication_name} "
                f"-[INTERACTS_VIA]-> {risk.interaction_severity.upper()}: "
                f"{risk.interaction_description[:100]}"
            )
    for cond in related_conditions[:5]:
        path_summaries.append(
            f"Patient -[HAS_SYMPTOM]-> {cond['symptom']} "
            f"-[INDICATES_CONDITION]-> {cond['condition']}"
        )

    # Assemble the RetrievedContext dataclass
    ctx = RetrievedContext(
        patient_id=patient_id,
        query=natural_language_query,
        current_medications=medication_risks,
        semantic_matches=all_semantic,
        related_conditions=related_conditions,
        raw_graph_paths=path_summaries,
    )

    log.info(
        "Retrieval complete: %d medication risks, %d semantic matches, "
        "%d condition links, %d PGx profiles.",
        len(medication_risks), len(all_semantic), len(related_conditions), len(pgx_data),
    )

    # -------------------------------------------------------------------------
    # STEP C — Construct prompt and call Gemini
    # -------------------------------------------------------------------------

    log.info("Step C: Constructing prompt and calling Gemini...")

    # Build the structured prompt from the retrieved context
    user_prompt_text = _build_user_prompt(ctx, pgx_data)

    # Initialise Gemini via Vertex AI
    llm = ChatVertexAI(
        model=config.gemini_model,
        project=config.gcp_project,
        location=config.gcp_location,
        temperature=config.gemini_temperature,
        max_output_tokens=config.gemini_max_tokens,
        max_retries=6,
    )

    # Call Gemini with a structured system + user message pair.
    # SystemMessage sets persistent safety guidelines.
    # HumanMessage carries the patient-specific evidence context.
    messages = [
        SystemMessage(content=SYSTEM_PROMPT),
        HumanMessage(content=user_prompt_text),
    ]

    ai_response = llm.invoke(messages)

    recommendation_text: str = ai_response.content

    # Extract token usage metadata if available (for cost tracking and audit)
    usage_metadata = getattr(ai_response, "usage_metadata", {}) or {}
    token_usage = {
        "input_tokens":  usage_metadata.get("input_tokens", "unknown"),
        "output_tokens": usage_metadata.get("output_tokens", "unknown"),
    }

    log.info(
        "Gemini response received. Tokens — in: %s, out: %s",
        token_usage["input_tokens"], token_usage["output_tokens"],
    )

    # -------------------------------------------------------------------------
    # Return structured result
    # -------------------------------------------------------------------------

    return {
        "recommendation": recommendation_text,
        "patient_id":     patient_id,
        "query":          natural_language_query,
        "token_usage":    token_usage,
        # Serialisable audit trail of what was retrieved
        "retrieved_context": {
            "medication_risks": [
                {
                    "medication":    r.medication_name,
                    "drug_class":    r.drug_class,
                    "interaction":   r.interaction_description,
                    "severity":      r.interaction_severity,
                    "evidence":      r.evidence_level,
                }
                for r in medication_risks
            ],
            "semantic_matches": [
                {
                    "type":        m.entity_type,
                    "name":        m.name,
                    "code":        m.clinical_code,
                    "similarity":  round(1 - m.similarity_score, 4),
                }
                for m in all_semantic[:10]
            ],
            "graph_paths": path_summaries,
            "conditions":  related_conditions[:6],
            "pgx_available": len(pgx_data) > 0,
        },
    }


# =============================================================================
# CONVENIENCE WRAPPER — pretty print for development/debugging
# =============================================================================

def print_recommendation(result: dict[str, Any]) -> None:
    """Print the result in a readable format for CLI debugging."""
    print("\n" + "=" * 70)
    print(f"PATIENT:  {result['patient_id']}")
    print(f"QUERY:    {result['query']}")
    print(f"TOKENS:   in={result['token_usage']['input_tokens']}, "
          f"out={result['token_usage']['output_tokens']}")
    print("=" * 70)

    if result["retrieved_context"]["medication_risks"]:
        print("\n[GRAPH TRAVERSAL — MEDICATION RISKS]")
        for r in result["retrieved_context"]["medication_risks"]:
            print(f"  {r['medication']} → {r['severity'].upper()}: {r['interaction'][:80]}")

    print("\n[GEMINI RECOMMENDATION]")
    print(result["recommendation"])
    print("=" * 70 + "\n")


# =============================================================================
# ENTRY POINT
# =============================================================================

if __name__ == "__main__":
    # Replace with a real patient_id present in your Spanner database.
    # The EHR note ingested via ingestion.py will have created the Patient node.
    DEMO_PATIENT_ID = "f47ac10b-58cc-4372-a567-0e02b2c3d479"

    DEMO_QUERY = (
        "Patient is a 76-year-old male presenting with severe headaches, nausea, "
        "and mild confusion. He was recently started on Amiodarone 200 mg daily for "
        "persistent atrial fibrillation and has been on Warfarin 5 mg daily and "
        "Aspirin 81 mg daily. Pharmacogenomics shows CYP2C9 *1/*3 and VKORC1 -1639G>A. "
        "What are the key drug interaction risks and what immediate actions are recommended?"
    )

    config = RAGConfig(
        gcp_project="mdepew-sandbox-488610",  # TODO: replace
        spanner_instance="clinical-graph-instance",
        spanner_database="cdss_db",
    )

    result = generate_treatment_recommendation(
        patient_id=DEMO_PATIENT_ID,
        natural_language_query=DEMO_QUERY,
        config=config,
    )

    print_recommendation(result)

"""
Clinical Decision Support System — Data Ingestion Pipeline
===========================================================
Converts unstructured medical text (EHR notes, journal articles, drug labels)
into a labelled property graph stored in Google Cloud Spanner Graph.

Pipeline stages
---------------
1. Chunk raw text into LangChain Documents.
2. Embed each chunk with Vertex AI text-embedding-004 (task_type=RETRIEVAL_DOCUMENT).
3. Extract nodes and relationships with LLMGraphTransformer (Gemini via Vertex AI).
4. Upsert graph elements into the Spanner backing tables defined in schema.sql.

Dependencies
------------
    pip install \
        google-cloud-spanner \
        langchain \
        langchain-core \
        langchain-experimental \
        langchain-google-genai \
        langchain-text-splitters \
        google-cloud-aiplatform
"""

from __future__ import annotations

import json
import logging
import os
import uuid
from array import array
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any

from google.cloud import spanner
from google.cloud.spanner_v1 import param_types
from langchain_core.documents import Document
from langchain_experimental.graph_transformers import LLMGraphTransformer
from langchain_experimental.graph_transformers.llm import (
    GraphDocument,
    Node,
    Relationship,
)
from langchain_google_vertexai import ChatVertexAI, VertexAIEmbeddings
from langchain_text_splitters import RecursiveCharacterTextSplitter

logging.basicConfig(level=logging.INFO, format="%(levelname)s | %(name)s | %(message)s")
log = logging.getLogger(__name__)


# =============================================================================
# CONFIGURATION
# =============================================================================

@dataclass
class IngestionConfig:
    """Central configuration.  Override via environment variables or subclass."""

    # Google Cloud
    gcp_project: str = os.getenv("GOOGLE_CLOUD_PROJECT", "mdepew-sandbox-488610")
    gcp_location: str = os.getenv("GOOGLE_CLOUD_REGION", "us-central1")

    # Spanner
    spanner_instance: str = os.getenv("SPANNER_INSTANCE", "clinical-graph-instance")
    spanner_database: str = os.getenv("SPANNER_DATABASE", "clinical-rag-spanner")

    # Vertex AI — Gemini model used for entity extraction
    llm_model: str = "gemini-2.0-flash-001"
    llm_temperature: float = 0.0      # deterministic extraction

    # Vertex AI — embedding model
    embedding_model: str = "text-embedding-004"
    embedding_dimensions: int = 768   # text-embedding-004 default

    # Text splitting parameters
    chunk_size: int = 1_500           # characters per chunk
    chunk_overlap: int = 200

    # Domain schema — node/edge types the extractor is constrained to
    allowed_nodes: list[str] = field(default_factory=lambda: [
        "Patient",
        "Symptom",
        "Medication",
        "Condition",
        "Interaction",
        "GeneticProfile",
    ])

    # Tuple form enforces (source_type, rel_type, destination_type) triples,
    # preventing hallucinated cross-type edges.
    allowed_relationships: list[tuple[str, str, str]] = field(default_factory=lambda: [
        ("Patient",     "HAS_SYMPTOM",          "Symptom"),
        ("Patient",     "TAKES",                "Medication"),
        ("Patient",     "DIAGNOSED_WITH",        "Condition"),
        ("Patient",     "HAS_GENETIC_PROFILE",   "GeneticProfile"),
        ("Symptom",     "INDICATES_CONDITION",   "Condition"),
        ("Condition",   "TREATED_BY",            "Medication"),
        ("Medication",  "INTERACTS_VIA",         "Interaction"),
        ("Interaction", "AFFECTS",               "Medication"),
    ])

    # Properties the extractor should attempt to populate on nodes
    node_properties: list[str] = field(default_factory=lambda: [
        "name",
        "description",
        "icd10_code",
        "snomed_code",
        "rxnorm_code",
        "drug_class",
        "severity",
        "dosage",
        "evidence_level",
        "gene_variants",
    ])

    # Properties the extractor should attempt to populate on edges
    relationship_properties: list[str] = field(default_factory=lambda: [
        "severity",
        "likelihood",
        "evidence_grade",
        "onset_date",
        "treatment_line",
    ])


# =============================================================================
# SAMPLE MEDICAL TEXTS
# =============================================================================

SAMPLE_EHR_NOTE = """
Patient: De-identified | DOB: 1948 | Sex: Male
Encounter date: 2024-11-14

Chief Complaint:
The patient presents with complaints of severe headaches (onset 3 days ago),
nausea, and mild confusion.  He reports easy bruising over the past week.

Current Medications:
- Warfarin 5 mg orally, once daily (initiated 6 months ago for atrial fibrillation)
- Aspirin 81 mg orally, once daily
- Amiodarone 200 mg orally, once daily (initiated 3 weeks ago for persistent AF)

Assessment:
The combination of Warfarin and Amiodarone is a well-documented major drug-drug
interaction.  Amiodarone inhibits CYP2C9, the primary enzyme responsible for
Warfarin metabolism, leading to significantly elevated Warfarin plasma levels,
a supratherapeutic INR, and increased haemorrhagic risk.  The patient's
neurological symptoms (severe headache, confusion) raise concern for intracranial
haemorrhage secondary to Warfarin toxicity potentiated by Amiodarone.

The concurrent use of Aspirin further increases bleeding risk through platelet
inhibition, compounding the anticoagulation effect.

Genetic note:
Pharmacogenomic screening indicates the patient carries the CYP2C9 *1/*3
variant (poor metaboliser phenotype) and the VKORC1 -1639G>A variant, both
of which confer heightened Warfarin sensitivity and a substantially narrowed
therapeutic window.

Plan:
Hold Warfarin pending urgent INR result.  Consider Vitamin K administration if
INR is supratherapeutic.  Neurology and haematology consults ordered.
"""

SAMPLE_LITERATURE_PARAGRAPH = """
The drug-drug interaction between Warfarin and Amiodarone is classified as a
contraindicated interaction (severity: major) by both the FDA drug label and the
Clinical Pharmacogenomics Implementation Consortium (CPIC) guidelines.  Amiodarone
and its active metabolite desethylamiodarone are potent inhibitors of CYP2C9 and
CYP3A4, the two principal cytochrome P450 isoforms responsible for the metabolism
of the S-enantiomer of Warfarin (the pharmacologically active form).  Co-administration
typically increases the International Normalised Ratio (INR) by 30–50 % within the
first week and may require a Warfarin dose reduction of 30–50 % to maintain the
target therapeutic range of 2.0–3.0.  Clinicians initiating Amiodarone in patients
stabilised on Warfarin should perform INR monitoring every 3–5 days for the first
month and monthly thereafter.
"""


# =============================================================================
# SPANNER UPSERT HELPERS
# =============================================================================

def _float32_embedding(vec: list[float]) -> list[float]:
    """
    Cast a Python float64 list to float32 precision.
    Spanner ARRAY<FLOAT32> columns reject float64 values from some client builds.
    We roundtrip through the 'f' (C float) array type to guarantee precision.
    """
    return list(array("f", vec))


class SpannerGraphWriter:
    """
    Thin wrapper around the Spanner client that handles upsert logic for each
    node and edge type defined in schema.sql.

    All writes use INSERT OR UPDATE (upsert) mutations so that re-ingesting the
    same document is idempotent.  IDs are deterministic SHA-based UUIDs derived
    from the node's canonical name to prevent duplicate entity creation.
    """

    def __init__(self, config: IngestionConfig) -> None:
        self.config = config
        self.client = spanner.Client(project=config.gcp_project)
        self.instance = self.client.instance(config.spanner_instance)
        self.database = self.instance.database(config.spanner_database)
        log.info("Connected to Spanner: %s / %s", config.spanner_instance, config.spanner_database)

    # ------------------------------------------------------------------
    # Deterministic ID generation
    # ------------------------------------------------------------------

    @staticmethod
    def _stable_id(namespace: str, name: str) -> str:
        """
        Generate a UUID5 from (namespace, name) so that identical entity names
        always resolve to the same node ID across ingestion runs.
        UUID5 is deterministic and collision-resistant for entity deduplication.
        """
        ns = uuid.UUID("12345678-1234-5678-1234-567812345678")  # fixed namespace
        return str(uuid.uuid5(ns, f"{namespace}::{name.lower().strip()}"))

    # ------------------------------------------------------------------
    # Node upsert methods
    # ------------------------------------------------------------------

    def upsert_symptom(
        self,
        node: Node,
        embedding: list[float],
        *,
        database_handle: Any,
    ) -> str:
        """Write a Symptom node.  Returns the symptom_id."""
        sid = self._stable_id("Symptom", node.id)
        props = node.properties or {}
        database_handle.write([
            spanner.param_types,  # placeholder — see actual write call below
        ])
        # Spanner mutation batch
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "Symptoms",
                ["symptom_id", "name", "description", "snomed_code", "icd10_code",
                 "body_system", "embedding", "created_at"],
                [
                    sid,
                    props.get("name", node.id),
                    props.get("description", ""),
                    props.get("snomed_code"),
                    props.get("icd10_code"),
                    props.get("body_system"),
                    _float32_embedding(embedding),
                    spanner.COMMIT_TIMESTAMP,
                ],
            )
        ])
        return sid

    def upsert_medication(
        self,
        node: Node,
        embedding: list[float],
        *,
        database_handle: Any,
    ) -> str:
        """Write a Medication node.  Returns the medication_id."""
        mid = self._stable_id("Medication", node.id)
        props = node.properties or {}
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "Medications",
                ["medication_id", "name", "generic_name", "rxnorm_code",
                 "drug_class", "mechanism_of_action", "embedding", "created_at"],
                [
                    mid,
                    props.get("name", node.id),
                    props.get("generic_name"),
                    props.get("rxnorm_code"),
                    props.get("drug_class"),
                    props.get("mechanism_of_action"),
                    _float32_embedding(embedding),
                    spanner.COMMIT_TIMESTAMP,
                ],
            )
        ])
        return mid

    def upsert_condition(
        self,
        node: Node,
        embedding: list[float],
        *,
        database_handle: Any,
    ) -> str:
        """Write a Condition node.  Returns the condition_id."""
        cid = self._stable_id("Condition", node.id)
        props = node.properties or {}
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "Conditions",
                ["condition_id", "name", "icd10_code", "snomed_code",
                 "description", "severity_class", "embedding", "created_at"],
                [
                    cid,
                    props.get("name", node.id),
                    props.get("icd10_code"),
                    props.get("snomed_code"),
                    props.get("description"),
                    props.get("severity_class"),
                    _float32_embedding(embedding),
                    spanner.COMMIT_TIMESTAMP,
                ],
            )
        ])
        return cid

    def upsert_interaction(
        self,
        node: Node,
        embedding: list[float],
        *,
        database_handle: Any,
    ) -> str:
        """Write an Interaction node.  Returns the interaction_id."""
        iid = self._stable_id("Interaction", node.id)
        props = node.properties or {}
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "Interactions",
                ["interaction_id", "interaction_type", "severity", "description",
                 "evidence_level", "source_doi", "embedding", "created_at"],
                [
                    iid,
                    props.get("interaction_type", "drug_drug"),
                    props.get("severity", "unknown"),
                    props.get("description", node.id),
                    props.get("evidence_level"),
                    props.get("source_doi"),
                    _float32_embedding(embedding),
                    spanner.COMMIT_TIMESTAMP,
                ],
            )
        ])
        return iid

    # ------------------------------------------------------------------
    # Edge upsert methods
    # ------------------------------------------------------------------

    def upsert_takes_edge(
        self,
        patient_id: str,
        medication_id: str,
        props: dict,
        *,
        database_handle: Any,
    ) -> None:
        """Write a Patient-[TAKES]->Medication edge."""
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "PatientTakesMedication",
                ["patient_id", "medication_id", "dosage_mg", "frequency",
                 "route", "recorded_at"],
                [
                    patient_id,
                    medication_id,
                    props.get("dosage_mg"),
                    props.get("frequency"),
                    props.get("route", "oral"),
                    spanner.COMMIT_TIMESTAMP,
                ],
            )
        ])

    def upsert_interacts_via_edge(
        self,
        medication_id: str,
        interaction_id: str,
        role: str,
        *,
        database_handle: Any,
    ) -> None:
        """Write a Medication-[INTERACTS_VIA]->Interaction edge."""
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "MedicationInteractsVia",
                ["medication_id", "interaction_id", "role"],
                [medication_id, interaction_id, role],
            )
        ])

    def upsert_indicates_condition_edge(
        self,
        symptom_id: str,
        condition_id: str,
        props: dict,
        *,
        database_handle: Any,
    ) -> None:
        """Write a Symptom-[INDICATES_CONDITION]->Condition edge."""
        database_handle.write([
            spanner.Mutation(
                "insert_or_update",
                "SymptomIndicatesCondition",
                ["symptom_id", "condition_id", "likelihood", "evidence_source"],
                [
                    symptom_id,
                    condition_id,
                    props.get("likelihood"),
                    props.get("evidence_source"),
                ],
            )
        ])


# =============================================================================
# MAIN INGESTION PIPELINE
# =============================================================================

class ClinicalIngestionPipeline:
    """
    End-to-end pipeline:
        raw text → chunks → embeddings + graph extraction → Spanner Graph

    Usage
    -----
        config = IngestionConfig(gcp_project="my-project")
        pipeline = ClinicalIngestionPipeline(config)
        pipeline.ingest(SAMPLE_EHR_NOTE, source_label="EHR-2024-11-14")
    """

    def __init__(self, config: IngestionConfig) -> None:
        self.config = config
        self._build_llm()
        self._build_embedder()
        self._build_transformer()
        self._build_splitter()
        self.writer = SpannerGraphWriter(config)

    # ------------------------------------------------------------------
    # Component initialisation
    # ------------------------------------------------------------------

    def _build_llm(self) -> None:
        """
        Instantiate Gemini via Vertex AI.
        temperature=0 is critical for deterministic structured extraction —
        any non-zero temperature risks hallucinated entity types or properties.
        """
        self.llm = ChatVertexAI(
            model=self.config.llm_model,
            project=self.config.gcp_project,
            location=self.config.gcp_location,
            temperature=self.config.llm_temperature,
            max_retries=6,
        )
        log.info("LLM initialised: %s", self.config.llm_model)

    def _build_embedder(self) -> None:
        """
        text-embedding-004 with task_type=RETRIEVAL_DOCUMENT for storage.
        Using RETRIEVAL_QUERY at query time produces a different vector that is
        optimised for asymmetric retrieval — don't mix the two task types.
        """
        self.embedder = VertexAIEmbeddings(
            model_name=self.config.embedding_model,
            project=self.config.gcp_project,
            location=self.config.gcp_location,
        )
        log.info("Embedder initialised: %s", self.config.embedding_model)

    def _build_transformer(self) -> None:
        """
        Configure LLMGraphTransformer.

        Key choices:
        - allowed_relationships in tuple form enforces (src, rel, dst) type triples.
          With strict_mode=True, the extractor silently discards any edge whose
          source or destination type is not in the declared pair — preventing
          cross-type hallucinations like Medication-[HAS_SYMPTOM]->Symptom.
        - node_properties / relationship_properties tell the LLM which attributes
          to look for; the model will set them to None if not found in the text.
        - additional_instructions injects domain context into the extraction prompt.
        """
        self.transformer = LLMGraphTransformer(
            llm=self.llm,
            allowed_nodes=self.config.allowed_nodes,
            allowed_relationships=self.config.allowed_relationships,
            node_properties=self.config.node_properties,
            relationship_properties=self.config.relationship_properties,
            strict_mode=True,
            additional_instructions=(
                "You are extracting entities from clinical medical text. "
                "Use standard medical terminology for node names. "
                "For medications, prefer the generic (INN) name as the node ID. "
                "For conditions, prefer the ICD-10 description as the node ID. "
                "Preserve specific values (dosages, SNP codes, severity levels) "
                "in node/edge properties — do not discard them."
            ),
        )
        log.info("LLMGraphTransformer initialised with %d node types.", len(self.config.allowed_nodes))

    def _build_splitter(self) -> None:
        """
        RecursiveCharacterTextSplitter with clinical separators.
        Clinical notes have natural paragraph breaks that make good chunk boundaries.
        """
        self.splitter = RecursiveCharacterTextSplitter(
            separators=["\n\n", "\n", ". ", " "],
            chunk_size=self.config.chunk_size,
            chunk_overlap=self.config.chunk_overlap,
            length_function=len,
        )

    # ------------------------------------------------------------------
    # Pipeline stages
    # ------------------------------------------------------------------

    def _chunk_text(self, raw_text: str, source_label: str) -> list[Document]:
        """Stage 1: Split raw text into overlapping chunks."""
        chunks = self.splitter.create_documents(
            texts=[raw_text],
            metadatas=[{"source": source_label, "ingested_at": datetime.now(timezone.utc).isoformat()}],
        )
        log.info("Split into %d chunk(s) from source '%s'.", len(chunks), source_label)
        return chunks

    def _embed_documents(self, docs: list[Document]) -> list[list[float]]:
        """
        Stage 2: Generate document embeddings.
        We embed each chunk's page_content with task_type=RETRIEVAL_DOCUMENT.
        These embeddings are stored on the Spanner node rows for ANN retrieval.
        """
        texts = [d.page_content for d in docs]
        # embed_documents returns List[List[float]] in the same order as input
        vectors = self.embedder.embed_documents(texts)
        log.info("Embedded %d chunk(s).", len(vectors))
        return vectors

    def _extract_graph(self, docs: list[Document]) -> list[GraphDocument]:
        """
        Stage 3: Run LLMGraphTransformer over each chunk.
        Each GraphDocument contains:
          - nodes: List[Node]         — extracted entities
          - relationships: List[Relationship] — extracted edges
          - source: Document          — the originating chunk
        """
        graph_docs = self.transformer.convert_to_graph_documents(docs)
        total_nodes = sum(len(gd.nodes) for gd in graph_docs)
        total_edges = sum(len(gd.relationships) for gd in graph_docs)
        log.info("Extracted %d node(s) and %d relationship(s).", total_nodes, total_edges)
        return graph_docs

    def _write_to_spanner(
        self,
        graph_docs: list[GraphDocument],
        chunk_embeddings: list[list[float]],
    ) -> None:
        """
        Stage 4: Upsert extracted graph elements into Spanner.

        We embed each node's text representation separately so that individual
        nodes get their own embedding rather than inheriting the chunk's embedding.
        This is important for accurate per-entity ANN retrieval.
        """
        # Collect all unique nodes across graph documents for batch embedding
        unique_nodes: dict[str, Node] = {}
        for gd in graph_docs:
            for node in gd.nodes:
                key = f"{node.type}::{node.id}"
                if key not in unique_nodes:
                    unique_nodes[key] = node

        # Embed node text representations in a single batch call
        node_texts = [
            f"{n.type}: {n.id}. {n.properties.get('description', '')}"
            for n in unique_nodes.values()
        ]
        node_embeddings_raw = self.embedder.embed_documents(node_texts)
        node_embedding_map: dict[str, list[float]] = {
            key: emb
            for key, emb in zip(unique_nodes.keys(), node_embeddings_raw)
        }

        # --- Write nodes ---
        # Spanner mutations are batched within a single transaction via run_in_transaction.
        id_map: dict[str, str] = {}  # maps "NodeType::NodeId" -> Spanner primary key

        def write_nodes(transaction: Any) -> None:
            for key, node in unique_nodes.items():
                emb = node_embedding_map[key]
                props = node.properties or {}
                node_type = node.type

                if node_type == "Symptom":
                    nid = self.writer._stable_id("Symptom", node.id)
                    transaction.insert_or_update(
                        "Symptoms",
                        columns=["symptom_id", "name", "description", "snomed_code",
                                 "icd10_code", "body_system", "embedding", "created_at"],
                        values=[[
                            nid,
                            props.get("name", node.id),
                            props.get("description", ""),
                            props.get("snomed_code"),
                            props.get("icd10_code"),
                            props.get("body_system"),
                            _float32_embedding(emb),
                            spanner.COMMIT_TIMESTAMP,
                        ]],
                    )
                    id_map[key] = nid

                elif node_type == "Medication":
                    nid = self.writer._stable_id("Medication", node.id)
                    transaction.insert_or_update(
                        "Medications",
                        columns=["medication_id", "name", "generic_name", "rxnorm_code",
                                 "drug_class", "mechanism_of_action", "embedding", "created_at"],
                        values=[[
                            nid,
                            props.get("name", node.id),
                            props.get("generic_name"),
                            props.get("rxnorm_code"),
                            props.get("drug_class"),
                            props.get("mechanism_of_action"),
                            _float32_embedding(emb),
                            spanner.COMMIT_TIMESTAMP,
                        ]],
                    )
                    id_map[key] = nid

                elif node_type == "Condition":
                    nid = self.writer._stable_id("Condition", node.id)
                    transaction.insert_or_update(
                        "Conditions",
                        columns=["condition_id", "name", "icd10_code", "snomed_code",
                                 "description", "severity_class", "embedding", "created_at"],
                        values=[[
                            nid,
                            props.get("name", node.id),
                            props.get("icd10_code"),
                            props.get("snomed_code"),
                            props.get("description"),
                            props.get("severity_class"),
                            _float32_embedding(emb),
                            spanner.COMMIT_TIMESTAMP,
                        ]],
                    )
                    id_map[key] = nid

                elif node_type == "Interaction":
                    nid = self.writer._stable_id("Interaction", node.id)
                    transaction.insert_or_update(
                        "Interactions",
                        columns=["interaction_id", "interaction_type", "severity", "description",
                                 "evidence_level", "source_doi", "embedding", "created_at"],
                        values=[[
                            nid,
                            props.get("interaction_type", "drug_drug"),
                            props.get("severity", "unknown"),
                            props.get("description", node.id),
                            props.get("evidence_level"),
                            props.get("source_doi"),
                            _float32_embedding(emb),
                            spanner.COMMIT_TIMESTAMP,
                        ]],
                    )
                    id_map[key] = nid

                else:
                    log.warning("Skipping unknown node type '%s'.", node_type)

        self.writer.database.run_in_transaction(write_nodes)
        log.info("Wrote %d node(s) to Spanner.", len(id_map))

        # --- Write edges ---
        def write_edges(transaction: Any) -> None:
            for gd in graph_docs:
                for rel in gd.relationships:
                    src_key = f"{rel.source.type}::{rel.source.id}"
                    dst_key = f"{rel.target.type}::{rel.target.id}"
                    src_id = id_map.get(src_key)
                    dst_id = id_map.get(dst_key)
                    props = rel.properties or {}

                    if not src_id or not dst_id:
                        log.warning(
                            "Skipping edge %s -[%s]-> %s: missing node ID(s).",
                            rel.source.id, rel.type, rel.target.id,
                        )
                        continue

                    rel_type = rel.type

                    if rel_type == "HAS_SYMPTOM":
                        transaction.insert_or_update(
                            "PatientHasSymptom",
                            columns=["patient_id", "symptom_id", "severity", "reported_by", "recorded_at"],
                            values=[[src_id, dst_id, props.get("severity"), "ingestion", spanner.COMMIT_TIMESTAMP]],
                        )

                    elif rel_type == "TAKES":
                        transaction.insert_or_update(
                            "PatientTakesMedication",
                            columns=["patient_id", "medication_id", "dosage_mg", "frequency",
                                     "route", "recorded_at"],
                            values=[[
                                src_id, dst_id,
                                props.get("dosage_mg"),
                                props.get("frequency"),
                                props.get("route", "oral"),
                                spanner.COMMIT_TIMESTAMP,
                            ]],
                        )

                    elif rel_type == "INDICATES_CONDITION":
                        transaction.insert_or_update(
                            "SymptomIndicatesCondition",
                            columns=["symptom_id", "condition_id", "likelihood", "evidence_source"],
                            values=[[src_id, dst_id, props.get("likelihood"), props.get("evidence_source")]],
                        )

                    elif rel_type == "INTERACTS_VIA":
                        transaction.insert_or_update(
                            "MedicationInteractsVia",
                            columns=["medication_id", "interaction_id", "role"],
                            values=[[src_id, dst_id, "precipitant"]],
                        )

                    elif rel_type == "TREATED_BY":
                        transaction.insert_or_update(
                            "ConditionTreatedBy",
                            columns=["condition_id", "medication_id", "treatment_line",
                                     "evidence_grade", "guideline_source"],
                            values=[[
                                src_id, dst_id,
                                props.get("treatment_line", "first"),
                                props.get("evidence_grade"),
                                props.get("guideline_source"),
                            ]],
                        )

                    else:
                        log.debug("Unhandled relationship type '%s' — skipped.", rel_type)

        self.writer.database.run_in_transaction(write_edges)
        log.info("Edge write complete.")

    # ------------------------------------------------------------------
    # Public entry point
    # ------------------------------------------------------------------

    def ingest(self, raw_text: str, source_label: str = "unknown") -> None:
        """
        Ingest a single medical document end-to-end.

        Parameters
        ----------
        raw_text     : The full text of an EHR note, journal article, etc.
        source_label : Provenance label stored in chunk metadata.
        """
        log.info("=== Ingestion started: '%s' ===", source_label)

        # Stage 1: chunk
        docs = self._chunk_text(raw_text, source_label)

        # Stage 2: embed chunks (stored for chunk-level retrieval if needed)
        chunk_embeddings = self._embed_documents(docs)

        # Stage 3: extract graph
        graph_docs = self._extract_graph(docs)

        # Stage 4: write to Spanner
        self._write_to_spanner(graph_docs, chunk_embeddings)

        log.info("=== Ingestion complete: '%s' ===", source_label)


# =============================================================================
# ENTRY POINT
# =============================================================================

if __name__ == "__main__":
    # IngestionConfig now pulls from environment variables by default
    config = IngestionConfig()

    pipeline = ClinicalIngestionPipeline(config)

    # Ingest the anonymised EHR note
    pipeline.ingest(SAMPLE_EHR_NOTE, source_label="EHR-de-identified-2024-11-14")

    # Ingest the literature paragraph
    pipeline.ingest(SAMPLE_LITERATURE_PARAGRAPH, source_label="literature-warfarin-amiodarone")

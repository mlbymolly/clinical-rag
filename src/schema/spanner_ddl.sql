-- =============================================================================
-- Clinical Decision Support System — Google Cloud Spanner Graph Schema
-- =============================================================================
-- Architecture: GraphRAG on Spanner Graph
-- Every graph element (node or edge) is backed by a standard GoogleSQL table.
-- The PROPERTY GRAPH statement at the bottom stitches them together.
--
-- Embedding column rule: ARRAY<FLOAT32>(vector_length=>N) annotation goes on
-- the CREATE TABLE column, NOT on the index. The vector index then references
-- that column. Nullable embedding columns MUST carry a WHERE IS NOT NULL filter
-- on both the index definition and every ANN query.
-- =============================================================================


-- =============================================================================
-- SECTION 1 — NODE BACKING TABLES
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Patient: a de-identified individual whose care record is being analysed.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS Patients (
    patient_id          STRING(36)  NOT NULL,   -- UUID v4
    mrn                 STRING(64),              -- Medical Record Number (hash)
    birth_year          INT64,                   -- age bucket for de-identification
    biological_sex      STRING(16),              -- 'male' | 'female' | 'intersex' | 'unknown'
    -- Embeddings are NOT stored on Patient directly; see GeneticProfiles below
    -- and PatientSymptomContext (a derived view used by the RAG engine).
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
    updated_at          TIMESTAMP               OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (patient_id);


-- -----------------------------------------------------------------------------
-- Symptom: a clinical finding reported by or observed in a patient.
-- Embeddings capture the semantic meaning of the free-text description so that
-- fuzzy query matching ("bad headache" ≈ "cephalalgia") works via ANN search.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS Symptoms (
    symptom_id          STRING(36)  NOT NULL,
    name                STRING(256) NOT NULL,   -- canonical clinical name
    description         STRING(MAX),            -- free-text definition
    snomed_code         STRING(32),             -- SNOMED-CT concept ID
    icd10_code          STRING(16),             -- ICD-10-CM code
    body_system         STRING(64),             -- e.g. 'neurological', 'cardiovascular'
    -- 768-dim embedding of (name + " " + description) from text-embedding-004
    embedding           ARRAY<FLOAT32>(vector_length=>768),
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (symptom_id);


-- -----------------------------------------------------------------------------
-- Medication: a drug or therapeutic agent.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS Medications (
    medication_id       STRING(36)  NOT NULL,
    name                STRING(256) NOT NULL,   -- brand name
    generic_name        STRING(256),            -- INN / generic
    rxnorm_code         STRING(32),             -- RxNorm concept identifier
    drug_class          STRING(128),            -- ATC top-level class
    mechanism_of_action STRING(MAX),
    -- Embedding of (generic_name + " " + mechanism_of_action)
    embedding           ARRAY<FLOAT32>(vector_length=>768),
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (medication_id);


-- -----------------------------------------------------------------------------
-- Condition: a disease, disorder, or clinical finding at the diagnostic level.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS Conditions (
    condition_id        STRING(36)  NOT NULL,
    name                STRING(256) NOT NULL,
    icd10_code          STRING(16),
    snomed_code         STRING(32),
    description         STRING(MAX),
    severity_class      STRING(32),             -- 'acute' | 'chronic' | 'episodic'
    -- Embedding of (name + " " + description)
    embedding           ARRAY<FLOAT32>(vector_length=>768),
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (condition_id);


-- -----------------------------------------------------------------------------
-- GeneticProfile: pharmacogenomic data relevant to drug metabolism.
-- Stored separately from Patient so it can be independently versioned and
-- access-controlled under HIPAA/GDPR data classification rules.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS GeneticProfiles (
    profile_id          STRING(36)  NOT NULL,
    patient_id          STRING(36)  NOT NULL,   -- FK → Patients
    -- gene_variants: JSON object, e.g. {"CYP2C9": "*1/*3", "VKORC1": "-1639G>A"}
    gene_variants       JSON        NOT NULL,
    -- risk_factors: JSON array of risk strings derived from variant interpretation
    risk_factors        JSON,
    pharmacogenomic_notes STRING(MAX),
    -- Embedding of the pharmacogenomic notes for semantic search
    embedding           ARRAY<FLOAT32>(vector_length=>768),
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (profile_id),
  INTERLEAVE IN PARENT Patients ON DELETE CASCADE;  -- co-located with parent patient


-- -----------------------------------------------------------------------------
-- Interaction: a known drug-drug, drug-condition, or drug-gene interaction.
-- Modelled as a first-class node (rather than purely as an edge property) so
-- it can carry rich evidence metadata and be directly queried.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS Interactions (
    interaction_id      STRING(36)  NOT NULL,
    interaction_type    STRING(32)  NOT NULL,   -- 'drug_drug' | 'drug_condition' | 'drug_gene'
    severity            STRING(16)  NOT NULL,   -- 'contraindicated' | 'major' | 'moderate' | 'minor'
    description         STRING(MAX),
    evidence_level      STRING(16),             -- 'A' | 'B' | 'C' (FDA/WHO evidence tiers)
    source_doi          STRING(256),            -- reference DOI
    -- Embedding of the interaction description for semantic retrieval
    embedding           ARRAY<FLOAT32>(vector_length=>768),
    created_at          TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (interaction_id);


-- =============================================================================
-- SECTION 2 — EDGE BACKING TABLES
-- =============================================================================
-- Edge tables hold the foreign key pairs that define graph connectivity plus
-- any edge-level properties. Primary key must include both endpoint keys.

-- -----------------------------------------------------------------------------
-- HAS_SYMPTOM: Patient → Symptom
-- Captures a patient's reported or observed symptom at a point in time.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS PatientHasSymptom (
    patient_id          STRING(36)  NOT NULL,   -- FK → Patients
    symptom_id          STRING(36)  NOT NULL,   -- FK → Symptoms
    onset_date          DATE,
    resolution_date     DATE,
    severity            STRING(16),             -- 'mild' | 'moderate' | 'severe'
    reported_by         STRING(32),             -- 'patient' | 'clinician' | 'device'
    notes               STRING(MAX),
    recorded_at         TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (patient_id, symptom_id);


-- -----------------------------------------------------------------------------
-- TAKES: Patient → Medication
-- Active or historical prescriptions.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS PatientTakesMedication (
    patient_id          STRING(36)  NOT NULL,   -- FK → Patients
    medication_id       STRING(36)  NOT NULL,   -- FK → Medications
    start_date          DATE,
    end_date            DATE,                   -- NULL = currently active
    dosage_mg           FLOAT64,
    frequency           STRING(64),             -- e.g. 'once_daily', 'twice_daily'
    route               STRING(32),             -- 'oral' | 'iv' | 'topical'
    prescriber_id       STRING(36),
    recorded_at         TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (patient_id, medication_id);


-- -----------------------------------------------------------------------------
-- DIAGNOSED_WITH: Patient → Condition
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS PatientDiagnosis (
    patient_id          STRING(36)  NOT NULL,   -- FK → Patients
    condition_id        STRING(36)  NOT NULL,   -- FK → Conditions
    diagnosed_date      DATE,
    status              STRING(16),             -- 'active' | 'resolved' | 'suspected'
    confidence          FLOAT64,                -- 0.0–1.0, clinician or model confidence
    recorded_at         TIMESTAMP   NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (patient_id, condition_id);


-- -----------------------------------------------------------------------------
-- INDICATES_CONDITION: Symptom → Condition
-- Encodes the diagnostic relationship (one symptom can indicate many conditions).
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS SymptomIndicatesCondition (
    symptom_id          STRING(36)  NOT NULL,   -- FK → Symptoms
    condition_id        STRING(36)  NOT NULL,   -- FK → Conditions
    likelihood          FLOAT64,                -- prior probability P(condition | symptom)
    evidence_source     STRING(128),            -- 'MeSH' | 'SNOMED' | 'literature'
) PRIMARY KEY (symptom_id, condition_id);


-- -----------------------------------------------------------------------------
-- TREATED_BY: Condition → Medication
-- First-line and alternative treatment relationships.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ConditionTreatedBy (
    condition_id        STRING(36)  NOT NULL,   -- FK → Conditions
    medication_id       STRING(36)  NOT NULL,   -- FK → Medications
    treatment_line      STRING(16),             -- 'first' | 'second' | 'adjunct'
    evidence_grade      STRING(8),              -- 'A' | 'B' | 'C' | 'D'
    guideline_source    STRING(256),            -- e.g. 'ACC/AHA 2023'
) PRIMARY KEY (condition_id, medication_id);


-- -----------------------------------------------------------------------------
-- INTERACTS_WITH: Medication → Medication (via Interaction node)
-- We use a bridging pattern: Medication -[INTERACTS_WITH]-> Interaction
-- and then Interaction -[AFFECTS]-> Medication.
-- This lets a single Interaction node link to all affected drugs.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS MedicationInteractsVia (
    medication_id       STRING(36)  NOT NULL,   -- FK → Medications (the precipitant drug)
    interaction_id      STRING(36)  NOT NULL,   -- FK → Interactions
    role                STRING(16)  NOT NULL,   -- 'precipitant' | 'object'
) PRIMARY KEY (medication_id, interaction_id);


-- -----------------------------------------------------------------------------
-- HAS_GENETIC_PROFILE: Patient → GeneticProfile
-- Explicit edge for graph traversal (even though GeneticProfiles is interleaved,
-- an edge makes traversal via GQL MATCH natural).
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS PatientHasGeneticProfile (
    patient_id          STRING(36)  NOT NULL,   -- FK → Patients
    profile_id          STRING(36)  NOT NULL,   -- FK → GeneticProfiles
    profile_version     INT64       NOT NULL DEFAULT (1),
) PRIMARY KEY (patient_id, profile_id);


-- =============================================================================
-- SECTION 3 — VECTOR INDEXES
-- =============================================================================
-- COSINE distance is preferred for semantic embedding similarity.
-- num_leaves controls the ANN index granularity; tune based on dataset size.
-- Every nullable embedding column needs WHERE embedding IS NOT NULL.

CREATE VECTOR INDEX IF NOT EXISTS SymptomEmbeddingIdx
    ON Symptoms (embedding)
    WHERE embedding IS NOT NULL
    OPTIONS (
        distance_type = 'COSINE',
        tree_depth    = 2,
        num_leaves    = 1000
    );

CREATE VECTOR INDEX IF NOT EXISTS MedicationEmbeddingIdx
    ON Medications (embedding)
    WHERE embedding IS NOT NULL
    OPTIONS (
        distance_type = 'COSINE',
        tree_depth    = 2,
        num_leaves    = 1000
    );

CREATE VECTOR INDEX IF NOT EXISTS ConditionEmbeddingIdx
    ON Conditions (embedding)
    WHERE embedding IS NOT NULL
    OPTIONS (
        distance_type = 'COSINE',
        tree_depth    = 2,
        num_leaves    = 1000
    );

CREATE VECTOR INDEX IF NOT EXISTS InteractionEmbeddingIdx
    ON Interactions (embedding)
    WHERE embedding IS NOT NULL
    OPTIONS (
        distance_type = 'COSINE',
        tree_depth    = 2,
        num_leaves    = 500
    );

CREATE VECTOR INDEX IF NOT EXISTS GeneticProfileEmbeddingIdx
    ON GeneticProfiles (embedding)
    WHERE embedding IS NOT NULL
    OPTIONS (
        distance_type = 'COSINE',
        tree_depth    = 2,
        num_leaves    = 200
    );


-- =============================================================================
-- SECTION 4 — PROPERTY GRAPH DEFINITION
-- =============================================================================
-- This is the logical graph schema that GQL queries operate against.
-- It maps the physical tables above into labelled nodes and edges.
-- Use CREATE OR REPLACE for schema evolution (there is no ALTER PROPERTY GRAPH).
-- =============================================================================

CREATE OR REPLACE PROPERTY GRAPH ClinicalGraph

    NODE TABLES (

        -- Patient nodes expose de-identified demographics only
        Patients
            KEY (patient_id)
            LABEL Patient
            PROPERTIES (patient_id, mrn, birth_year, biological_sex),

        -- Symptom nodes carry clinical codes and a queryable embedding
        Symptoms
            KEY (symptom_id)
            LABEL Symptom
            PROPERTIES (symptom_id, name, description, snomed_code, icd10_code, body_system),
        -- NOTE: embedding is intentionally excluded from graph properties;
        -- it is accessed directly via the backing table in ANN queries.

        -- Medication nodes
        Medications
            KEY (medication_id)
            LABEL Medication
            PROPERTIES (medication_id, name, generic_name, rxnorm_code, drug_class, mechanism_of_action),

        -- Condition nodes
        Conditions
            KEY (condition_id)
            LABEL Condition
            PROPERTIES (condition_id, name, icd10_code, snomed_code, description, severity_class),

        -- Interaction nodes — first-class, queryable evidence records
        Interactions
            KEY (interaction_id)
            LABEL Interaction
            PROPERTIES (interaction_id, interaction_type, severity, description, evidence_level, source_doi),

        -- GeneticProfile nodes
        GeneticProfiles
            KEY (profile_id)
            LABEL GeneticProfile
            PROPERTIES (profile_id, patient_id, gene_variants, risk_factors, pharmacogenomic_notes)
    )

    EDGE TABLES (

        -- Patient -[HAS_SYMPTOM]-> Symptom
        PatientHasSymptom
            KEY (patient_id, symptom_id)
            SOURCE      KEY (patient_id) REFERENCES Patients      (patient_id)
            DESTINATION KEY (symptom_id) REFERENCES Symptoms       (symptom_id)
            LABEL HAS_SYMPTOM
            PROPERTIES  (onset_date, resolution_date, severity, reported_by, notes),

        -- Patient -[TAKES]-> Medication
        PatientTakesMedication
            KEY (patient_id, medication_id)
            SOURCE      KEY (patient_id)    REFERENCES Patients    (patient_id)
            DESTINATION KEY (medication_id) REFERENCES Medications (medication_id)
            LABEL TAKES
            PROPERTIES  (start_date, end_date, dosage_mg, frequency, route),

        -- Patient -[DIAGNOSED_WITH]-> Condition
        PatientDiagnosis
            KEY (patient_id, condition_id)
            SOURCE      KEY (patient_id)   REFERENCES Patients   (patient_id)
            DESTINATION KEY (condition_id) REFERENCES Conditions (condition_id)
            LABEL DIAGNOSED_WITH
            PROPERTIES  (diagnosed_date, status, confidence),

        -- Symptom -[INDICATES_CONDITION]-> Condition
        SymptomIndicatesCondition
            KEY (symptom_id, condition_id)
            SOURCE      KEY (symptom_id)   REFERENCES Symptoms   (symptom_id)
            DESTINATION KEY (condition_id) REFERENCES Conditions (condition_id)
            LABEL INDICATES_CONDITION
            PROPERTIES  (likelihood, evidence_source),

        -- Condition -[TREATED_BY]-> Medication
        ConditionTreatedBy
            KEY (condition_id, medication_id)
            SOURCE      KEY (condition_id)  REFERENCES Conditions  (condition_id)
            DESTINATION KEY (medication_id) REFERENCES Medications (medication_id)
            LABEL TREATED_BY
            PROPERTIES  (treatment_line, evidence_grade, guideline_source),

        -- Medication -[INTERACTS_VIA]-> Interaction  (precipitant side)
        MedicationInteractsVia
            KEY (medication_id, interaction_id)
            SOURCE      KEY (medication_id)  REFERENCES Medications  (medication_id)
            DESTINATION KEY (interaction_id) REFERENCES Interactions (interaction_id)
            LABEL INTERACTS_VIA
            PROPERTIES  (role),

        -- Patient -[HAS_GENETIC_PROFILE]-> GeneticProfile
        PatientHasGeneticProfile
            KEY (patient_id, profile_id)
            SOURCE      KEY (patient_id) REFERENCES Patients        (patient_id)
            DESTINATION KEY (profile_id) REFERENCES GeneticProfiles (profile_id)
            LABEL HAS_GENETIC_PROFILE
            PROPERTIES  (profile_version)
    );


-- =============================================================================
-- USAGE NOTES
-- =============================================================================
-- 1. Run sections 1–3 first (tables + indexes), then section 4 (property graph).
--    Spanner processes DDL statements as a batch — submit them in dependency order.
--
-- 2. To update the graph schema (e.g. add a new node type), add the backing table
--    and index DDL, then re-issue CREATE OR REPLACE PROPERTY GRAPH with the full
--    updated definition.
--
-- 3. Embedding writes must cast Python float64 → float32 before binding:
--       import struct, array
--       float32_bytes = array.array('f', python_float_list).tobytes()
--    Or pass List[float] directly; the Spanner client library handles the cast.
--
-- 4. Example GQL pattern (k-hop drug interaction traversal):
--
--    GRAPH ClinicalGraph
--    MATCH (p:Patient {patient_id: @pid})
--          -[:TAKES]->(m:Medication)
--          -[:INTERACTS_VIA]->(ix:Interaction)
--    WHERE ix.severity IN ('contraindicated', 'major')
--    RETURN m.name AS precipitant, ix.severity, ix.description
--    ORDER BY ix.severity
--    LIMIT 20
-- =============================================================================

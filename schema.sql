-- Agent Memory Layer v1 schema
-- Target: PostgreSQL 15+ with pgvector extension

BEGIN;

CREATE EXTENSION IF NOT EXISTS vector;

-- Optional but commonly useful for text search tuning.
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- =========================
-- Session and turn storage
-- =========================

CREATE TABLE IF NOT EXISTS sessions (
  session_id        BIGSERIAL PRIMARY KEY,
  user_id           TEXT NOT NULL,
  started_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  ended_at          TIMESTAMPTZ,
  meta              JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_sessions_user_started_at
  ON sessions (user_id, started_at DESC);

CREATE TABLE IF NOT EXISTS turns (
  turn_id           BIGSERIAL PRIMARY KEY,
  session_id        BIGINT NOT NULL REFERENCES sessions(session_id) ON DELETE CASCADE,
  turn_index        INTEGER NOT NULL,
  role              TEXT NOT NULL CHECK (role IN ('user', 'assistant', 'system', 'tool')),
  text              TEXT NOT NULL,
  event_time        TIMESTAMPTZ NOT NULL,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (session_id, turn_index)
);

CREATE INDEX IF NOT EXISTS idx_turns_session_turn_index
  ON turns (session_id, turn_index);

CREATE INDEX IF NOT EXISTS idx_turns_event_time
  ON turns (event_time DESC);

-- =========================
-- Chunk and vector storage
-- =========================

CREATE TABLE IF NOT EXISTS chunks (
  chunk_id          BIGSERIAL PRIMARY KEY,
  turn_id           BIGINT NOT NULL REFERENCES turns(turn_id) ON DELETE CASCADE,
  chunk_index       INTEGER NOT NULL,
  raw_text          TEXT NOT NULL,
  enriched_text     TEXT NOT NULL,
  sparse_text       TEXT NOT NULL,
  commit_time       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- For PostgreSQL FTS-based sparse retrieval fallback.
  sparse_tsv        TSVECTOR GENERATED ALWAYS AS (to_tsvector('simple', sparse_text)) STORED,
  UNIQUE (turn_id, chunk_index)
);

CREATE INDEX IF NOT EXISTS idx_chunks_turn_chunk_index
  ON chunks (turn_id, chunk_index);

CREATE INDEX IF NOT EXISTS idx_chunks_commit_time
  ON chunks (commit_time DESC);

CREATE INDEX IF NOT EXISTS idx_chunks_sparse_tsv
  ON chunks USING GIN (sparse_tsv);

-- Keep embeddings in a separate table so dimensions can be changed independently.
CREATE TABLE IF NOT EXISTS chunk_embeddings (
  chunk_id          BIGINT PRIMARY KEY REFERENCES chunks(chunk_id) ON DELETE CASCADE,
  model_name        TEXT NOT NULL,
  v_content         VECTOR(1536) NOT NULL,
  v_latent          VECTOR(1536) NOT NULL,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- IVFFlat is good for larger datasets; tune lists per dataset size.
CREATE INDEX IF NOT EXISTS idx_chunk_embeddings_v_content_ivfflat
  ON chunk_embeddings USING ivfflat (v_content vector_cosine_ops) WITH (lists = 100);

CREATE INDEX IF NOT EXISTS idx_chunk_embeddings_v_latent_ivfflat
  ON chunk_embeddings USING ivfflat (v_latent vector_cosine_ops) WITH (lists = 100);

-- =========================
-- Entity graph primitives
-- =========================

CREATE TABLE IF NOT EXISTS entities (
  entity_id         BIGSERIAL PRIMARY KEY,
  canonical_name    TEXT NOT NULL,
  entity_type       TEXT NOT NULL,
  normalized_name   TEXT NOT NULL,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (normalized_name, entity_type)
);

CREATE INDEX IF NOT EXISTS idx_entities_canonical_name_trgm
  ON entities USING GIN (canonical_name gin_trgm_ops);

CREATE TABLE IF NOT EXISTS entity_aliases (
  alias_id          BIGSERIAL PRIMARY KEY,
  entity_id         BIGINT NOT NULL REFERENCES entities(entity_id) ON DELETE CASCADE,
  alias             TEXT NOT NULL,
  normalized_alias  TEXT NOT NULL,
  UNIQUE (entity_id, normalized_alias)
);

CREATE INDEX IF NOT EXISTS idx_entity_aliases_norm_alias
  ON entity_aliases (normalized_alias);

CREATE TABLE IF NOT EXISTS chunk_entities (
  chunk_id          BIGINT NOT NULL REFERENCES chunks(chunk_id) ON DELETE CASCADE,
  entity_id         BIGINT NOT NULL REFERENCES entities(entity_id) ON DELETE CASCADE,
  mention_text      TEXT NOT NULL,
  confidence        DOUBLE PRECISION NOT NULL CHECK (confidence >= 0 AND confidence <= 1),
  PRIMARY KEY (chunk_id, entity_id, mention_text)
);

CREATE INDEX IF NOT EXISTS idx_chunk_entities_entity_id
  ON chunk_entities (entity_id);

CREATE INDEX IF NOT EXISTS idx_chunk_entities_chunk_id
  ON chunk_entities (chunk_id);

-- =========================
-- Versioned relation ledger
-- =========================

CREATE TABLE IF NOT EXISTS relation_events (
  event_id              BIGSERIAL PRIMARY KEY,

  -- Slot key components (from DESIGN.md):
  subject_id            BIGINT NOT NULL REFERENCES entities(entity_id) ON DELETE RESTRICT,
  relation_family       TEXT NOT NULL,
  scope_key             TEXT NOT NULL,

  -- Relation payload:
  relation_type         TEXT NOT NULL CHECK (
    relation_type IN (
      'singleton_state',
      'multi_value_state',
      'preference_state',
      'episodic_event',
      'assistant_assertion'
    )
  ),
  object_entity_id      BIGINT REFERENCES entities(entity_id) ON DELETE RESTRICT,
  value_json            JSONB,

  -- Immutable timing fields:
  commit_time           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  valid_from            TIMESTAMPTZ NOT NULL,
  valid_to              TIMESTAMPTZ,

  -- Metadata needed for explainability and conflict handling:
  context_text          TEXT NOT NULL,
  sentiment             DOUBLE PRECISION,
  confidence            DOUBLE PRECISION NOT NULL CHECK (confidence >= 0 AND confidence <= 1),
  source_role           TEXT NOT NULL CHECK (source_role IN ('user', 'assistant', 'system', 'tool')),
  provenance_chunk_id   BIGINT NOT NULL REFERENCES chunks(chunk_id) ON DELETE RESTRICT,

  conflict_class        TEXT NOT NULL CHECK (
    conflict_class IN ('new', 'duplicate', 'supersede', 'coexist', 'correction', 'uncertain')
  ),
  is_uncertain          BOOLEAN NOT NULL DEFAULT FALSE,
  supersedes_event_id   BIGINT REFERENCES relation_events(event_id) ON DELETE RESTRICT,

  created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CHECK (valid_to IS NULL OR valid_to > valid_from),
  CHECK (object_entity_id IS NOT NULL OR value_json IS NOT NULL)
);

-- Hot-path index: current state lookup by slot.
CREATE INDEX IF NOT EXISTS idx_relation_events_slot_time
  ON relation_events (subject_id, relation_family, scope_key, valid_from DESC, commit_time DESC)
  WHERE is_uncertain = FALSE;

-- For temporal AS-OF queries.
CREATE INDEX IF NOT EXISTS idx_relation_events_slot_valid_window
  ON relation_events (subject_id, relation_family, scope_key, valid_from, valid_to)
  WHERE is_uncertain = FALSE;

-- For supersession chain traversal.
CREATE INDEX IF NOT EXISTS idx_relation_events_supersedes
  ON relation_events (supersedes_event_id)
  WHERE supersedes_event_id IS NOT NULL;

-- For 1-2 hop graph traversal (subject -> object edges).
CREATE INDEX IF NOT EXISTS idx_relation_events_subject_object
  ON relation_events (subject_id, object_entity_id)
  WHERE is_uncertain = FALSE;

CREATE INDEX IF NOT EXISTS idx_relation_events_object_subject
  ON relation_events (object_entity_id, subject_id)
  WHERE is_uncertain = FALSE;

-- For provenance and debugging.
CREATE INDEX IF NOT EXISTS idx_relation_events_provenance_chunk
  ON relation_events (provenance_chunk_id);

-- Optional candidate area for uncertain facts (if you want strict separation).
CREATE TABLE IF NOT EXISTS relation_candidates (
  candidate_id          BIGSERIAL PRIMARY KEY,
  subject_id            BIGINT NOT NULL REFERENCES entities(entity_id) ON DELETE RESTRICT,
  relation_family       TEXT NOT NULL,
  scope_key             TEXT NOT NULL,
  object_entity_id      BIGINT REFERENCES entities(entity_id) ON DELETE RESTRICT,
  value_json            JSONB,
  extracted_valid_from  TIMESTAMPTZ,
  context_text          TEXT NOT NULL,
  confidence            DOUBLE PRECISION NOT NULL CHECK (confidence >= 0 AND confidence <= 1),
  provenance_chunk_id   BIGINT NOT NULL REFERENCES chunks(chunk_id) ON DELETE RESTRICT,
  reason                TEXT NOT NULL,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_relation_candidates_slot
  ON relation_candidates (subject_id, relation_family, scope_key, created_at DESC);

-- =========================
-- Helpful views
-- =========================

-- Naive "current state" view by slot using latest valid_from/commit_time.
-- For production logic, keep resolver in app code to apply stronger tie-break rules.
CREATE OR REPLACE VIEW relation_current_state AS
SELECT DISTINCT ON (re.subject_id, re.relation_family, re.scope_key)
  re.*
FROM relation_events re
WHERE re.is_uncertain = FALSE
  AND re.valid_from <= NOW()
  AND (re.valid_to IS NULL OR re.valid_to > NOW())
ORDER BY
  re.subject_id,
  re.relation_family,
  re.scope_key,
  re.valid_from DESC,
  re.commit_time DESC,
  re.confidence DESC;

COMMIT;

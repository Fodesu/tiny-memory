-- Agent Memory Layer v1 query templates
-- These are SQL templates meant to be bound with parameters in application code.

-- =====================================
-- 0) Common notes
-- =====================================
-- Parameter style below uses :name for readability.
-- Replace with your driver style, e.g. $1/$2 for psycopg.

-- =====================================
-- 1) Current state (Knowledge Update)
-- =====================================
-- Return latest effective fact in a slot.

/*
params:
  :subject_id BIGINT
  :relation_family TEXT
  :scope_key TEXT
*/
SELECT re.*
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.is_uncertain = FALSE
  AND re.valid_from <= NOW()
  AND (re.valid_to IS NULL OR re.valid_to > NOW())
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;


-- =====================================
-- 2) AS-OF state (Temporal Reasoning)
-- =====================================
-- Return fact effective at a historical timestamp.

/*
params:
  :subject_id BIGINT
  :relation_family TEXT
  :scope_key TEXT
  :as_of_time TIMESTAMPTZ
*/
SELECT re.*
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.is_uncertain = FALSE
  AND re.valid_from <= :as_of_time
  AND (re.valid_to IS NULL OR re.valid_to > :as_of_time)
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;


-- =====================================
-- 3) Evolution timeline (Why/How changed)
-- =====================================
-- Return all versions in a slot, oldest to newest.

/*
params:
  :subject_id BIGINT
  :relation_family TEXT
  :scope_key TEXT
*/
SELECT
  re.event_id,
  re.subject_id,
  re.relation_family,
  re.scope_key,
  re.object_entity_id,
  re.value_json,
  re.valid_from,
  re.valid_to,
  re.commit_time,
  re.context_text,
  re.confidence,
  re.conflict_class,
  re.supersedes_event_id,
  re.provenance_chunk_id
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.is_uncertain = FALSE
ORDER BY re.valid_from ASC, re.commit_time ASC;


-- =====================================
-- 4) Supersession chain (latest -> older)
-- =====================================
-- Useful when answering "why changed from A to B" with explicit chain.

/*
params:
  :latest_event_id BIGINT
*/
WITH RECURSIVE chain AS (
  SELECT
    re.event_id,
    re.supersedes_event_id,
    re.subject_id,
    re.relation_family,
    re.scope_key,
    re.object_entity_id,
    re.value_json,
    re.valid_from,
    re.context_text,
    1 AS depth
  FROM relation_events re
  WHERE re.event_id = :latest_event_id

  UNION ALL

  SELECT
    prev.event_id,
    prev.supersedes_event_id,
    prev.subject_id,
    prev.relation_family,
    prev.scope_key,
    prev.object_entity_id,
    prev.value_json,
    prev.valid_from,
    prev.context_text,
    c.depth + 1
  FROM chain c
  JOIN relation_events prev
    ON prev.event_id = c.supersedes_event_id
)
SELECT *
FROM chain
ORDER BY depth ASC;


-- =====================================
-- 5) 1-2 hop expansion from query entities
-- =====================================
-- Simulate graph traversal using recursive CTE.

/*
params:
  :start_entity_id BIGINT
  :max_depth INT  -- recommended 2 in v1
*/
WITH RECURSIVE path AS (
  SELECT
    re.event_id,
    re.subject_id,
    re.object_entity_id,
    re.relation_family,
    re.context_text,
    re.valid_from,
    re.commit_time,
    1 AS depth,
    ARRAY[re.subject_id, re.object_entity_id] AS visited
  FROM relation_events re
  WHERE re.subject_id = :start_entity_id
    AND re.is_uncertain = FALSE

  UNION ALL

  SELECT
    re2.event_id,
    re2.subject_id,
    re2.object_entity_id,
    re2.relation_family,
    re2.context_text,
    re2.valid_from,
    re2.commit_time,
    p.depth + 1,
    p.visited || re2.object_entity_id
  FROM path p
  JOIN relation_events re2
    ON re2.subject_id = p.object_entity_id
  WHERE p.depth < :max_depth
    AND re2.is_uncertain = FALSE
    AND re2.object_entity_id IS NOT NULL
    AND NOT re2.object_entity_id = ANY(p.visited)
)
SELECT *
FROM path
ORDER BY depth ASC, valid_from DESC, commit_time DESC;


-- =====================================
-- 6) Chunk-to-entity expansion (vector topK -> graph)
-- =====================================
-- Use this after vector retrieval when you already have candidate chunk ids.

/*
params:
  :chunk_ids BIGINT[]
  :max_depth INT
*/
WITH seed_entities AS (
  SELECT DISTINCT ce.entity_id
  FROM chunk_entities ce
  WHERE ce.chunk_id = ANY(:chunk_ids)
),
path AS (
  SELECT
    re.event_id,
    re.subject_id,
    re.object_entity_id,
    re.relation_family,
    re.context_text,
    re.valid_from,
    re.commit_time,
    1 AS depth,
    ARRAY[re.subject_id, re.object_entity_id] AS visited,
    re.subject_id AS root_entity_id
  FROM relation_events re
  JOIN seed_entities se
    ON se.entity_id = re.subject_id
  WHERE re.is_uncertain = FALSE

  UNION ALL

  SELECT
    re2.event_id,
    re2.subject_id,
    re2.object_entity_id,
    re2.relation_family,
    re2.context_text,
    re2.valid_from,
    re2.commit_time,
    p.depth + 1,
    p.visited || re2.object_entity_id,
    p.root_entity_id
  FROM path p
  JOIN relation_events re2
    ON re2.subject_id = p.object_entity_id
  WHERE p.depth < :max_depth
    AND re2.is_uncertain = FALSE
    AND re2.object_entity_id IS NOT NULL
    AND NOT re2.object_entity_id = ANY(p.visited)
)
SELECT *
FROM path
ORDER BY root_entity_id, depth ASC, valid_from DESC;


-- =====================================
-- 7) Hybrid retrieval (dense + dense + sparse)
-- =====================================
-- Returns candidate chunks with fused score.

/*
params:
  :q_content VECTOR(1536)
  :q_latent VECTOR(1536)
  :q_tsquery TSQUERY
  :w_content DOUBLE PRECISION
  :w_latent DOUBLE PRECISION
  :w_sparse DOUBLE PRECISION
  :k INT
*/
WITH scored AS (
  SELECT
    c.chunk_id,
    c.turn_id,
    c.raw_text,
    c.enriched_text,
    c.commit_time,
    -- Convert cosine distance to similarity with (1 - distance)
    (1 - (ce.v_content <=> :q_content)) AS s_content,
    (1 - (ce.v_latent  <=> :q_latent))  AS s_latent,
    ts_rank_cd(c.sparse_tsv, :q_tsquery) AS s_sparse
  FROM chunks c
  JOIN chunk_embeddings ce
    ON ce.chunk_id = c.chunk_id
)
SELECT
  s.*,
  (:w_content * s.s_content) +
  (:w_latent  * s.s_latent)  +
  (:w_sparse  * s.s_sparse)  AS fused_score
FROM scored s
ORDER BY fused_score DESC
LIMIT :k;


-- =====================================
-- 8) Contradiction check in top candidates
-- =====================================
-- Helps abstention when top candidates imply mutually exclusive states.

/*
params:
  :subject_id BIGINT
  :relation_family TEXT
  :scope_key TEXT
  :lookback_n INT
*/
WITH latest AS (
  SELECT
    re.event_id,
    re.object_entity_id,
    re.value_json,
    re.valid_from,
    re.commit_time,
    re.confidence
  FROM relation_events re
  WHERE re.subject_id = :subject_id
    AND re.relation_family = :relation_family
    AND re.scope_key = :scope_key
    AND re.is_uncertain = FALSE
  ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
  LIMIT :lookback_n
)
SELECT
  COUNT(*) AS candidate_count,
  COUNT(DISTINCT COALESCE(object_entity_id::TEXT, value_json::TEXT)) AS distinct_values
FROM latest;


-- =====================================
-- 9) Abstention gate helper
-- =====================================
-- Evaluate top-1 / top-2 margin in application code after this query.

/*
params:
  :fused_scores DOUBLE PRECISION[]
*/
-- This is intentionally app-level logic; SQL here is illustrative.
-- Example rule:
--   abstain if top1 < tau OR (top1 - top2) < margin
-- Keep tau/margin configurable per question type.


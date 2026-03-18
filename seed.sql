-- Minimal seed data for Agent Memory Layer v1
-- Focus: relation updates, temporal queries, why-chain, 2-hop traversal, abstention checks.

BEGIN;

-- 1) Sessions and turns
INSERT INTO sessions (session_id, user_id, started_at, meta)
VALUES
  (1001, 'u_alice', '2022-02-01 10:00:00+00', '{"source":"seed"}'),
  (1002, 'u_alice', '2024-05-15 09:00:00+00', '{"source":"seed"}'),
  (1003, 'u_alice', '2025-01-03 11:00:00+00', '{"source":"seed"}')
ON CONFLICT (session_id) DO NOTHING;

INSERT INTO turns (turn_id, session_id, turn_index, role, text, event_time)
VALUES
  (2001, 1001, 1, 'user', 'I live in New York because I work at StartupXYZ.', '2022-02-01 10:01:00+00'),
  (2002, 1002, 1, 'user', 'I moved to London because I joined Meta and want to be closer to my parents.', '2024-05-15 09:02:00+00'),
  (2003, 1002, 2, 'user', 'I dislike React now; Vue is easier for me.', '2024-05-15 09:03:00+00'),
  (2004, 1003, 1, 'assistant', 'Your current city is London based on your latest update.', '2025-01-03 11:01:00+00')
ON CONFLICT (turn_id) DO NOTHING;

-- 2) Chunks
INSERT INTO chunks (chunk_id, turn_id, chunk_index, raw_text, enriched_text, sparse_text, commit_time)
VALUES
  (3001, 2001, 1,
   'I live in New York because I work at StartupXYZ.',
   'User Alice lives in New York due to employment at StartupXYZ.',
   'alice new york startupxyz lives',
   '2022-02-01 10:01:10+00'),
  (3002, 2002, 1,
   'I moved to London because I joined Meta and want to be closer to my parents.',
   'User Alice moved to London; reason: joined Meta and proximity to parents.',
   'alice london meta moved parents',
   '2024-05-15 09:02:20+00'),
  (3003, 2003, 1,
   'I dislike React now; Vue is easier for me.',
   'User Alice currently dislikes React and prefers Vue in frontend framework.',
   'alice react dislike vue frontend preference',
   '2024-05-15 09:03:15+00'),
  (3004, 2004, 1,
   'Your current city is London based on your latest update.',
   'Assistant assertion: Alice current city is London from latest facts.',
   'assistant assertion london current city',
   '2025-01-03 11:01:10+00')
ON CONFLICT (chunk_id) DO NOTHING;

-- 3) Entities
INSERT INTO entities (entity_id, canonical_name, entity_type, normalized_name)
VALUES
  (4001, 'Alice', 'person', 'alice'),
  (4002, 'New York', 'city', 'new york'),
  (4003, 'London', 'city', 'london'),
  (4004, 'StartupXYZ', 'company', 'startupxyz'),
  (4005, 'Meta', 'company', 'meta'),
  (4006, 'React', 'technology', 'react'),
  (4007, 'Vue', 'technology', 'vue'),
  (4008, 'Parents', 'social_group', 'parents')
ON CONFLICT (entity_id) DO NOTHING;

INSERT INTO entity_aliases (entity_id, alias, normalized_alias)
VALUES
  (4003, 'LDN', 'ldn'),
  (4006, 'ReactJS', 'reactjs')
ON CONFLICT DO NOTHING;

-- 4) Chunk-entity links
INSERT INTO chunk_entities (chunk_id, entity_id, mention_text, confidence)
VALUES
  (3001, 4001, 'I', 0.99),
  (3001, 4002, 'New York', 0.99),
  (3001, 4004, 'StartupXYZ', 0.96),
  (3002, 4001, 'I', 0.99),
  (3002, 4003, 'London', 0.99),
  (3002, 4005, 'Meta', 0.98),
  (3002, 4008, 'parents', 0.88),
  (3003, 4001, 'I', 0.99),
  (3003, 4006, 'React', 0.99),
  (3003, 4007, 'Vue', 0.97),
  (3004, 4001, 'Your', 0.90),
  (3004, 4003, 'London', 0.90)
ON CONFLICT DO NOTHING;

-- 5) Relation events (append-only ledger)
-- Residence timeline: New York -> London
INSERT INTO relation_events (
  event_id, subject_id, relation_family, scope_key,
  relation_type, object_entity_id, value_json,
  commit_time, valid_from, valid_to,
  context_text, sentiment, confidence, source_role,
  provenance_chunk_id, conflict_class, is_uncertain, supersedes_event_id
)
VALUES
  (5001, 4001, 'residence', 'global',
   'singleton_state', 4002, NULL,
   '2022-02-01 10:01:10+00', '2022-02-01 10:01:00+00', NULL,
   'Lives in New York due to work at StartupXYZ.', 0.10, 0.98, 'user',
   3001, 'new', FALSE, NULL),

  (5002, 4001, 'employment', 'global',
   'singleton_state', 4004, NULL,
   '2022-02-01 10:01:10+00', '2022-02-01 10:01:00+00', NULL,
   'Works at StartupXYZ.', 0.05, 0.93, 'user',
   3001, 'new', FALSE, NULL),

  (5003, 4001, 'residence', 'global',
   'singleton_state', 4003, NULL,
   '2024-05-15 09:02:20+00', '2024-05-15 09:02:00+00', NULL,
   'Moved to London after joining Meta and to stay close to parents.', 0.20, 0.99, 'user',
   3002, 'supersede', FALSE, 5001),

  (5004, 4001, 'employment', 'global',
   'singleton_state', 4005, NULL,
   '2024-05-15 09:02:20+00', '2024-05-15 09:02:00+00', NULL,
   'Joined Meta.', 0.10, 0.97, 'user',
   3002, 'supersede', FALSE, 5002),

  -- preference_frontend domain
  (5005, 4001, 'preference_frontend', 'frontend_framework',
   'preference_state', 4006, '{"stance":"avoid","strength":0.92}'::jsonb,
   '2024-05-15 09:03:15+00', '2024-05-15 09:03:00+00', NULL,
   'User dislikes React currently.', -0.70, 0.96, 'user',
   3003, 'new', FALSE, NULL),

  (5006, 4001, 'preference_frontend', 'frontend_framework',
   'preference_state', 4007, '{"stance":"prefer","strength":0.88}'::jsonb,
   '2024-05-15 09:03:15+00', '2024-05-15 09:03:00+00', NULL,
   'User prefers Vue for easier workflow.', 0.60, 0.95, 'user',
   3003, 'coexist', FALSE, NULL),

  -- assistant assertion for assistant-recall category
  (5007, 4001, 'assistant_city_assertion', 'global',
   'assistant_assertion', 4003, NULL,
   '2025-01-03 11:01:10+00', '2025-01-03 11:01:00+00', NULL,
   'Assistant stated current city is London.', 0.00, 0.90, 'assistant',
   3004, 'new', FALSE, NULL),

  -- uncertain candidate-like event kept in same table (is_uncertain=true)
  (5008, 4001, 'residence', 'global',
   'singleton_state', 4002, NULL,
   '2025-02-01 08:00:00+00', '2025-01-31 08:00:00+00', NULL,
   'Low-confidence message hinted NYC short trip; not trusted as residence.', 0.00, 0.31, 'tool',
   3001, 'uncertain', TRUE, NULL)
ON CONFLICT (event_id) DO NOTHING;

-- 6) Optional relation_candidates example
INSERT INTO relation_candidates (
  candidate_id, subject_id, relation_family, scope_key,
  object_entity_id, value_json, extracted_valid_from,
  context_text, confidence, provenance_chunk_id, reason
)
VALUES
  (6001, 4001, 'favorite_color', 'global', NULL,
   '{"value":"blue"}'::jsonb, '2025-02-01 08:00:00+00',
   'Weak mention maybe blue.', 0.28, 3001,
   'insufficient evidence')
ON CONFLICT (candidate_id) DO NOTHING;

COMMIT;

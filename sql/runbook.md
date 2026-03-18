# Runbook (MVP Local Verification)

## 1) 初始化数据库

```bash
createdb tiny_memory
psql -d tiny_memory -f schema.sql
psql -d tiny_memory -f seed.sql
```

如果你没有 `createdb` 权限，可以直接指定现有库名执行后两条。

## 2) 快速验证（不依赖 embedding）

### 2.1 当前状态（Knowledge Update）

问题：Alice 现在住哪？

```sql
SELECT re.event_id, e.canonical_name AS city, re.valid_from, re.context_text
FROM relation_events re
JOIN entities e ON e.entity_id = re.object_entity_id
WHERE re.subject_id = 4001
  AND re.relation_family = 'residence'
  AND re.scope_key = 'global'
  AND re.is_uncertain = FALSE
  AND re.valid_from <= NOW()
  AND (re.valid_to IS NULL OR re.valid_to > NOW())
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;
```

预期：`London`（event_id `5003`）。

### 2.2 历史时点（Temporal / AS OF）

问题：Alice 在 2023-06-01 住哪？

```sql
SELECT re.event_id, e.canonical_name AS city, re.valid_from
FROM relation_events re
JOIN entities e ON e.entity_id = re.object_entity_id
WHERE re.subject_id = 4001
  AND re.relation_family = 'residence'
  AND re.scope_key = 'global'
  AND re.is_uncertain = FALSE
  AND re.valid_from <= '2023-06-01 00:00:00+00'
  AND (re.valid_to IS NULL OR re.valid_to > '2023-06-01 00:00:00+00')
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;
```

预期：`New York`（event_id `5001`）。

### 2.3 演化轨迹（How changed）

```sql
SELECT event_id, relation_family, scope_key, object_entity_id, valid_from,
       supersedes_event_id, conflict_class, context_text
FROM relation_events
WHERE subject_id = 4001
  AND relation_family = 'residence'
  AND scope_key = 'global'
  AND is_uncertain = FALSE
ORDER BY valid_from ASC, commit_time ASC;
```

预期：先 `5001(New York)`，后 `5003(London, supersedes=5001)`。

### 2.4 变更原因链（supersede chain）

```sql
WITH RECURSIVE chain AS (
  SELECT event_id, supersedes_event_id, context_text, 1 AS depth
  FROM relation_events
  WHERE event_id = 5003
  UNION ALL
  SELECT re.event_id, re.supersedes_event_id, re.context_text, c.depth + 1
  FROM chain c
  JOIN relation_events re ON re.event_id = c.supersedes_event_id
)
SELECT * FROM chain ORDER BY depth ASC;
```

预期：看到 London 事件及其上一个 New York 事件。

### 2.5 2-hop 关系扩展（模拟图检索）

从 Alice(4001) 向外扩展 2 跳：

```sql
WITH RECURSIVE path AS (
  SELECT event_id, subject_id, object_entity_id, relation_family, context_text,
         1 AS depth, ARRAY[subject_id, object_entity_id] AS visited
  FROM relation_events
  WHERE subject_id = 4001
    AND is_uncertain = FALSE

  UNION ALL

  SELECT re2.event_id, re2.subject_id, re2.object_entity_id, re2.relation_family,
         re2.context_text, p.depth + 1, p.visited || re2.object_entity_id
  FROM path p
  JOIN relation_events re2 ON re2.subject_id = p.object_entity_id
  WHERE p.depth < 2
    AND re2.is_uncertain = FALSE
    AND re2.object_entity_id IS NOT NULL
    AND NOT re2.object_entity_id = ANY(p.visited)
)
SELECT * FROM path ORDER BY depth, event_id;
```

说明：seed 数据里二跳路径较少，主要用于验证 CTE 和索引通路。

### 2.6 Abstention 辅助判定（冲突统计）

```sql
WITH latest AS (
  SELECT object_entity_id, value_json, valid_from, confidence
  FROM relation_events
  WHERE subject_id = 4001
    AND relation_family = 'residence'
    AND scope_key = 'global'
    AND is_uncertain = FALSE
  ORDER BY valid_from DESC, commit_time DESC, confidence DESC
  LIMIT 3
)
SELECT COUNT(*) AS candidate_count,
       COUNT(DISTINCT COALESCE(object_entity_id::TEXT, value_json::TEXT)) AS distinct_values
FROM latest;
```

如果你把 `is_uncertain=TRUE` 的记录也纳入，会观察到冲突值增多，可触发 abstain 逻辑。

## 3) 用 queries.sql 模板

`queries.sql` 里是参数化模板（`:param`），应用代码里改成驱动占位符即可。

- Python psycopg：`$1,$2...` 或命名参数
- Go pgx：`$1,$2...`
- Node pg：`$1,$2...`

## 4) 关于 embedding 查询

当前 `seed.sql` 没写 `chunk_embeddings`，所以 `queries.sql` 的第 7 条（hybrid retrieval）不会直接跑通。

原因：`schema.sql` 固定了 `VECTOR(1536)`，手写 1536 维样例向量不适合做最小演示。

建议：
1. 先跑通关系检索链路（本 runbook 已覆盖）
2. 再用真实 embedding 模型批量写入 `chunk_embeddings`
3. 再启用 hybrid 检索模板

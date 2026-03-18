# Agent Memory Layer v1 设计（PostgreSQL + pgvector）

> 目标：先做指标导向（LongMemEval-s 风格），不是上线优先。  
> 技术约束：不使用图数据库；只用 PostgreSQL 表结构来表达“图关系”。

## 1. 给不懂图数据库同学的最短解释

- “图”可以理解成：
  - 点（Node）= 实体（用户、城市、公司、技术）
  - 线（Edge）= 关系（住在、喜欢、曾任职、导致）
- 我们不需要 Neo4j。只要在 PostgreSQL 里存：
  - 一张 `entities`（点）
  - 一张 `relation_events`（线的历史版本）
- 关键原则：**关系只新增，不覆盖（append-only）**。

这样做后，系统既能回答“现在是什么”，也能回答“过去是什么、为什么变化”。

---

## 2. 关系槽位（Slot）定义

槽位是“同一类可更新事实”的位置。一个槽位里有多个版本事件。

### 2.1 槽位键

定义：

`slot_key = (subject_id, relation_family, scope_key)`

- `subject_id`：事实主体（通常是 user）
- `relation_family`：关系归一化类别（如 `residence`、`employer`、`preference_frontend`）
- `scope_key`：控制“覆盖还是并存”

### 2.2 scope_key 规则

- 单值状态（会更新覆盖）：`scope_key='global'`
  - 例：当前居住地、当前公司
- 多值并存：`scope_key=object_id` 或标准化值
  - 例：会说的语言、掌握技能
- 偏好：`scope_key=偏好域`
  - 例：`frontend_framework`、`db_engine`
- 事件：`scope_key=事件类型或事件ID`
  - 例：某次旅行、某次会议

### 2.3 关系类型（决定更新策略）

- `singleton_state`：单值状态，后值通常 supersede 前值
- `multi_value_state`：多值并存，不 supersede
- `preference_state`：偏好/厌恶，可反转
- `episodic_event`：事件型，默认新增
- `assistant_assertion`：助手历史陈述（用于 assistant recall）

---

## 3. 冲突判定规则（写入时）

写入新关系事件时，只和同 `slot_key` 的历史做比较。

### 3.1 冲突分类

- `duplicate`：同义重复（同对象、同时间、同语义）
- `supersede`：互斥且更新（新状态替代旧状态）
- `coexist`：不互斥，可并存
- `correction`：明确纠错（“不是A，是B”）
- `uncertain`：证据不足（不进主事实链）

### 3.2 判定优先级（固定）

1. 显式纠错信号（不是/改成/更新为）
2. 明确时间新旧（`valid_from`）
3. 关系基数规则（单值还是多值）
4. 语义相似度与置信度

### 3.3 动作语义

- `duplicate`：不新增主事件（可做出现计数）
- `supersede`：新增事件，写 `supersedes_event_id=旧事件id`
- `coexist`：新增事件，不 supersede
- `correction`：新增更正事件，supersede 被更正事件
- `uncertain`：写候选区（低置信），默认不参与回答

### 3.4 时间判定硬规则

- 优先使用语义时间 `valid_from`
- 缺失时退化到 `commit_time`
- 时间相同且值冲突：取更高 `confidence`
- 若仍无法区分：进入 abstain 条件（不强答）

---

## 4. SQL 级查询语义（核心）

下面是“语义模板”，不是最终 DDL。

### 4.1 当前状态查询（Knowledge Update）

问题形态：
- “我现在住哪里？”
- “我目前用什么技术栈？”

语义：
- 在目标 `slot_key` 中，取“当前有效 + 最新 + 高置信”的事件。

```sql
-- 输入: :subject_id, :relation_family, :scope_key
SELECT *
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.valid_from <= NOW()
  AND (re.valid_to IS NULL OR re.valid_to > NOW())
  AND re.is_uncertain = FALSE
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;
```

### 4.2 时点查询（Temporal Reasoning, AS OF）

问题形态：
- “我 2023 年住哪里？”

语义：
- 按 `AS OF t` 查当时有效状态。

```sql
-- 输入: :as_of_time
SELECT *
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.valid_from <= :as_of_time
  AND (re.valid_to IS NULL OR re.valid_to > :as_of_time)
  AND re.is_uncertain = FALSE
ORDER BY re.valid_from DESC, re.commit_time DESC, re.confidence DESC
LIMIT 1;
```

### 4.3 演化轨迹查询（How it changed）

问题形态：
- “我为什么从 A 变成 B？”

语义：
- 返回同槽位完整时间线。

```sql
SELECT re.event_id, re.valid_from, re.valid_to,
       re.object_entity_id, re.value_json,
       re.context_text, re.supersedes_event_id,
       re.provenance_chunk_id
FROM relation_events re
WHERE re.subject_id = :subject_id
  AND re.relation_family = :relation_family
  AND re.scope_key = :scope_key
  AND re.is_uncertain = FALSE
ORDER BY re.valid_from ASC, re.commit_time ASC;
```

### 4.4 2-hop 关系扩展（模拟图检索）

问题形态：
- “这个项目为什么延期？”（需要跨实体关系）

语义：
- 从起始实体向外扩展 1~2 跳，拼接路径上下文。

```sql
WITH RECURSIVE path AS (
  SELECT
    re.event_id,
    re.subject_id,
    re.object_entity_id,
    re.relation_family,
    re.context_text,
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
    p.depth + 1,
    p.visited || re2.object_entity_id
  FROM path p
  JOIN relation_events re2
    ON re2.subject_id = p.object_entity_id
  WHERE p.depth < 2
    AND re2.is_uncertain = FALSE
    AND NOT re2.object_entity_id = ANY(p.visited)
)
SELECT * FROM path;
```

### 4.5 Abstention 判定语义

语义：以下任一成立则输出 “I don’t know”

- `top1_score < tau`
- `top1_score - top2_score < margin` 且两者为互斥答案
- 命中记录全部是 `uncertain`
- 仅有历史无当前态，但问题要求“current”

---

## 5. Hybrid 检索语义（向量 + 稀疏 + 关系）

先召回，再重排，再组装。

### 5.1 召回评分

`S = a * sim(q, v_content) + b * sim(q, v_latent) + c * bm25(q, sparse_text)`

- `v_content`：原文本向量（字面语义）
- `v_latent`：增强文本向量（补足隐含语义）
- `bm25`：关键词兜底（ID、专有词）

### 5.2 图扩展来源

- 直接从 query 抽实体 -> 实体检索
- 从 topK chunks 的 `chunk_entities` 扩展 1~2 hop

### 5.3 最终上下文组成

- 高分 chunk（文本证据）
- 与 chunk 相关的路径（关系证据）
- 每条证据都保留时间与来源（用于解释和判定）

---

## 6. 面向 LongMemEval-s 的行为开关

- `single-session`：提高 chunk 召回权重
- `preference`：偏好槽位聚合 + `v_latent` 权重上调
- `knowledge update`：强制 current-state 查询
- `temporal reasoning`：强制 AS-OF 查询
- `multi-session`：启用 2-hop 扩展
- `abstention`：阈值严格（宁缺勿错）

---

## 7. 推荐学习链接（按你当前阶段）

### 7.1 先理解 PostgreSQL 就够了

- PostgreSQL `WITH RECURSIVE`（图遍历核心）  
  https://www.postgresql.org/docs/current/queries-with.html
- PostgreSQL Full-Text Search（BM25 替代路径可从这入手）  
  https://www.postgresql.org/docs/current/textsearch.html
- pgvector 官方仓库（向量索引与查询）  
  https://github.com/pgvector/pgvector

### 7.2 记忆系统与评测背景

- LongMemEval 论文（任务定义）  
  https://arxiv.org/abs/2410.10813
- Lost in the Middle（长上下文退化）  
  https://arxiv.org/abs/2307.03172
- RAG 基础论文  
  https://arxiv.org/abs/2005.11401
- GraphRAG（图增强检索思路）  
  https://arxiv.org/abs/2404.16130
- Zep Temporal KG（和你目标最接近的公开架构之一）  
  https://arxiv.org/abs/2501.13956

---

## 8. v1 冻结建议（先不变）

- 只做 append-only，不做物理更新
- 图扩展深度固定 2
- 冲突判定遵循固定优先级，不做复杂策略学习
- 时间语义先 `valid_from`，缺失再降级 `commit_time`
- 冲突无法区分就 abstain

这套规则先跑通评测，再考虑性能与工程化重构（Rust/Go）。

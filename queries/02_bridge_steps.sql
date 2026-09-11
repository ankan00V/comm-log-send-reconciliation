-- ============================================================================
-- 02_bridge_steps.sql — the reconciliation bridge, one step at a time.
-- Run:  sqlite3 data/comm_log.db < queries/02_bridge_steps.sql
-- Numbers and step numbering match the bridge table in README.md exactly
-- (steps 0-6). Step 5 is a genuine wrong turn kept deliberately.
-- ============================================================================

.headers on
.mode column

-- [STEP 0] Naive: count everything. The "most obvious query" — no filters.
--          Expect: 30
SELECT 0 AS step, 'naive: COUNT(*) on communication_log' AS description,
       COUNT(*) AS result
FROM communication_log;

-- [STEP 1] Restrict to the stated scope: merchant 501, October 2026, type '2'.
--          Verified rather than assumed: it drops 0 rows here.
--          Expect: 30
SELECT 1 AS step, 'restrict to merchant 501 / Oct-2026 / type Campaign' AS description,
       COUNT(*) AS result
FROM communication_log l
WHERE l.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01';

-- [STEP 2] Require the campaign to be reportable: creation workflow finalized
--          AND processing_status = 'processed'. Drops campaign 9004
--          (approval_awaiting): sends under ids 14..17 (C11..C14).
--          Expect: 26
SELECT 2 AS step, 'drop sends under non-finalized campaigns (9004: approval_awaiting)' AS description,
       COUNT(*) AS result
FROM communication_log l
JOIN campaign c ON c.id = l.communication_id
WHERE l.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
  AND c.creation_status IN ('approved','aborted','resumed','stopped')
  AND c.processing_status = 'processed';

-- [STEP 3] Keep only delivered attempts (delivery_status = 900). Drops the
--          four soft failures (ids 2, 4, 5, 25): C2@9001, C3@9001, C3@9002,
--          D1@9201 — each later succeeded by a delivered retry in its chain.
--          Expect: 22
SELECT 3 AS step, 'keep only delivered (900) attempts' AS description,
       COUNT(*) AS result
FROM communication_log l
JOIN campaign c ON c.id = l.communication_id
WHERE l.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
  AND c.creation_status IN ('approved','aborted','resumed','stopped')
  AND c.processing_status = 'processed'
  AND l.delivery_status = 900;

-- [STEP 4] Collapse each retry chain (campaign + everything chained off it
--          via parent_id) to ONE send per customer per underlying
--          communication — scoped to TRUE families only; standalone rows
--          still count individually here. In THIS dataset the dedupe removes
--          0 rows (no customer was delivered twice within one family), but
--          the scoping decision is what step 5 gets wrong.
--          Expect: 22
WITH RECURSIVE root_walk(node_id, root_id, depth) AS (
    SELECT id, id, 0 FROM campaign
    UNION ALL
    SELECT rw.node_id, c.parent_id, rw.depth + 1
    FROM root_walk rw JOIN campaign c ON c.id = rw.root_id
    WHERE c.parent_id IS NOT NULL AND rw.depth < 16
),
root_map AS (
    SELECT DISTINCT rw.node_id, rw.root_id
    FROM root_walk rw JOIN campaign rc ON rc.id = rw.root_id
    WHERE rc.parent_id IS NULL
),
family AS (
    SELECT root_id, COUNT(*) AS family_size FROM root_map GROUP BY root_id
)
SELECT 4 AS step, 'collapse retry families (families only): one send per customer' AS description,
       (SELECT COUNT(*) FROM (
            SELECT rm.root_id, l.customer_id
            FROM communication_log l
            JOIN campaign c ON c.id = l.communication_id
            JOIN root_map rm ON rm.node_id = l.communication_id
            JOIN family f ON f.root_id = rm.root_id
            WHERE l.merchant_id = 501
              AND l.communication_type = '2'
              AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
              AND l.delivery_status = 900
              AND c.creation_status IN ('approved','aborted','resumed','stopped')
              AND c.processing_status = 'processed'
              AND f.family_size > 1
            GROUP BY rm.root_id, l.customer_id
        ))
     + (SELECT COUNT(*)
        FROM communication_log l
        JOIN campaign c ON c.id = l.communication_id
        JOIN root_map rm ON rm.node_id = l.communication_id
        JOIN family f ON f.root_id = rm.root_id
        WHERE l.merchant_id = 501
          AND l.communication_type = '2'
          AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
          AND l.delivery_status = 900
          AND c.creation_status IN ('approved','aborted','resumed','stopped')
          AND c.processing_status = 'processed'
          AND f.family_size = 1) AS result;

-- [STEP 5] WRONG TURN (kept deliberately): wondering whether repeat sends by
--          the same customer should ALWAYS dedupe, the collapse is
--          over-generalized to STANDALONE campaigns too. It merges C20's two
--          independent sends on 9101 (ids 18 & 19) into one -> lands 1 short.
--          The dictionary is explicit: a campaign with no retry chain is a
--          standalone communication — every send is its own event.
--          Expect: 21 (NOT the answer — see step 6)
WITH RECURSIVE root_walk(node_id, root_id, depth) AS (
    SELECT id, id, 0 FROM campaign
    UNION ALL
    SELECT rw.node_id, c.parent_id, rw.depth + 1
    FROM root_walk rw JOIN campaign c ON c.id = rw.root_id
    WHERE c.parent_id IS NOT NULL AND rw.depth < 16
),
root_map AS (
    SELECT DISTINCT rw.node_id, rw.root_id
    FROM root_walk rw JOIN campaign rc ON rc.id = rw.root_id
    WHERE rc.parent_id IS NULL
),
family AS (
    SELECT root_id, COUNT(*) AS family_size FROM root_map GROUP BY root_id
)
SELECT 5 AS step,
       'WRONG TURN: dedupe (chain-root, customer) for ALL campaigns incl. standalone' AS description,
       COUNT(*) AS result
FROM (
    SELECT rm.root_id, l.customer_id
    FROM communication_log l
    JOIN campaign c ON c.id = l.communication_id
    JOIN root_map rm ON rm.node_id = l.communication_id
    JOIN family f ON f.root_id = rm.root_id
    WHERE l.merchant_id = 501
      AND l.communication_type = '2'
      AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
      AND l.delivery_status = 900
      AND c.creation_status IN ('approved','aborted','resumed','stopped')
      AND c.processing_status = 'processed'
    GROUP BY rm.root_id, l.customer_id
);

-- [STEP 6] CORRECT RULE: collapse only TRUE retry families (family_size > 1);
--          standalone sends each count individually.
--          Cart Recovery family 9001->9002->9003: 10 customers reached.
--          Wave 2 family 9201->9202:              5 customers reached.
--          Standalone 9101:                       7 delivered sends
--                                                 (C20 twice, on purpose).
--          Expect: 22 = FINAL
WITH RECURSIVE root_walk(node_id, root_id, depth) AS (
    SELECT id, id, 0 FROM campaign
    UNION ALL
    SELECT rw.node_id, c.parent_id, rw.depth + 1
    FROM root_walk rw JOIN campaign c ON c.id = rw.root_id
    WHERE c.parent_id IS NOT NULL AND rw.depth < 16
),
root_map AS (
    SELECT DISTINCT rw.node_id, rw.root_id
    FROM root_walk rw JOIN campaign rc ON rc.id = rw.root_id
    WHERE rc.parent_id IS NULL
),
family AS (
    SELECT root_id, COUNT(*) AS family_size FROM root_map GROUP BY root_id
),
scoped_delivered AS (
    SELECT l.id, l.customer_id, rm.root_id, f.family_size
    FROM communication_log l
    JOIN campaign c ON c.id = l.communication_id
    JOIN root_map rm ON rm.node_id = l.communication_id
    JOIN family f ON f.root_id = rm.root_id
    WHERE l.merchant_id = 501
      AND l.communication_type = '2'
      AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
      AND l.delivery_status = 900
      AND c.creation_status IN ('approved','aborted','resumed','stopped')
      AND c.processing_status = 'processed'
)
SELECT 6 AS step,
       'collapse only true retry families; standalone sends each count' AS description,
       (SELECT COUNT(*) FROM (SELECT root_id, customer_id FROM scoped_delivered
                              WHERE family_size > 1 GROUP BY root_id, customer_id))
     + (SELECT COUNT(*) FROM scoped_delivered WHERE family_size = 1) AS result;

-- ============================================================================
-- 03_target_base.sql — final answer as ONE self-contained query.
-- Run:  sqlite3 data/comm_log.db < queries/03_target_base.sql
--
-- target_base (merchant 501, Diwali campaigns, Oct 2026) = qualifying sends:
--   * sends scoped to merchant 501 / October 2026 / communication_type '2',
--   * under reportable campaigns (creation workflow finalized AND processed),
--   * delivered (delivery_status = 900),
--   * counted per UNDERLYING COMMUNICATION: a retry family (campaign plus
--     everything chained off it via parent_id) counts each customer once,
--     while a standalone campaign (no parent, no children) counts every
--     delivered send as its own event — even the same customer twice.
--
-- Expected result: 22.
-- Tweak @month_start / @month_end to reuse for any other period.
-- ============================================================================

.headers on
.mode column

WITH RECURSIVE
-- Walk every campaign up to the root of its parent_id chain.
root_walk(node_id, root_id, depth) AS (
    SELECT id, id, 0 FROM campaign
    UNION ALL
    SELECT rw.node_id, c.parent_id, rw.depth + 1
    FROM root_walk rw JOIN campaign c ON c.id = rw.root_id
    WHERE c.parent_id IS NOT NULL AND rw.depth < 16   -- defensive cycle cap
),
root_map AS (
    -- (node campaign -> family root); a root IS its own root.
    SELECT DISTINCT rw.node_id, rw.root_id
    FROM root_walk rw JOIN campaign rc ON rc.id = rw.root_id
    WHERE rc.parent_id IS NULL
),
family AS (
    SELECT root_id, COUNT(*) AS family_size FROM root_map GROUP BY root_id
),
-- In-scope, reportable, delivered send attempts.
scoped_delivered AS (
    SELECT l.id, l.customer_id, rm.root_id, f.family_size
    FROM communication_log l
    JOIN campaign c ON c.id = l.communication_id
    JOIN root_map rm ON rm.node_id = l.communication_id
    JOIN family f ON f.root_id = rm.root_id
    WHERE l.merchant_id        = 501
      AND l.communication_type = '2'
      AND l.sent_time         >= '2026-10-01'
      AND l.sent_time          < '2026-11-01'
      AND l.delivery_status    = 900
      AND c.creation_status IN ('approved', 'aborted', 'resumed', 'stopped')
      AND c.processing_status  = 'processed'
),
-- The qualifying send, per underlying communication:
--   retry family -> one row per (root, customer);
--   standalone   -> one row per delivered send.
qualifying_send AS (
    SELECT root_id, customer_id FROM scoped_delivered WHERE family_size > 1
    GROUP BY root_id, customer_id
    UNION ALL
    SELECT root_id, customer_id FROM scoped_delivered WHERE family_size = 1
)
SELECT 'target_base' AS metric, COUNT(*) AS value FROM qualifying_send;

-- ---- Supporting detail (what each qualifying send is) ----------------------
WITH RECURSIVE
root_walk(node_id, root_id, depth) AS (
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
    SELECT l.id, l.customer_id, l.sent_time, rm.root_id, f.family_size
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
SELECT sd.root_id AS root_campaign, rc.name AS root_name,
       CASE WHEN sd.family_size > 1 THEN 'retry family' ELSE 'standalone' END AS comm_kind,
       sd.customer_id,
       COUNT(*) AS delivered_sends,
       CASE WHEN sd.family_size > 1 THEN 1 ELSE COUNT(*) END AS counts_as
FROM scoped_delivered sd
JOIN campaign rc ON rc.id = sd.root_id
GROUP BY sd.root_id, rc.name, comm_kind, sd.customer_id
ORDER BY sd.root_id, sd.customer_id;

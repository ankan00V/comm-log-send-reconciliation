-- ============================================================================
-- 04_verify_ground_truth.sql — independent cross-check.
-- Run:  sqlite3 data/comm_log.db < queries/04_verify_ground_truth.sql
--
-- Deliberately does NOT reuse the qualifying_send logic from 03. It derives
-- the final number as a naive-minus-adjustments identity over row counts:
--
--   final = naive_total
--         - sends under campaigns failing the reportability gate
--         - failed (1100) sends under reportable campaigns
--         - duplicate delivered sends inside one retry family
--
-- Note the family-dedupe term is 0 HERE: no customer was delivered twice
-- within one family (C3 failed at 9001 and 9002, so only C3@9003 is
-- delivered). The collapse rule still matters — see bridge step 4, where
-- applying it to STANDALONE campaigns wrongly produced 21.
--
-- Expected row: 30 | 4 | 4 | 0 | 22 | PASS
-- ============================================================================

.headers on
.mode column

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
delivered_reportable AS (
    SELECT l.id, l.customer_id, rm.root_id, f.family_size
    FROM communication_log l
    JOIN campaign c ON c.id = l.communication_id
    JOIN root_map rm ON rm.node_id = l.communication_id
    JOIN family f ON f.root_id = rm.root_id
    WHERE c.creation_status IN ('approved','aborted','resumed','stopped')
      AND c.processing_status = 'processed'
      AND l.delivery_status = 900
),
components AS (
    SELECT
        (SELECT COUNT(*) FROM communication_log) AS naive_total,

        (SELECT COUNT(*)
         FROM communication_log l
         JOIN campaign c ON c.id = l.communication_id
         WHERE NOT (c.creation_status IN ('approved','aborted','resumed','stopped')
                    AND c.processing_status = 'processed')) AS ineligible_sends,

        (SELECT COUNT(*)
         FROM communication_log l
         JOIN campaign c ON c.id = l.communication_id
         WHERE c.creation_status IN ('approved','aborted','resumed','stopped')
           AND c.processing_status = 'processed'
           AND l.delivery_status <> 900) AS failed_sends,

        (SELECT COUNT(*) - COUNT(DISTINCT root_id || '|' || customer_id)
         FROM delivered_reportable WHERE family_size > 1) AS family_dedupe_removed
)
SELECT naive_total,
       ineligible_sends,
       failed_sends,
       family_dedupe_removed,
       naive_total - ineligible_sends - failed_sends - family_dedupe_removed
           AS final_target_base,
       CASE WHEN naive_total - ineligible_sends - failed_sends - family_dedupe_removed = 22
            THEN 'PASS' ELSE 'FAIL' END AS ground_truth_check
FROM components;

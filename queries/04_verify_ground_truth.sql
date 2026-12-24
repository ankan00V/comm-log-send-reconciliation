# Copyright (c) 2026 Ankan Ghosh
# All rights reserved.

-- ============================================================================
-- 04_verify_ground_truth.sql — independent cross-check + sensitivity check.
-- Run:  sqlite3 data/comm_log.db < queries/04_verify_ground_truth.sql
--
-- Part 1 re-derives 22 WITHOUT reusing 03's logic: it walks the chain
-- bottom-up (03 walks top-down) and marks each send qualifying with a window
-- function (first attempt per family+customer, or any standalone send),
-- then checks the naive-minus-adjustments identity:
--
--   final = naive_total
--         - sends under non-reportable campaigns        (9004)
--         - repeat attempts inside one retry family     (C2, C3 x2, D1)
--
-- Part 2 asks: does the answer depend on how failed (1100) sends are treated?
--
-- Expected: Part 1 -> 30 | 4 | 4 | 1 | 22 | PASS
--           Part 2 -> 22 | 22 | 22
-- ============================================================================

.headers on
.mode column

-- ---- Part 1: independent derivation + arithmetic identity ------------------
WITH RECURSIVE
up(node_id, cur_id) AS (                       -- bottom-up: node -> ancestors
    SELECT id, id FROM campaign
    UNION ALL
    SELECT up.node_id, c.parent_id
    FROM up JOIN campaign c ON c.id = up.cur_id
    WHERE c.parent_id IS NOT NULL
),
root_of AS (
    SELECT up.node_id, up.cur_id AS root_id
    FROM up JOIN campaign c ON c.id = up.cur_id
    WHERE c.parent_id IS NULL
),
has_child AS (
    SELECT DISTINCT parent_id AS id FROM campaign WHERE parent_id IS NOT NULL
),
send AS (
    SELECT l.id, l.customer_id, r.root_id,
           CASE WHEN c.creation_status IN ('approved','aborted','resumed','stopped')
                 AND c.processing_status = 'processed' THEN 1 ELSE 0 END AS reportable,
           -- standalone = no parent AND nobody points at it
           CASE WHEN c.parent_id IS NULL AND hc.id IS NULL THEN 1 ELSE 0 END AS standalone
    FROM communication_log l
    JOIN campaign c ON c.id = l.communication_id
    JOIN root_of  r ON r.node_id = l.communication_id
    LEFT JOIN has_child hc ON hc.id = l.communication_id
    WHERE l.merchant_id = 501 AND l.communication_type = '2'
      AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
      AND c.name LIKE '%Diwali%'
),
ranked AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY root_id, customer_id ORDER BY id) AS attempt_no
    FROM send WHERE reportable = 1
),
components AS (
    SELECT
        (SELECT COUNT(*) FROM communication_log)                          AS naive_total,
        (SELECT COUNT(*) FROM send WHERE reportable = 0)                  AS non_reportable,
        (SELECT COUNT(*) FROM ranked WHERE standalone = 0 AND attempt_no > 1) AS retry_repeats,
        (SELECT COUNT(*) FROM ranked WHERE standalone = 1 AND attempt_no > 1) AS standalone_repeats_kept,
        (SELECT COUNT(*) FROM ranked WHERE standalone = 1 OR attempt_no = 1)  AS derived_target_base
)
SELECT naive_total, non_reportable, retry_repeats, standalone_repeats_kept,
       derived_target_base,
       CASE WHEN naive_total - non_reportable - retry_repeats = 22
             AND derived_target_base = 22
            THEN 'PASS' ELSE 'FAIL' END AS ground_truth_check
FROM components;

-- ---- Part 2: sensitivity to the treatment of failed (1100) sends -----------
--   as_shipped            : 03's rule, delivery_status ignored.
--   require_delivery      : a family customer counts only if SOME attempt in
--                           the chain was delivered; a standalone send counts
--                           only if delivered. ("reached" read literally.)
--   delivered_filter_only : drop 1100 rows and do NO chain dedupe. Lands on
--                           22 only by coincidence — every failure here was
--                           followed by exactly one delivered retry. It would
--                           over-count if a customer were delivered twice in a
--                           chain, so it is not a substitute for the collapse.
WITH RECURSIVE
family(campaign_id, root_id) AS (
    SELECT id, id FROM campaign WHERE parent_id IS NULL
    UNION ALL
    SELECT c.id, f.root_id FROM campaign c JOIN family f ON c.parent_id = f.campaign_id
),
root_kind AS (
    SELECT root_id, CASE WHEN COUNT(*) > 1 THEN 'retry family' ELSE 'standalone' END AS kind
    FROM family GROUP BY root_id
),
eligible_send AS (
    SELECT l.id, l.customer_id, l.delivery_status, f.root_id, rk.kind
    FROM communication_log l
    JOIN campaign  c  ON c.id = l.communication_id
    JOIN family    f  ON f.campaign_id = l.communication_id
    JOIN root_kind rk ON rk.root_id = f.root_id
    WHERE l.merchant_id = 501 AND c.merchant_id = 501
      AND l.communication_type = '2'
      AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
      AND c.name LIKE '%Diwali%'
      AND c.creation_status IN ('approved','aborted','resumed','stopped')
      AND c.processing_status = 'processed'
)
SELECT
    (SELECT COUNT(*) FROM (SELECT DISTINCT root_id, customer_id FROM eligible_send
                           WHERE kind = 'retry family'))
  + (SELECT COUNT(*) FROM eligible_send WHERE kind = 'standalone')     AS as_shipped,
    (SELECT COUNT(*) FROM (SELECT root_id, customer_id FROM eligible_send
                           WHERE kind = 'retry family'
                           GROUP BY root_id, customer_id
                           HAVING MAX(delivery_status = 900) = 1))
  + (SELECT COUNT(*) FROM eligible_send
     WHERE kind = 'standalone' AND delivery_status = 900)              AS require_delivery,
    (SELECT COUNT(*) FROM eligible_send WHERE delivery_status = 900)   AS delivered_filter_only;

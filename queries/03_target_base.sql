# Copyright (c) 2026 Ankan Ghosh
# All rights reserved.

-- ============================================================================
-- 03_target_base.sql — final answer as ONE self-contained query.
-- Run:  sqlite3 data/comm_log.db < queries/03_target_base.sql
--
-- target_base (merchant 501, Diwali campaigns, Oct 2026) = qualifying sends:
--   * sends scoped to merchant 501 / October 2026 / communication_type '2' /
--     Diwali campaigns,
--   * under reportable campaigns (creation workflow finalized AND processed),
--     judged per campaign — a child retry does not inherit its root's status,
--   * counted per UNDERLYING COMMUNICATION: a retry family (a root campaign
--     plus everything chained off it via parent_id) counts each customer
--     once, however many attempts it took; a standalone campaign (no parent,
--     no children) counts every send as its own event — even the same
--     customer twice.
--
-- delivery_status is deliberately NOT a filter: the metric's unit is
-- "customer per underlying communication", and the standalone rule counts
-- every send. Requiring a delivered attempt also gives 22 on this data —
-- see the sensitivity check in 04_verify_ground_truth.sql.
--
-- Expected result: 22.
-- ============================================================================

.headers on
.mode column

WITH RECURSIVE
-- Top-down walk: every campaign mapped to the root of its retry chain.
family(campaign_id, root_id) AS (
    SELECT id, id FROM campaign WHERE parent_id IS NULL
    UNION ALL
    SELECT c.id, f.root_id
    FROM campaign c JOIN family f ON c.parent_id = f.campaign_id
),
-- A root with no campaign chained off it is a standalone communication.
root_kind AS (
    SELECT root_id,
           CASE WHEN COUNT(*) > 1 THEN 'retry family' ELSE 'standalone' END AS kind
    FROM family GROUP BY root_id
),
-- In-scope sends under reportable campaigns.
eligible_send AS (
    SELECT l.id, l.customer_id, f.root_id, rk.kind
    FROM communication_log l
    JOIN campaign  c  ON c.id = l.communication_id
    JOIN family    f  ON f.campaign_id = l.communication_id
    JOIN root_kind rk ON rk.root_id = f.root_id
    WHERE l.merchant_id        = 501
      AND c.merchant_id        = 501
      AND l.communication_type = '2'
      AND l.sent_time         >= '2026-10-01'
      AND l.sent_time          < '2026-11-01'
      AND c.name            LIKE '%Diwali%'
      AND c.creation_status   IN ('approved', 'aborted', 'resumed', 'stopped')
      AND c.processing_status  = 'processed'
),
-- One row per qualifying send.
qualifying_send AS (
    SELECT DISTINCT root_id, customer_id, NULL AS send_id   -- retry family
    FROM eligible_send WHERE kind = 'retry family'
    UNION ALL
    SELECT root_id, customer_id, id                          -- standalone
    FROM eligible_send WHERE kind = 'standalone'
)
SELECT 'target_base' AS metric, COUNT(*) AS value FROM qualifying_send;

-- ---- Supporting detail: where each of the 22 comes from --------------------
WITH RECURSIVE
family(campaign_id, root_id) AS (
    SELECT id, id FROM campaign WHERE parent_id IS NULL
    UNION ALL
    SELECT c.id, f.root_id
    FROM campaign c JOIN family f ON c.parent_id = f.campaign_id
),
root_kind AS (
    SELECT root_id,
           CASE WHEN COUNT(*) > 1 THEN 'retry family' ELSE 'standalone' END AS kind
    FROM family GROUP BY root_id
),
eligible_send AS (
    SELECT l.id, l.customer_id, l.communication_id, l.delivery_status,
           f.root_id, rk.kind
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
SELECT es.root_id AS root_campaign, rc.name AS root_name, es.kind AS comm_kind,
       es.customer_id,
       COUNT(*) AS attempts,
       GROUP_CONCAT(es.communication_id || ':' || es.delivery_status, ' ') AS campaign_status_path,
       CASE WHEN es.kind = 'retry family' THEN 1 ELSE COUNT(*) END AS counts_as
FROM eligible_send es
JOIN campaign rc ON rc.id = es.root_id
GROUP BY es.root_id, rc.name, es.kind, es.customer_id
ORDER BY es.root_id, es.customer_id;

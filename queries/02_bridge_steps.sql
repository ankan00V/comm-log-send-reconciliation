# Copyright (c) 2026 Ankan Ghosh
# All rights reserved.

-- ============================================================================
-- 02_bridge_steps.sql — the reconciliation bridge, one step at a time.
-- Run:  sqlite3 data/comm_log.db < queries/02_bridge_steps.sql
-- Numbers and step numbering match the bridge table in README.md exactly
-- (steps 0-4). Step 3 is a genuine wrong turn, kept deliberately.
-- ============================================================================

.headers on
.mode column

-- [STEP 0] Naive: count everything. The "most obvious query" — no filters.
--          Expect: 30
SELECT 0 AS step, 'naive: COUNT(*) on communication_log' AS description,
       COUNT(*) AS result
FROM communication_log;

-- [STEP 1] Restrict to the stated scope: merchant 501, October 2026,
--          type '2' (Campaign), Diwali campaigns. Verified rather than
--          assumed: it drops 0 rows here.
--          Expect: 30
SELECT 1 AS step, 'scope: merchant 501 / Oct-2026 / type 2 / Diwali' AS description,
       COUNT(*) AS result
FROM communication_log l
JOIN campaign c ON c.id = l.communication_id
WHERE l.merchant_id = 501 AND c.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
  AND c.name LIKE '%Diwali%';

-- [STEP 2] Require the campaign to be reportable: creation workflow finalized
--          AND processing_status = 'processed', judged per campaign.
--          Drops campaign 9004 (approval_awaiting): log ids 14..17, C11..C14.
--          Expect: 26
SELECT 2 AS step, 'drop sends under non-reportable campaigns (9004)' AS description,
       COUNT(*) AS result
FROM communication_log l
JOIN campaign c ON c.id = l.communication_id
WHERE l.merchant_id = 501 AND c.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
  AND c.name LIKE '%Diwali%'
  AND c.creation_status IN ('approved','aborted','resumed','stopped')
  AND c.processing_status = 'processed';

-- [STEP 3] WRONG TURN (kept deliberately). 26 is still 4 above 22 and the
--          log visibly repeats customers, so the obvious fix is
--          COUNT(DISTINCT customer_id). It removes 5 rows and overshoots to
--          21: it treats two different kinds of repeat the same way (see
--          D7/D8 in 01_diagnostics.sql).
--          Expect: 21 (NOT the answer — see step 4)
SELECT 3 AS step, 'WRONG TURN: COUNT(DISTINCT customer_id)' AS description,
       COUNT(DISTINCT l.customer_id) AS result
FROM communication_log l
JOIN campaign c ON c.id = l.communication_id
WHERE l.merchant_id = 501 AND c.merchant_id = 501
  AND l.communication_type = '2'
  AND l.sent_time >= '2026-10-01' AND l.sent_time < '2026-11-01'
  AND c.name LIKE '%Diwali%'
  AND c.creation_status IN ('approved','aborted','resumed','stopped')
  AND c.processing_status = 'processed';

-- [STEP 4] CORRECT RULE: dedupe per UNDERLYING COMMUNICATION, not globally.
--          Walk parent_id to each campaign's chain root. Retry families
--          (9001->9002->9003, 9201->9202) count each customer once — this
--          removes C2's, C3's (x2) and D1's retry attempts (-4). Standalone
--          9101 keeps every send, so C20's two sends both count (+1 vs step 3).
--          10 (family 9001) + 5 (family 9201) + 7 (standalone 9101) = 22.
--          Expect: 22 = FINAL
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
    SELECT l.id, l.customer_id, f.root_id, rk.kind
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
SELECT 4 AS step,
       'dedupe per retry family; standalone sends each count' AS description,
       (SELECT COUNT(*) FROM (SELECT DISTINCT root_id, customer_id
                              FROM eligible_send WHERE kind = 'retry family'))
     + (SELECT COUNT(*) FROM eligible_send WHERE kind = 'standalone') AS result;

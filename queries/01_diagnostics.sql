# Copyright (c) 2026 Ankan Ghosh
# All rights reserved.

-- ============================================================================
-- 01_diagnostics.sql — the investigation, in the order I ran it.
-- Run:  sqlite3 data/comm_log.db < queries/01_diagnostics.sql
-- ============================================================================

.headers on
.mode column

-- [D1] How big is the data?
--      Expect: 7 campaigns, 30 send attempts.
SELECT 'campaign' AS tbl, COUNT(*) AS row_count FROM campaign
UNION ALL
SELECT 'communication_log', COUNT(*) FROM communication_log;

-- [D2] Is the data really all in scope (one merchant, October 2026, type '2')?
--      Expect: merchant 501 only; sent_time all in 2026-10; type '2' only.
SELECT MIN(merchant_id) AS min_merchant, MAX(merchant_id) AS max_merchant,
       MIN(communication_type) AS min_type, MAX(communication_type) AS max_type,
       MIN(sent_time) AS first_sent, MAX(sent_time) AS last_sent
FROM communication_log;

--      Expect: 30 rows — every log row falls inside 2026-10-01..2026-10-31,
--      so a date filter would remove nothing. Worth confirming, not assuming.
SELECT COUNT(*) AS out_of_scope_rows
FROM communication_log
WHERE merchant_id <> 501
   OR communication_type <> '2'
   OR sent_time < '2026-10-01' OR sent_time >= '2026-11-01';

-- [D3] Campaign-level state. The data dictionary defines "eligible for reporting"
--      as creation_status IN ('approved','aborted','resumed','stopped')
--      AND processing_status = 'processed'.
--      Expect: 9004 is approval_awaiting + processed → NOT eligible. 6 eligible.
SELECT id, parent_id, name, creation_status, processing_status,
       CASE WHEN creation_status IN ('approved','aborted','resumed','stopped')
             AND processing_status = 'processed'
            THEN 'eligible' ELSE 'not eligible' END AS reporting_gate
FROM campaign ORDER BY id;

-- [D4] Which campaigns actually have sends, and do any ineligible ones?
--      Expect: 9004 has 4 sends (C11..C14) despite being approval_awaiting —
--      the send pipeline ran ahead of approval bookkeeping (dictionary says
--      this can happen). Those 4 sends must not count.
SELECT l.communication_id, c.creation_status, c.processing_status,
       COUNT(*) AS send_attempts
FROM communication_log l
LEFT JOIN campaign c ON c.id = l.communication_id
GROUP BY l.communication_id, c.creation_status, c.processing_status
ORDER BY l.communication_id;

-- [D5] Retry chains: who points at whom? Depth beyond one level must be found
--      by walking parent_id transitively (9001 -> 9002 -> 9003).
--      Expect: 9002→9001, 9003→9002, 9004→9001, 9202→9201; roots 9001, 9101, 9201.
SELECT id, parent_id FROM campaign WHERE parent_id IS NOT NULL ORDER BY id;

-- [D6] Chain depth proof: recursive walk from every campaign up to its root.
--      Expect: 9003 shows depth 3 (9003→9002→9001); 9004 depth 2 (→9001).
WITH RECURSIVE chain AS (
    SELECT id AS root_id, id, parent_id, 1 AS depth FROM campaign
    UNION ALL
    SELECT ch.root_id, c.id, c.parent_id, ch.depth + 1
    FROM chain ch JOIN campaign c ON c.id = ch.parent_id
)
SELECT root_id, MAX(depth) AS chain_depth FROM chain GROUP BY root_id ORDER BY root_id;

-- [D7] Duplicate sends: same customer, same communication_id, more than once.
--      Expect: exactly one pair — C20 on 9101 (ids 18, 19), 10 days apart,
--      both delivered. 9101 is standalone (no parent, no children) → both
--      rows are genuine independent sends and BOTH count.
SELECT communication_id, customer_id, COUNT(*) AS attempts,
       GROUP_CONCAT(id) AS row_ids, MIN(sent_time) AS first_sent, MAX(sent_time) AS last_sent
FROM communication_log
GROUP BY communication_id, customer_id
HAVING COUNT(*) > 1;

-- [D8] Customers touched by more than one campaign in a chain (retry targets).
--      Expect: C2 (9001→9002), C3 (9001→9002→9003), D1 (9201→9202).
--      Each chain must collapse to ONE counted send per customer.
--      D7 + D8 together explain the step-3 overshoot: of the 5 rows that
--      COUNT(DISTINCT customer_id) removes, 4 are retries (D8, correctly
--      removed) and 1 is C20's standalone repeat (D7, wrongly removed).
SELECT customer_id, GROUP_CONCAT(communication_id) AS campaigns_tried,
       COUNT(*) AS attempts
FROM communication_log
WHERE communication_id IN (9001, 9002, 9003, 9201, 9202)
GROUP BY customer_id
HAVING COUNT(DISTINCT communication_id) > 1
ORDER BY customer_id;

-- [D9] Where are the failed (1100) rows, and what happened next?
--      Expect: 4 rows (ids 2, 4, 5, 25) — C2@9001, C3@9001, C3@9002, D1@9201.
--      Every one is the SAME retry-family customer as a later attempt, so the
--      4 failures are exactly the 4 retry repeats the chain collapse removes.
--      That overlap is why "filter to delivered" also happens to give 22 here
--      (checked explicitly in 04_verify_ground_truth.sql, part 2).
SELECT l.id, l.communication_id, l.customer_id, l.delivery_status,
       (SELECT GROUP_CONCAT(n.communication_id || ':' || n.delivery_status, ' ')
        FROM communication_log n
        WHERE n.customer_id = l.customer_id AND n.id > l.id) AS later_attempts
FROM communication_log l
WHERE l.delivery_status = 1100
ORDER BY l.id;

-- [D10] Timing and billing columns — anything hiding there?
--      Expect: sent_time = scheduled_time on every row; credit_used = 1 on
--      every row (30 credits billed, incl. the 4 failures and 9004's 4 sends).
SELECT SUM(sent_time <> scheduled_time) AS time_mismatches,
       SUM(credit_used) AS credits_billed,
       SUM(CASE WHEN communication_id = 9004 THEN credit_used END) AS credits_on_9004,
       SUM(CASE WHEN delivery_status = 1100 THEN credit_used END) AS credits_on_failures
FROM communication_log;

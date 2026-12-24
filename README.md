# comm-log-send-reconciliation

**Created and developed by Ankan Ghosh**

© 2026 Ankan Ghosh. All rights reserved.

This repository is published for portfolio review, educational
evaluation, and technical demonstration.

Viewing this project does not grant permission to:
- Claim this project or its implementation as your own.
- Reproduce or redistribute its source code without permission.
- Use substantial portions of the implementation in another
  project without authorization.

Original authorship and development history are documented
through this repository's Git commit history.

For permissions, contact the author.

# Comm-Log Send Reconciliation: target_base = 22

Merchant **501**, **October 2026**, all **Diwali** campaigns. A naive `COUNT(*)`
on the send log gives **30**. Finance's `target_base` is **22**. This repo
reproduces the 22 and explains the gap.

| Deliverable | Where |
|---|---|
| 1. Reconciliation bridge | [below](#1-reconciliation-bridge) · runnable: [`queries/02_bridge_steps.sql`](queries/02_bridge_steps.sql) |
| 2. Final SQL | [below](#2-final-sql) · runnable: [`queries/03_target_base.sql`](queries/03_target_base.sql) |
| 3. What surprised me | [below](#3-what-surprised-me) |

```bash
./run_all.sh     # runs every query + the test suite; needs sqlite3 (>= 3.25) and python3
```

---

## 1. Reconciliation bridge

Steps are listed in the order I found I needed them. Step 3 is a wrong turn I
left in on purpose.

| Step | Description | Result | Reason |
|---|---|---|---|
| 0 | Naive `SELECT COUNT(*) FROM communication_log` | **30** | Starting point, with no filters. |
| 1 | Scope: merchant 501, `sent_time` in Oct-2026, `communication_type = '2'`, Diwali campaigns | 30 | Checked rather than assumed. Every row is already in scope. |
| 2 | Keep only reportable campaigns: finalized `creation_status` AND `processing_status = 'processed'` | **26** | 9004 is `approval_awaiting` but already has 4 sends (C11–C14), and unapproved campaigns aren't reported. |
| 3 | ~~`COUNT(DISTINCT customer_id)`~~ (**wrong turn**) | 21 | This was the obvious fix for repeated customers, but it undershoots by 1, so the repeats are not all the same kind. |
| 4 | Dedupe per underlying communication: one per customer per retry chain; every send counts on standalone campaigns | **22** ✅ | Removes the 4 retry attempts (C2, C3 ×2, D1) and keeps C20's 2 independent sends on standalone 9101. |
| **final** | | **22** | 10 (chain 9001→9002→9003) + 5 (chain 9201→9202) + 7 (standalone 9101) |

### How I investigated

Query numbers D1–D10 refer to [`queries/01_diagnostics.sql`](queries/01_diagnostics.sql).

1. **Scope** (D1–D2). First, I checked whether the naive count was even scoped
   correctly. All 30 rows are merchant 501, type `'2'`, and Oct 2026, and all 7
   campaigns are Diwali campaigns. The scope filter changes nothing.
2. **Campaign state** (D3–D4). The data dictionary defines a reporting gate, so
   I joined the log to `campaign`. 9004 is still `approval_awaiting`, yet 4 of
   its sends are logged as delivered. 9004 is a *child of an approved campaign*
   (9001), so the gate has to be checked **per campaign** and can't be inherited
   from the chain root. That took me from 30 to 26.
3. **Repeated customers** (D7–D8). 26 was still 4 too high.
   `COUNT(DISTINCT customer_id)` removed 5 rows and gave 21, one too few. When I
   listed the repeats, they turned out to be two different things:
   - C2, C3, and D1 appear across *different* campaigns linked by `parent_id`.
     These are **retries** of one communication, so each counts once.
   - C20 appears twice on the *same* campaign, 9101, which has no parent and no
     children. That's a **standalone re-target**, and the data dictionary says
     every send under a standalone campaign is its own event, so both count.

   So the dedupe key is (chain root, customer) for retry chains and the
   individual send for standalone campaigns. That gives **22**.
4. **Failed sends** (D9, and part 2 of `04`). Should `delivery_status = 1100`
   rows be filtered out? All 4 failures are exactly the 4 retry attempts that
   step 4 already removes, so a "delivered only" filter would also give 22 here.
   That's a coincidence, and I didn't make it the rule, for three reasons:
   - The metric counts customers per communication.
   - The standalone rule counts every send, with no mention of delivery.
   - A delivered-only filter would over-count if a customer were delivered twice
     in one chain. A test covers this case: that rule would give 23, mine gives 22.

   Both readings give 22 on this data. Whether a customer who fails *every*
   attempt in a chain should count is something I'd confirm with Finance.

### Where the 22 comes from

| Root campaign | Kind | Counted |
|---|---|---|
| 9001 Cart Recovery (retries 9002, 9003; 9004 excluded) | retry chain | 10: C1–C10 once each (C2 took 2 attempts, C3 took 3) |
| 9101 Flash Sale | standalone | 7: C21–C25 once, **C20 twice** |
| 9201 Wave 2 (retry 9202) | retry chain | 5: D1–D5 once each (D1 took 2 attempts) |
| **Total** | | **22** |

---

## 2. Final SQL

Run it against the database:

```bash
sqlite3 data/comm_log.db < queries/03_target_base.sql
```

The file also prints a per-customer breakdown showing each customer's attempt
path, e.g. `9001:1100 9002:1100 9003:900`.

```sql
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
-- -> 22
```

### How I verified it

- **Independent cross-check.** [`queries/04_verify_ground_truth.sql`](queries/04_verify_ground_truth.sql)
  re-derives 22 a different way. It walks the chains bottom-up and uses
  `ROW_NUMBER()`, then checks that `30 − 4 non-reportable − 4 retry attempts = 22`
  and prints `PASS`. It also runs the delivery-status sensitivity check from
  step 4 of the investigation.
- **Tests.** [`tests/test_reconciliation.py`](tests/test_reconciliation.py)
  (19 checks, standard library only) does three things:
  - re-derives every bridge step from the CSVs in plain Python;
  - compares the SQL's per-customer output with that derivation row by row;
  - runs mutation tests. Each mutation targets one adjustment and must change the
    result exactly as predicted: approving 9004 gives 26, detaching 9003 from its
    chain gives 23, giving 9101 a retry child gives 21, and renaming 9101 so it
    isn't a Diwali campaign gives 15.

---

## 3. What surprised me

The send pipeline and approval process disagree. Campaign 9004 is still
`approval_awaiting`, yet 4 of its sends are already logged as delivered, each
billed a credit. Nothing in the log flags them; you only see the problem by
joining campaign state. Also, 9004 is a retry of an *approved* campaign, so
eligibility can't be inherited down a chain. Repeated customer rows mean two
opposite things: C20's two sends on standalone 9101 both count, while the
C2/C3/D1 repeats across retry chains count once. Over-deduplicating (21) is as
wrong as not deduplicating (26). Finally, the 4 failed sends are exactly the 4
retry attempts, so "delivered only" also lands on 22, but that's a coincidence
and the rule itself is wrong. I added a test to separate the two rules.

---

## Repo map

```
├── README.md                     ← this file
├── DATA_DICTIONARY.md            ← data dictionary, as provided
├── generate_dataset.py           ← dataset generator, as provided
├── data/                         ← comm_log.db + CSVs, unmodified
├── queries/
│   ├── 01_diagnostics.sql        ← D1–D10 investigation checks
│   ├── 02_bridge_steps.sql       ← bridge steps 0–4, each runnable
│   ├── 03_target_base.sql        ← FINAL answer (22) + per-customer detail
│   └── 04_verify_ground_truth.sql← independent cross-check + sensitivity
├── tests/test_reconciliation.py  ← 19 behavioral checks
└── run_all.sh                    ← runs everything
```

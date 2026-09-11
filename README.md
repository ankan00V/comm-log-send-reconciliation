# Comm-Log Send Reconciliation — target_base = 22

A naive `COUNT(*)` on the send log says **30**. Finance's official `target_base`
for merchant 501's Diwali campaigns in October 2026 is **22**. This repo walks
the bridge between those two numbers — every adjustment documented in the order
I discovered it, one wrong turn kept on display on purpose, and every number on
the bridge re-derived independently and stress-tested against mutated copies of
the database.

Merchant **501**, **October 2026**, all Diwali campaigns.

---

## TL;DR

| | |
|---|---|
| Naive `COUNT(*)` on `communication_log` | **30** |
| Final reconciled `target_base` | **22** |
| Run everything | `./run_all.sh` |
| Final query | `queries/03_target_base.sql` |
| Independent cross-check | `queries/04_verify_ground_truth.sql` → `PASS` |
| Behavioral tests | `tests/test_reconciliation.py` → `19/19 PASS` |

## How to run

```bash
sqlite3 data/comm_log.db < queries/01_diagnostics.sql    # the investigation
sqlite3 data/comm_log.db < queries/02_bridge_steps.sql   # bridge, step by step
sqlite3 data/comm_log.db < queries/03_target_base.sql    # final answer (22)
sqlite3 data/comm_log.db < queries/04_verify_ground_truth.sql  # must print PASS
python3 tests/test_reconciliation.py              # 19 behavioral checks
```
or all of it at once: `./run_all.sh` (needs only `sqlite3` + Python 3).

`data/` ships with the assignment (`comm_log.db` + equivalent CSVs);
`generate_dataset.py` (from the assignment folder) regenerates both.

---

## Reconciliation bridge

Starting point: the most naive query that could be written against this data.
Every adjustment is listed in the order it became necessary, with the reason.

| Step | Description | Result | Reason |
|---|---|---|---|
| 0 | Naive count: `SELECT COUNT(*) FROM communication_log` | **30** | starting point — no filters at all |
| 1 | Restrict to scope: `merchant_id = 501`, `sent_time` in Oct-2026, `communication_type = '2'` | 30 | the stated scope; verified rather than assumed — it drops 0 rows here, but a bridge should show that |
| 2 | Require the campaign to be *reportable*: `creation_status IN ('approved','aborted','resumed','stopped')` AND `processing_status = 'processed'` | 26 | drops campaign **9004** (`approval_awaiting`): its 4 sends (ids 14–17, customers C11–C14) exist in the log, but the campaign never cleared approval — the send pipeline ran ahead of approval bookkeeping |
| 3 | Keep only delivered attempts: `delivery_status = 900` | 22 | drops 4 soft failures (1100) — ids 2, 4, 5, 25. Every one of them was later succeeded by a delivered retry inside its chain (C2 via 9002, C3 via 9003, D1 via 9202); the metric counts customers **reached**, so a failed attempt superseded by a success is not a qualifying send |
| 4 | Collapse each retry chain (campaign + everything chained off it via `parent_id`) to **one send per customer per underlying communication** | 22 | de-duplicates within families. Changes 0 rows in *this* dataset (C3 failed twice before delivering once, so no customer was delivered twice inside one family) — but it is the rule that makes the metric correct in general and it is load-bearing in step 6 |
| 5 | ~~Same collapse applied to standalone campaigns too~~ — **wrong turn, kept deliberately** | **21** | WRONG. It merged C20's two independent sends on campaign 9101 (ids 18 & 19, Oct 10 + Oct 20) into one. The data dictionary is explicit: a campaign with no retry chain is a **standalone** communication — *every send under it is its own event, whether or not the same customer appears twice* |
| 6 | Correct rule: collapse **only true retry families** (family size > 1); standalone sends count individually | **22 = FINAL** | 10 (Cart Recovery family 9001→9002→9003: 10 distinct customers reached) + 5 (Wave 2 family 9201→9202) + 7 standalone sends on 9101 (**C20 twice, on purpose**) |

### The investigation — what didn't match, and what I checked next

The first question any reconciliation should ask: is the naive number even
scoped correctly?

- **First suspicion: the date/merchant/type scope.** Diagnostic D2 showed all
  30 rows already in scope — the "adjustment" contributes −0, and the bridge
  says so honestly instead of inventing a change.
- **Second: campaign state.** D4 found the smoking gun: 4 sends logged under
  9004, which is `approval_awaiting`. Notably, 9004 is a *child of an approved
  campaign* (9001) — eligibility is judged **per campaign**, not inherited from
  the family root. A family-level gate would have wrongly kept these 4 sends.
- **Third: retries vs duplicates.** D7/D8 separated the two look-alike
  phenomena: same customer on the *same* `communication_id` (C20 on 9101 —
  a legitimate repeat, kept) vs the *same underlying communication* retried via
  a **new** campaign row (C2, C3, D1 — collapsed). My first recursive CTE
  silently failed to collapse the families (it returned 25); hand-tallying the
  expected families (10 + 5 + 7) exposed the bug, and re-reading the
  standalone rule resolved the 21-vs-22 question. Both corrections are baked
  into the final query, and the 21 is preserved as bridge step 5.
- **Failures.** All four `1100` rows sit at the front of their chains and every
  one is later succeeded — no customer was left permanently failed inside an
  eligible chain, so "delivered-only" removes nothing that wasn't re-attempted.

### Where the 22 comes from (per underlying communication)

| Root campaign | Kind | Qualifying sends |
|---|---|---|
| 9001 Diwali Cart Recovery (with retries 9002, 9003) | retry family | 10 (C1–C10, one each) |
| 9101 Diwali Flash Sale — Standalone | standalone | 7 (C21–C25 once, **C20 twice**) |
| 9201 Diwali Wave 2 (with retry 9202) | retry family | 5 (D1–D5, one each) |
| **Total** | | **22** |

(9004's four sends are excluded at step 2; see `queries/03_target_base.sql`
second result set for this table per customer.)

---

## Final SQL

```sql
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
      AND l.delivery_status    = 900          -- delivered successfully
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
-- -> 22
```

Also in `queries/`: `01_diagnostics.sql` (the D1–D9 checks referenced above),
`02_bridge_steps.sql` (each bridge step as a runnable labeled query),
`04_verify_ground_truth.sql` (an independent arithmetic cross-check:
`30 − 4 ineligible − 4 failed − 0 family-dedupe = 22`, prints `PASS`).

And `tests/test_reconciliation.py` proves the whole thing behaves correctly:
it re-derives every bridge step from the raw CSVs in pure Python (no SQL),
set-compares the SQL's per-customer output against that derivation element by
element, and runs 8 mutation tests on corrupted copies of the database — each
mutation targets one bridge adjustment and asserts the exact number the logic
must return, so no adjustment can be decorative.

---

## What surprised me in the data

The biggest surprise was that the operational pipeline and the approval
bookkeeping openly disagree: campaign 9004 is still `approval_awaiting`, yet
four of its sends are already in `communication_log` as *delivered* (Oct 6). A
count taken from the log alone silently includes sends Finance would never
report, and nothing in the data flags the mismatch — you only find it by
joining campaign state. Second, the same "duplicate" customer rows mean two
opposite things: C20's two delivered sends on standalone 9101 are genuinely
independent events that must **both** count, while C2/C3/D1's repeats across
9001→9002→9003 and 9201→9202 are the *same* communication retrying and must
count **once** — and over-deduplicating (21) is exactly as wrong as not
deduplicating at all (30). It's also subtle that 9004 is a child of an
*approved* campaign: eligibility is per campaign, not inherited down the retry
chain. Finally, all four failed sends cluster at the front of their chains and
every one is later succeeded — the retry mechanism behaved exactly as designed,
which is easy to miss when you're staring at "failures" in a log.

*(This is the paragraph pasted into the submission form.)*

---

## Repo map

```
├── README.md                  ← this file (bridge, final SQL, surprises)
├── DATA_DICTIONARY.md         ← original assignment data dictionary
├── run_all.sh                 ← runs all query files + the test suite
├── tests/
│   └── test_reconciliation.py ← 19-check behavioral suite (stdlib only)
├── generate_dataset.py        ← (from assignment) regenerates data/
├── data/
│   ├── comm_log.db            ← SQLite DB used by all queries
│   ├── campaign.csv
│   └── communication_log.csv
└── queries/
    ├── 01_diagnostics.sql     ← D1–D9 investigation checks
    ├── 02_bridge_steps.sql    ← bridge steps 0–6, each runnable & labeled
    ├── 03_target_base.sql     ← FINAL answer (22) + per-customer detail
    └── 04_verify_ground_truth.sql ← independent cross-check, prints PASS
```

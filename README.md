# Comm-Log Send Reconciliation: target_base = 22

A naive `COUNT(*)` on the send log gives **30**. Finance's official `target_base`
for merchant 501's Diwali campaigns in October 2026 is **22**. This repo explains
the gap between those two numbers. Every adjustment is listed in the order I
found I needed it, and I left one wrong turn in the bridge on purpose. Each
number on the bridge is re-derived independently and tested against mutated
copies of the database.

---

## TL;DR

| | |
|---|---|
| Naive `COUNT(*)` on `communication_log` | **30** |
| Final reconciled `target_base` | **22** |
| The real adjustments | −4 sends under an unapproved campaign, −4 retry attempts collapsed into their chains |
| Run everything | `./run_all.sh` |
| Final query | `queries/03_target_base.sql` |
| Independent cross-check + sensitivity | `queries/04_verify_ground_truth.sql` → `PASS` |
| Behavioral tests | `tests/test_reconciliation.py` → `19/19 PASS` |

## How to run

```bash
sqlite3 data/comm_log.db < queries/01_diagnostics.sql         # the investigation
sqlite3 data/comm_log.db < queries/02_bridge_steps.sql        # bridge, step by step
sqlite3 data/comm_log.db < queries/03_target_base.sql         # final answer (22)
sqlite3 data/comm_log.db < queries/04_verify_ground_truth.sql # must print PASS
python3 tests/test_reconciliation.py                          # behavioral checks
```
You can also run everything at once with `./run_all.sh`. It needs only `sqlite3`
(3.25 or later) and Python 3.

`data/` is exactly as it shipped with the assignment (`comm_log.db` plus the
matching CSVs). `generate_dataset.py`, also from the assignment folder,
regenerates both.

---

## Reconciliation bridge

The bridge starts from the most naive query you could write against this data.
Adjustments appear in the order I found I needed them.

| Step | Description | Result | Reason |
|---|---|---|---|
| 0 | Naive count: `SELECT COUNT(*) FROM communication_log` | **30** | Starting point, with no filters at all. |
| 1 | Restrict to the stated scope: `merchant_id = 501`, `sent_time` in Oct-2026, `communication_type = '2'`, campaign name contains "Diwali" | 30 | I checked the scope instead of assuming it. It removes 0 rows here, and the bridge shows that honestly. |
| 2 | Keep only sends under reportable campaigns: `creation_status IN ('approved','aborted','resumed','stopped')` AND `processing_status = 'processed'`, judged **per campaign** | **26** (−4) | Campaign **9004** is still `approval_awaiting`, but it has 4 sends in the log (ids 14–17, C11–C14). The send pipeline ran ahead of approval, and Finance doesn't report unapproved campaigns. |
| 3 | ~~`COUNT(DISTINCT customer_id)`~~: **wrong turn, kept on purpose** | **21** | 26 was still 4 too high and the log clearly repeats customers, so global distinct was the obvious next try. It removed 5 rows and undershot by 1. That told me there are two different kinds of repeat, and they can't be treated the same way. |
| 4 | Deduplicate per **underlying communication**: walk `parent_id` to each campaign's chain root. A retry family counts each customer once. A standalone campaign counts every send. | **22 = FINAL** (−4 vs step 2) | 4 of the 5 repeats are **retries** (C2: 9001→9002; C3: 9001→9002→9003; D1: 9201→9202), meaning the same communication re-attempted, so each collapses to one. The 5th is C20 sent twice on **standalone** 9101 (Oct 10 and Oct 20). The data dictionary says every send under a standalone campaign is its own event, so both count. |

### How I investigated: what didn't match, and what I checked next

- **Scope first** (D1–D2). Before adjusting anything, I checked whether the naive
  number was even scoped correctly. All 30 rows are merchant 501, type `'2'`, and
  October 2026, and all 7 campaigns are Diwali campaigns. That step changes nothing.
- **Campaign state** (D3–D4). The data dictionary defines a reporting gate, so I
  joined the log to `campaign`. Campaign 9004 is `approval_awaiting` but already
  has 4 sends. 9004 is a *child of an approved campaign* (9001), so the gate has
  to be checked per campaign and can't be inherited from the family root. That
  took me from 30 to 26.
- **Repeats** (D7–D8). 26 was still 4 above Finance's number. The obvious fix,
  `COUNT(DISTINCT customer_id)`, gave 21, which undershot. I listed the repeated
  rows and found two different things. C2, C3, and D1 appear across *different*
  campaigns linked by `parent_id`: those are retries of one communication. C20
  appears twice on the *same* campaign 9101, which has no parent and no children:
  that's a standalone re-target. The dictionary treats these in opposite ways, so
  the dedupe key has to be (chain root, customer) for families and the individual
  send for standalone campaigns. Result: 10 + 5 + 7 = **22**.
- **Failed sends** (D9, and part 2 of `04`). I wasn't sure whether
  `delivery_status = 1100` rows should be filtered out. I checked, and all 4
  failures are exactly the 4 retry repeats that step 4 removes. Each one is a
  customer who was attempted again later in the same chain. Because of that
  overlap, "filter to delivered" also gives 22 on this data. I decided **not** to
  make it the rule, for three reasons:
  1. The metric's unit is "a customer per underlying communication", and a
     customer attempted three times is still one customer.
  2. The standalone rule counts *every* send, with no mention of delivery.
  3. A delivered-only filter would over-count as soon as a customer was
     delivered twice inside one chain (a mutation test checks this: 23 vs 22).

  The sensitivity check shows that both readings of "reached" give 22 here.
  "Does a customer who fails every attempt in a chain count?" is still a question
  I'd confirm with Finance.

### Where the 22 comes from (per underlying communication)

| Root campaign | Kind | Qualifying sends |
|---|---|---|
| 9001 Diwali Cart Recovery (retries 9002, 9003; 9004 excluded) | retry family | 10 (C1–C10, once each: C2 took 2 attempts, C3 took 3) |
| 9101 Diwali Flash Sale: Standalone | standalone | 7 (C21–C25 once, **C20 twice**) |
| 9201 Diwali Wave 2 (retry 9202) | retry family | 5 (D1–D5, once each: D1 took 2 attempts) |
| **Total** | | **22** |

The second result set of `queries/03_target_base.sql` prints this per customer,
including each customer's attempt path, for example `9001:1100 9002:1100 9003:900`.

---

## Final SQL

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

The `queries/` folder also contains:

- `01_diagnostics.sql`: the D1–D10 checks referenced above.
- `02_bridge_steps.sql`: each bridge step as a runnable, labeled query.
- `04_verify_ground_truth.sql`: an independent re-derivation. It walks the chain
  bottom-up and uses `ROW_NUMBER()` instead of `DISTINCT`, then checks the
  identity `30 − 4 non-reportable − 4 retry repeats = 22` and prints `PASS`. It
  also runs the delivery-status sensitivity check described above.

`tests/test_reconciliation.py` re-derives every bridge step from the raw CSVs in
pure Python, without SQL. It then compares the SQL's per-customer output with
that derivation row by row. Finally, it runs mutation tests on corrupted copies
of the database. Each mutation targets one adjustment and asserts the exact
number the logic must return. For example:

| Mutation | Result |
|---|---|
| Approve 9004 | 26 |
| Detach 9003 from its chain | 23 |
| Give 9101 a retry child | 21 |
| Rename 9101 so it isn't a Diwali campaign | 15 |

Because every adjustment moves the number when its input changes, none of them
is decorative.

---

## What surprised me in the data

The biggest surprise was that the send pipeline and the approval process
disagree. Campaign 9004 is still `approval_awaiting`, yet four of its sends are
already in `communication_log` as *delivered* (Oct 6), and each one used a
billing credit. A count taken from the log alone includes sends Finance would
never report, and nothing in the log flags them. You only find them by joining
campaign state. It's also subtle that 9004 is a child of an *approved* campaign,
so eligibility has to be judged per campaign rather than inherited down the
retry chain.

Second, repeated customer rows mean two opposite things. C20's two sends on
standalone 9101 are independent events and must **both** count. The repeats of
C2, C3, and D1 across 9001→9002→9003 and 9201→9202 are the *same* communication
being retried and must count **once**. Over-deduplicating (21) is as wrong as
not deduplicating (26).

Finally, the four failed sends line up exactly with the four retry repeats. That
makes a "delivered only" filter land on 22 by coincidence, even though it
measures something different. Because two different rules give the right answer
here, I wanted a test that separates them.

---

## Repo map

```
├── README.md                  ← this file (bridge, final SQL, surprises)
├── DATA_DICTIONARY.md         ← original assignment data dictionary
├── run_all.sh                 ← runs all query files + the test suite
├── tests/
│   └── test_reconciliation.py ← behavioral suite (stdlib only)
├── generate_dataset.py        ← (from assignment) regenerates data/
├── data/
│   ├── comm_log.db            ← SQLite DB used by all queries
│   ├── campaign.csv
│   └── communication_log.csv
└── queries/
    ├── 01_diagnostics.sql     ← D1–D10 investigation checks
    ├── 02_bridge_steps.sql    ← bridge steps 0–4, each runnable & labeled
    ├── 03_target_base.sql     ← FINAL answer (22) + per-customer detail
    └── 04_verify_ground_truth.sql ← independent cross-check + sensitivity
```

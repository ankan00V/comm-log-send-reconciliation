#!/usr/bin/env python3
"""
Behavioral test suite for the comm-log reconciliation.

Three layers of verification, all headless, stdlib-only (Python 3.9+):

  A. Independent re-derivation — bridge numbers recomputed from the CSVs with
     plain Python (no SQL), asserted against the expected bridge sequence.

  B. Set equality vs the DB — the exact per-customer qualifying-send detail
     produced by queries/03_target_base.sql is compared, element by element,
     against a first-principles Python derivation. Proves the SQL finds the
     RIGHT 22, not just some 22.

  C. Mutation tests — copies of the SQLite DB are deliberately corrupted and
     the shipped SQL must react with the hand-derived value. Each mutation
     targets one bridge adjustment; if an adjustment were decorative, its
     mutation would not move the number and the test would fail.

Run:  python3 tests/test_reconciliation.py
"""

import csv
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DB = ROOT / "data" / "comm_log.db"
CSV_CAMPAIGN = ROOT / "data" / "campaign.csv"
CSV_LOG = ROOT / "data" / "communication_log.csv"
FINAL_SQL = ROOT / "queries" / "03_target_base.sql"

_results = []


# --------------------------------------------------------------------------
# shared derivation helpers (plain Python, no SQL)
# --------------------------------------------------------------------------

def load_csvs():
    with open(CSV_CAMPAIGN, newline="") as f:
        campaigns = list(csv.DictReader(f))
    with open(CSV_LOG, newline="") as f:
        log = list(csv.DictReader(f))
    return campaigns, log


def eligible(c):
    return (c["creation_status"] in ("approved", "aborted", "resumed", "stopped")
            and c["processing_status"] == "processed")


def py_root(campaigns, cid):
    """Walk parent_id up to the chain root."""
    seen = set()
    while True:
        assert cid not in seen, "parent_id cycle detected"
        seen.add(cid)
        row = next(c for c in campaigns if c["id"] == str(cid))
        p = int(row["parent_id"]) if row["parent_id"] else None
        if p is None:
            return cid
        cid = p


def in_scope(r, camp_by_id):
    c = camp_by_id[r["communication_id"]]
    return (r["merchant_id"] == "501" and c["merchant_id"] == "501"
            and r["communication_type"] == "2"
            and "2026-10-01" <= r["sent_time"] < "2026-11-01"
            and "Diwali" in c["name"])


def family_sizes(campaigns):
    sizes = defaultdict(int)
    for c in campaigns:
        sizes[py_root(campaigns, int(c["id"]))] += 1
    return sizes


def eligible_sends(campaigns, log):
    """In-scope sends under reportable campaigns (bridge step 2)."""
    camp_by_id = {c["id"]: c for c in campaigns}
    return [r for r in log
            if in_scope(r, camp_by_id) and eligible(camp_by_id[r["communication_id"]])]


def qualifying_units(campaigns, log):
    """One entry per qualifying send:
       family     -> (root, customer): one unit however many attempts
       standalone -> one unit PER send (keyed by log row id)."""
    sizes = family_sizes(campaigns)
    units = set()
    for r in eligible_sends(campaigns, log):
        root = str(py_root(campaigns, int(r["communication_id"])))
        if sizes[int(root)] > 1:
            units.add((root, r["customer_id"]))
        else:
            units.add((r["id"], r["customer_id"]))
    return units


def qualifying_detail(campaigns, log):
    """Aggregated per (root, customer): (attempts, counts_as),
       mirroring the detail block of queries/03_target_base.sql."""
    sizes = family_sizes(campaigns)
    agg = {}
    for r in eligible_sends(campaigns, log):
        root = str(py_root(campaigns, int(r["communication_id"])))
        key = (root, r["customer_id"])
        sends, _ = agg.get(key, (0, 0))
        agg[key] = (sends + 1, 0)  # counts_as fixed up below
    out = set()
    for (root, cust), (sends, _) in agg.items():
        counts_as = 1 if sizes[int(root)] > 1 else sends
        out.add((root, cust, sends, counts_as))
    return out


# --------------------------------------------------------------------------
# Layer A — independent re-derivation of the whole bridge from the CSVs
# --------------------------------------------------------------------------

def rederive_bridge():
    campaigns, log = load_csvs()
    camp_by_id = {c["id"]: c for c in campaigns}

    step0 = len(log)

    scoped = [r for r in log if in_scope(r, camp_by_id)]
    step1 = len(scoped)

    gated = eligible_sends(campaigns, log)
    step2 = len(gated)

    # WRONG TURN: global distinct customers — also merges C20's standalone pair.
    step3 = len({r["customer_id"] for r in gated})

    step4 = len(qualifying_units(campaigns, log))

    return {0: step0, 1: step1, 2: step2, 3: step3, 4: step4}


def test_layer_a():
    expected = {0: 30, 1: 30, 2: 26, 3: 21, 4: 22}
    got = rederive_bridge()
    for step, want in expected.items():
        check(f"A: bridge step {step} re-derived from CSVs == {want}",
              got[step] == want, f"got {got[step]}")


# --------------------------------------------------------------------------
# Layer B — set equality between the shipped SQL and the Python derivation
# --------------------------------------------------------------------------

def run_sql_on(db_path, sql_path):
    out = subprocess.run(
        ["sqlite3", str(db_path)],
        input=Path(sql_path).read_text(),
        capture_output=True, text=True, timeout=60,
    )
    if out.returncode != 0:
        raise RuntimeError(f"sqlite3 failed: {out.stderr.strip()}")
    return out.stdout


def parse_metric_value(stdout):
    """The final SELECT prints, in .mode column:
         metric       value
         -----------  -----
         target_base  22"""
    for line in stdout.splitlines():
        parts = line.split()
        if parts and parts[0] == "target_base":
            return int(parts[-1])
    raise AssertionError("no target_base line found in SQL output")


def parse_detail_rows(stdout):
    """Detail rows in .mode column look like:
         9101  Diwali Flash Sale - Standalone  standalone  C20  2  9101:900 9101:900  2
       Fields are separated by 2+ spaces; names/paths contain single spaces only."""
    import re
    rows = set()
    for line in stdout.splitlines():
        parts = [p for p in re.split(r"\s{2,}", line.strip()) if p]
        if len(parts) == 7 and parts[0].isdigit() and parts[2] in ("retry family", "standalone"):
            rows.add((parts[0], parts[3], int(parts[4]), int(parts[6])))
    return rows


def test_layer_b():
    stdout = run_sql_on(DB, FINAL_SQL)
    metric = parse_metric_value(stdout)
    check("B: shipped SQL returns target_base == 22", metric == 22, f"got {metric}")

    campaigns, log = load_csvs()
    units = qualifying_units(campaigns, log)
    check("B: Python-derivated unit count == 22", len(units) == 22, f"got {len(units)}")

    sql_detail = parse_detail_rows(stdout)
    py_detail = qualifying_detail(campaigns, log)
    check("B: SQL detail rows == Python-derived detail rows (set equality)",
          sql_detail == py_detail,
          f"SQL-only={sorted(sql_detail - py_detail)} "
          f"PY-only={sorted(py_detail - sql_detail)}")

    sizes = family_sizes(campaigns)
    fam = sum(1 for (r, cu, s, ca) in py_detail if sizes[int(r)] > 1)
    standalone = sum(ca for (r, cu, s, ca) in py_detail if sizes[int(r)] == 1)
    check("B: split is 15 family units + 7 standalone units = 22",
          fam == 15 and standalone == 7,
          f"family={fam} standalone={standalone}")


# --------------------------------------------------------------------------
# Layer C — mutation tests: each bridge adjustment must do real work
# --------------------------------------------------------------------------

def mutated_db(mutator):
    tmp = Path(tempfile.mkdtemp()) / "mutated.db"
    shutil.copy(DB, tmp)
    conn = sqlite3.connect(tmp)
    mutator(conn)
    conn.commit()
    conn.close()
    return tmp


def run_final_value(db_path):
    return parse_metric_value(run_sql_on(db_path, FINAL_SQL))


def sql(statement):
    return lambda conn: conn.execute(statement)


MUTATIONS = [
    ("delete all 1100 failures",
     sql("DELETE FROM communication_log WHERE delivery_status = 1100"),
     22,
     "every failure is a retry repeat already absorbed by the chain collapse"),

    ("mark 9004 approved",
     sql("UPDATE campaign SET creation_status='approved' WHERE id=9004"),
     26,
     "the campaign-state gate was hiding 4 real sends (bridge step 2, +4)"),

    ("mark 9201 approval_awaiting",
     sql("UPDATE campaign SET creation_status='approval_awaiting' WHERE id=9201"),
     18,
     "gate is per-campaign: 9201's own 4 sends vanish, but D1's delivered send "
     "on 9202 survives because the CHILD campaign is itself eligible"),

    ("attach a fake retry child under standalone 9101",
     sql("INSERT INTO campaign VALUES (9299, 501, 9101, 'fake retry child', "
         "'approved', 'processed')"),
     21,
     "turning 9101 into a family collapses C20's two sends — the wrong-turn "
     "number; proves the +1 for standalone repeats is load-bearing (steps 3-4)"),

    ("detach 9003 from the Cart Recovery chain",
     sql("UPDATE campaign SET parent_id=NULL WHERE id=9003"),
     23,
     "the parent_id link is load-bearing: detached, 9003 is its own "
     "communication, so C3 counts once in family 9001 AND once in 9003 (step 4)"),

    ("move C20's second send to September",
     sql("UPDATE communication_log SET sent_time='2026-09-20 10:00:00' WHERE id=19"),
     21,
     "the October scope filter is real and enforced (bridge step 1, -1)"),

    ("rename 9101 to a non-Diwali campaign",
     sql("UPDATE campaign SET name='Flash Sale - Standalone' WHERE id=9101"),
     15,
     "the Diwali scope filter is real and enforced (bridge step 1, -7)"),

    ("a standalone send fails (C21 on 9101 -> 1100)",
     sql("UPDATE communication_log SET delivery_status=1100 WHERE id=20"),
     22,
     "documented assumption: delivery outcome is not a filter — every "
     "standalone send is its own event (see 04 part 2 for the alternative)"),
]


def test_layer_c():
    for name, mut, expected, why in MUTATIONS:
        got = run_final_value(mutated_db(mut))
        check(f"C: mutation [{name}] -> {expected} ({why})",
              got == expected, f"got {got}")

    # Wrong-model guard: inject a retry that ALSO delivers (C2 gets a second
    # delivered attempt on 9002 — a duplicate delivery inside family A).
    # The shipped rule still counts C2 once (22); a "filter to delivered"
    # model with no chain collapse would say 23. Proves the delivery filter
    # is not a substitute for the collapse.
    def c2_double_delivered(conn):
        conn.execute("UPDATE communication_log SET delivery_status=900 WHERE id=2")

    db = mutated_db(c2_double_delivered)
    got = run_final_value(db)
    conn = sqlite3.connect(db)
    delivered_only = conn.execute(
        "SELECT COUNT(*) FROM communication_log l JOIN campaign c "
        "ON c.id = l.communication_id WHERE c.creation_status = 'approved' "
        "AND l.delivery_status = 900").fetchone()[0]
    conn.close()
    check("C: mutation [C2 delivered on both 9001 and 9002 -> 22, "
          "delivered-filter model would say 23]",
          got == 22 and delivered_only == 23,
          f"shipped={got} delivered_only={delivered_only}")

    # Targeted collapse mutation: give family A a third attempt for C2
    # (a new 9003 row). The family must still count C2 once: 22 + 0 = 22.
    def deliver_c2_twice(conn):
        conn.execute(
            "INSERT INTO communication_log VALUES "
            "(31, 501, 9003, 'C2', '2', 900, '2026-10-05 11:00:00', "
            "'2026-10-05 11:00:00', 1, 'sms')")

    got = run_final_value(mutated_db(deliver_c2_twice))
    check("C: mutation [C2 delivered twice inside family A -> 22] "
          "(chain collapse must dedupe the repeat)",
          got == 22, f"got {got}")


# --------------------------------------------------------------------------
# harness
# --------------------------------------------------------------------------

def check(label, ok, detail=""):
    _results.append(ok)
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + ("" if ok else f"  -> {detail}"))


def main():
    print("Layer A — independent re-derivation from CSVs (no SQL)")
    test_layer_a()

    print("Layer B — set equality: shipped SQL vs first-principles derivation")
    test_layer_b()

    print("Layer C — mutation tests on copied DBs")
    test_layer_c()

    total, ok = len(_results), sum(_results)
    print(f"\n{ok}/{total} checks passed")
    if ok != total:
        sys.exit(1)


if __name__ == "__main__":
    main()

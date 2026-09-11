#!/usr/bin/env bash
# Re-runs the whole reconciliation end-to-end against data/comm_log.db.
# Usage: ./run_all.sh
set -euo pipefail
cd "$(dirname "$0")"

DB="data/comm_log.db"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }

step "Diagnostics"
sqlite3 "$DB" < queries/01_diagnostics.sql

step "Reconciliation bridge (naive 30 -> final 22, incl. one documented wrong turn)"
sqlite3 "$DB" < queries/02_bridge_steps.sql

step "Final answer: target_base"
sqlite3 "$DB" < queries/03_target_base.sql

step "Independent cross-check (must PASS)"
sqlite3 "$DB" < queries/04_verify_ground_truth.sql

step "Behavioral test suite (19 checks: re-derivation, set equality, mutations)"
python3 tests/test_reconciliation.py

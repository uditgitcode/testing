#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Project 6 – Smart Parking Management & Allocation System – build and demonstrate the whole database in one go.
# Usage:   ./run_all.sh [database_name]
# Needs:   PostgreSQL 14+ client tools (psql, createdb, dropdb) on PATH.
#          Connection is taken from the usual env vars: PGHOST PGPORT PGUSER PGPASSWORD
#          The user must be allowed to CREATE DATABASE and CREATE ROLE (e.g. postgres).
# Output:  every script's output is saved in ./output/ as evidence for the report.
# ---------------------------------------------------------------------------
set -u
DB=${1:-p6_smart_parking}
ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT="$ROOT/output"; mkdir -p "$OUT"
cd "$ROOT/sql"

echo ">> (Re)creating database $DB"
dropdb --if-exists "$DB" && createdb "$DB" || exit 1

# Build phase: stop at the first error
for f in 01_schema.sql 02_functions_procedures_triggers.sql 03_seed_data.sql 04_views_indexes.sql; do
  echo ">> $f"
  psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f" > "$OUT/${f%.sql}.txt" 2>&1 || { cat "$OUT/${f%.sql}.txt"; exit 1; }
done

# Demonstration phase: some statements are EXPECTED to fail (negative demos), so no ON_ERROR_STOP
for f in 05_queries.sql 06_transactions.sql 08_security_rbac.sql 09_star_schema_etl.sql; do
  echo ">> $f"
  psql -X -e -d "$DB" -f "$f" > "$OUT/${f%.sql}.txt" 2>&1
done

echo ">> 07 concurrency demo (two sessions running in parallel)"
psql -X -e -d "$DB" -f 07_concurrency_session_A.sql > "$OUT/07_concurrency_session_A.txt" 2>&1 &
sleep 1
psql -X -e -d "$DB" -f 07_concurrency_session_B.sql > "$OUT/07_concurrency_session_B.txt" 2>&1
wait

echo ">> 10_test_cases.sql"
psql -X -q -d "$DB" -f 10_test_cases.sql > "$OUT/10_test_cases.txt" 2>&1
grep -E "PASS \||FAIL \|" "$OUT/10_test_cases.txt" | sed 's/^.*NOTICE: *//'
echo ">> Done. Logs are in $OUT"

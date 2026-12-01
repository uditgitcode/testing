# Project 6 – Smart Parking Management & Allocation System

DBMS capstone (ETCCMS304), implemented in **PostgreSQL 14+**. Dynamic slot allocation uses `SELECT … FOR UPDATE SKIP LOCKED`. The project also includes a MongoDB real-time event log and a Python 10-thread allocation race.

## Folder structure

```
sql/
  01_schema.sql                        12 tables, union-type CHECKs, partial UNIQUE indexes
  02_functions_procedures_triggers.sql 4 functions, 6 procedures (dynamic allocation, cursor), 5 triggers
  03_seed_data.sql                     4 weeks history, cars parked right now, 5 days ahead
  04_views_indexes.sql                 5 views (current availability ...), 6 indexes
  05_queries.sql                       16 complex query groups
  06_transactions.sql                  allocation, overstay, failure + ROLLBACK, SAVEPOINT, blocking
  07_concurrency_session_A.sql         SKIP LOCKED / named-slot wait / failure-rollback demo (run with B)
  07_concurrency_session_B.sql
  08_security_rbac.sql                 security / admin / user privileges, RLS, injection demo
  09_star_schema_etl.sql               galaxy schema + ETL (CO4)
  10_test_cases.sql                    30 automated tests
nosql/mongo_parking_events.js          MongoDB sensor / ANPR / barrier event log (CO4)
app/parking_gate_app.py                Python: injection demo + 10 simultaneous allocations
docs/Project_Report.docx               full report
docs/er_diagram.png / .dot             ER diagram
output/                                sample output of every script
run_all.sh                             builds and demonstrates everything
```

## Quick start

```bash
export PGHOST=localhost PGUSER=postgres PGPASSWORD=yourpassword
./run_all.sh                 # creates database p6_smart_parking
```

Without Bash, run `sql/01` … `sql/10` in order. For file 07, start A, then start B within one second in a second terminal.

`ERROR` lines in the output of files 06, 07 and 08 are expected. They are the negative demonstrations: a conflict, a blocked user, the simulated failure and the permission-denied tests.

## Mandatory challenge (brief §8)

Two users requesting a slot at the same time never get the same slot. See:

- `07_concurrency_session_A/B.sql`: part 1 shows SKIP LOCKED, part 2 a named slot where B waits and then conflicts, part 3 a failure with ROLLBACK that releases the slot.
- `06_transactions.sql` T3 and T5.
- Report section 13.

## Optional parts

```bash
pip install psycopg2-binary && PGDATABASE=p6_smart_parking python app/parking_gate_app.py
mongosh nosql/mongo_parking_events.js
```

# 1. Introduction

Universities, business parks and residential complexes have far fewer parking slots than vehicles. Static allocation (every person gets "their" slot) leaves many slots empty while other zones overflow, visitors are handled on paper, and nobody knows who overstays or parks in a disabled bay.

The **Smart Parking Management & Allocation System** stores users, vehicles, visitors, zones, slots, reservations, gate entries/exits, visitor passes, violations and payments in PostgreSQL. Its core is **dynamic allocation**: a stored procedure picks the best compatible free slot and locks it with `SELECT … FOR UPDATE SKIP LOCKED`. Concurrent requests therefore always receive *different* slots without waiting for each other. Gate logs, automatic overstay detection, blocking of repeat offenders and analytics complete the system.

# 2. Objectives and Scope

| # | Objective | Implementation |
|---|---|---|
| O1 | Maintain users and vehicles | APP_USER, VEHICLE (union type: user or visitor), VISITOR |
| O2 | Reservations and dynamic allocation | `sp_reserve_slot`, `sp_allocate_slot` (SKIP LOCKED) |
| O3 | Prevent duplicate slot allocation | Row lock + overlap check trigger; partial unique indexes on open entries |
| O4 | Track entry/exit | ENTRY_LOG, EXIT_LOG, `sp_record_entry`, `sp_record_exit` |
| O5 | Visitor passes | PASS (validity window, zone) |
| O6 | Track violations and payments | VIOLATION (manual + automatic overstay), PAYMENT (fee XOR penalty) |
| O7 | Capacity and peak-demand analysis | Hourly demand CTE, utilisation ranking, star schema |

**In scope:** six zones (student, staff basement, residents, visitors, EV bay, general multi-level), car/SUV/EV/two-wheeler/disabled slots, reservations, walk-ins, visitors. **Out of scope:** payment-gateway integration, number-plate recognition itself (simulated in MongoDB events), barrier hardware.

# 3. Stakeholders and Users

| Stakeholder | DB role | Capabilities |
|---|---|---|
| Students / employees / residents | `p6_parker` | See availability and own reservations (RLS), reserve/allocate through procedures, pay fines |
| Visitors | (no login) | Receive a pass issued by security |
| Security staff | `p6_security` | Gate entry/exit procedures, issue passes, record violations, see vehicles inside; **no** payments, **no** phone numbers |
| Parking administrators | `p6_admin` | Full DML except rewriting gate and payment logs |
| Facility management | `p6_facility` | Analytics, slot maintenance (status), no-show job; no personal data |

# 4. Requirements

**Functional.** FR1 register users, vehicles and visitors · FR2 define zones, permitted user types and slots · FR3 reserve a named slot or let the system allocate one · FR4 handle walk-ins (allocation at the gate) · FR5 visitor passes with validity window · FR6 gate entry/exit with fee calculation · FR7 automatic overstay violations, manual violations · FR8 block users with ≥ 3 unpaid violations; unblock on payment · FR9 release no-shows · FR10 utilisation, peak hours, repeat violators, no-show reports.

**Non-functional.** NFR1 no slot is ever assigned twice, even with many simultaneous requests · NFR2 allocation must not make users wait for each other · NFR3 append-only gate and money logs · NFR4 privacy (security sees plates, not phone numbers) · NFR5 overlap checks use indexes.

# 5. Business Rules

| ID | Rule | Enforced by |
|---|---|---|
| BR1 | No two live reservations of a slot overlap | `trg_reservation_validate` (locks the slot row, then checks) |
| BR2 | Slot type must suit the vehicle; DISABLED bays only for badge holders; user type must be permitted in the zone; blocked users cannot reserve; a vehicle has one reservation per window | Same trigger + `fn_slot_compatible` |
| BR3 | Dynamic allocation gives concurrent requests different slots without waiting | `sp_allocate_slot` – `FOR UPDATE SKIP LOCKED` |
| BR4 | A slot holds one vehicle; a vehicle is inside at most once | Partial UNIQUE indexes `uq_slot_occupied`, `uq_vehicle_inside` |
| BR5 | Entry: reservation window (−15/+30 min) or valid visitor pass or walk-in allocation; otherwise ACCESS_DENIED | `sp_record_entry` |
| BR6 | Exit closes the entry, completes the reservation/uses the pass and creates an OVERSTAY violation (Rs 100 per started hour) if > 30 min late | `trg_exit_apply` |
| BR7 | ≥ 3 UNPAID violations block the owner; paying unblocks automatically | `trg_violation_block`, `trg_payment_apply` |
| BR8 | Reservations not used within 30 min become NO_SHOW | `sp_release_no_shows` (cursor) |
| BR9 | A slot taken out of service cancels its future reservations | `trg_slot_status` |
| BR10 | A payment is either a parking fee or a penalty, never both; a penalty must equal the fine | CHECK + trigger |

# 6. Conceptual Design (ER / EER)

| Relationship | Cardinality | Participation |
|---|---|---|
| PARKING_ZONE *contains* PARKING_SLOT | 1 : N | Slot total |
| PARKING_ZONE *permits* user type | 1 : N (ZONE_PERMISSION) | Zone total |
| APP_USER *owns* VEHICLE / VISITOR *owns* VEHICLE | 1 : N each – **category (union type)**: every vehicle has exactly one owner of either kind | Vehicle total |
| APP_USER *hosts* VISITOR | 1 : N | Partial |
| APP_USER *makes* RESERVATION for VEHICLE on SLOT | ternary, 1 : N on each side | Reservation total |
| VISITOR *holds* PASS for VEHICLE in ZONE | 1 : N | Pass total |
| VEHICLE *enters* SLOT (ENTRY_LOG) | 1 : N; ENTRY uses 0..1 RESERVATION or 0..1 PASS | Entry total |
| ENTRY_LOG *ends with* EXIT_LOG | 1 : 0..1 | Exit total |
| VEHICLE *commits* VIOLATION | 1 : N | Violation total |
| EXIT_LOG / VIOLATION *settled by* PAYMENT | 1 : 0..1 (exclusive) | Payment total |

**EER.** (1) *Specialisation* of APP_USER by `user_type` (disjoint, total), single-table mapping, with ZONE_PERMISSION expressing which sub-types may use which zone. (2) *Category / union type*: a VEHICLE's owner is a registered USER **or** a VISITOR, mapped as two nullable FKs with `CHECK (num_nonnulls(owner_user_id, visitor_id) = 1)`. (3) PAYMENT is an exclusive-arc relationship to EXIT_LOG *or* VIOLATION, enforced by the same CHECK pattern.

![ER diagram – Smart Parking Management](er_diagram.png){width=6.5in}

# 7. Relational Schema and Data Dictionary

{{DATA_DICTIONARY}}

# 8. Functional Dependencies and Normalisation

**Starting relation – the security register:**
`GATE_REGISTER(date, reg_no, vehicle_type, owner_name, owner_type, phone, slot_code, zone_name, zone_rate, allowed_types, in_time, out_time, reserved_from, reserved_to, pass_no, visitor_name, fee, violation, fine, paid)`

**Functional dependencies.** FD1 `reg_no → vehicle_type, owner_id`; FD2 `owner_id → owner_name, owner_type, phone`; FD3 `slot_code → slot_type, zone_code`; FD4 `zone_code → zone_name, zone_type, hourly_rate`; FD5 `{zone_code} →→ allowed_types` (multi-valued); FD6 `reservation_id → user, vehicle, slot, start, end, status`; FD7 `entry_id → vehicle, slot, entry_ts, reservation_id, pass_id`; FD8 `entry_id → exit_ts, fee`; FD9 `pass_code → visitor, vehicle, zone, valid_from, valid_to`; FD10 `violation_id → vehicle, type, fine, status`.

| Step | Problem | Result |
|---|---|---|
| 1NF | `allowed_types` is a list (multi-valued) | ZONE_PERMISSION(zone_id, user_type) – also removes the MVD (4NF) |
| 2NF | Register keyed by `{reg_no, in_time}`: owner and vehicle facts depend on `reg_no` alone | VEHICLE, APP_USER separated |
| 3NF | `slot_code → zone_code → hourly_rate`; `reg_no → owner_id → phone` | PARKING_SLOT / PARKING_ZONE; VEHICLE / APP_USER / VISITOR |
| 3NF | Exit and violation data are NULL for most rows | EXIT_LOG (1:0..1), VIOLATION, PAYMENT |
| BCNF | Every determinant is a candidate key (`slot_code`, `reg_no`, `pass_code`, `member_id` are UNIQUE alternate keys) | All relations in BCNF |

**Derived flag.** `entry_log.is_open` is derivable from "no EXIT_LOG row exists". It is stored because a *partial unique index* can only reference columns of its own table, and that index is what makes "one car per slot" a declarative guarantee. The exit trigger keeps the flag correct.

# 9. SQL Implementation and Query Catalogue

| File | Contents |
|---|---|
| `01_schema.sql` | 12 tables, union-type CHECKs, partial unique indexes |
| `02_functions_procedures_triggers.sql` | 4 functions, 6 procedures (cursor in `sp_release_no_shows`), 5 triggers |
| `03_seed_data.sql` | 4 weeks of history, cars parked *right now*, 5 days of bookings |
| `04_views_indexes.sql` | 5 views, 6 partial/composite indexes |
| `05_queries.sql` | 16 query groups |
| `06_transactions.sql` | 9 scenarios |
| `07_concurrency_session_A/B.sql` | SKIP LOCKED, named-slot wait, failure + rollback |
| `08_security_rbac.sql` | RBAC, column privileges, RLS, injection |
| `09_star_schema_etl.sql` | Galaxy schema + ETL |
| `10_test_cases.sql` | 30 tests |

| Query | Brief requirement | Technique |
|---|---|---|
| Q1 | Currently available slots by zone | View with FILTER aggregates |
| Q2 | Average parking duration | AVG + median (percentile_cont) |
| Q3 | Rank zones by utilisation | CTEs, RANK |
| Q4 | Peak parking hours / hourly demand (CTE) | generate_series + LATERAL count + RANK |
| Q5 | Repeated violators | HAVING + correlated subquery |
| Q6 | Users who reserve but do not enter | LEFT JOIN + FILTER |
| Q7 | Arrivals per hour, weekday vs weekend | CTE + FILTER |
| Q8 | Tight turnovers | SELF JOIN |
| Q9 | EV + other zones / never parked / registered vs visitors | INTERSECT, EXCEPT, UNION ALL |
| Q10 | Reservation vs entry consistency | FULL OUTER JOIN |
| Q11 | Zone × time heat-map | CROSS JOIN |
| Q12 | Revenue | ROLLUP |
| Q13 | Visit frequency | LAG, NTILE |
| Q14 | Overstay severity | percentile_cont |
| Q15 | Free slots per hour tomorrow | Recursive CTE |
| Q16 | Index benchmark | EXPLAIN ANALYZE |

# 10. Views and Indexes

| View | Purpose |
|---|---|
| `v_slot_status` | FREE / RESERVED_SOON / OCCUPIED / BLOCKED per slot with the parked vehicle |
| `v_current_availability` | **Required:** free / reserved / occupied / out-of-service per zone and slot type |
| `v_parking_sessions` | Completed sessions with duration, fee and access type |
| `v_unpaid_violations` | Outstanding fines and block status per owner |
| `v_vehicles_inside` | Security desk view without personal contact data |

| Index | Why |
|---|---|
| `idx_res_slot_time` (partial, live statuses) | Overlap check for every candidate slot during allocation |
| `idx_res_vehicle_start` (partial) | Gate: "does this car have a booking now?" |
| `idx_res_booked_start` (partial) | No-show job |
| `idx_entry_ts` | Hourly demand analytics |
| `idx_violation_vehicle_status` | Blocking rule count |
| `idx_pass_vehicle_window` (partial) | Visitor gate check |
| `uq_slot_occupied`, `uq_vehicle_inside` (partial UNIQUE) | Integrity (BR4) |

**Measured effect (Q16, 200 000 reservations):** {{PERF}}.

# 11. Procedures, Functions, Cursor and Triggers

{{OBJECT_SUMMARY}}

# 12. Transactions

| Scenario | Demonstrates | Result |
|---|---|---|
| T1 | Reserve named slot B1-005, COMMIT | Saved |
| T2 | Second user, overlapping window on B1-005, ROLLBACK | RESERVATION_CONFLICT |
| T3 | **Dynamic allocation** for three employees in the same window | Three different staff slots |
| T4 | Entry 09:05 → exit 18:10, COMMIT | Reservation COMPLETED, automatic OVERSTAY fine |
| T5 | **Failure case + ROLLBACK:** the same car is entered twice | Error; the first entry is undone too (0 rows) |
| T6 | **SAVEPOINT:** visitor pass issued, too-early entry fails, `ROLLBACK TO SAVEPOINT`, valid entry + exit, COMMIT | Pass kept and USED, fee charged |
| T7 | Three unpaid fines block the user; allocation refused; paying unblocks (ROLLBACK after inspection) | Blocking triggers |
| T8 | Cursor no-show job (simulated clock) | NO_SHOW |
| T9 | Slot out of service cancels future bookings | Trigger |

# 13. Concurrency Control

**Dynamic allocation with SKIP LOCKED.** `sp_allocate_slot` runs one statement:
`SELECT … FROM parking_slot … WHERE <compatible, permitted, free> ORDER BY <preference> LIMIT 1 FOR UPDATE OF s SKIP LOCKED`.
If another transaction has already locked the best slot, it is skipped and the next one is taken immediately. The validation trigger then re-checks, under the lock, that the slot is still free.

| Part | Session A | Session B | Outcome |
|---|---|---|---|
| 1 | Allocates in STAFF zone, holds 3 s | Same request 1 s later | B gets the **next** slot instantly (no wait), A keeps its slot |
| 2 | Reserves named slot B1-020 10–14, holds 3 s | Reserves B1-020 12–16 | B **waits** on the row lock, then RESERVATION_CONFLICT |
| 3 | Allocates slot X, then fails (`1/0`) → **ROLLBACK** | While A holds X → gets Y; after A's rollback → gets X | Nothing leaked; the slot returned to the pool |

The Python app (`app/parking_gate_app.py`) fires **10 threads** at the same moment for the same zone and window. All 10 got distinct slots in about 0.5 s each, with no queueing.

**Why not just a constraint?** An exclusion constraint (as in Project 3) prevents double booking but makes the second request *wait* for the first, and then fail, so the user has to retry. With SKIP LOCKED, the allocator assigns another slot instead of waiting. **Isolation:** READ COMMITTED; locks are held only for the short allocation transaction.

# 14. Security

- **RBAC.** Parkers have no INSERT on `reservation`, so every booking passes through validated procedures. Security staff can run the gate procedures, issue passes and record violations, but cannot see payments or phone numbers (column-level grant on `app_user`). Facility management gets analytics without personal data. Even the admin cannot UPDATE or DELETE `entry_log`, `exit_log` or `payment`.
- **RLS.** A parker sees only their own reservations (`app.member_id`). Staff roles have permissive policies.
- **SQL injection.** The unsafe plate look-up leaked every owner's name and phone number through `X' OR 'A'='A`. The safe version (`USING $1`) and the psycopg2 app return 0 rows.

# 15. CO4 Extension

**Star / galaxy schema.** `dw.fact_parking_session` has one row per entry/exit pair. Its measures are duration, fee, overstay minutes, the is_overstay flag and fines, plus the access type (reservation, walk-in or pass). `dw.fact_reservation` has one row per reservation, with reserved minutes, lead time and the no-show and cancelled flags. Both share the date, hour, slot (flattened with zone), parker type and vehicle type dimensions. `dw.sp_etl_refresh()` loads them, and the OLAP queries report utilisation, overstay rate, arrivals by hour band (CUBE) and no-show rates.

**MongoDB real-time event log.** `nosql/mongo_parking_events.js` stores slot-sensor readings, ANPR reads and barrier events, each with a device-specific payload. The script shows a TTL index (30-day retention), compound indexes, CRUD, sensor occupancy %, gate throughput per 30-minute bucket (`$dateTrunc`) and barrier latency. Relational transaction processing (allocation, billing) stays in PostgreSQL, while the high-volume, schema-flexible event stream goes to MongoDB.

**Cloud.** Runs unchanged on managed PostgreSQL (RDS, Azure, Cloud SQL, Neon, Supabase) and MongoDB Atlas.

# 16. Testing

{{TEST_RESULTS}}

# 17. Dataset

The seed covers four weeks of reservations, walk-ins and visitor passes, plus about 14 cars parked *right now*. Their timestamps are relative to `now()`, so the availability view is never empty. It also includes overstays that the exit trigger turned into violations, repeat offenders who are automatically blocked, and five days of future bookings.

{{ROW_COUNTS}}

# 18. How to Run

1. PostgreSQL 14+; `export PGHOST=… PGUSER=… PGPASSWORD=…`; `./run_all.sh` (database `p6_smart_parking`).
2. Without Bash, run `sql/01` … `10` in order. For 07, use two terminals and start B within one second of A.
3. Optional: `python app/parking_gate_app.py` (10-thread allocation race) and `mongosh nosql/mongo_parking_events.js`.

# 19. Syllabus Coverage Checklist

| Requirement | Where |
|---|---|
| ≥ 10 normalised tables, realistic data | 12 tables, section 17 |
| ER/EER (specialisation, union type), FDs, BCNF | Sections 6, 8 |
| DDL / DML / DCL / TCL | Files 01, 03, 08, 06 |
| Joins, subqueries, set ops, views, windows, CTEs | Files 04–05 |
| Dynamic allocation procedure (brief §11) | `sp_allocate_slot` |
| ≥ 2 triggers / ≥ 2 procedures / ≥ 1 function / ≥ 2 indexes / ≥ 3 transactions | 5 / 6 / 4 / 6 + 2 partial unique / 9 |
| Two-session behaviour, failure case + ROLLBACK (brief §8) | File 07 part 3, T5 |
| RBAC, injection | File 08, app |
| NoSQL / cloud | `nosql/`, section 15 |
| Tests | File 10 |

# 20. Conclusion and Future Scope

`SKIP LOCKED` turns slot allocation into a queue-free operation: requests never collide and never wait for each other. Triggers and partial unique indexes keep the gate logs consistent and enforce fines and blocking automatically. Future work includes price-based allocation (dynamic tariffs at peak hours), mobile check-in by QR code, EV charging sessions as a separate metered entity, and feeding sensor occupancy from MongoDB back into allocation.

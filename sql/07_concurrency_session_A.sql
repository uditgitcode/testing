-- =====================================================================
-- PROJECT 6 : Concurrency demo – SESSION A   (start SESSION B ~1 s later)
-- Part 1  two users request a slot in the same zone at the same time -> SKIP LOCKED gives different slots, nobody waits
-- Part 2  two users request the SAME named slot -> B waits for A's row lock, then gets RESERVATION_CONFLICT
-- Part 3  failure case: A's transaction fails after allocating -> ROLLBACK releases the slot -> B can take it
-- Demo day: CURRENT_DATE + 9
-- =====================================================================
\pset pager off
\set D '(CURRENT_DATE + 9)'
DELETE FROM reservation WHERE start_ts::date = CURRENT_DATE + 9;
SELECT u.member_id AS ua, v.reg_no AS ca FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 4 LIMIT 1 \gset
SELECT u.member_id AS ua2, v.reg_no AS ca2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 6 LIMIT 1 \gset
SELECT u.member_id AS ua3, v.reg_no AS ca3 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 8 LIMIT 1 \gset

\echo '==== PART 1: dynamic allocation with FOR UPDATE SKIP LOCKED ===='
-- t=0  A1
BEGIN;
CALL sp_allocate_slot(:'ua', :'ca', :D + TIME '09:00', :D + TIME '17:00', 'STAFF', NULL, NULL);
SELECT clock_timestamp() AS a_allocated_at;
SELECT pg_sleep(3);
-- t=3  A2
COMMIT;

\echo '==== PART 2: same named slot B1-020 ===='
-- t=3  A3
BEGIN;
CALL sp_reserve_slot(:'ua2', :'ca2', 'B1-020', :D + TIME '10:00', :D + TIME '14:00', NULL);
SELECT pg_sleep(3);
-- t=6  A4
COMMIT;

\echo '==== PART 3: allocation followed by a failure -> ROLLBACK frees the slot ===='
-- t=6  A5
BEGIN;
CALL sp_allocate_slot(:'ua3', :'ca3', :D + TIME '18:00', :D + TIME '22:00', 'STAFF', NULL, NULL);
SELECT s.slot_code AS a_held_slot FROM reservation r JOIN parking_slot s USING (slot_id) JOIN vehicle v USING (vehicle_id)
 WHERE v.reg_no = :'ca3' AND r.start_ts::date = CURRENT_DATE + 9;
SELECT pg_sleep(2);
-- t=8  A6  e.g. payment-gateway / application error after the slot was taken
SELECT 1 / 0 AS simulated_failure;
ROLLBACK;
\echo 'A: rolled back – the slot A held is free again'
SELECT pg_sleep(3);
SELECT u.member_id, s.slot_code, r.start_ts::time AS from_t, r.end_ts::time AS to_t
FROM reservation r JOIN app_user u USING (user_id) JOIN parking_slot s USING (slot_id)
WHERE r.start_ts::date = CURRENT_DATE + 9 ORDER BY r.start_ts, s.slot_code;

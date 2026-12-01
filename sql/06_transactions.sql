-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 06    : Transactions – allocation, release, failure + ROLLBACK, SAVEPOINT (CO3)
-- ERROR lines are EXPECTED. Re-runnable: demo day = CURRENT_DATE + 8.
-- =====================================================================
\pset pager off
\set D '(CURRENT_DATE + 8)'

-- ---------------------------------------------------------------- clean previous runs
BEGIN;
CREATE TEMP TABLE demo_entries AS SELECT entry_id FROM entry_log WHERE entry_ts::date = CURRENT_DATE + 8;
DELETE FROM payment   WHERE violation_id IN (SELECT violation_id FROM violation WHERE entry_id IN (SELECT entry_id FROM demo_entries));
DELETE FROM violation WHERE entry_id IN (SELECT entry_id FROM demo_entries);
DELETE FROM payment   WHERE exit_id IN (SELECT exit_id FROM exit_log WHERE entry_id IN (SELECT entry_id FROM demo_entries));
DELETE FROM exit_log  WHERE entry_id IN (SELECT entry_id FROM demo_entries);
DELETE FROM entry_log WHERE entry_id IN (SELECT entry_id FROM demo_entries);
DELETE FROM reservation WHERE start_ts::date = CURRENT_DATE + 8;
DELETE FROM pass WHERE pass_code LIKE 'DEMO%';
UPDATE parking_slot SET status = 'ACTIVE' WHERE slot_code = 'B1-010';
UPDATE app_user u SET is_blocked = (SELECT count(*) >= 3 FROM violation vi JOIN vehicle v USING (vehicle_id) WHERE v.owner_user_id = u.user_id AND vi.status = 'UNPAID');
DROP TABLE demo_entries;
COMMIT;

-- fixtures: four unblocked employees with a car
SELECT u.member_id AS e1, v.reg_no AS c1 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id LIMIT 1 \gset
SELECT u.member_id AS e2, v.reg_no AS c2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 1 LIMIT 1 \gset
SELECT u.member_id AS e3, v.reg_no AS c3 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 2 LIMIT 1 \gset
SELECT u.member_id AS e4, v.reg_no AS c4 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 3 LIMIT 1 \gset

-- =====================================================================
\echo '#### T1  Reserve named slot B1-005 09:00-17:00 for employee 1 (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_reserve_slot(:'e1', :'c1', 'B1-005', :D + TIME '09:00', :D + TIME '17:00', NULL);
COMMIT;

\echo '#### T2  Employee 2 asks for the same slot 10:00-12:00 -> RESERVATION_CONFLICT -> ROLLBACK'
BEGIN;
CALL sp_reserve_slot(:'e2', :'c2', 'B1-005', :D + TIME '10:00', :D + TIME '12:00', NULL);   -- ERROR
ROLLBACK;

-- =====================================================================
\echo '#### T3  DYNAMIC ALLOCATION: three employees, same window, staff zone preferred -> three DIFFERENT slots (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_allocate_slot(:'e2', :'c2', :D + TIME '09:00', :D + TIME '17:00', 'STAFF', NULL, NULL);
CALL sp_allocate_slot(:'e3', :'c3', :D + TIME '09:00', :D + TIME '17:00', 'STAFF', NULL, NULL);
CALL sp_allocate_slot(:'e4', :'c4', :D + TIME '09:00', :D + TIME '17:00', 'STAFF', NULL, NULL);
COMMIT;
SELECT u.member_id, s.slot_code, r.start_ts, r.end_ts, r.status FROM reservation r JOIN app_user u USING (user_id) JOIN parking_slot s USING (slot_id)
WHERE r.start_ts::date = :D ORDER BY s.slot_code;

-- =====================================================================
\echo '#### T4  Gate entry 09:05 -> exit 18:10 (1 h 10 min after the reservation ended) -> automatic OVERSTAY violation (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_record_entry(:'c1', 'G1', (:D + TIME '09:05')::timestamp, NULL);
CALL sp_record_exit(:'c1', 'G2', (:D + TIME '18:10')::timestamp, NULL);
COMMIT;
SELECT r.status AS reservation_status, e.is_open, x.exit_ts, vi.violation_type, vi.fine, vi.status
FROM reservation r JOIN entry_log e USING (reservation_id) JOIN exit_log x USING (entry_id) LEFT JOIN violation vi ON vi.entry_id = e.entry_id
JOIN vehicle v ON v.vehicle_id = e.vehicle_id WHERE v.reg_no = :'c1' AND r.start_ts::date = :D;

-- =====================================================================
\echo '#### T5  FAILURE CASE: the same car is entered twice (gate glitch) -> rejected (already inside with an ACTIVE reservation; uq_vehicle_inside is the last guard) -> ROLLBACK'
-- =====================================================================
BEGIN;
CALL sp_record_entry(:'c2', 'G1', (:D + TIME '09:00')::timestamp, NULL);
CALL sp_record_entry(:'c2', 'G3', (:D + TIME '09:02')::timestamp, NULL);        -- ERROR: car is already inside
ROLLBACK;                                                                        -- first entry undone as well
SELECT count(*) AS c2_entries_saved FROM entry_log e JOIN vehicle v USING (vehicle_id) WHERE v.reg_no = :'c2' AND e.entry_ts::date = :D;

-- =====================================================================
\echo '#### T6  SAVEPOINT – visitor: pass issued, too-early entry fails, retry inside the window succeeds (COMMIT)'
-- =====================================================================
SELECT v.reg_no AS vv, v.vehicle_id AS vvid, vi.visitor_id AS vis FROM vehicle v JOIN visitor vi ON vi.visitor_id = v.visitor_id
 WHERE v.vehicle_type = 'CAR' ORDER BY v.vehicle_id LIMIT 1 \gset
SELECT user_id AS guard FROM app_user WHERE user_type = 'SECURITY' LIMIT 1 \gset
BEGIN;
INSERT INTO pass(pass_code, visitor_id, vehicle_id, zone_id, valid_from, valid_to, issued_by)
SELECT 'DEMO-P1', :vis, :vvid, zone_id, :D + TIME '11:00', :D + TIME '14:00', :guard FROM parking_zone WHERE zone_code = 'Z-VIS';
SAVEPOINT pass_issued;
CALL sp_record_entry(:'vv', 'G3', (:D + TIME '10:15')::timestamp, NULL);        -- ERROR: pass not yet valid
ROLLBACK TO SAVEPOINT pass_issued;                                              -- keep the pass
CALL sp_record_entry(:'vv', 'G3', (:D + TIME '11:05')::timestamp, NULL);
CALL sp_record_exit(:'vv', 'G3', (:D + TIME '13:20')::timestamp, NULL);
COMMIT;
SELECT p.pass_code, p.status, x.fee FROM pass p JOIN entry_log e USING (pass_id) JOIN exit_log x USING (entry_id) WHERE p.pass_code = 'DEMO-P1';

-- =====================================================================
\echo '#### T7  Repeated violations BLOCK the user; paying one UNBLOCKS (inspect, then ROLLBACK)'
-- =====================================================================
BEGIN;
INSERT INTO violation(vehicle_id, violation_type, detected_at, fine)
SELECT v.vehicle_id, t, now(), 500 FROM vehicle v, unnest(ARRAY['NO_PERMIT','BLOCKING']) t WHERE v.reg_no = :'c1';
SELECT member_id, is_blocked FROM app_user WHERE member_id = :'e1';                            -- TRUE (3 unpaid incl. overstay)
CALL sp_allocate_slot(:'e1', :'c1', :D + TIME '19:00', :D + TIME '21:00', NULL, NULL, NULL);    -- ERROR: USER_BLOCKED
ROLLBACK;
BEGIN;
INSERT INTO violation(vehicle_id, violation_type, detected_at, fine)
SELECT v.vehicle_id, t, now(), 500 FROM vehicle v, unnest(ARRAY['NO_PERMIT','BLOCKING']) t WHERE v.reg_no = :'c1';
SELECT violation_id AS vpay FROM violation vi JOIN vehicle v USING (vehicle_id) WHERE v.reg_no = :'c1' AND vi.status = 'UNPAID' ORDER BY violation_id DESC LIMIT 1 \gset
CALL sp_pay_violation(:vpay, 'UPI');
SELECT member_id, is_blocked FROM app_user WHERE member_id = :'e1';                            -- FALSE again
ROLLBACK;

-- =====================================================================
\echo '#### T8  Cursor job: reservations not used 30 min after start become NO_SHOW (simulated clock, ROLLBACK)'
-- =====================================================================
BEGIN;
CALL sp_release_no_shows((:D + TIME '10:00')::timestamp, NULL);
SELECT u.member_id, s.slot_code, r.status FROM reservation r JOIN app_user u USING (user_id) JOIN parking_slot s USING (slot_id)
WHERE r.start_ts::date = :D ORDER BY s.slot_code;
ROLLBACK;

-- =====================================================================
\echo '#### T9  Slot B1-010 taken out of service -> its future BOOKED reservations are cancelled by trigger (ROLLBACK)'
-- =====================================================================
BEGIN;
CALL sp_reserve_slot(:'e4', :'c4', 'B1-010', :D + TIME '18:00', :D + TIME '20:00', NULL);
UPDATE parking_slot SET status = 'BLOCKED' WHERE slot_code = 'B1-010';
SELECT s.slot_code, r.start_ts, r.status FROM reservation r JOIN parking_slot s USING (slot_id) WHERE s.slot_code = 'B1-010' AND r.start_ts::date = :D;
ROLLBACK;

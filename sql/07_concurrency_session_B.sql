-- =====================================================================
-- PROJECT 6 : Concurrency demo – SESSION B   (start ~1 s after SESSION A)
-- =====================================================================
\pset pager off
\set D '(CURRENT_DATE + 9)'
SELECT u.member_id AS ub, v.reg_no AS cb FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 5 LIMIT 1 \gset
SELECT u.member_id AS ub2, v.reg_no AS cb2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 7 LIMIT 1 \gset
SELECT u.member_id AS ub3, v.reg_no AS cb3 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 9 LIMIT 1 \gset

\echo '==== PART 1 ===='
-- t=1  B1  same zone, same window, while A still holds its slot row -> SKIP LOCKED returns the NEXT slot immediately
BEGIN;
SELECT clock_timestamp() AS b_started;
CALL sp_allocate_slot(:'ub', :'cb', :D + TIME '09:00', :D + TIME '17:00', 'STAFF', NULL, NULL);
SELECT clock_timestamp() AS b_allocated_at;      -- no waiting: B finished before A committed
COMMIT;

\echo '==== PART 2 ===='
SELECT pg_sleep(2.5);
-- t=4  B2  explicit request for the slot A is reserving -> blocks on the row lock taken by the validation trigger
BEGIN;
SELECT clock_timestamp() AS b_waiting_since;
CALL sp_reserve_slot(:'ub2', :'cb2', 'B1-020', :D + TIME '12:00', :D + TIME '16:00', NULL);
-- t=6  A committed -> B re-checks -> RESERVATION_CONFLICT
ROLLBACK;
SELECT clock_timestamp() AS b_done;

\echo '==== PART 3 ===='
SELECT pg_sleep(1);
-- t=7  B3  A holds a slot for 18-22 (not committed). B is allocated a DIFFERENT slot because A's is locked.
BEGIN;
CALL sp_allocate_slot(:'ub3', :'cb3', :D + TIME '18:00', :D + TIME '22:00', 'STAFF', NULL, NULL);
ROLLBACK;
SELECT pg_sleep(2);
-- t=10 B4  A has rolled back: the same request now gets the slot A had (the best one) – nothing was leaked
BEGIN;
CALL sp_allocate_slot(:'ub3', :'cb3', :D + TIME '18:00', :D + TIME '22:00', 'STAFF', NULL, NULL);
COMMIT;

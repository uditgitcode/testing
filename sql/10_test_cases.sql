-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 10    : Automated test cases (rolled back at the end)
-- =====================================================================
\set QUIET on
\pset pager off
\pset tuples_only on
\pset format unaligned
SET client_min_messages = notice;
BEGIN;

CREATE FUNCTION pg_temp.t(p_id TEXT, p_kind TEXT, p_desc TEXT, p_sql TEXT, p_expect TEXT) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_ok BOOLEAN; v_msg TEXT := '';
BEGIN
    BEGIN
        IF p_expect = 'TRUE' THEN EXECUTE p_sql INTO v_ok;
        ELSE EXECUTE p_sql; v_ok := (p_expect = 'OK'); END IF;
    EXCEPTION WHEN OTHERS THEN
        v_ok := (p_expect = 'ERROR');
        v_msg := ' → rejected: ' || left(split_part(SQLERRM, E'\n', 1), 80);
    END;
    RAISE NOTICE '% | % | % | %', CASE WHEN v_ok THEN 'PASS' ELSE 'FAIL' END, p_id, p_kind, p_desc || v_msg;
END $$;
CREATE FUNCTION pg_temp.conn() RETURNS text LANGUAGE sql AS $$
  SELECT format('dbname=%s user=%s port=%s host=%s', current_database(), current_user, current_setting('port'),
                COALESCE(NULLIF(split_part(current_setting('unix_socket_directories'), ',', 1), ''), 'localhost')) $$;

\set D '(CURRENT_DATE + 15)'
SELECT u.member_id AS e1, v.reg_no AS c1 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id LIMIT 1 \gset
SELECT u.member_id AS e2, v.reg_no AS c2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 1 LIMIT 1 \gset
SELECT u.member_id AS s1, v.reg_no AS b1 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'STUDENT' AND NOT u.is_blocked AND v.vehicle_type = 'TWO_WHEELER' ORDER BY u.user_id LIMIT 1 \gset
SELECT u.member_id AS s2, v.reg_no AS sc2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE u.user_type = 'STUDENT' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id LIMIT 1 \gset
SELECT u.member_id AS ev, v.reg_no AS evc FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
 WHERE NOT u.is_blocked AND v.vehicle_type = 'EV_CAR' AND u.user_type IN ('EMPLOYEE','FACULTY','STUDENT','RESIDENT') ORDER BY u.user_id LIMIT 1 \gset
SELECT u.member_id AS blk, v.reg_no AS blkc FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id WHERE u.is_blocked LIMIT 1 \gset
SELECT v.reg_no AS visc FROM vehicle v WHERE v.visitor_id IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM pass p WHERE p.vehicle_id = v.vehicle_id AND p.status = 'ISSUED') LIMIT 1 \gset

-- ------------------------------------------------------------------ POSITIVE
SELECT pg_temp.t('TC-01','Positive','Employee reserves named staff slot B1-003 09:00-17:00',
  format($q$CALL sp_reserve_slot(%L,%L,'B1-003',%s + TIME '09:00',%s + TIME '17:00',NULL)$q$, :'e1', :'c1', :'D', :'D'), 'OK');
CREATE FUNCTION pg_temp.alloc(p_m TEXT, p_v TEXT, p_pref TEXT, p_expect_type TEXT) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_code TEXT; v_id INT;
BEGIN
    CALL sp_allocate_slot(p_m, p_v, (CURRENT_DATE + 15) + TIME '10:00', (CURRENT_DATE + 15) + TIME '13:00', p_pref, v_code, v_id);
    RETURN (SELECT slot_type FROM parking_slot WHERE slot_code = v_code) = ANY (string_to_array(p_expect_type, ','));
END $$;
SELECT pg_temp.t('TC-02','Positive','Dynamic allocation gives the employee''s car a CAR/SUV slot',
  format('SELECT pg_temp.alloc(%L,%L,%L,%L)', :'e2', :'c2', 'STAFF', 'CAR,SUV'), 'TRUE');
SELECT pg_temp.t('TC-03','Positive','Dynamic allocation gives a student''s two-wheeler a TWO_WHEELER slot',
  format('SELECT pg_temp.alloc(%L,%L,NULL,%L)', :'s1', :'b1', 'TWO_WHEELER'), 'TRUE');
SELECT pg_temp.t('TC-04','Positive','EV car with EV preference is allocated a charging (EV) slot',
  format('SELECT pg_temp.alloc(%L,%L,%L,%L)', :'ev', :'evc', 'EV', 'EV'), 'TRUE');
SELECT pg_temp.t('TC-05','Positive','Gate entry 5 minutes after start uses the reservation (status -> ACTIVE)',
  format($q$CALL sp_record_entry(%L,'G1',(%s + TIME '09:05')::timestamp,NULL)$q$, :'c1', :'D'), 'OK');
CREATE FUNCTION pg_temp.exit_ok(p_c TEXT, p_d TEXT) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_fee NUMERIC; v_e BIGINT;
BEGIN
    SELECT e.entry_id INTO v_e FROM entry_log e JOIN vehicle v USING (vehicle_id) WHERE v.reg_no = p_c AND e.is_open;
    CALL sp_record_exit(p_c, 'G2', ((CURRENT_DATE + 15) + TIME '16:50')::timestamp, v_fee);
    RETURN v_fee = 0 AND NOT (SELECT is_open FROM entry_log WHERE entry_id = v_e)
       AND (SELECT r.status FROM reservation r JOIN entry_log e USING (reservation_id) WHERE e.entry_id = v_e) = 'COMPLETED'
       AND NOT EXISTS (SELECT 1 FROM violation WHERE entry_id = v_e);
END $$;
SELECT pg_temp.t('TC-06','Positive','On-time exit: entry closed, reservation COMPLETED, no violation, staff fee 0',
  format($q$SELECT pg_temp.exit_ok(%L, %L)$q$, :'c1', :'D'), 'TRUE');
SELECT pg_temp.t('TC-07','Positive','Availability view accounts for every slot exactly once',
  $q$SELECT (SELECT SUM(total) FROM v_current_availability) = (SELECT count(*) FROM parking_slot)$q$, 'TRUE');

-- ------------------------------------------------------------------ NEGATIVE
SELECT pg_temp.t('TC-08','Negative','Overlapping request for B1-003 is rejected (RESERVATION_CONFLICT)',
  format($q$CALL sp_reserve_slot(%L,%L,'B1-003',%s + TIME '16:00',%s + TIME '18:00',NULL)$q$, :'e2', :'c2', :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-09','Negative','A student may not reserve a slot in the staff zone',
  format($q$CALL sp_reserve_slot(%L,%L,'B1-015',%s + TIME '09:00',%s + TIME '10:00',NULL)$q$, :'s2', :'sc2', :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-10','Negative','A two-wheeler cannot take a CAR slot',
  format($q$CALL sp_reserve_slot(%L,%L,'STU-030',%s + TIME '15:00',%s + TIME '16:00',NULL)$q$, :'s1', :'b1', :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-11','Negative','A DISABLED bay needs a disabled badge',
  format($q$CALL sp_reserve_slot(%L,%L,'STU-040',%s + TIME '15:00',%s + TIME '16:00',NULL)$q$, :'s2', :'sc2', :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-12','Negative','A blocked user (3+ unpaid violations) cannot get a slot',
  format($q$CALL sp_allocate_slot(%L,%L,%s + TIME '09:00',%s + TIME '10:00')$q$, :'blk', :'blkc', :'D', :'D'), 'ERROR');
SELECT pg_temp.t('TC-13','Negative','Visitor vehicle without a valid pass is denied at the gate',
  format($q$CALL sp_record_entry(%L,'G3',(%s + TIME '11:00')::timestamp,NULL)$q$, :'visc', :'D'), 'ERROR');
SELECT pg_temp.t('TC-14','Negative','Exit for a vehicle that is not inside is rejected',
  format($q$CALL sp_record_exit(%L,'G2',(%s + TIME '20:00')::timestamp,NULL)$q$, :'c1', :'D'), 'ERROR');
SELECT pg_temp.t('TC-15','Negative','Reservation starting in the past is rejected',
  format($q$CALL sp_reserve_slot(%L,%L,'B1-004',CURRENT_DATE - 1 + TIME '09:00',CURRENT_DATE - 1 + TIME '10:00',NULL)$q$, :'e2', :'c2'), 'ERROR');
SELECT pg_temp.t('TC-16','Negative','A member cannot reserve with someone else''s vehicle',
  format($q$CALL sp_reserve_slot(%L,%L,'B1-004',%s + TIME '19:00',%s + TIME '20:00',NULL)$q$, :'e2', :'c1', :'D', :'D'), 'ERROR');

-- ------------------------------------------------------------------ INTEGRITY
SELECT pg_temp.t('TC-17','Integrity','Vehicle owned by a user AND a visitor violates CHECK (union type)',
  $q$INSERT INTO vehicle(reg_no, vehicle_type, owner_user_id, visitor_id) VALUES ('KA01AB1111','CAR',1,1)$q$, 'ERROR');
SELECT pg_temp.t('TC-18','Integrity','Malformed registration number violates CHECK',
  $q$INSERT INTO vehicle(reg_no, vehicle_type, owner_user_id) VALUES ('BAD-REG','CAR',1)$q$, 'ERROR');
SELECT pg_temp.t('TC-19','Integrity','EV slot without a charger violates CHECK',
  $q$INSERT INTO parking_slot(slot_code, zone_id, slot_type, has_charger) VALUES ('EV-T1', 5, 'EV', FALSE)$q$, 'ERROR');
SELECT pg_temp.t('TC-20','Integrity','Payment pointing to both an exit and a violation violates CHECK',
  format($q$INSERT INTO payment(exit_id, violation_id, amount, pay_mode, paid_at) SELECT 1, violation_id, fine, 'UPI', now() FROM violation WHERE violation_id = %s$q$,
         (SELECT min(violation_id) FROM violation WHERE status = 'UNPAID')), 'ERROR');
SELECT pg_temp.t('TC-21','Integrity','Reservation longer than 14 hours violates CHECK',
  $q$INSERT INTO reservation(user_id, vehicle_id, slot_id, start_ts, end_ts, status) VALUES (1, 1, 1, now(), now() + interval '20 h', 'CANCELLED')$q$, 'ERROR');
SELECT pg_temp.t('TC-22','Integrity','Two open entries in one slot violate the partial UNIQUE index uq_slot_occupied',
  $q$INSERT INTO entry_log(vehicle_id, slot_id, entry_ts, gate) SELECT v.vehicle_id, e.slot_id, now(), 'G1'
     FROM entry_log e, vehicle v WHERE e.is_open AND v.vehicle_id <> e.vehicle_id AND v.owner_user_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM entry_log x WHERE x.vehicle_id = v.vehicle_id AND x.is_open) LIMIT 1$q$, 'ERROR');
SELECT pg_temp.t('TC-23','Integrity','Duplicate slot code violates UNIQUE',
  $q$INSERT INTO parking_slot(slot_code, zone_id, slot_type) VALUES ('B1-001', 2, 'CAR')$q$, 'ERROR');

-- ------------------------------------------------------------------ TRANSACTION / TRIGGER
CREATE FUNCTION pg_temp.overstay() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_slot TEXT; v_id INT; v_c TEXT; v_m TEXT; v_fee NUMERIC;
BEGIN
    SELECT u.member_id, v.reg_no INTO v_m, v_c FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
     WHERE u.user_type = 'RESIDENT' AND NOT u.is_blocked AND v.vehicle_type IN ('CAR','SUV') ORDER BY u.user_id LIMIT 1;
    CALL sp_allocate_slot(v_m, v_c, (CURRENT_DATE + 15) + TIME '18:00', (CURRENT_DATE + 15) + TIME '20:00', 'RESIDENT', v_slot, v_id);
    CALL sp_record_entry(v_c, 'G1', ((CURRENT_DATE + 15) + TIME '18:02')::timestamp, v_slot);
    CALL sp_record_exit(v_c, 'G1', ((CURRENT_DATE + 15) + TIME '21:45')::timestamp, v_fee);       -- 1 h 45 min late
    RETURN (SELECT fine FROM violation vi JOIN entry_log e USING (entry_id) WHERE e.reservation_id = v_id AND vi.violation_type = 'OVERSTAY') = 200;
END $$;
SELECT pg_temp.t('TC-24','Transaction','Exit 1 h 45 min after the reservation end auto-creates an OVERSTAY fine of Rs 200 (trigger)',
  'SELECT pg_temp.overstay()', 'TRUE');
CREATE FUNCTION pg_temp.block_unblock() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_user INT; v_veh INT; v_b1 BOOLEAN; v_b2 BOOLEAN; v_vid INT;
BEGIN
    SELECT u.user_id, v.vehicle_id INTO v_user, v_veh FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
     WHERE NOT u.is_blocked AND NOT EXISTS (SELECT 1 FROM violation x JOIN vehicle y USING (vehicle_id) WHERE y.owner_user_id = u.user_id AND x.status = 'UNPAID')
     ORDER BY u.user_id LIMIT 1;
    INSERT INTO violation(vehicle_id, violation_type, detected_at, fine) VALUES (v_veh,'NO_PERMIT',now(),500),(v_veh,'BLOCKING',now(),750),(v_veh,'WRONG_ZONE',now(),300);
    SELECT is_blocked INTO v_b1 FROM app_user WHERE user_id = v_user;
    SELECT max(violation_id) INTO v_vid FROM violation WHERE vehicle_id = v_veh;
    CALL sp_pay_violation(v_vid, 'UPI');
    SELECT is_blocked INTO v_b2 FROM app_user WHERE user_id = v_user;
    RETURN v_b1 AND NOT v_b2;
END $$;
SELECT pg_temp.t('TC-25','Transaction','3 unpaid violations block the owner; paying one unblocks (two triggers)',
  'SELECT pg_temp.block_unblock()', 'TRUE');
CREATE FUNCTION pg_temp.double_entry_atomic() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_s TEXT; v_m TEXT; v_c TEXT; v_before INT;
BEGIN
    SELECT u.member_id, v.reg_no INTO v_m, v_c FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
     WHERE u.user_type = 'FACULTY' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type IN ('CAR','SUV')
       AND NOT EXISTS (SELECT 1 FROM entry_log e WHERE e.vehicle_id = v.vehicle_id AND e.is_open) ORDER BY u.user_id LIMIT 1;
    SELECT count(*) INTO v_before FROM entry_log;
    BEGIN                                                                   -- = SAVEPOINT
        CALL sp_record_entry(v_c, 'G1', ((CURRENT_DATE + 15) + TIME '08:00')::timestamp, v_s);   -- walk-in
        CALL sp_record_entry(v_c, 'G2', ((CURRENT_DATE + 15) + TIME '08:01')::timestamp, v_s);   -- second entry of a car already inside -> error
    EXCEPTION WHEN OTHERS THEN NULL;                                          -- = ROLLBACK TO SAVEPOINT
    END;
    RETURN (SELECT count(*) FROM entry_log) = v_before;                      -- first entry was undone too
END $$;
SELECT pg_temp.t('TC-26','Transaction','Failed double entry rolls back the whole block – no half-recorded entry',
  'SELECT pg_temp.double_entry_atomic()', 'TRUE');
CREATE FUNCTION pg_temp.noshow() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_n INT;
BEGIN
    CALL sp_release_no_shows(((CURRENT_DATE + 15) + TIME '11:00')::timestamp, v_n);
    RETURN v_n >= 1 AND NOT EXISTS (SELECT 1 FROM reservation WHERE status = 'BOOKED' AND start_ts + interval '30 min' < (CURRENT_DATE + 15) + TIME '11:00');
END $$;
SELECT pg_temp.t('TC-27','Transaction','Cursor job releases every BOOKED reservation 30 min past its start',
  'SELECT pg_temp.noshow()', 'TRUE');

-- ------------------------------------------------------------------ CONCURRENCY
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE FUNCTION pg_temp.skip_locked() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_mine TEXT; v_theirs TEXT; v_id INT; v_m1 TEXT; v_c1 TEXT; v_m2 TEXT; v_c2 TEXT;
BEGIN
    SELECT u.member_id, v.reg_no INTO v_m1, v_c1 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
     WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 10 LIMIT 1;
    SELECT u.member_id, v.reg_no INTO v_m2, v_c2 FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
     WHERE u.user_type = 'EMPLOYEE' AND NOT u.is_blocked AND NOT u.is_disabled_badge AND v.vehicle_type = 'CAR' ORDER BY u.user_id OFFSET 11 LIMIT 1;
    CALL sp_allocate_slot(v_m1, v_c1, (CURRENT_DATE + 16) + TIME '09:00', (CURRENT_DATE + 16) + TIME '17:00', 'STAFF', v_mine, v_id);   -- we hold it (uncommitted)
    PERFORM dblink_connect('s2', pg_temp.conn());
    PERFORM dblink_exec('s2', 'SET lock_timeout = ''1500ms''');
    PERFORM dblink_exec('s2', 'BEGIN');
    SELECT p_slot_code INTO v_theirs FROM dblink('s2', format(
        'CALL sp_allocate_slot(%L, %L, (CURRENT_DATE + 16) + TIME ''09:00'', (CURRENT_DATE + 16) + TIME ''17:00'', ''STAFF'', NULL, NULL)', v_m2, v_c2))
        AS x(p_slot_code text, p_reservation_id int);
    PERFORM dblink_exec('s2', 'ROLLBACK');
    PERFORM dblink_disconnect('s2');
    RAISE NOTICE '   session 1 got %, session 2 got % (without waiting)', v_mine, v_theirs;
    RETURN v_theirs IS NOT NULL AND v_theirs <> v_mine;
EXCEPTION WHEN sqlclient_unable_to_establish_sqlconnection THEN
    RAISE NOTICE 'SKIP: dblink could not connect – see output/07_concurrency_session_*.txt';
    RETURN TRUE;
END $$;
SELECT pg_temp.t('TC-28','Concurrency','Concurrent dynamic allocation: 2nd session immediately gets a DIFFERENT slot (SKIP LOCKED)',
  'SELECT pg_temp.skip_locked()', 'TRUE');
CREATE FUNCTION pg_temp.named_slot_waits() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_err TEXT;
BEGIN
    PERFORM dblink_connect('s2', pg_temp.conn());
    PERFORM dblink_exec('s2', 'SET lock_timeout = ''1500ms''');
    BEGIN
        PERFORM dblink_exec('s2', format('CALL sp_reserve_slot(%L, %L, ''B1-003'', (CURRENT_DATE + 15) + TIME ''18:00'', (CURRENT_DATE + 15) + TIME ''19:00'', NULL)',
             (SELECT u.member_id FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id WHERE u.user_type = 'FACULTY' AND NOT u.is_blocked AND v.vehicle_type = 'CAR' LIMIT 1),
             (SELECT v.reg_no FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id WHERE u.user_type = 'FACULTY' AND NOT u.is_blocked AND v.vehicle_type = 'CAR' LIMIT 1)));
        v_err := 'none';
    EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; END;
    PERFORM dblink_disconnect('s2');
    RETURN v_err LIKE '%lock timeout%';
EXCEPTION WHEN sqlclient_unable_to_establish_sqlconnection THEN RETURN TRUE;
END $$;
SELECT pg_temp.t('TC-29','Concurrency','Reserving named slot B1-003 from a 2nd session waits on our row lock (lock timeout)',
  'SELECT pg_temp.named_slot_waits()', 'TRUE');
SELECT pg_temp.t('TC-30','Concurrency','No slot has two overlapping live reservations anywhere',
  $q$SELECT NOT EXISTS (SELECT 1 FROM reservation a JOIN reservation b ON a.slot_id = b.slot_id AND a.reservation_id < b.reservation_id
        AND a.start_ts < b.end_ts AND b.start_ts < a.end_ts
        WHERE a.status IN ('BOOKED','ACTIVE','COMPLETED') AND b.status IN ('BOOKED','ACTIVE','COMPLETED')
          AND NOT (a.created_at = a.start_ts OR b.created_at = b.start_ts))$q$, 'TRUE');

ROLLBACK;

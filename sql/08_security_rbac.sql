-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 08    : Security – RBAC (security / admin / user), RLS, SQL injection (CO3)
-- "permission denied" lines are EXPECTED negative tests.
-- =====================================================================
\pset pager off

DO $$
DECLARE r TEXT;
BEGIN
  FOREACH r IN ARRAY ARRAY['p6_parker','p6_security','p6_facility','p6_admin'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN EXECUTE format('CREATE ROLE %I NOLOGIN', r); END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p6_user_demo')  THEN CREATE ROLE p6_user_demo  LOGIN PASSWORD 'Usr#Demo2026'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p6_guard_demo') THEN CREATE ROLE p6_guard_demo LOGIN PASSWORD 'Grd#Demo2026'; END IF;
END $$;
GRANT p6_parker TO p6_user_demo;  GRANT p6_security TO p6_guard_demo;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL PROCEDURES IN SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO p6_parker, p6_security, p6_facility, p6_admin;

-- Parker (student / employee / resident): availability, own reservations, book via procedures, pay fines
GRANT SELECT ON parking_zone, v_current_availability TO p6_parker;
GRANT SELECT ON reservation TO p6_parker;
GRANT SELECT (user_id, member_id) ON app_user TO p6_parker;                               -- needed by the RLS policy
GRANT EXECUTE ON PROCEDURE sp_reserve_slot, sp_allocate_slot, sp_pay_violation TO p6_parker;
GRANT EXECUTE ON FUNCTION fn_slot_free(INT, TIMESTAMP, TIMESTAMP, INT), fn_zone_occupancy(TEXT) TO p6_parker;

-- Security staff: gates, passes, violations, who is inside – NOT payments or user phone numbers
GRANT SELECT ON vehicle, parking_slot, parking_zone, pass, visitor, v_vehicles_inside, v_slot_status TO p6_security;
GRANT INSERT ON pass, visitor, violation TO p6_security;
GRANT USAGE ON SEQUENCE pass_pass_id_seq, visitor_visitor_id_seq, violation_violation_id_seq TO p6_security;
GRANT SELECT (user_id, member_id, full_name, user_type, is_blocked) ON app_user TO p6_security;
GRANT UPDATE (is_blocked) ON app_user TO p6_security;                                     -- via the blocking trigger
GRANT SELECT ON violation TO p6_security;
GRANT EXECUTE ON PROCEDURE sp_record_entry, sp_record_exit TO p6_security;

-- Facility management: capacity planning, slot maintenance, analytics
GRANT SELECT ON ALL TABLES IN SCHEMA public TO p6_facility;
GRANT UPDATE (status) ON parking_slot TO p6_facility;
GRANT UPDATE (status) ON reservation TO p6_facility;                                       -- slot-blocked trigger cancels bookings
GRANT EXECUTE ON PROCEDURE sp_release_no_shows TO p6_facility;
REVOKE SELECT ON app_user FROM p6_facility;                                                -- analytics without personal data
GRANT SELECT (user_id, user_type) ON app_user TO p6_facility;

-- Administrator
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO p6_admin;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO p6_admin;
GRANT EXECUTE ON ALL PROCEDURES IN SCHEMA public TO p6_admin;
REVOKE UPDATE, DELETE ON payment, exit_log, entry_log FROM p6_admin;                       -- gate & money logs are append-only

-- RLS: a parker sees only his/her own reservations
ALTER TABLE reservation ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pol_own_res ON reservation;
DROP POLICY IF EXISTS pol_staff_res ON reservation;
CREATE POLICY pol_own_res ON reservation FOR SELECT TO p6_parker
  USING (user_id = (SELECT user_id FROM app_user WHERE member_id = current_setting('app.member_id', true)));
CREATE POLICY pol_staff_res ON reservation FOR ALL TO p6_security, p6_facility, p6_admin USING (true) WITH CHECK (true);

\echo '--- RBAC 1: a parker inserts a reservation directly (skipping allocation rules) -> permission denied'
SET ROLE p6_user_demo;
INSERT INTO reservation(user_id, vehicle_id, slot_id, start_ts, end_ts) VALUES (1, 1, 1, now(), now() + interval '1 h');
RESET ROLE;

\echo '--- RBAC 2: RLS – parker S0001 sees only own reservations'
SET ROLE p6_user_demo;
SET app.member_id = 'S0001';
SELECT count(*) AS my_reservations, count(DISTINCT user_id) AS owners_visible FROM reservation;
RESET app.member_id;
RESET ROLE;

\echo '--- RBAC 3: security guard cannot read payments or phone numbers'
SET ROLE p6_guard_demo;
SELECT * FROM payment LIMIT 1;
SELECT phone FROM app_user LIMIT 1;
SELECT reg_no, slot_code, zone_code FROM v_vehicles_inside LIMIT 3;          -- allowed
RESET ROLE;

\echo '--- RBAC 4: even the admin cannot rewrite gate logs'
SET ROLE p6_admin;
UPDATE exit_log SET fee = 0 WHERE exit_id = 1;
RESET ROLE;

\echo '--- Privilege matrix'
SELECT grantee, table_name, string_agg(DISTINCT privilege_type, ',') AS privileges
FROM information_schema.role_table_grants WHERE grantee LIKE 'p6_%' GROUP BY grantee, table_name ORDER BY grantee, table_name;

-- ---------------------------------------------------------------- SQL injection
CREATE OR REPLACE FUNCTION fn_find_vehicle_unsafe(p_reg TEXT)
RETURNS TABLE (reg_no VARCHAR, owner VARCHAR, phone VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE 'SELECT v.reg_no, u.full_name, u.phone FROM vehicle v JOIN app_user u ON u.user_id = v.owner_user_id
                        WHERE v.reg_no = ''' || upper(p_reg) || '''';
END $$;
CREATE OR REPLACE FUNCTION fn_find_vehicle_safe(p_reg TEXT)
RETURNS TABLE (reg_no VARCHAR, owner VARCHAR, phone VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE 'SELECT v.reg_no, u.full_name, u.phone FROM vehicle v JOIN app_user u ON u.user_id = v.owner_user_id
                        WHERE v.reg_no = $1' USING upper(p_reg);
END $$;
REVOKE ALL ON FUNCTION fn_find_vehicle_unsafe(TEXT) FROM PUBLIC;

\echo '--- the guard looks up one plate'
SELECT * FROM fn_find_vehicle_safe((SELECT reg_no FROM vehicle WHERE owner_user_id IS NOT NULL ORDER BY vehicle_id LIMIT 1));
\echo '--- tautology payload on the UNSAFE function dumps every owner and phone number'
SELECT count(*) AS leaked_rows FROM fn_find_vehicle_unsafe($$X' OR 'A'='A$$);
\echo '--- same payload on the SAFE function -> 0 rows'
SELECT count(*) AS rows FROM fn_find_vehicle_safe($$X' OR 'A'='A$$);

-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 04    : Views and indexes                                    (CO2)
-- =====================================================================

-- V1  Slot-level live status
CREATE OR REPLACE VIEW v_slot_status AS
SELECT s.slot_id, s.slot_code, z.zone_code, s.slot_type,
       CASE WHEN s.status <> 'ACTIVE' THEN s.status
            WHEN e.entry_id IS NOT NULL THEN 'OCCUPIED'
            WHEN EXISTS (SELECT 1 FROM reservation r WHERE r.slot_id = s.slot_id AND r.status = 'BOOKED'
                           AND r.start_ts < localtimestamp + INTERVAL '1 hour' AND r.end_ts > localtimestamp) THEN 'RESERVED_SOON'
            ELSE 'FREE' END AS state,
       v.reg_no AS parked_vehicle, e.entry_ts AS parked_since
FROM parking_slot s JOIN parking_zone z USING (zone_id)
LEFT JOIN entry_log e ON e.slot_id = s.slot_id AND e.is_open
LEFT JOIN vehicle v ON v.vehicle_id = e.vehicle_id;

-- V2  CURRENT AVAILABILITY by zone (required by the brief)
CREATE OR REPLACE VIEW v_current_availability AS
SELECT zone_code, slot_type,
       count(*) FILTER (WHERE state = 'FREE')          AS free_now,
       count(*) FILTER (WHERE state = 'RESERVED_SOON') AS reserved_next_hour,
       count(*) FILTER (WHERE state = 'OCCUPIED')      AS occupied,
       count(*) FILTER (WHERE state IN ('BLOCKED','RETIRED')) AS out_of_service,
       count(*)                                        AS total
FROM v_slot_status GROUP BY zone_code, slot_type;

-- V3  Completed parking sessions with duration and fee
CREATE OR REPLACE VIEW v_parking_sessions AS
SELECT e.entry_id, v.reg_no, v.vehicle_type, COALESCE(u.user_type, 'VISITOR') AS parker_type, z.zone_code, s.slot_code,
       e.entry_ts, x.exit_ts, ROUND(EXTRACT(EPOCH FROM x.exit_ts - e.entry_ts) / 60) AS minutes, x.fee,
       CASE WHEN e.reservation_id IS NOT NULL THEN 'RESERVATION' WHEN e.pass_id IS NOT NULL THEN 'PASS' ELSE 'OTHER' END AS access_via
FROM entry_log e JOIN exit_log x USING (entry_id)
JOIN vehicle v ON v.vehicle_id = e.vehicle_id LEFT JOIN app_user u ON u.user_id = v.owner_user_id
JOIN parking_slot s ON s.slot_id = e.slot_id JOIN parking_zone z ON z.zone_id = s.zone_id;

-- V4  Outstanding violations per registered owner
CREATE OR REPLACE VIEW v_unpaid_violations AS
SELECT u.member_id, u.full_name, u.is_blocked, count(*) AS unpaid, SUM(vi.fine) AS amount_due,
       string_agg(DISTINCT vi.violation_type, ', ') AS types
FROM violation vi JOIN vehicle v USING (vehicle_id) JOIN app_user u ON u.user_id = v.owner_user_id
WHERE vi.status = 'UNPAID' GROUP BY u.member_id, u.full_name, u.is_blocked;

-- V5  Security desk: vehicles inside right now (no personal phone numbers)
CREATE OR REPLACE VIEW v_vehicles_inside AS
SELECT v.reg_no, v.vehicle_type, s.slot_code, z.zone_code, e.entry_ts, localtimestamp - e.entry_ts AS parked_for,
       CASE WHEN e.pass_id IS NOT NULL THEN 'VISITOR' ELSE 'REGISTERED' END AS kind
FROM entry_log e JOIN vehicle v USING (vehicle_id) JOIN parking_slot s USING (slot_id) JOIN parking_zone z USING (zone_id)
WHERE e.is_open;

-- ------------------------------------------------------------------ INDEXES
ANALYZE;
\echo '---- EXPLAIN before index: is slot 20 free tomorrow 09:00-12:00? ----'
EXPLAIN (COSTS OFF) SELECT fn_slot_free(20, (CURRENT_DATE + 1) + TIME '09:00', (CURRENT_DATE + 1) + TIME '12:00');
EXPLAIN (COSTS OFF) SELECT 1 FROM reservation WHERE slot_id = 20 AND status IN ('BOOKED','ACTIVE','COMPLETED')
  AND start_ts < (CURRENT_DATE + 1) + TIME '12:00' AND (CURRENT_DATE + 1) + TIME '09:00' < end_ts;

-- I1  availability / overlap check (runs for every candidate slot during allocation)
CREATE INDEX idx_res_slot_time ON reservation (slot_id, start_ts, end_ts) WHERE status IN ('BOOKED','ACTIVE','COMPLETED');
-- I2  entry gate: "does this vehicle have a booking now?"
CREATE INDEX idx_res_vehicle_start ON reservation (vehicle_id, start_ts) WHERE status IN ('BOOKED','ACTIVE');
-- I3  no-show job
CREATE INDEX idx_res_booked_start ON reservation (start_ts) WHERE status = 'BOOKED';
-- I4  analytics on entries by time
CREATE INDEX idx_entry_ts ON entry_log (entry_ts);
-- I5  violations per vehicle/status (blocking rule)
CREATE INDEX idx_violation_vehicle_status ON violation (vehicle_id, status);
-- I6  visitor pass check at the gate
CREATE INDEX idx_pass_vehicle_window ON pass (vehicle_id, valid_from, valid_to) WHERE status = 'ISSUED';

ANALYZE;
\echo '---- EXPLAIN after index ----'
EXPLAIN (COSTS OFF) SELECT 1 FROM reservation WHERE slot_id = 20 AND status IN ('BOOKED','ACTIVE','COMPLETED')
  AND start_ts < (CURRENT_DATE + 1) + TIME '12:00' AND (CURRENT_DATE + 1) + TIME '09:00' < end_ts;

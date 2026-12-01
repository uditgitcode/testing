-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 09    : CO4 – star schema for parking utilisation + ETL
--   FACT_PARKING_SESSION (grain: one entry/exit pair)
--   FACT_RESERVATION     (grain: one reservation)   -> shared dimensions = galaxy
--   dim_date, dim_hour, dim_slot (slot -> zone flattened), dim_parker, dim_vehicle_type
-- =====================================================================
\pset pager off
CREATE SCHEMA IF NOT EXISTS dw;
SET client_min_messages = warning;
DROP TABLE IF EXISTS dw.fact_parking_session, dw.fact_reservation, dw.dim_date, dw.dim_hour, dw.dim_slot, dw.dim_parker,
                     dw.dim_vehicle_type, dw.etl_run_log CASCADE;

CREATE TABLE dw.dim_date (date_key INT PRIMARY KEY, full_date DATE UNIQUE, day_name VARCHAR(10), is_weekend BOOLEAN, iso_week SMALLINT);
CREATE TABLE dw.dim_hour (hour_key SMALLINT PRIMARY KEY, band VARCHAR(12));
CREATE TABLE dw.dim_slot (slot_key SERIAL PRIMARY KEY, slot_id INT UNIQUE, slot_code VARCHAR(12), slot_type VARCHAR(12),
                          zone_code VARCHAR(10), zone_type VARCHAR(10), level_no SMALLINT, hourly_rate NUMERIC(6,2));
CREATE TABLE dw.dim_parker (parker_key SMALLINT PRIMARY KEY, parker_type VARCHAR(10) UNIQUE);
CREATE TABLE dw.dim_vehicle_type (vt_key SMALLINT PRIMARY KEY, vehicle_type VARCHAR(12) UNIQUE);
CREATE TABLE dw.fact_parking_session (
    entry_id BIGINT PRIMARY KEY, date_key INT REFERENCES dw.dim_date, hour_key SMALLINT REFERENCES dw.dim_hour,
    slot_key INT REFERENCES dw.dim_slot, parker_key SMALLINT REFERENCES dw.dim_parker, vt_key SMALLINT REFERENCES dw.dim_vehicle_type,
    access_via VARCHAR(12), duration_min INT, fee NUMERIC(8,2), overstay_min INT, is_overstay SMALLINT, fines NUMERIC(8,2));
CREATE TABLE dw.fact_reservation (
    reservation_id INT PRIMARY KEY, date_key INT REFERENCES dw.dim_date, hour_key SMALLINT REFERENCES dw.dim_hour,
    slot_key INT REFERENCES dw.dim_slot, parker_key SMALLINT REFERENCES dw.dim_parker,
    status VARCHAR(10), reserved_min INT, lead_time_hours INT, is_no_show SMALLINT, is_cancelled SMALLINT);
CREATE TABLE dw.etl_run_log (run_id BIGSERIAL PRIMARY KEY, started_at TIMESTAMP, finished_at TIMESTAMP, sessions INT, reservations INT, status TEXT);

CREATE OR REPLACE PROCEDURE dw.sp_etl_refresh()
LANGUAGE plpgsql AS $$
DECLARE v_run BIGINT; v_s INT; v_r INT;
BEGIN
    INSERT INTO dw.etl_run_log(started_at, status) VALUES (clock_timestamp(), 'RUNNING') RETURNING run_id INTO v_run;
    INSERT INTO dw.dim_date SELECT to_char(d,'YYYYMMDD')::int, d, to_char(d,'Dy'), EXTRACT(ISODOW FROM d) IN (6,7), EXTRACT(WEEK FROM d)
      FROM generate_series((SELECT min(start_ts)::date FROM reservation), (SELECT max(end_ts)::date FROM reservation), INTERVAL '1 day') d
      ON CONFLICT DO NOTHING;
    INSERT INTO dw.dim_hour SELECT h, CASE WHEN h < 9 THEN 'Early' WHEN h < 12 THEN 'Morning peak' WHEN h < 16 THEN 'Midday'
                                         WHEN h < 19 THEN 'Evening peak' ELSE 'Night' END FROM generate_series(0, 23) h ON CONFLICT DO NOTHING;
    INSERT INTO dw.dim_slot(slot_id, slot_code, slot_type, zone_code, zone_type, level_no, hourly_rate)
    SELECT s.slot_id, s.slot_code, s.slot_type, z.zone_code, z.zone_type, z.level_no, z.hourly_rate FROM parking_slot s JOIN parking_zone z USING (zone_id)
    ON CONFLICT (slot_id) DO UPDATE SET slot_type = EXCLUDED.slot_type, zone_code = EXCLUDED.zone_code, hourly_rate = EXCLUDED.hourly_rate;
    INSERT INTO dw.dim_parker VALUES (1,'STUDENT'),(2,'EMPLOYEE'),(3,'RESIDENT'),(4,'FACULTY'),(5,'SECURITY'),(6,'ADMIN'),(7,'VISITOR') ON CONFLICT DO NOTHING;
    INSERT INTO dw.dim_vehicle_type VALUES (1,'CAR'),(2,'TWO_WHEELER'),(3,'EV_CAR'),(4,'SUV') ON CONFLICT DO NOTHING;

    TRUNCATE dw.fact_parking_session, dw.fact_reservation;
    INSERT INTO dw.fact_parking_session
    SELECT e.entry_id, to_char(e.entry_ts,'YYYYMMDD')::int, EXTRACT(HOUR FROM e.entry_ts), ds.slot_key, dp.parker_key, dv.vt_key,
           CASE WHEN e.pass_id IS NOT NULL THEN 'PASS' WHEN r.created_at >= e.entry_ts - INTERVAL '1 minute' THEN 'WALK_IN' ELSE 'RESERVATION' END,
           ROUND(EXTRACT(EPOCH FROM x.exit_ts - e.entry_ts) / 60), x.fee,
           GREATEST(0, ROUND(EXTRACT(EPOCH FROM x.exit_ts - COALESCE(r.end_ts, p.valid_to)) / 60)),
           (EXISTS (SELECT 1 FROM violation vi WHERE vi.entry_id = e.entry_id AND vi.violation_type = 'OVERSTAY'))::int,
           COALESCE((SELECT SUM(fine) FROM violation vi WHERE vi.entry_id = e.entry_id), 0)
    FROM entry_log e JOIN exit_log x USING (entry_id)
    JOIN vehicle v ON v.vehicle_id = e.vehicle_id LEFT JOIN app_user u ON u.user_id = v.owner_user_id
    LEFT JOIN reservation r ON r.reservation_id = e.reservation_id LEFT JOIN pass p ON p.pass_id = e.pass_id
    JOIN dw.dim_slot ds ON ds.slot_id = e.slot_id
    JOIN dw.dim_parker dp ON dp.parker_type = COALESCE(u.user_type, 'VISITOR')
    JOIN dw.dim_vehicle_type dv ON dv.vehicle_type = v.vehicle_type;
    GET DIAGNOSTICS v_s = ROW_COUNT;
    INSERT INTO dw.fact_reservation
    SELECT r.reservation_id, to_char(r.start_ts,'YYYYMMDD')::int, EXTRACT(HOUR FROM r.start_ts), ds.slot_key, dp.parker_key, r.status,
           ROUND(EXTRACT(EPOCH FROM r.end_ts - r.start_ts) / 60), GREATEST(0, ROUND(EXTRACT(EPOCH FROM r.start_ts - r.created_at) / 3600)),
           (r.status = 'NO_SHOW')::int, (r.status = 'CANCELLED')::int
    FROM reservation r JOIN app_user u USING (user_id)
    JOIN dw.dim_slot ds ON ds.slot_id = r.slot_id JOIN dw.dim_parker dp ON dp.parker_type = u.user_type
    WHERE r.start_ts::date <= CURRENT_DATE;
    GET DIAGNOSTICS v_r = ROW_COUNT;
    UPDATE dw.etl_run_log SET finished_at = clock_timestamp(), sessions = v_s, reservations = v_r, status = 'SUCCESS' WHERE run_id = v_run;
END $$;

CALL dw.sp_etl_refresh();
SELECT * FROM dw.etl_run_log ORDER BY run_id DESC LIMIT 1;

\echo '== DW-Q1 Average duration, fee revenue and overstay rate by zone and parker type'
SELECT s.zone_code, p.parker_type, count(*) AS sessions, ROUND(AVG(f.duration_min)) AS avg_min, SUM(f.fee) AS fee_revenue,
       ROUND(100.0 * AVG(f.is_overstay), 1) AS overstay_pct
FROM dw.fact_parking_session f JOIN dw.dim_slot s USING (slot_key) JOIN dw.dim_parker p USING (parker_key)
GROUP BY s.zone_code, p.parker_type ORDER BY s.zone_code, sessions DESC;

\echo '== DW-Q2 CUBE: arrivals by hour band x vehicle type'
SELECT COALESCE(h.band,'ALL') AS band, COALESCE(v.vehicle_type,'ALL') AS vehicle_type, count(*) AS arrivals
FROM dw.fact_parking_session f JOIN dw.dim_hour h USING (hour_key) JOIN dw.dim_vehicle_type v USING (vt_key)
GROUP BY CUBE (h.band, v.vehicle_type) ORDER BY 1, 2;

\echo '== DW-Q3 No-show and cancellation rate by parker type and weekday/weekend (reservation fact)'
SELECT p.parker_type, d.is_weekend, count(*) AS reservations, ROUND(100.0 * AVG(f.is_no_show), 1) AS no_show_pct,
       ROUND(100.0 * AVG(f.is_cancelled), 1) AS cancel_pct, ROUND(AVG(f.lead_time_hours)) AS avg_lead_h
FROM dw.fact_reservation f JOIN dw.dim_parker p USING (parker_key) JOIN dw.dim_date d USING (date_key)
GROUP BY p.parker_type, d.is_weekend ORDER BY p.parker_type, d.is_weekend;

GRANT USAGE ON SCHEMA dw TO p6_facility;
GRANT SELECT ON ALL TABLES IN SCHEMA dw TO p6_facility;

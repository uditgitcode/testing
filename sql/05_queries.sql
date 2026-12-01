-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 05    : Complex SQL query set                                (CO2)
-- =====================================================================
\pset pager off
\pset null '—'

\echo '== Q1  CURRENTLY AVAILABLE slots by zone (view)'
SELECT zone_code, SUM(free_now) AS free, SUM(reserved_next_hour) AS reserved_next_hour, SUM(occupied) AS occupied, SUM(total) AS total
FROM v_current_availability GROUP BY zone_code ORDER BY zone_code;

\echo '== Q2  AVERAGE PARKING DURATION by parker type and zone (minutes) – last 28 days'
SELECT parker_type, zone_code, count(*) AS sessions, ROUND(AVG(minutes)) AS avg_minutes,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY minutes) AS median_minutes
FROM v_parking_sessions WHERE entry_ts >= CURRENT_DATE - 28 GROUP BY parker_type, zone_code ORDER BY parker_type, zone_code;

\echo '== Q3  RANK zones by utilisation = occupied slot-minutes / available slot-minutes (06:00-23:00, last 14 days)'
WITH occ AS (
  SELECT z.zone_code, SUM(EXTRACT(EPOCH FROM LEAST(x.exit_ts, CURRENT_DATE::timestamp) - GREATEST(e.entry_ts, (CURRENT_DATE - 14)::timestamp)) / 60) AS used_min
  FROM entry_log e JOIN exit_log x USING (entry_id) JOIN parking_slot s USING (slot_id) JOIN parking_zone z USING (zone_id)
  WHERE x.exit_ts > CURRENT_DATE - 14 AND e.entry_ts < CURRENT_DATE GROUP BY z.zone_code),
cap AS (SELECT z.zone_code, count(*) * 14 * 17 * 60 AS cap_min FROM parking_slot s JOIN parking_zone z USING (zone_id) WHERE s.status = 'ACTIVE' GROUP BY 1)
SELECT zone_code, ROUND(100.0 * used_min / cap_min, 1) AS utilisation_pct,
       RANK() OVER (ORDER BY used_min / cap_min DESC) AS rnk
FROM occ JOIN cap USING (zone_code) ORDER BY rnk;

\echo '== Q4  CTE: HOURLY DEMAND – average number of cars inside at each hour (last 14 days) and the PEAK hour'
WITH hours AS (SELECT d::date AS day, h FROM generate_series(CURRENT_DATE - 14, CURRENT_DATE - 1, INTERVAL '1 day') d, generate_series(6, 22) h),
inside AS (
  SELECT h.h, h.day, c.cars
  FROM hours h CROSS JOIN LATERAL (
       SELECT count(*) AS cars FROM entry_log e LEFT JOIN exit_log x USING (entry_id)
       WHERE e.entry_ts <= h.day + make_time(h.h, 30, 0) AND COALESCE(x.exit_ts, 'infinity') > h.day + make_time(h.h, 30, 0)) c)
SELECT h AS hour_of_day, ROUND(AVG(cars), 1) AS avg_cars_inside, RANK() OVER (ORDER BY AVG(cars) DESC) AS peak_rank
FROM inside GROUP BY h ORDER BY h;

\echo '== Q5  REPEATED VIOLATORS: vehicles with >= 3 violations (correlated subquery for the most recent one)'
SELECT v.reg_no, COALESCE(u.member_id, 'VISITOR') AS owner, count(*) AS violations, SUM(vi.fine) AS total_fines,
       count(*) FILTER (WHERE vi.status = 'UNPAID') AS unpaid,
       (SELECT vi2.violation_type FROM violation vi2 WHERE vi2.vehicle_id = v.vehicle_id ORDER BY vi2.detected_at DESC LIMIT 1) AS latest_type
FROM violation vi JOIN vehicle v USING (vehicle_id) LEFT JOIN app_user u ON u.user_id = v.owner_user_id
GROUP BY v.vehicle_id, v.reg_no, u.member_id HAVING count(*) >= 3 ORDER BY violations DESC;

\echo '== Q6  Users who RESERVE BUT DO NOT ENTER (no-shows, last 28 days)'
SELECT u.member_id, u.full_name, u.user_type, count(*) AS reservations,
       count(*) FILTER (WHERE e.entry_id IS NULL AND r.status IN ('NO_SHOW','BOOKED') AND r.start_ts < localtimestamp) AS not_used,
       ROUND(100.0 * count(*) FILTER (WHERE e.entry_id IS NULL AND r.status IN ('NO_SHOW','BOOKED') AND r.start_ts < localtimestamp) / count(*), 0) AS no_show_pct
FROM reservation r JOIN app_user u USING (user_id) LEFT JOIN entry_log e ON e.reservation_id = r.reservation_id
WHERE r.start_ts >= CURRENT_DATE - 28 AND r.status <> 'CANCELLED'
GROUP BY u.member_id, u.full_name, u.user_type HAVING count(*) FILTER (WHERE e.entry_id IS NULL AND r.status IN ('NO_SHOW','BOOKED') AND r.start_ts < localtimestamp) >= 2
ORDER BY not_used DESC LIMIT 15;

\echo '== Q7  CTE: arrivals per hour of day, weekday vs weekend'
WITH arr AS (SELECT EXTRACT(HOUR FROM entry_ts)::int AS hr, EXTRACT(ISODOW FROM entry_ts) IN (6, 7) AS weekend FROM entry_log)
SELECT hr, count(*) FILTER (WHERE NOT weekend) AS weekday_arrivals, count(*) FILTER (WHERE weekend) AS weekend_arrivals
FROM arr GROUP BY hr ORDER BY hr;

\echo '== Q8  SELF-JOIN: tight turnovers – next car entered the same slot < 10 minutes after the previous one left'
SELECT s.slot_code, x1.exit_ts AS previous_left, e2.entry_ts AS next_entered, e2.entry_ts - x1.exit_ts AS gap
FROM entry_log e1 JOIN exit_log x1 ON x1.entry_id = e1.entry_id
JOIN entry_log e2 ON e2.slot_id = e1.slot_id AND e2.entry_ts >= x1.exit_ts AND e2.entry_ts < x1.exit_ts + INTERVAL '10 minutes'
JOIN parking_slot s ON s.slot_id = e1.slot_id ORDER BY gap LIMIT 10;

\echo '== Q9  SET OPERATIONS'
\echo '   a) users who parked in the EV bay AND elsewhere (INTERSECT)'
SELECT u.member_id FROM entry_log e JOIN vehicle v USING (vehicle_id) JOIN app_user u ON u.user_id = v.owner_user_id JOIN parking_slot s USING (slot_id) JOIN parking_zone z USING (zone_id) WHERE z.zone_code = 'Z-EV'
INTERSECT
SELECT u.member_id FROM entry_log e JOIN vehicle v USING (vehicle_id) JOIN app_user u ON u.user_id = v.owner_user_id JOIN parking_slot s USING (slot_id) JOIN parking_zone z USING (zone_id) WHERE z.zone_code <> 'Z-EV'
ORDER BY 1;
\echo '   b) registered users who NEVER parked (EXCEPT)'
SELECT count(*) AS never_parked FROM (SELECT member_id FROM app_user EXCEPT
  SELECT u.member_id FROM entry_log e JOIN vehicle v USING (vehicle_id) JOIN app_user u ON u.user_id = v.owner_user_id) x;
\echo '   c) every vehicle seen at the gates this week – registered and visitors (UNION)'
SELECT 'REGISTERED' AS kind, count(DISTINCT e.vehicle_id) FROM entry_log e JOIN vehicle v USING (vehicle_id) WHERE v.owner_user_id IS NOT NULL AND e.entry_ts >= CURRENT_DATE - 7
UNION ALL
SELECT 'VISITOR', count(DISTINCT e.vehicle_id) FROM entry_log e JOIN vehicle v USING (vehicle_id) WHERE v.visitor_id IS NOT NULL AND e.entry_ts >= CURRENT_DATE - 7;

\echo '== Q10 FULL OUTER JOIN: completed reservations vs entries (expect only walk-in/visitor rows on the right side)'
SELECT CASE WHEN r.reservation_id IS NULL THEN 'entry without reservation (visitor pass)' ELSE 'completed reservation without entry' END AS kind, count(*)
FROM (SELECT * FROM reservation WHERE status = 'COMPLETED') r FULL OUTER JOIN entry_log e ON e.reservation_id = r.reservation_id
WHERE r.reservation_id IS NULL OR e.entry_id IS NULL GROUP BY 1;

\echo '== Q11 CROSS JOIN heat-map: arrivals per zone x 3-hour band'
SELECT z.zone_code, b.band, count(e.entry_id) AS arrivals
FROM parking_zone z CROSS JOIN (VALUES ('06-09',6,9),('09-12',9,12),('12-15',12,15),('15-18',15,18),('18-23',18,23)) b(band, h1, h2)
LEFT JOIN parking_slot s ON s.zone_id = z.zone_id
LEFT JOIN entry_log e ON e.slot_id = s.slot_id AND EXTRACT(HOUR FROM e.entry_ts) >= b.h1 AND EXTRACT(HOUR FROM e.entry_ts) < b.h2
GROUP BY z.zone_code, b.band ORDER BY z.zone_code, b.band;

\echo '== Q12 Revenue with ROLLUP: parking fees and penalty payments by week'
SELECT COALESCE(to_char(date_trunc('week', paid_at), 'YYYY-MM-DD'), 'TOTAL') AS week,
       COALESCE(CASE WHEN exit_id IS NOT NULL THEN 'PARKING FEE' ELSE 'PENALTY' END, 'ALL') AS source, SUM(amount) AS amount
FROM payment GROUP BY ROLLUP (date_trunc('week', paid_at), CASE WHEN exit_id IS NOT NULL THEN 'PARKING FEE' ELSE 'PENALTY' END)
ORDER BY date_trunc('week', paid_at) NULLS LAST, 2;

\echo '== Q13 Window: visit frequency – average days between visits per vehicle (LAG) and frequency quartile (NTILE)'
WITH visits AS (
  SELECT vehicle_id, entry_ts::date AS d, LAG(entry_ts::date) OVER (PARTITION BY vehicle_id ORDER BY entry_ts) AS prev_d FROM entry_log),
per AS (SELECT vehicle_id, count(*) AS visits, ROUND(AVG(d - prev_d), 1) AS avg_gap_days FROM visits GROUP BY vehicle_id)
SELECT v.reg_no, p.visits, p.avg_gap_days, NTILE(4) OVER (ORDER BY p.visits DESC) AS frequency_quartile
FROM per p JOIN vehicle v USING (vehicle_id) ORDER BY p.visits DESC LIMIT 12;

\echo '== Q14 Overstay severity per zone (minutes late; percentiles)'
SELECT z.zone_code, count(*) AS overstays,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM x.exit_ts - r.end_ts) / 60) AS median_min_late,
       MAX(ROUND(EXTRACT(EPOCH FROM x.exit_ts - r.end_ts) / 60)) AS worst_min_late
FROM violation vi JOIN entry_log e ON e.entry_id = vi.entry_id JOIN exit_log x ON x.entry_id = e.entry_id
JOIN reservation r ON r.reservation_id = e.reservation_id JOIN parking_slot s ON s.slot_id = e.slot_id JOIN parking_zone z USING (zone_id)
WHERE vi.violation_type = 'OVERSTAY' GROUP BY z.zone_code ORDER BY overstays DESC;

\echo '== Q15 RECURSIVE CTE: hour-by-hour count of FREE staff slots tomorrow (for the booking page)'
WITH RECURSIVE hrs(h) AS (SELECT 7 UNION ALL SELECT h + 1 FROM hrs WHERE h < 20)
SELECT h AS hour, count(*) FILTER (WHERE fn_slot_free(s.slot_id, (CURRENT_DATE + 1) + make_time(h, 0, 0), (CURRENT_DATE + 1) + make_time(h + 1, 0, 0))) AS free_staff_slots
FROM hrs CROSS JOIN parking_slot s JOIN parking_zone z USING (zone_id)
WHERE z.zone_code = 'Z-STF' AND s.status = 'ACTIVE' GROUP BY h ORDER BY h;

\echo '== Q16 Index demo: overlap check on 200 000 synthetic reservations (EXPLAIN ANALYZE before/after)'
BEGIN;
CREATE TEMP TABLE perf_res AS
SELECT g AS id, (g % 300) + 1 AS slot_id, CURRENT_DATE - 300 + (g / 300) * INTERVAL '10 hours' AS start_ts,
       CURRENT_DATE - 300 + (g / 300) * INTERVAL '10 hours' + INTERVAL '4 hours' AS end_ts FROM generate_series(1, 200000) g;
ANALYZE perf_res;
EXPLAIN ANALYZE SELECT count(*) FROM perf_res WHERE slot_id = 42 AND start_ts < CURRENT_DATE + TIME '12:00' AND CURRENT_DATE + TIME '09:00' < end_ts;
CREATE INDEX idx_perf_res ON perf_res (slot_id, start_ts, end_ts);
ANALYZE perf_res;
EXPLAIN ANALYZE SELECT count(*) FROM perf_res WHERE slot_id = 42 AND start_ts < CURRENT_DATE + TIME '12:00' AND CURRENT_DATE + TIME '09:00' < end_ts;
ROLLBACK;

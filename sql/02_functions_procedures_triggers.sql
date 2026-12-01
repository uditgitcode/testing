-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 02    : Functions, procedures (incl. cursor) and triggers   (CO3)
-- =====================================================================
-- Business rules
--  BR1  A slot cannot have overlapping live reservations (BOOKED/ACTIVE/COMPLETED).
--  BR2  Slot type must suit the vehicle (2-wheeler, car, SUV, EV); DISABLED slots
--       only for badge holders; the user type must be permitted in the zone;
--       blocked users cannot reserve.                     trg_reservation_validate
--  BR3  Dynamic allocation never gives one slot to two requests: candidate slots
--       are locked with FOR UPDATE SKIP LOCKED, so concurrent requests take
--       DIFFERENT slots without waiting.                   sp_allocate_slot
--  BR4  A slot holds one vehicle; a vehicle is inside once.   partial UNIQUE indexes
--  BR5  Entry uses the reservation window (-15 / +30 min), a valid visitor pass,
--       or a walk-in allocation.                           sp_record_entry
--  BR6  Exit closes the entry, completes the reservation and auto-creates an
--       OVERSTAY violation if the car left > 30 min after the reservation end.
--                                                          trg_exit_apply
--  BR7  3 or more UNPAID violations block the owner; paying unblocks.  trg_violation_block
--  BR8  Reservations not used within 30 min become NO_SHOW. sp_release_no_shows (cursor)
--  BR9  Blocking a slot cancels its future reservations.   trg_slot_status
-- =====================================================================

-- ------------------------------------------------------------------ FUNCTION 1 : compatibility
CREATE OR REPLACE FUNCTION fn_slot_compatible(p_slot_type TEXT, p_vehicle_type TEXT, p_disabled_badge BOOLEAN)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_slot_type
             WHEN 'TWO_WHEELER' THEN p_vehicle_type = 'TWO_WHEELER'
             WHEN 'CAR'         THEN p_vehicle_type IN ('CAR','EV_CAR')
             WHEN 'SUV'         THEN p_vehicle_type IN ('SUV','CAR','EV_CAR')
             WHEN 'EV'          THEN p_vehicle_type = 'EV_CAR'
             WHEN 'DISABLED'    THEN p_disabled_badge AND p_vehicle_type IN ('CAR','EV_CAR','SUV')
           END;
$$;

-- ------------------------------------------------------------------ FUNCTION 2 : is a slot free for a window
CREATE OR REPLACE FUNCTION fn_slot_free(p_slot_id INT, p_start TIMESTAMP, p_end TIMESTAMP, p_ignore_res INT DEFAULT NULL)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (SELECT 1 FROM reservation r WHERE r.slot_id = p_slot_id AND r.status IN ('BOOKED','ACTIVE','COMPLETED')
                         AND r.reservation_id IS DISTINCT FROM p_ignore_res
                         AND r.start_ts < p_end AND p_start < r.end_ts)
       AND NOT EXISTS (SELECT 1 FROM entry_log e WHERE e.slot_id = p_slot_id AND e.is_open AND e.entry_ts < p_end);
$$;

-- ------------------------------------------------------------------ FUNCTION 3 : parking fee (first 30 min free, then per started hour)
CREATE OR REPLACE FUNCTION fn_parking_fee(p_zone_id INT, p_in TIMESTAMP, p_out TIMESTAMP)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_out - p_in <= INTERVAL '30 minutes' THEN 0
                ELSE z.hourly_rate * ceil(EXTRACT(EPOCH FROM p_out - p_in) / 3600) END
    FROM parking_zone z WHERE z.zone_id = p_zone_id;
$$;

-- ------------------------------------------------------------------ FUNCTION 4 : live occupancy of a zone
CREATE OR REPLACE FUNCTION fn_zone_occupancy(p_zone_code TEXT, OUT slots INT, OUT occupied INT, OUT occupancy_pct NUMERIC)
LANGUAGE sql STABLE AS $$
    SELECT count(*)::int, count(e.entry_id)::int, ROUND(100.0 * count(e.entry_id) / NULLIF(count(*), 0), 1)
    FROM parking_slot s JOIN parking_zone z USING (zone_id)
    LEFT JOIN entry_log e ON e.slot_id = s.slot_id AND e.is_open
    WHERE z.zone_code = p_zone_code AND s.status = 'ACTIVE';
$$;

-- ================================================================== TRIGGERS
-- ------------------------------------------------------------------ TRIGGER 1 : reservation validation (BR1, BR2)
CREATE OR REPLACE FUNCTION trg_fn_reservation_validate() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_slot parking_slot%ROWTYPE; v_user app_user%ROWTYPE; v_veh vehicle%ROWTYPE;
BEGIN
    IF NEW.status NOT IN ('BOOKED','ACTIVE') THEN RETURN NEW; END IF;
    IF TG_OP = 'UPDATE' AND NEW.slot_id = OLD.slot_id AND NEW.start_ts = OLD.start_ts AND NEW.end_ts = OLD.end_ts THEN
        RETURN NEW;                                                       -- status-only change (BOOKED -> ACTIVE)
    END IF;
    SELECT * INTO v_slot FROM parking_slot WHERE slot_id = NEW.slot_id FOR UPDATE;   -- serialise competing bookings of this slot
    SELECT * INTO v_user FROM app_user WHERE user_id = NEW.user_id;
    SELECT * INTO v_veh  FROM vehicle  WHERE vehicle_id = NEW.vehicle_id;
    IF v_slot.status <> 'ACTIVE' THEN RAISE EXCEPTION 'Slot % is %', v_slot.slot_code, v_slot.status; END IF;
    IF v_user.is_blocked THEN RAISE EXCEPTION 'USER_BLOCKED: % has unpaid violations', v_user.member_id; END IF;
    IF v_veh.owner_user_id IS DISTINCT FROM NEW.user_id THEN
        RAISE EXCEPTION 'Vehicle % is not registered to %', v_veh.reg_no, v_user.member_id;
    END IF;
    IF NOT fn_slot_compatible(v_slot.slot_type, v_veh.vehicle_type, v_user.is_disabled_badge) THEN
        RAISE EXCEPTION 'Slot % (%) is not suitable for % %', v_slot.slot_code, v_slot.slot_type, v_veh.vehicle_type, v_veh.reg_no;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM zone_permission WHERE zone_id = v_slot.zone_id AND user_type = v_user.user_type) THEN
        RAISE EXCEPTION 'User type % may not park in zone of slot %', v_user.user_type, v_slot.slot_code;
    END IF;
    IF NOT fn_slot_free(NEW.slot_id, NEW.start_ts, NEW.end_ts, NEW.reservation_id) THEN       -- re-checked AFTER the lock
        RAISE EXCEPTION 'RESERVATION_CONFLICT: slot % is taken between % and %', v_slot.slot_code, NEW.start_ts, NEW.end_ts;
    END IF;
    IF EXISTS (SELECT 1 FROM reservation r WHERE r.vehicle_id = NEW.vehicle_id AND r.status IN ('BOOKED','ACTIVE')
                 AND r.reservation_id IS DISTINCT FROM NEW.reservation_id AND r.start_ts < NEW.end_ts AND NEW.start_ts < r.end_ts) THEN
        RAISE EXCEPTION 'Vehicle % already has a reservation in that window', v_veh.reg_no;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_reservation_validate BEFORE INSERT OR UPDATE ON reservation
FOR EACH ROW EXECUTE FUNCTION trg_fn_reservation_validate();

-- ------------------------------------------------------------------ TRIGGER 2 : exit effects (BR6)
CREATE OR REPLACE FUNCTION trg_fn_exit_apply() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_e entry_log%ROWTYPE; v_end TIMESTAMP; v_late INTERVAL;
BEGIN
    SELECT * INTO v_e FROM entry_log WHERE entry_id = NEW.entry_id FOR UPDATE;
    IF NEW.exit_ts <= v_e.entry_ts THEN RAISE EXCEPTION 'Exit time must be after entry time'; END IF;
    UPDATE entry_log SET is_open = FALSE WHERE entry_id = NEW.entry_id AND is_open;
    IF v_e.reservation_id IS NOT NULL THEN
        UPDATE reservation SET status = 'COMPLETED' WHERE reservation_id = v_e.reservation_id AND status = 'ACTIVE';
        SELECT end_ts INTO v_end FROM reservation WHERE reservation_id = v_e.reservation_id;
    ELSIF v_e.pass_id IS NOT NULL THEN
        UPDATE pass SET status = 'USED' WHERE pass_id = v_e.pass_id AND status = 'ISSUED';
        SELECT valid_to INTO v_end FROM pass WHERE pass_id = v_e.pass_id;
    END IF;
    v_late := NEW.exit_ts - v_end;
    IF v_end IS NOT NULL AND v_late > INTERVAL '30 minutes' THEN
        INSERT INTO violation(vehicle_id, slot_id, entry_id, violation_type, detected_at, fine)
        VALUES (v_e.vehicle_id, v_e.slot_id, v_e.entry_id, 'OVERSTAY', NEW.exit_ts,
                100 * ceil(EXTRACT(EPOCH FROM v_late) / 3600));                      -- Rs 100 per started hour late
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER trg_exit_apply AFTER INSERT ON exit_log
FOR EACH ROW EXECUTE FUNCTION trg_fn_exit_apply();

-- ------------------------------------------------------------------ TRIGGER 3 : block / unblock (BR7)
CREATE OR REPLACE FUNCTION trg_fn_violation_block() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_owner INT; v_unpaid INT;
BEGIN
    SELECT owner_user_id INTO v_owner FROM vehicle WHERE vehicle_id = NEW.vehicle_id;
    IF v_owner IS NULL THEN RETURN NULL; END IF;                                  -- visitor vehicle
    SELECT count(*) INTO v_unpaid FROM violation v JOIN vehicle ve USING (vehicle_id)
     WHERE ve.owner_user_id = v_owner AND v.status = 'UNPAID';
    UPDATE app_user SET is_blocked = (v_unpaid >= 3) WHERE user_id = v_owner AND is_blocked IS DISTINCT FROM (v_unpaid >= 3);
    RETURN NULL;
END $$;
CREATE TRIGGER trg_violation_block AFTER INSERT OR UPDATE OF status ON violation
FOR EACH ROW EXECUTE FUNCTION trg_fn_violation_block();

-- ------------------------------------------------------------------ TRIGGER 4 : penalty payment
CREATE OR REPLACE FUNCTION trg_fn_payment_apply() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_v violation%ROWTYPE;
BEGIN
    IF NEW.violation_id IS NOT NULL THEN
        SELECT * INTO v_v FROM violation WHERE violation_id = NEW.violation_id FOR UPDATE;
        IF v_v.status <> 'UNPAID' THEN RAISE EXCEPTION 'Violation % is already %', v_v.violation_id, v_v.status; END IF;
        IF NEW.amount <> v_v.fine THEN RAISE EXCEPTION 'Fine is %, payment was %', v_v.fine, NEW.amount; END IF;
        UPDATE violation SET status = 'PAID' WHERE violation_id = NEW.violation_id;   -- fires trg_violation_block (may unblock)
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_payment_apply BEFORE INSERT ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_apply();

-- ------------------------------------------------------------------ TRIGGER 5 : slot blocked (BR9)
CREATE OR REPLACE FUNCTION trg_fn_slot_status() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status <> 'ACTIVE' AND OLD.status = 'ACTIVE' THEN
        UPDATE reservation SET status = 'CANCELLED' WHERE slot_id = NEW.slot_id AND status = 'BOOKED' AND start_ts > now();
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER trg_slot_status AFTER UPDATE OF status ON parking_slot
FOR EACH ROW EXECUTE FUNCTION trg_fn_slot_status();

-- ================================================================== PROCEDURES
-- ------------------------------------------------------------------ PROCEDURE 1 : reserve a named slot
CREATE OR REPLACE PROCEDURE sp_reserve_slot(p_member TEXT, p_reg_no TEXT, p_slot_code TEXT, p_start TIMESTAMP, p_end TIMESTAMP,
                                            INOUT p_reservation_id INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_user INT; v_veh INT; v_slot INT;
BEGIN
    SELECT user_id INTO v_user FROM app_user WHERE member_id = p_member;
    SELECT vehicle_id INTO v_veh FROM vehicle WHERE reg_no = p_reg_no;
    SELECT slot_id INTO v_slot FROM parking_slot WHERE slot_code = p_slot_code;
    IF v_user IS NULL OR v_veh IS NULL OR v_slot IS NULL THEN
        RAISE EXCEPTION 'Unknown member %, vehicle % or slot %', p_member, p_reg_no, p_slot_code;
    END IF;
    IF p_start < now() - INTERVAL '5 minutes' THEN RAISE EXCEPTION 'Reservation cannot start in the past'; END IF;
    INSERT INTO reservation(user_id, vehicle_id, slot_id, start_ts, end_ts) VALUES (v_user, v_veh, v_slot, p_start, p_end)
    RETURNING reservation_id INTO p_reservation_id;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 2 : DYNAMIC ALLOCATION (BR3)
CREATE OR REPLACE PROCEDURE sp_allocate_slot(p_member TEXT, p_reg_no TEXT, p_start TIMESTAMP, p_end TIMESTAMP,
                                             p_pref_zone_type TEXT DEFAULT NULL,
                                             INOUT p_slot_code TEXT DEFAULT NULL, INOUT p_reservation_id INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_user app_user%ROWTYPE; v_veh vehicle%ROWTYPE; v_slot RECORD;
BEGIN
    SELECT * INTO v_user FROM app_user WHERE member_id = p_member;
    SELECT * INTO v_veh  FROM vehicle  WHERE reg_no = p_reg_no;
    IF v_user.user_id IS NULL OR v_veh.vehicle_id IS NULL THEN RAISE EXCEPTION 'Unknown member or vehicle'; END IF;
    IF v_user.is_blocked THEN RAISE EXCEPTION 'USER_BLOCKED: % has unpaid violations', p_member; END IF;

    -- best compatible, permitted, free slot; rows locked by a concurrent allocator are SKIPPED, not waited for
    SELECT s.slot_id, s.slot_code INTO v_slot
    FROM parking_slot s JOIN parking_zone z USING (zone_id)
    WHERE s.status = 'ACTIVE'
      AND fn_slot_compatible(s.slot_type, v_veh.vehicle_type, v_user.is_disabled_badge)
      AND EXISTS (SELECT 1 FROM zone_permission zp WHERE zp.zone_id = z.zone_id AND zp.user_type = v_user.user_type)
      AND fn_slot_free(s.slot_id, p_start, p_end)
    ORDER BY (z.zone_type = p_pref_zone_type) DESC NULLS LAST,          -- preferred zone first
             (s.slot_type = 'DISABLED'),                                 -- keep disabled bays for last
             (s.slot_type = 'EV' AND v_veh.vehicle_type <> 'EV_CAR'),
             z.level_no, s.slot_code
    LIMIT 1
    FOR UPDATE OF s SKIP LOCKED;

    IF v_slot.slot_id IS NULL THEN
        RAISE EXCEPTION 'NO_SLOT_AVAILABLE for % between % and %', p_reg_no, p_start, p_end;
    END IF;
    INSERT INTO reservation(user_id, vehicle_id, slot_id, start_ts, end_ts)
    VALUES (v_user.user_id, v_veh.vehicle_id, v_slot.slot_id, p_start, p_end) RETURNING reservation_id INTO p_reservation_id;
    p_slot_code := v_slot.slot_code;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 3 : gate entry (BR5)
CREATE OR REPLACE PROCEDURE sp_record_entry(p_reg_no TEXT, p_gate TEXT, p_at TIMESTAMP DEFAULT now()::timestamp,
                                            INOUT p_slot_code TEXT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_veh vehicle%ROWTYPE; v_res reservation%ROWTYPE; v_pass pass%ROWTYPE; v_slot INT; v_member TEXT; v_rid INT;
BEGIN
    SELECT * INTO v_veh FROM vehicle WHERE reg_no = p_reg_no;
    IF NOT FOUND THEN RAISE EXCEPTION 'ACCESS_DENIED: unknown vehicle %', p_reg_no; END IF;

    SELECT * INTO v_res FROM reservation
     WHERE vehicle_id = v_veh.vehicle_id AND status = 'BOOKED'
       AND p_at BETWEEN start_ts - INTERVAL '15 minutes' AND LEAST(start_ts + INTERVAL '30 minutes', end_ts)
     ORDER BY start_ts LIMIT 1 FOR UPDATE;
    IF FOUND THEN
        v_slot := v_res.slot_id;
        UPDATE reservation SET status = 'ACTIVE' WHERE reservation_id = v_res.reservation_id;
    ELSIF v_veh.visitor_id IS NOT NULL THEN
        SELECT * INTO v_pass FROM pass WHERE vehicle_id = v_veh.vehicle_id AND status = 'ISSUED'
           AND p_at BETWEEN valid_from AND valid_to LIMIT 1;
        IF NOT FOUND THEN RAISE EXCEPTION 'ACCESS_DENIED: no valid pass for visitor vehicle %', p_reg_no; END IF;
        SELECT s.slot_id INTO v_slot FROM parking_slot s
         WHERE s.zone_id = v_pass.zone_id AND s.status = 'ACTIVE' AND fn_slot_compatible(s.slot_type, v_veh.vehicle_type, FALSE)
           AND fn_slot_free(s.slot_id, p_at, v_pass.valid_to)
         ORDER BY s.slot_code LIMIT 1 FOR UPDATE SKIP LOCKED;
        IF v_slot IS NULL THEN RAISE EXCEPTION 'NO_SLOT_AVAILABLE in visitor zone'; END IF;
    ELSE                                                                  -- registered walk-in: allocate for 4 hours
        SELECT member_id INTO v_member FROM app_user WHERE user_id = v_veh.owner_user_id;
        CALL sp_allocate_slot(v_member, p_reg_no, p_at, p_at + INTERVAL '4 hours', NULL, p_slot_code, v_rid);
        SELECT slot_id INTO v_slot FROM reservation WHERE reservation_id = v_rid;
        UPDATE reservation SET status = 'ACTIVE' WHERE reservation_id = v_rid;
        v_res.reservation_id := v_rid;
    END IF;
    INSERT INTO entry_log(vehicle_id, slot_id, reservation_id, pass_id, entry_ts, gate)
    VALUES (v_veh.vehicle_id, v_slot, v_res.reservation_id, v_pass.pass_id, p_at, p_gate);      -- unique indexes guard BR4
    SELECT slot_code INTO p_slot_code FROM parking_slot WHERE slot_id = v_slot;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 4 : gate exit
CREATE OR REPLACE PROCEDURE sp_record_exit(p_reg_no TEXT, p_gate TEXT, p_at TIMESTAMP DEFAULT now()::timestamp,
                                           INOUT p_fee NUMERIC DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_e entry_log%ROWTYPE; v_zone INT;
BEGIN
    SELECT e.* INTO v_e FROM entry_log e JOIN vehicle v USING (vehicle_id) WHERE v.reg_no = p_reg_no AND e.is_open FOR UPDATE OF e;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vehicle % is not inside', p_reg_no; END IF;
    SELECT zone_id INTO v_zone FROM parking_slot WHERE slot_id = v_e.slot_id;
    p_fee := fn_parking_fee(v_zone, v_e.entry_ts, p_at);
    INSERT INTO exit_log(entry_id, exit_ts, gate, fee) VALUES (v_e.entry_id, p_at, p_gate, p_fee);     -- trigger does the rest
END $$;

-- ------------------------------------------------------------------ PROCEDURE 5 : release no-shows with an explicit CURSOR (BR8)
CREATE OR REPLACE PROCEDURE sp_release_no_shows(p_as_of TIMESTAMP DEFAULT now()::timestamp, INOUT p_released INT DEFAULT 0)
LANGUAGE plpgsql AS $$
DECLARE
    c_late CURSOR FOR SELECT reservation_id FROM reservation
                       WHERE status = 'BOOKED' AND start_ts + INTERVAL '30 minutes' < p_as_of
                       FOR UPDATE SKIP LOCKED;
    v_id INT;
BEGIN
    p_released := 0;
    OPEN c_late;
    LOOP
        FETCH c_late INTO v_id;
        EXIT WHEN NOT FOUND;
        UPDATE reservation SET status = 'NO_SHOW' WHERE CURRENT OF c_late;
        p_released := p_released + 1;
    END LOOP;
    CLOSE c_late;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 6 : pay a violation
CREATE OR REPLACE PROCEDURE sp_pay_violation(p_violation_id INT, p_mode TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    INSERT INTO payment(violation_id, amount, pay_mode, paid_at)
    SELECT violation_id, fine, p_mode, now() FROM violation WHERE violation_id = p_violation_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Violation % not found', p_violation_id; END IF;
END $$;

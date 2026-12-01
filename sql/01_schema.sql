-- =====================================================================
-- PROJECT 6 : Smart Parking Management & Allocation System
-- File 01    : DDL – schema, keys and integrity constraints   (CO1, CO2)
-- Target     : PostgreSQL 14+
-- =====================================================================
-- Design notes
--  * PARKING_ZONE 1:N PARKING_SLOT; ZONE_PERMISSION says which user types
--    may park in a zone (multi-valued attribute -> its own table, 1NF).
--  * VEHICLE belongs EITHER to a registered USER or to a VISITOR
--    (EER category / union type) – enforced with CHECK (num_nonnulls = 1).
--  * ENTRY_LOG / EXIT_LOG are separate facts (a vehicle inside has an entry
--    but no exit yet). Partial UNIQUE indexes guarantee that a slot holds at
--    most one vehicle and a vehicle is inside at most once.
--  * Dynamic allocation uses SELECT ... FOR UPDATE SKIP LOCKED (file 02).
-- =====================================================================
SET client_min_messages = warning;
DROP TABLE IF EXISTS payment, violation, exit_log, entry_log, pass, reservation, parking_slot, zone_permission,
                     parking_zone, vehicle, visitor, app_user CASCADE;

CREATE TABLE app_user (
    user_id     SERIAL PRIMARY KEY,
    member_id   VARCHAR(12) NOT NULL UNIQUE,
    full_name   VARCHAR(80) NOT NULL,
    user_type   VARCHAR(10) NOT NULL CHECK (user_type IN ('STUDENT','EMPLOYEE','RESIDENT','FACULTY','SECURITY','ADMIN')),
    phone       VARCHAR(15) NOT NULL,
    email       VARCHAR(120) UNIQUE,
    is_blocked  BOOLEAN NOT NULL DEFAULT FALSE,                -- set by trigger after repeated unpaid violations
    is_disabled_badge BOOLEAN NOT NULL DEFAULT FALSE           -- may use DISABLED slots
);
COMMENT ON TABLE app_user IS 'Registered parker (student, employee, resident) or staff (security, admin).';

CREATE TABLE visitor (
    visitor_id  SERIAL PRIMARY KEY,
    full_name   VARCHAR(80) NOT NULL,
    phone       VARCHAR(15) NOT NULL,
    id_proof    VARCHAR(30) NOT NULL,
    host_user_id INT REFERENCES app_user(user_id)             -- who invited the visitor
);
COMMENT ON TABLE visitor IS 'Unregistered guest who parks with a temporary pass.';

CREATE TABLE vehicle (
    vehicle_id    SERIAL PRIMARY KEY,
    reg_no        VARCHAR(12) NOT NULL UNIQUE CHECK (reg_no ~ '^[A-Z]{2}[0-9]{2}[A-Z]{0,3}[0-9]{4}$'),
    vehicle_type  VARCHAR(12) NOT NULL CHECK (vehicle_type IN ('CAR','TWO_WHEELER','EV_CAR','SUV')),
    owner_user_id INT REFERENCES app_user(user_id),
    visitor_id    INT REFERENCES visitor(visitor_id),
    make_model    VARCHAR(60),
    CONSTRAINT chk_vehicle_owner CHECK (num_nonnulls(owner_user_id, visitor_id) = 1)   -- union type: exactly one owner kind
);
COMMENT ON TABLE vehicle IS 'Vehicle owned by a registered user OR a visitor (EER category).';

CREATE TABLE parking_zone (
    zone_id      SERIAL PRIMARY KEY,
    zone_code    VARCHAR(10) NOT NULL UNIQUE,
    zone_name    VARCHAR(60) NOT NULL,
    zone_type    VARCHAR(10) NOT NULL CHECK (zone_type IN ('STUDENT','STAFF','RESIDENT','VISITOR','EV','GENERAL')),
    level_no     SMALLINT NOT NULL DEFAULT 0,
    hourly_rate  NUMERIC(6,2) NOT NULL DEFAULT 0 CHECK (hourly_rate >= 0),
    opens_at     TIME NOT NULL DEFAULT '06:00',
    closes_at    TIME NOT NULL DEFAULT '23:00'
);
COMMENT ON TABLE parking_zone IS 'Parking area (surface lot, basement level, EV bay...).';

CREATE TABLE zone_permission (                                -- multi-valued attribute "allowed user types"
    zone_id    INT NOT NULL REFERENCES parking_zone(zone_id) ON DELETE CASCADE,
    user_type  VARCHAR(10) NOT NULL CHECK (user_type IN ('STUDENT','EMPLOYEE','RESIDENT','FACULTY','SECURITY','ADMIN','VISITOR')),
    PRIMARY KEY (zone_id, user_type)
);
COMMENT ON TABLE zone_permission IS 'Which kinds of parkers may use a zone.';

CREATE TABLE parking_slot (
    slot_id    SERIAL PRIMARY KEY,
    slot_code  VARCHAR(12) NOT NULL UNIQUE,                   -- e.g. B1-A-017
    zone_id    INT NOT NULL REFERENCES parking_zone(zone_id),
    slot_type  VARCHAR(12) NOT NULL CHECK (slot_type IN ('CAR','TWO_WHEELER','EV','DISABLED','SUV')),
    status     VARCHAR(10) NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','BLOCKED','RETIRED')),
    has_charger BOOLEAN NOT NULL DEFAULT FALSE,
    CONSTRAINT chk_ev_has_charger CHECK (slot_type <> 'EV' OR has_charger)
);
COMMENT ON TABLE parking_slot IS 'Individual parking slot.';

CREATE TABLE reservation (
    reservation_id SERIAL PRIMARY KEY,
    user_id      INT NOT NULL REFERENCES app_user(user_id),
    vehicle_id   INT NOT NULL REFERENCES vehicle(vehicle_id),
    slot_id      INT NOT NULL REFERENCES parking_slot(slot_id),
    start_ts     TIMESTAMP NOT NULL,
    end_ts       TIMESTAMP NOT NULL,
    status       VARCHAR(10) NOT NULL DEFAULT 'BOOKED' CHECK (status IN ('BOOKED','ACTIVE','COMPLETED','CANCELLED','NO_SHOW')),
    created_at   TIMESTAMP NOT NULL DEFAULT now(),
    CONSTRAINT chk_res_interval CHECK (end_ts > start_ts AND end_ts - start_ts <= INTERVAL '14 hours')
);
COMMENT ON TABLE reservation IS 'Slot reservation for a time window (BOOKED -> ACTIVE on entry -> COMPLETED on exit).';

CREATE TABLE pass (
    pass_id     SERIAL PRIMARY KEY,
    pass_code   VARCHAR(12) NOT NULL UNIQUE,
    visitor_id  INT NOT NULL REFERENCES visitor(visitor_id),
    vehicle_id  INT NOT NULL REFERENCES vehicle(vehicle_id),
    zone_id     INT NOT NULL REFERENCES parking_zone(zone_id),
    valid_from  TIMESTAMP NOT NULL,
    valid_to    TIMESTAMP NOT NULL,
    issued_by   INT NOT NULL REFERENCES app_user(user_id),
    status      VARCHAR(10) NOT NULL DEFAULT 'ISSUED' CHECK (status IN ('ISSUED','USED','EXPIRED','REVOKED')),
    CONSTRAINT chk_pass_window CHECK (valid_to > valid_from AND valid_to - valid_from <= INTERVAL '3 days')
);
COMMENT ON TABLE pass IS 'Temporary visitor pass for one vehicle and one zone.';

CREATE TABLE entry_log (
    entry_id       BIGSERIAL PRIMARY KEY,
    vehicle_id     INT NOT NULL REFERENCES vehicle(vehicle_id),
    slot_id        INT NOT NULL REFERENCES parking_slot(slot_id),
    reservation_id INT UNIQUE REFERENCES reservation(reservation_id),
    pass_id        INT REFERENCES pass(pass_id),
    entry_ts       TIMESTAMP NOT NULL,
    gate           VARCHAR(10) NOT NULL,
    is_open        BOOLEAN NOT NULL DEFAULT TRUE              -- TRUE until the matching EXIT_LOG row exists (trigger)
);
CREATE UNIQUE INDEX uq_slot_occupied   ON entry_log (slot_id)    WHERE is_open;   -- one vehicle per slot
CREATE UNIQUE INDEX uq_vehicle_inside  ON entry_log (vehicle_id) WHERE is_open;   -- a vehicle is inside at most once
COMMENT ON TABLE entry_log IS 'Gate entry event (with reservation, pass or walk-in).';

CREATE TABLE exit_log (
    exit_id   BIGSERIAL PRIMARY KEY,
    entry_id  BIGINT NOT NULL UNIQUE REFERENCES entry_log(entry_id),
    exit_ts   TIMESTAMP NOT NULL,
    gate      VARCHAR(10) NOT NULL,
    fee       NUMERIC(8,2) NOT NULL DEFAULT 0 CHECK (fee >= 0)
);
COMMENT ON TABLE exit_log IS 'Gate exit event (1:1 with entry) and parking fee.';

CREATE TABLE violation (
    violation_id   SERIAL PRIMARY KEY,
    vehicle_id     INT NOT NULL REFERENCES vehicle(vehicle_id),
    slot_id        INT REFERENCES parking_slot(slot_id),
    entry_id       BIGINT REFERENCES entry_log(entry_id),
    violation_type VARCHAR(16) NOT NULL CHECK (violation_type IN ('OVERSTAY','WRONG_ZONE','NO_PERMIT','DOUBLE_PARKING','BLOCKING','DISABLED_MISUSE')),
    detected_at    TIMESTAMP NOT NULL,
    reported_by    INT REFERENCES app_user(user_id),          -- security staff; NULL = automatic (trigger)
    fine           NUMERIC(8,2) NOT NULL CHECK (fine >= 0),
    status         VARCHAR(10) NOT NULL DEFAULT 'UNPAID' CHECK (status IN ('UNPAID','PAID','WAIVED'))
);
COMMENT ON TABLE violation IS 'Parking violation (manual or automatically detected overstay).';

CREATE TABLE payment (
    payment_id   SERIAL PRIMARY KEY,
    exit_id      BIGINT UNIQUE REFERENCES exit_log(exit_id),
    violation_id INT UNIQUE REFERENCES violation(violation_id),
    amount       NUMERIC(8,2) NOT NULL CHECK (amount > 0),
    pay_mode     VARCHAR(8) NOT NULL CHECK (pay_mode IN ('UPI','CARD','CASH','FASTAG','WALLET')),
    paid_at      TIMESTAMP NOT NULL,
    CONSTRAINT chk_payment_for CHECK (num_nonnulls(exit_id, violation_id) = 1)       -- parking fee XOR penalty
);
COMMENT ON TABLE payment IS 'Parking-fee or penalty payment.';

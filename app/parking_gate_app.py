#!/usr/bin/env python3
"""
PROJECT 6 – Smart Parking Management & Allocation System
Integration demo:
  1. SQL injection vs parameterised plate look-up.
  2. Ten threads request a slot in the same zone at the same moment – every
     request gets a DIFFERENT slot thanks to FOR UPDATE SKIP LOCKED, and nobody
     waits for anybody else.

    pip install psycopg2-binary
    export PGHOST=localhost PGUSER=postgres PGPASSWORD=... PGDATABASE=p6_smart_parking
    python app/parking_gate_app.py
"""
import os, threading, time, datetime as dt
import psycopg2

DB = os.environ.get("PGDATABASE", "p6_smart_parking")
PAYLOAD = "X' OR 'A'='A"


def lookup_UNSAFE(cur, plate):
    cur.execute("SELECT v.reg_no, u.full_name, u.phone FROM vehicle v JOIN app_user u ON u.user_id = v.owner_user_id "
                "WHERE v.reg_no = '" + plate.upper() + "'")
    return cur.fetchall()


def lookup(cur, plate):
    cur.execute("SELECT v.reg_no, u.full_name, u.phone FROM vehicle v JOIN app_user u ON u.user_id = v.owner_user_id "
                "WHERE v.reg_no = %s", (plate.upper(),))
    return cur.fetchall()


def request_slot(member, reg, start, end, out, barrier):
    con = psycopg2.connect(dbname=DB); cur = con.cursor()
    barrier.wait()                                         # all threads fire together
    t0 = time.time()
    try:
        cur.execute("CALL sp_allocate_slot(%s, %s, %s, %s, 'STAFF', NULL, NULL)", (member, reg, start, end))
        slot, _ = cur.fetchone()
        time.sleep(0.5)                                    # keep the lock a little while (payment, UI ...)
        con.commit()
        out.append((member, slot, round(time.time() - t0, 2)))
    except psycopg2.Error as e:
        con.rollback(); out.append((member, "ERROR " + e.diag.message_primary[:50], round(time.time() - t0, 2)))
    con.close()


def main():
    con = psycopg2.connect(dbname=DB); cur = con.cursor()
    cur.execute("SELECT reg_no FROM vehicle WHERE owner_user_id IS NOT NULL ORDER BY vehicle_id LIMIT 1")
    plate = cur.fetchone()[0]
    print("== lookup", plate, "->", lookup(cur, plate))
    print("== payload", repr(PAYLOAD), "UNSAFE ->", len(lookup_UNSAFE(cur, PAYLOAD)), "rows (all owners + phones)",
          "| SAFE ->", len(lookup(cur, PAYLOAD)), "rows")

    day = dt.date.today() + dt.timedelta(days=12)
    s, e = dt.datetime.combine(day, dt.time(9)), dt.datetime.combine(day, dt.time(17))
    cur.execute("DELETE FROM reservation WHERE start_ts::date = %s", (day,)); con.commit()
    cur.execute("""SELECT u.member_id, v.reg_no FROM app_user u JOIN vehicle v ON v.owner_user_id = u.user_id
                   WHERE u.user_type IN ('EMPLOYEE','FACULTY') AND NOT u.is_blocked AND NOT u.is_disabled_badge
                     AND v.vehicle_type = 'CAR' ORDER BY u.user_id LIMIT 10""")
    people = cur.fetchall(); con.close()
    out, barrier = [], threading.Barrier(len(people))
    threads = [threading.Thread(target=request_slot, args=(m, r, s, e, out, barrier)) for m, r in people]
    [t.start() for t in threads]; [t.join() for t in threads]
    print(f"== {len(people)} simultaneous allocation requests for {day} 09:00-17:00")
    for m, slot, secs in sorted(out, key=lambda x: x[1]):
        print(f"   {m:6} -> {slot:10} in {secs}s")
    slots = [o[1] for o in out if not o[1].startswith("ERROR")]
    print("   distinct slots:", len(set(slots)), "of", len(slots), "-> no double allocation" if len(set(slots)) == len(slots) else "-> PROBLEM")


if __name__ == "__main__":
    main()

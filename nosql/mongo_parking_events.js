// =====================================================================
// PROJECT 6 : Smart Parking Management & Allocation System
// CO4 extension – MongoDB as a REAL-TIME EVENT LOG for gate cameras, ANPR
// reads, slot sensors and visitor check-in records.
//
// Run:   mongosh "mongodb://localhost:27017" nosql/mongo_parking_events.js
// Atlas: mongosh "mongodb+srv://<cluster>.mongodb.net/" --username <user> nosql/mongo_parking_events.js
//
// Relational (PostgreSQL)              | Document event log (MongoDB)
// -------------------------------------|-------------------------------------
// reservations, allocation, payments   | raw high-volume sensor / ANPR events
// need ACID + row locks (SKIP LOCKED)  | append-only, no multi-row transactions
// fixed schema, FKs, uniqueness        | payload differs per device type
// "the truth" for billing              | used for monitoring, anomaly detection
// The two are linked by slot_code / reg_no; a nightly job can load
// aggregated sensor occupancy into the dw schema for comparison.
// =====================================================================

db = db.getSiblingDB("smart_parking");
db.parking_events.drop();

// capped-like retention with a TTL index (events older than 30 days disappear automatically)
db.parking_events.createIndex({ ts: 1 }, { expireAfterSeconds: 30 * 24 * 3600 });
db.parking_events.createIndex({ slot_code: 1, ts: -1 });
db.parking_events.createIndex({ "anpr.plate": 1, ts: -1 });

// ------------------------------------------------------------------ CREATE: simulate 2 hours of events
const slots = ["B1-001", "B1-002", "B1-003", "STU-001", "STU-002", "EV-001", "VIS-001", "P2-004"];
const plates = ["KA15U6666", "KA19N3491", "TN03A8262", "KA01AB1234", "MH12XY4321", "KA05MN0007"];
const now = Date.now();
const ev = [];
for (let i = 0; i < 120; i++) {
  const t = new Date(now - (120 - i) * 60000);
  const kind = ["SENSOR", "SENSOR", "SENSOR", "ANPR", "GATE"][i % 5];
  const doc = { ts: t, type: kind, device: { id: kind.substring(0, 3) + "-" + (i % 7), firmware: "2.3." + (i % 4) } };
  if (kind === "SENSOR") {
    doc.slot_code = slots[i % slots.length];
    doc.occupied = (i % 3) !== 0;
    doc.sensor = { kind: (i % 2) ? "ultrasonic" : "magnetometer", distance_cm: (i % 3) ? 40 + (i % 20) : 250, battery_pct: 100 - (i % 60) };
  } else if (kind === "ANPR") {
    doc.gate = ["G1", "G2", "G3"][i % 3];
    doc.anpr = { plate: plates[i % plates.length], confidence: 0.80 + (i % 20) / 100, direction: (i % 2) ? "IN" : "OUT",
                 image: "s3://anpr/" + i + ".jpg" };
  } else {
    doc.gate = ["G1", "G2", "G3"][i % 3];
    doc.barrier = { action: (i % 2) ? "OPEN" : "CLOSE", latency_ms: 300 + (i * 37) % 900, manual_override: i % 23 === 0 };
  }
  ev.push(doc);
}
db.parking_events.insertMany(ev);

// ------------------------------------------------------------------ READ
print("--- Last 3 ANPR reads with low confidence (< 0.85) – need manual check");
db.parking_events.find({ type: "ANPR", "anpr.confidence": { $lt: 0.85 } }).sort({ ts: -1 }).limit(3)
  .forEach(d => printjson({ ts: d.ts, gate: d.gate, plate: d.anpr.plate, conf: d.anpr.confidence }));
print("--- Manual barrier overrides (security audit)");
db.parking_events.find({ "barrier.manual_override": true }, { _id: 0, ts: 1, gate: 1 }).forEach(printjson);

// ------------------------------------------------------------------ UPDATE / DELETE
db.parking_events.updateMany({ type: "ANPR", "anpr.confidence": { $lt: 0.85 } }, { $set: { needs_review: true } });
db.parking_events.deleteMany({ type: "SENSOR", "sensor.battery_pct": { $lt: 45 }, occupied: false });   // drop unreliable empty readings

// ------------------------------------------------------------------ AGGREGATIONS
print("--- Sensor occupancy % per slot over the window (compare with PostgreSQL v_slot_status)");
db.parking_events.aggregate([
  { $match: { type: "SENSOR" } },
  { $group: { _id: "$slot_code", readings: { $sum: 1 }, occupied: { $sum: { $cond: ["$occupied", 1, 0] } } } },
  { $project: { readings: 1, occupancy_pct: { $round: [{ $multiply: [{ $divide: ["$occupied", "$readings"] }, 100] }, 0] } } },
  { $sort: { occupancy_pct: -1 } }
]).forEach(printjson);

print("--- Gate throughput per 30-minute bucket ($dateTrunc, MongoDB 5+)");
db.parking_events.aggregate([
  { $match: { type: "ANPR" } },
  { $group: { _id: { bucket: { $dateTrunc: { date: "$ts", unit: "minute", binSize: 30 } }, dir: "$anpr.direction" }, cars: { $sum: 1 } } },
  { $sort: { "_id.bucket": 1, "_id.dir": 1 } }
]).forEach(printjson);

print("--- Average barrier latency per gate and slowest device ($group + $max)");
db.parking_events.aggregate([
  { $match: { type: "GATE" } },
  { $group: { _id: "$gate", avg_latency_ms: { $avg: "$barrier.latency_ms" }, worst_ms: { $max: "$barrier.latency_ms" } } },
  { $project: { avg_latency_ms: { $round: ["$avg_latency_ms", 0] }, worst_ms: 1 } }, { $sort: { _id: 1 } }
]).forEach(printjson);

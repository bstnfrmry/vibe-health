"""python3 -m unittest discover mac"""
import json, os, subprocess, sys, tempfile, time, unittest
from pathlib import Path

import mcp_server, receiver


class MCPTest(unittest.TestCase):
    def setUp(self):
        zone = os.environ.get("TZ")
        os.environ["TZ"] = "Europe/Paris"; time.tzset()
        def restore():
            os.environ.pop("TZ") if zone is None else os.environ.update(TZ=zone)
            time.tzset()
        self.addCleanup(restore)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder, self.count = Path(tmp.name), 0
        self.store = receiver.Store(self.folder / "health.db")      # left open, like the real one
        self.addCleanup(self.store.db.close)
        self.health = mcp_server.Health(self.folder / "health.db")

    def add(self, type, start, end=None, value=1.0, source="Watch", unit="count", **details):
        self.count += 1
        self.store.apply({"type": type, "deleted": [], "added": [{"uuid": str(self.count), "start": start + ":00.000Z",
            "end": (end or start) + ":00.000Z", "value": value, "unit": unit, "source": source, "details": details}]})

    def call(self, name, **args):
        r = mcp_server.call(self.health, {"name": name, "arguments": args})
        return r["content"][0]["text"], r["isError"]

    def test_totals_dont_count_twice(self):
        self.add("step_count", "2026-01-10T08:00", value=100)
        self.add("step_count", "2026-01-10T08:30", value=50)
        self.add("step_count", "2026-01-10T08:10", value=120, source="Phone")
        self.add("step_count", "2026-01-10T12:00", value=30, source="Phone")
        self.add("step_count", "2026-01-10T23:30", value=7)          # already the 11th in Paris
        days = {"from": "2026-01-10", "to": "2026-01-11"}
        self.assertEqual(self.call("trend", type="step_count", **days)[0], "day,total,unit\n2026-01-10,180.0,count\n2026-01-11,7.0,count\n")
        self.assertIn("2026-01-10,150.0", self.call("trend", type="step_count", source="Phone", **days)[0])
        self.assertIn("2026-01,187.0", self.call("trend", type="step_count", by="month", **days)[0])

    def test_readings_are_averaged(self):
        self.add("heart_rate", "2026-01-10T08:00", value=60, unit="count/min")
        self.add("heart_rate", "2026-01-10T09:00", value=80, unit="count/min", min=50, max=120)
        text, _ = self.call("trend", type="heart_rate", **{"from": "2026-01-10", "to": "2026-01-10"})
        self.assertEqual(text.splitlines()[1], "2026-01-10,70.0,50.0,120.0,2,count/min")

    def test_sleep_uses_one_source_a_night(self):
        self.add("sleep_analysis", "2026-01-09T22:00", "2026-01-10T00:00", label="asleep core")
        self.add("sleep_analysis", "2026-01-10T00:00", "2026-01-10T01:00", label="asleep deep")
        self.add("sleep_analysis", "2026-01-10T00:30", "2026-01-10T01:30", label="asleep core")     # overlaps
        self.add("sleep_analysis", "2026-01-09T21:00", "2026-01-10T07:00", source="Phone", label="asleep unspecified")
        self.add("sleep_analysis", "2026-01-10T21:00", "2026-01-11T07:00", source="Phone", label="in bed")
        text, _ = self.call("sleep", **{"from": "2026-01-10", "to": "2026-01-11"})
        self.assertEqual(text.splitlines()[1:], ["2026-01-10,3.5,1.0,3.0,,,23:00,02:30,Watch"])

    def test_query_only_reads_this_database(self):
        self.add("body_mass", "2026-01-10T08:00", value=70)
        self.assertEqual(self.call("query", sql="SELECT type, value FROM samples"), ("type,value\nbody_mass,70.0\n", False))
        other = self.folder / "other.db"
        for sql in ("DELETE FROM samples", "DROP TABLE samples", f"ATTACH '{other}' AS o", f"VACUUM INTO '{other}'",
                    "PRAGMA journal_mode = DELETE", "CREATE TEMP TABLE t (a)", "SELECT load_extension('x')", "SELECT 1; SELECT 2", "SELECT nope"):
            self.assertTrue(self.call("query", sql=sql)[1], sql)
        self.assertFalse(other.exists())
        self.assertEqual(self.call("query", sql="SELECT count(*) AS n FROM samples")[0], "n\n1\n")

    def test_limits(self):
        many = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n"
        self.assertIn("Cut after 1000 rows", self.call("query", sql=many)[0])
        self.assertIn("cut, 5000 characters", self.call("query", sql="SELECT printf('%5000d', 1)")[0])
        self.addCleanup(setattr, mcp_server, "MAX_SECONDS", mcp_server.MAX_SECONDS)
        mcp_server.MAX_SECONDS = 0.1
        self.assertIn("Stopped", self.call("query", sql=many.replace("SELECT i FROM", "SELECT max(i) FROM"))[0])

    def test_helpful_problems(self):
        self.add("body_mass", "2020-01-10T08:00", value=70)
        self.assertIn("goes from 2020-01-10", self.call("trend", type="body_mass")[0])
        self.assertIn("Call `types`", self.call("trend", type="nope")[0])
        self.assertTrue(self.call("trend", type="body_mass", **{"from": "yesterday"})[1])
        self.assertTrue(self.call("trend")[1])
        self.assertIn("body_mass,count,1,2020-01-10,2020-01-10,Watch (1)", self.call("types")[0])
        self.assertIn("sync", mcp_server.call(mcp_server.Health(self.folder / "no.db"), {"name": "types"})["content"][0]["text"])

    def test_both_protocol_versions(self):
        meta = {"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}}
        old = {"_meta": {"io.modelcontextprotocol/protocolVersion": "1900-01-01"}}
        lines = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}, {"method": "notifications/initialized"},
                 {"id": 2, "method": "tools/list"}, {"id": 3, "method": "server/discover", "params": meta},
                 {"id": 4, "method": "tools/call", "params": {"name": "types", **meta}}, {"id": 5, "method": "tools/list", "params": old},
                 {"id": 6, "method": "nope"}, {"id": 7, "method": "tools/call", "params": {"name": "nope"}}]
        sent = "\n".join(json.dumps({"jsonrpc": "2.0", **m}) for m in lines) + "\nnot json\n"
        out = subprocess.run([sys.executable, mcp_server.__file__, "--data", str(self.folder)], input=sent, capture_output=True, text=True, timeout=20)
        got = [json.loads(l) for l in out.stdout.splitlines()]
        self.assertEqual([g["id"] for g in got], [1, 2, 3, 4, 5, 6, 7, None])
        self.assertEqual(got[0]["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual(len(got[1]["result"]["tools"]), 4)
        self.assertIn("2026-07-28", got[2]["result"]["supportedVersions"])
        self.assertEqual(got[3]["result"]["resultType"], "complete")
        self.assertEqual([g["error"]["code"] for g in got[4:]], [-32022, -32601, -32602, -32700])


if __name__ == "__main__":
    unittest.main()

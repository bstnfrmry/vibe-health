#!/bin/bash
# Tests the receiver and the MCP server, then syncs fake data from the simulator into a throwaway database.
set -euo pipefail
cd "$(dirname "$0")/.."
/usr/bin/python3 -m unittest discover mac
data=$(mktemp -d)
/usr/bin/python3 mac/receiver.py --simulator --port 8788 --data "$data" & server=$!
# A simulator of its own, so other apps' health data can't get in the way.
phone=$(xcrun simctl create "Vibe Health test" "iPhone 17 Pro")
trap 'kill $server; rm -rf "$data"; xcrun simctl delete $phone' EXIT
xcrun simctl boot "$phone"
xcrun simctl bootstatus "$phone" >/dev/null
xcrun simctl status_bar "$phone" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4
until [ -s "$data/key" ]; do sleep 0.2; done
xcodegen -q
rm -rf build/test.xcresult
TEST_RUNNER_VIBE_URL=http://localhost:8788 TEST_RUNNER_VIBE_KEY=$(cat "$data/key") \
  xcodebuild test -quiet -project VibeHealth.xcodeproj -scheme VibeHealth -derivedDataPath build \
  -resultBundlePath build/test.xcresult -destination "platform=iOS Simulator,id=$phone"
/usr/bin/python3 - "$data/health.db" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
def rows(t):
    return [(v, u, json.loads(d)) for v, u, d in db.execute("SELECT value, unit, details FROM samples WHERE type = ? ORDER BY start", (t,))]
def one(t):
    r = rows(t); assert len(r) == 1, (t, len(r)); return r[0]
print(db.execute("SELECT type, count(*) FROM samples GROUP BY type").fetchall())
hrv = rows("heart_rate_variability_sdnn")
assert len(hrv) == 2502 and all(40 <= v < 70 and u == "ms" for v, u, _ in hrv), len(hrv)
assert one("body_mass")[:2] == (70, "kg")
assert one("oxygen_saturation")[:2] == (97, "%")
assert one("sleep_analysis")[2]["label"] == "asleep deep"
assert one("headache")[2]["label"] == "mild"
assert len(one("blood_pressure")[2]["samples"]) == 2
assert one("blood_pressure_systolic")[0] == 120
mood = one("state_of_mind"); assert mood[0] == .5 and mood[2]["feelings"] == ["calm"] and mood[2]["about"] == ["fitness"], mood
value, unit, run = one("workout")
assert (value, unit, run["activity"]) == (30, "min", "running") and run["distance_walking_running"] == {"total": 5000, "unit": "m"}, run
assert run["heart_rate"]["average"] == 140, run
route = one("workout_route"); assert route[0] == 3 and route[2]["points"][2][1] == 48.002, route
single, packed = rows("heart_rate")
assert single[0] == 140 and "readings" not in single[2]
assert round(packed[0], 6) == 110 and packed[2]["readings"] == [[0, 100], [5, 110], [10, 120]], packed
print("PASS")
PY

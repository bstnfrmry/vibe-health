#!/usr/bin/python3
"""A pretend Garmin Connect for tools/test.sh. Like the real one, it wants a session cookie and a token header."""
import json, sys
from datetime import date, datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

SIGN_IN = "<button style='font-size:60px' onclick=\"document.cookie='session=1;path=/';location='/app/'\">Sign in</button>"
APP = "<script>fetch('/api/open-service/news'); setTimeout(() => fetch('/api/userprofile-service/me', {headers: {'x-token': 'secret'}}), 3000)</script>Garmin"


def activity(i):
    return {"activityId": 1000 - i, "activityName": f"Ride {i}", "startTimeGMT": str(datetime(2026, 1, 1, 8) - timedelta(i)), "duration": 1800.0,
            "distance": 15000.5, "activityType": {"typeKey": "road_biking"}, "ownerFullName": "Someone", "ownerDisplayName": "abc-1", "favorite": False, "description": None}


def answer(path, q):
    """One of each shape Garmin uses: a list, a list inside something, days as names. The rest is unknown, or empty."""
    if "activities" in path:
        return 200, [activity(i) for i in range(150)][int(q["start"]):int(q["start"]) + int(q["limit"])]
    if path.endswith(("/me", "/userProfileBase")):
        return 200, {"id": 7}
    if "socialProfile" in path:
        return 403, {}
    if path.endswith("/details"):
        return 200, {"metricDescriptors": [{"key": "directTimestamp", "metricsIndex": 0}], "activityDetailMetrics": [{"metrics": [1767254400000]}]}
    found = sorted(p for p in path.split("/") + list(q.values()) if p[:2] == "20" and len(p) == 10)
    if not found:
        return 404, {}
    first, last = date.fromisoformat(found[0]), date.fromisoformat(found[-1])
    if (last - first).days >= 28:
        return 400, {}
    days = [d for d in (date.today() - timedelta(i) for i in range(10)) if first <= d <= last]
    if "dailysummaries" in path:
        empty = [{"calendarDate": str(first + timedelta(i)), "totalSteps": None} for i in range((last - first).days + 1) if first + timedelta(i) not in days]
        return 200, {"data": empty + [{"calendarDate": str(d), "totalSteps": 5000, "maxHeartRate": 150, "userProfileId": 7} for d in days]}
    if "/hrv/daily/" in path:
        return 200, {"hrvSummaries": [{"calendarDate": str(d), "lastNightAvg": 52} for d in days], "userProfilePk": 7}
    if "trainingreadiness" in path:
        return 200, [{"calendarDate": str(d), "timestamp": f"{d}T{h}:00:00.0", "score": 72, "recoveryTime": 90} for d in days for h in ("06", "18")]
    if "endurancescore" in path:
        return 200, {"avg": 1, "groupMap": {str(d): {"groupAverage": 4000} for d in days}}
    if "maxmet" in path:
        return 200, [{"generic": {"calendarDate": str(d), "vo2MaxPreciseValue": 51.2}, "cycling": None} for d in days]
    if "fitnessage" in path:
        return 403, {}
    if "dailySleepData" in path and days:
        return 200, {"dailySleepDTO": {"calendarDate": str(first), "sleepTimeSeconds": 25200}, "sleepLevels": [{"activityLevel": 1.0}]}
    return 200, []


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url, inside = urlparse(self.path), "session=1" in self.headers.get("Cookie", "")
        kind, code, body = "text/html", 200, APP if inside else SIGN_IN
        if url.path.startswith("/api/"):
            kind, code, body = "application/json", 403, "{}"
            if "open-service" in url.path:
                code = 200
            elif inside and self.headers.get("x-token") == "secret":
                code, found = answer(url.path, {k: v[0] for k, v in parse_qs(url.query).items()})
                body = json.dumps(found)
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *_):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()

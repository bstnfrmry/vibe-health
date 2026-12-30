#!/usr/bin/python3
"""Lets an AI on this Mac read your Apple Health data, over MCP. It can't change anything.

    claude mcp add --scope user vibe-health -- /usr/bin/python3 "$PWD/mac/mcp_server.py"

The AI app starts it and talks to it through stdin and stdout, so there's no port and no key.
"""
import argparse, csv, io, json, sqlite3, sys, time
from collections import defaultdict
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

DATA = Path.home() / "Library/Application Support/VibeHealth"
MODERN = "2026-07-28"                                                   # no handshake
LEGACY = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")       # starts with `initialize`
SERVER = {"name": "vibe-health", "version": "1.0.0"}
MAX_ROWS, MAX_CELL, MAX_TEXT, MAX_SECONDS = 1000, 2000, 60_000, 30

# What Apple adds up over a day. Everything else is a reading, to average.
TOTALS = set("""active_energy_burned apple_exercise_time apple_move_time apple_stand_time basal_energy_burned flights_climbed
    nike_fuel push_count step_count swimming_stroke_count insulin_delivery number_of_alcoholic_beverages number_of_times_fallen
    time_in_daylight inhaler_usage""".split())
TOTAL_PREFIXES = ("distance_", "dietary_")
BUCKETS = {"day": "%Y-%m-%d", "month": "%Y-%m", "year": "%Y"}

INSTRUCTIONS = """The user's own Apple Health history, and Garmin Connect's if they use it, copied from their iPhone to a SQLite database on this Mac.
Call `types` first to see what there is. Use `trend` for totals and averages over time, `sleep` for nights, and `query` for the rest.
The data is only as recent as the last sync, which can be hours ago, so check the last date before saying something didn't happen.
This is private health data: read what the question needs, no more."""

SQL_HELP = f"""Run one read-only SQLite SELECT. At most {MAX_ROWS} rows come back, and long cells are cut.

samples(uuid, type, start, end, value, unit, source, device, details, received_at)
- start and end are UTC text (2026-01-31T07:30:00.000Z). For the user's own days, use date(start, 'localtime').
- Filter on type, and on start when you can: that's what is indexed.
- details is JSON and can be huge. Take fields from it, as in details->>'$.activity', never the whole column.
- Percentages go from 0 to 100.
- An iPhone, a watch and other apps often record the same thing. Never sum or count across sources: filter on source, or use `trend` and `sleep`.
- workout: value is minutes. details has activity, events, and totals or averages such as details->>'$.distance_walking_running.total'.
- workout_route: details has points and columns. heart_rate and similar: details may have min, max and readings (seconds from start, value).
- sleep_analysis, symptoms and other events: value is Apple's code, details->>'$.label' says what it means.
- garmin_*: from Garmin Connect, a separate copy. A garmin_activity may also be a workout, so don't add them up. garmin_day has daily summaries,
  garmin_training_readiness has details->>'$.recoveryTime' in minutes, and the *_detail types are long: take one field.
- activity_rings: one row a day, with goals. electrocardiogram: details has result and microvolts.
- When joining json_each(samples.details), write samples.type and samples.value: json_each has columns with the same names."""

DAY = {"type": "string", "description": "YYYY-MM-DD, in the Mac's time zone, included"}


def tool(name, title, description, properties=None, required=()):
    return {"name": name, "title": title, "description": description,
            "inputSchema": {"type": "object", "properties": properties or {}, "required": list(required), "additionalProperties": False},
            "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False}}


TOOLS = [
    tool("types", "What's there", "List every kind of health data stored, with its unit, number of rows, first and last day, and sources."),
    tool("trend", "Totals and averages over time",
         "One kind of measurement per day, month or year. Steps, energy, distance, food and the like are added up; the rest "
         "(heart rate, weight...) gives average, min and max. For totals, when several sources overlap, the highest one is kept for each "
         "hour, so nothing counts twice. That can differ a little from the Health app. The default is the last 30 days.",
         {"type": {"type": "string", "description": "From `types`, such as step_count or resting_heart_rate"},
          "from": DAY, "to": DAY, "by": {"type": "string", "enum": list(BUCKETS)},
          "source": {"type": "string", "description": "Only this source, spelled as in `types`"}}, ["type"]),
    tool("sleep", "Sleep per night",
         "Hours asleep and per stage for each night, dated by the morning. Anything from 6 pm to 6 pm the next day counts, naps too. When several "
         "sources recorded a night, one is used: one with stages if possible, then the one with the most sleep. The default is the last 30 nights.",
         {"from": DAY, "to": DAY, "source": {"type": "string", "description": "Only this source"}}),
    tool("query", "SQL", SQL_HELP, {"sql": {"type": "string"}}, ["sql"]),
]


class Problem(Exception):
    """Something the AI can read and fix."""


class Health:
    def __init__(self, path):
        self.path = path

    def rows(self, sql, args=(), limit=None):
        """Column names and rows, from a connection that can only read this one database."""
        if not self.path.exists():
            raise Problem("There's no health data on this Mac yet. The user has to sync from the iPhone first.")
        db = sqlite3.connect(self.path.resolve().as_uri() + "?mode=ro", uri=True, timeout=10)
        try:
            # Read-only mode still lets ATTACH open other files, so only reading is allowed.
            reads = {sqlite3.SQLITE_SELECT, sqlite3.SQLITE_READ, sqlite3.SQLITE_FUNCTION, 33}   # 33: recursive queries
            db.set_authorizer(lambda action, *_: sqlite3.SQLITE_OK if action in reads else sqlite3.SQLITE_DENY)
            stop = time.monotonic() + MAX_SECONDS
            db.set_progress_handler(lambda: time.monotonic() > stop, 10_000)
            found = db.execute(sql, args)
            rows = found.fetchall() if limit is None else found.fetchmany(limit + 1)
            return [c[0] for c in found.description or []], rows
        except (sqlite3.Error, sqlite3.Warning) as e:
            if str(e) == "interrupted":
                raise Problem(f"Stopped after {MAX_SECONDS} seconds. Narrow it down by type and start.")
            raise Problem("Only reading is allowed." if "not authorized" in str(e) else f"SQLite: {e}")
        finally:
            db.close()

    def types(self):
        return table(*self.rows("""SELECT type, max(unit) AS unit, sum(n) AS rows, date(min(first), 'localtime') AS first,
            date(max(last), 'localtime') AS last, group_concat(coalesce(source, '?') || ' (' || n || ')', '; ') AS sources
            FROM (SELECT type, source, max(unit) AS unit, count(*) AS n, min(start) AS first, max(start) AS last
                  FROM samples GROUP BY type, source ORDER BY n DESC) GROUP BY type ORDER BY type"""))

    def trend(self, type, by="day", source=None, **days):
        if by not in BUCKETS:
            raise Problem("`by` is day, month or year.")
        first, last = period(days)
        where, args = "type = ? AND start >= ? AND start < ? AND value IS NOT NULL", [type, utc(first), utc(last + timedelta(1))]
        if source is not None:
            where, args = where + " AND source = ?", args + [source]
        if type in TOTALS or type.startswith(TOTAL_PREFIXES):
            sql = f"""SELECT strftime('{BUCKETS[by]}', hour) AS {by}, round(sum(most), 2) AS total, max(unit) AS unit FROM (
                SELECT hour, max(total) AS most, max(unit) AS unit FROM (
                    SELECT strftime('%Y-%m-%d %H:00', start, 'localtime') AS hour, sum(value) AS total, max(unit) AS unit
                    FROM samples WHERE {where} GROUP BY hour, source) GROUP BY hour) GROUP BY 1 ORDER BY 1"""
        else:
            sql = f"""SELECT strftime('{BUCKETS[by]}', start, 'localtime') AS {by}, round(avg(value), 2) AS average,
                round(min(coalesce(details->>'$.min', value)), 2) AS min, round(max(coalesce(details->>'$.max', value)), 2) AS max,
                count(*) AS rows, max(unit) AS unit FROM samples WHERE {where} GROUP BY 1 ORDER BY 1"""
        names, rows = self.rows(sql, args)
        return table(names, rows) if rows else self.nothing(type, first, last)

    def sleep(self, source=None, **days):
        first, last = period(days)
        # A night runs from 6 pm to 6 pm.
        args = [utc(first - timedelta(1), 18), utc(last, 18)]
        sql = "SELECT source, start, end, details->>'$.label' FROM samples WHERE type = 'sleep_analysis' AND start >= ? AND start < ?"
        if source is not None:
            sql, args = sql + " AND source = ?", args + [source]
        nights = defaultdict(lambda: defaultdict(lambda: defaultdict(list)))
        for name, start, end, label in self.rows(sql, args)[1]:
            start, end = moment(start), moment(end)
            nights[(start + timedelta(hours=6)).date()][name][label or ""].append((start, end))
        out = []
        for night, sources in sorted(nights.items()):
            best = None
            for name, stages in sources.items():
                asleep = [span for label, spans in stages.items() if label.startswith("asleep") for span in spans]
                if not asleep:
                    continue
                staged = any(s in stages for s in ("asleep core", "asleep deep", "asleep rem"))
                rank = (staged, hours(asleep))
                if best is None or rank > best[0]:
                    one = lambda label: round(hours(stages[label]), 2) if label in stages else None
                    best = rank, [night, round(rank[1], 2), one("asleep deep"), one("asleep core"), one("asleep rem"), one("awake"),
                                  f"{min(asleep)[0]:%H:%M}", f"{max(e for _, e in asleep):%H:%M}", name]
            if best:
                out.append(best[1])
        names = ["night", "asleep_hours", "deep", "core", "rem", "awake", "fell_asleep", "woke_up", "source"]
        return table(names, out) if out else self.nothing("sleep_analysis", first, last)

    def query(self, sql):
        return table(*self.rows(sql, limit=MAX_ROWS))

    def nothing(self, type, first, last):
        found = self.rows("SELECT date(min(start), 'localtime'), date(max(start), 'localtime') FROM samples WHERE type = ?", (type,))[1][0]
        return (f"Nothing from {first} to {last}. This type goes from {found[0]} to {found[1]}." if found[0]
                else f"No {type} in the database. Call `types` to see what there is.")


def table(names, rows):
    """CSV, cut to a size an AI can take in."""
    out, note = io.StringIO(), ""
    write = csv.writer(out, lineterminator="\n").writerow
    write(names)
    for i, row in enumerate(rows):
        if i == MAX_ROWS or out.tell() > MAX_TEXT:
            note = f"\nCut after {i} rows. Narrow it down, or group rows together."
            break
        write([f"{c[:MAX_CELL]}... (cut, {len(c)} characters)" if isinstance(c, str) and len(c) > MAX_CELL else c for c in row])
    return out.getvalue() + note


def period(days):
    try:
        last = date.fromisoformat(days["to"]) if days.get("to") else date.today()
        first = date.fromisoformat(days["from"]) if days.get("from") else last - timedelta(29)
        if first > last:
            raise Problem("`from` is after `to`.")
        utc(first - timedelta(1)), utc(last + timedelta(1))
        return first, last
    except (ValueError, TypeError, OverflowError):
        raise Problem("Dates look like 2026-01-31.")


def utc(day, hour=0):
    return datetime(day.year, day.month, day.day, hour).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def moment(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).astimezone()


def hours(spans):
    """Time covered, counting overlaps once."""
    total, reached = timedelta(), None
    for start, end in sorted(spans):
        if reached is None or start > reached:
            reached = start
        if end > reached:
            total, reached = total + (end - reached), end
    return total.total_seconds() / 3600


def call(health, params):
    name, args = params.get("name"), params.get("arguments") or {}
    known = next((t for t in TOOLS if t["name"] == name), None)
    if not known:
        raise LookupError(f"Unknown tool: {name}")
    try:
        schema = known["inputSchema"]
        if not isinstance(args, dict) or any(not isinstance(v, str) for v in args.values()):
            raise Problem("Every argument is text.")
        wrong = set(args) - set(schema["properties"]) or set(schema["required"]) - set(args)
        if wrong:
            raise Problem(f"Unknown or missing: {', '.join(sorted(wrong))}.")
        text, failed = getattr(health, name)(**args), False
    except Problem as e:
        text, failed = str(e), True
    return {"content": [{"type": "text", "text": text}], "isError": failed}


def answer(health, message):
    """The reply to one message, or None if it doesn't want one."""
    if not isinstance(message, dict) or not isinstance(message.get("method"), str):
        # A reply to something we never asked is ignored.
        return None if isinstance(message, dict) and "id" in message else failure(None, -32600, "Invalid request")
    if "id" not in message:
        return None
    id, method, params = message["id"], message["method"], message.get("params") or {}
    if not isinstance(params, dict):
        return failure(id, -32602, "Invalid params")
    asked = (params.get("_meta") or {}).get("io.modelcontextprotocol/protocolVersion")
    if asked and asked != MODERN:
        return failure(id, -32022, "Unsupported protocol version", {"supported": [MODERN, *LEGACY], "requested": asked})
    about = {"capabilities": {"tools": {}}, "instructions": INSTRUCTIONS}
    lasting = {"ttlMs": 3_600_000, "cacheScope": "public"} if asked else {}
    try:
        if method == "initialize":
            wanted = params.get("protocolVersion")
            result = {"protocolVersion": wanted if wanted in LEGACY else LEGACY[0], "serverInfo": SERVER, **about}
        elif method == "server/discover":
            result = {"supportedVersions": [MODERN, *LEGACY], **about, **lasting}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS, **lasting}
        elif method == "tools/call":
            result = call(health, params)
        else:
            return failure(id, -32601, f"Unknown method: {method}")
    except LookupError as e:
        return failure(id, -32602, str(e))
    except Exception as e:
        print(f"{method}: {type(e).__name__}", file=sys.stderr)    # the type only: no health values in a log
        return failure(id, -32603, "Internal error")
    if asked:
        result = {"resultType": "complete", **result, "_meta": {"io.modelcontextprotocol/serverInfo": SERVER}}
    return {"jsonrpc": "2.0", "id": id, "result": result}


def failure(id, code, message, data=None):
    return {"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message, **({"data": data} if data else {})}}


def main():
    p = argparse.ArgumentParser(description="Lets an AI on this Mac read your Apple Health data, over MCP.")
    p.add_argument("--data", type=Path, default=DATA, help="folder of the database")
    health = Health(p.parse_args().data / "health.db")
    for line in sys.stdin.buffer:
        if not line.strip():
            continue
        try:
            reply = answer(health, json.loads(line))
        except ValueError:
            reply = failure(None, -32700, "Parse error")
        if reply:
            sys.stdout.buffer.write(json.dumps(reply, default=str).encode() + b"\n")
            sys.stdout.buffer.flush()


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, BrokenPipeError):
        pass

#!/usr/bin/python3
"""Receives Apple Health data from the Vibe Health iPhone app and stores it in SQLite.

    mac/receiver.py

Listens on this Mac's Tailscale address only. Data and key: ~/Library/Application Support/VibeHealth
"""
import argparse, hmac, json, os, secrets, sqlite3, subprocess, sys, threading, uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DATA = Path.home() / "Library/Application Support/VibeHealth"
PORT = 8787
MAX_BODY = 64 * 1024 * 1024
COLUMNS = ("uuid", "type", "start", "end", "value", "unit", "source", "device", "details")

SCHEMA = """
CREATE TABLE IF NOT EXISTS info (name TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS samples (
    uuid        TEXT PRIMARY KEY,   -- Apple Health's own id, so a batch sent twice changes nothing
    type        TEXT NOT NULL,
    start       TEXT NOT NULL,      -- UTC, ISO 8601
    end         TEXT NOT NULL,
    value       REAL,
    unit        TEXT,
    source      TEXT,
    device      TEXT,
    details     TEXT,               -- JSON
    received_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS samples_type_start ON samples (type, start);
"""


class Store:
    def __init__(self, path):
        self.lock = threading.Lock()
        self.db = sqlite3.connect(str(path), check_same_thread=False)
        self.db.executescript("PRAGMA journal_mode = WAL;" + SCHEMA)
        with self.db:
            self.db.execute("INSERT OR IGNORE INTO info VALUES ('id', ?)", (str(uuid.uuid4()),))
        # The phone keeps its place per database, so a new database gets the full history.
        self.id = self.db.execute("SELECT value FROM info WHERE name = 'id'").fetchone()[0]

    def apply(self, batch):
        """Stores one batch, all or nothing."""
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        rows = []
        for s in batch["added"]:
            row = {**s, "type": batch["type"]}
            if row.get("details") is not None:
                row["details"] = json.dumps(row["details"], ensure_ascii=False, sort_keys=True)
            rows.append([row.get(c) for c in COLUMNS] + [now])
        updates = ", ".join(f"{c} = excluded.{c}" for c in COLUMNS[1:] + ("received_at",))
        with self.lock, self.db:
            self.db.executemany(
                f"INSERT INTO samples ({', '.join(COLUMNS)}, received_at) VALUES ({', '.join('?' * (len(COLUMNS) + 1))}) "
                f"ON CONFLICT (uuid) DO UPDATE SET {updates}", rows)
            self.db.executemany("DELETE FROM samples WHERE uuid = ?", [(u,) for u in batch["deleted"]])
        return {"added": len(rows), "deleted": len(batch["deleted"])}


def tailscale(*args):
    for exe in ("/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"):
        if os.path.exists(exe):
            return subprocess.run([exe, *args], check=True, capture_output=True, text=True, timeout=10).stdout
    sys.exit("Tailscale isn't installed.")


def phone_id(status, ip):
    """The Tailscale id of the iPhone or iPad at this address, if it's signed in as this Mac's owner."""
    for p in (status.get("Peer") or {}).values():
        if ip in (p.get("TailscaleIPs") or []):
            mine = p.get("UserID") == status["Self"]["UserID"] and not p.get("Tags")
            return p["ID"] if mine and p.get("OS") == "iOS" else None
    return None


class Gate:
    """Lets in one phone: the first of yours to arrive with the key. Delete the `phone` file to change it."""
    def __init__(self, folder, status=lambda: json.loads(tailscale("status", "--json"))):
        self.file, self.status, self.lock = folder / "phone", status, threading.Lock()

    def allows(self, ip):
        found = phone_id(self.status(), ip)
        if not found:
            return False
        with self.lock:
            if not self.file.exists():
                write_private(self.file, found)
            return self.file.read_text().strip() == found


def write_private(path, text):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(text)


def load_key(folder):
    path = folder / "key"
    if not path.exists():
        write_private(path, secrets.token_urlsafe(32))
    return path.read_text().strip()


def make_handler(store, key, allows):
    class Handler(BaseHTTPRequestHandler):
        timeout = 30

        def reply(self, code, body):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def refused(self):
            given = self.headers.get("Authorization", "").encode("latin-1", "replace")
            if not hmac.compare_digest(given, f"Bearer {key}".encode()):
                self.reply(401, {"error": "Wrong key."})
                return True
            try:
                ok = allows(self.client_address[0])
            except Exception as e:
                self.log_message("Tailscale check failed: %s", type(e).__name__)
                self.reply(503, {"error": "The Mac couldn't ask Tailscale who is calling."})
                return True
            if not ok:
                self.reply(403, {"error": "This device isn't allowed."})
            return not ok

        def do_GET(self):
            if self.refused():
                return
            if self.path != "/hello":
                return self.reply(404, {"error": "Not found."})
            self.reply(200, {"database": store.id})

        def do_POST(self):
            if self.refused():
                return
            if self.path != "/batch":
                return self.reply(404, {"error": "Not found."})
            try:
                size = int(self.headers.get("Content-Length", ""))
            except ValueError:
                return self.reply(411, {"error": "No length."})
            if not 0 <= size <= MAX_BODY:
                return self.reply(413, {"error": "Batch too large."})
            try:
                batch = json.loads(self.rfile.read(size))
                # A phone that kept its place in another database would leave gaps in this one.
                if batch["database"] != store.id:
                    return self.reply(409, {"error": "The database changed. Sync again."})
                done = store.apply(batch)
            except (ValueError, KeyError, TypeError, AttributeError, sqlite3.IntegrityError, sqlite3.InterfaceError,
                    sqlite3.ProgrammingError) as e:
                self.log_message("bad batch: %s", type(e).__name__)
                return self.reply(400, {"error": "The Mac couldn't read this batch."})
            except sqlite3.Error as e:
                self.log_message("database: %s", e)
                return self.reply(500, {"error": "The Mac couldn't save this batch."})
            # Counts only: no health values in the log.
            self.log_message("%s: +%d -%d", batch["type"], done["added"], done["deleted"])
            self.reply(200, done)

    return Handler


def main():
    p = argparse.ArgumentParser(description="Receives Apple Health data from your iPhone.")
    p.add_argument("--data", type=Path, default=DATA, help="folder for the database and key")
    p.add_argument("--port", type=int, default=PORT)
    p.add_argument("--simulator", action="store_true", help="testing: listen on 127.0.0.1 and skip the Tailscale check")
    a = p.parse_args()
    if a.simulator and a.data.expanduser().resolve() == DATA.resolve():
        p.error("--simulator needs its own --data folder, so test data never mixes with yours")
    a.data.mkdir(parents=True, exist_ok=True)
    os.chmod(a.data, 0o700)
    os.umask(0o077)
    host = "127.0.0.1" if a.simulator else tailscale("ip", "-4").strip()
    if not host:
        sys.exit("Tailscale isn't connected.")
    allows = (lambda ip: True) if a.simulator else Gate(a.data).allows
    server = ThreadingHTTPServer((host, a.port), make_handler(Store(a.data / "health.db"), load_key(a.data), allows))
    print(f"Listening on {host}:{a.port}. Database: {a.data / 'health.db'}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

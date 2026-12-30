"""python3 -m unittest discover mac"""
import json, tempfile, threading, unittest, urllib.error, urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

import receiver

ME, OTHER = 1, 2
STATUS = {"Self": {"UserID": ME}, "Peer": {
    "a": {"ID": "phone", "UserID": ME, "OS": "iOS", "TailscaleIPs": ["100.1.1.1"]},
    "b": {"ID": "ipad", "UserID": ME, "OS": "iOS", "TailscaleIPs": ["100.1.1.2"]},
    "c": {"ID": "colleague", "UserID": OTHER, "OS": "iOS", "TailscaleIPs": ["100.1.1.3"]},
    "d": {"ID": "old-mac", "UserID": ME, "OS": "macOS", "TailscaleIPs": ["100.1.1.4"]}}}


def sample(uuid, value=1.0):
    return {"uuid": uuid, "start": "2026-01-01T00:00:00.000Z", "end": "2026-01-01T00:01:00.000Z", "value": value,
            "unit": "ms", "source": "Test", "details": {"k": "v"}}


class ReceiverTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.store = receiver.Store(self.folder / "health.db")
        self.addCleanup(self.store.db.close)
        self.allowed = True
        server = ThreadingHTTPServer(("127.0.0.1", 0), receiver.make_handler(self.store, "secret", lambda ip: self.allowed))
        server.RequestHandlerClass.log_message = lambda *a: None
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def call(self, path, body=None, key="secret"):
        r = urllib.request.Request(self.url + path, None if body is None else json.dumps(body).encode(),
                                   {"Authorization": f"Bearer {key}"})
        try:
            with urllib.request.urlopen(r) as f:
                return f.status, json.load(f)
        except urllib.error.HTTPError as e:
            with e:
                return e.code, json.load(e)

    def batch(self, added=(), deleted=(), **extra):
        return self.call("/batch", {"database": self.store.id, "type": "hrv", "added": list(added), "deleted": list(deleted), **extra})

    def rows(self):
        return self.store.db.execute("SELECT uuid, value FROM samples ORDER BY uuid").fetchall()

    def test_same_batch_twice_changes_nothing(self):
        for _ in range(2):
            self.assertEqual(self.batch([sample("a"), sample("b")])[0], 200)
        self.assertEqual(self.rows(), [("a", 1.0), ("b", 1.0)])

    def test_deletion(self):
        self.batch([sample("a"), sample("b")])
        self.assertEqual(self.batch(deleted=["a", "never-seen"])[0], 200)
        self.assertEqual(self.rows(), [("b", 1.0)])

    def test_bad_batch_saves_nothing(self):
        self.assertEqual(self.batch([sample("a"), {"uuid": "b"}])[0], 400)
        self.assertEqual(self.rows(), [])

    def test_other_database_is_refused(self):
        self.assertEqual(self.batch([sample("a")], database="old")[0], 409)
        self.assertEqual(self.rows(), [])

    def test_wrong_key_or_device(self):
        self.assertEqual(self.call("/hello", key="nope")[0], 401)
        self.allowed = False
        self.assertEqual(self.call("/hello")[0], 403)
        self.assertEqual(self.batch([sample("a")])[0], 403)
        self.assertEqual(self.rows(), [])

    def test_gate_keeps_the_first_phone(self):
        gate = receiver.Gate(self.folder, lambda: STATUS)
        for ip in ("100.1.1.3", "100.1.1.4", "100.9.9.9"):
            self.assertFalse(gate.allows(ip))
        self.assertTrue(gate.allows("100.1.1.1"))
        self.assertFalse(gate.allows("100.1.1.2"))
        self.assertTrue(gate.allows("100.1.1.1"))

    def test_key_is_private_and_stable(self):
        key = receiver.load_key(self.folder)
        self.assertEqual(key, receiver.load_key(self.folder))
        self.assertEqual((self.folder / "key").stat().st_mode & 0o777, 0o600)


if __name__ == "__main__":
    unittest.main()

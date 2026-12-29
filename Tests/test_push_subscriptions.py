"""Checks the mock's PushSubscription methods, which the XCTest push tests rely on."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "MockServer"))
from mock_jmap_server.methods import METHODS


class PushSubscriptionMockTests(unittest.TestCase):
    def test_create_update_and_destroy(self):
        set_, get = METHODS["PushSubscription/set"], METHODS["PushSubscription/get"]
        result = set_({"create": {
            "ok": {"deviceClientId": "device", "url": "https://relay.example.com/wp/1"},
            "insecure": {"deviceClientId": "device", "url": "http://relay.example.com/wp/1"},
        }}, {})
        self.assertEqual(list(result["notCreated"]), ["insecure"])
        sid = result["created"]["ok"]["id"]

        result = set_({"update": {sid: {"expires": "2027-01-01T00:00:00Z"}, "gone": {}}}, {})
        self.assertEqual((list(result["updated"]), list(result["notUpdated"])), ([sid], ["gone"]))
        listed = get({"ids": None}, {})["list"]
        self.assertEqual([(s["id"], s["deviceClientId"], s["expires"]) for s in listed],
                         [(sid, "device", "2027-01-01T00:00:00Z")])
        self.assertNotIn("url", listed[0])

        result = set_({"destroy": [sid, "gone"]}, {})
        self.assertEqual((result["destroyed"], list(result["notDestroyed"])), ([sid], ["gone"]))
        self.assertEqual(get({"ids": [sid]}, {}), {"list": [], "notFound": [sid]})


if __name__ == "__main__":
    unittest.main()

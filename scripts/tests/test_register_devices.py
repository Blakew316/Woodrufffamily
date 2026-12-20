"""scripts/register_devices.py against a stand-in for Apple: what it reads from the list, what it asks of App Store
Connect and what it adds there. Nothing here reaches Apple or needs a key.

Run from the repository root: python3 -m unittest discover -s scripts/tests -p 'test_*.py'
"""

import io
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import register_devices as rd  # noqa: E402

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NEW = "00008140-0014645101FB401C"
OLD = "00008150-001E68E80A32401C"
KEY = ("/nowhere/AuthKey_TEST.p8", "TEST", "issuer")


class Apple:
    """App Store Connect's devices, as far as register_devices.py asks: every call is kept in .calls."""

    def __init__(self, devices=(), page=200, refuse=(), late=()):
        self.devices = [dict(d) for d in devices]
        self.page = page
        self.refuse = set(refuse)   # identifiers Apple won't add
        self.late = set(late)       # identifiers added by someone else after the list was read
        self.calls = []

    def __call__(self, key, method, path, body=None):
        self.calls.append((method, path, body))
        if method == "GET":
            start = int(path.split("#from=")[1]) if "#from=" in path else 0
            chunk = self.devices[start:start + self.page]
            links = {}
            if start + self.page < len(self.devices):
                links["next"] = "https://api.appstoreconnect.apple.com/v1/devices?cursor#from=%d" % (start + self.page)
            return {"data": [{"type": "devices", "id": str(i), "attributes": d} for i, d in enumerate(chunk)],
                    "links": links}
        if method == "POST" and path == "/devices":
            attributes = body["data"]["attributes"]
            if attributes["udid"] in self.late:
                raise RuntimeError("POST /devices: HTTP 409 {\"errors\":[{\"detail\":\"A device with number '%s' "
                                   "already exists on this team.\"}]}" % attributes["udid"])
            if attributes["udid"] in self.refuse:
                raise RuntimeError("POST /devices: HTTP 403 {\"errors\":[{\"detail\":\"This key can't do that.\"}]}")
            self.devices.append(dict(attributes, status="ENABLED"))
            return {"data": {"type": "devices", "id": "new", "attributes": attributes}}
        raise AssertionError("unexpected call: %s %s" % (method, path))

    def posts(self):
        return [body["data"]["attributes"] for method, _, body in self.calls if method == "POST"]


def device(udid, name="Family iPhone", status="ENABLED"):
    return {"udid": udid, "name": name, "status": status, "platform": "IOS"}


class ListTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="devices-test.")
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def listed(self, text):
        path = os.path.join(self.tmp, "apple-devices.txt")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return rd.read_list(path)

    def test_identifier_then_name(self):
        devices, problems = self.listed("# the family's\n\n%s  New iPhone (December 2026)   # hers\n" % NEW)
        self.assertEqual(devices, [(NEW, "New iPhone (December 2026)")])
        self.assertEqual(problems, [])

    def test_a_line_that_isnt_an_identifier_is_said_and_left_out(self):
        devices, problems = self.listed("New iPhone %s\n%s\n" % (NEW, OLD))
        self.assertEqual(devices, [(OLD, "iPhone")])
        self.assertEqual(len(problems), 1)
        self.assertIn("line 1", problems[0])
        self.assertTrue(problems[0].startswith("Couldn't "), problems[0])

    def test_twice_counts_once_whatever_its_capitals(self):
        devices, _ = self.listed("%s One\n%s Two\n" % (NEW, NEW.lower()))
        self.assertEqual(devices, [(NEW, "One")])

    def test_the_older_kind_of_identifier(self):
        old = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
        self.assertEqual(self.listed(old + " iPad\n")[0], [(old, "iPad")])

    def test_a_name_is_cut_to_apples_limit(self):
        devices, _ = self.listed("%s %s\n" % (NEW, "x" * 80))
        self.assertEqual(len(devices[0][1]), 50)

    def test_no_list(self):
        devices, problems = rd.read_list(os.path.join(self.tmp, "none.txt"))
        self.assertEqual(devices, [])
        self.assertEqual(len(problems), 1)

    def test_the_familys_own_list(self):
        # The list that ships: every line reads, and it holds few enough that one run adds them all.
        devices, problems = rd.read_list(os.path.join(SCRIPTS, "apple-devices.txt"))
        self.assertEqual(problems, [])
        self.assertLessEqual(len(devices), 20)
        for udid, name in devices:
            self.assertTrue(rd.UDID.match(udid), udid)
            self.assertTrue(name)


class RegisterTests(unittest.TestCase):
    def run_it(self, devices, apple, **kw):
        said = []
        added = rd.register(devices, KEY, call=apple, say=said.append, **kw)
        return added, said

    def test_adds_only_what_apples_list_doesnt_have(self):
        apple = Apple([device(OLD)])
        added, said = self.run_it([(OLD, "Old one"), (NEW, "New iPhone")], apple)
        self.assertEqual(added, 1)
        self.assertEqual(apple.posts(), [{"name": "New iPhone", "platform": "IOS", "udid": NEW}])
        self.assertEqual(said, ["Family iPhone (%s) is on Apple's device list." % OLD,
                                "Added New iPhone (%s) to Apple's device list." % NEW])

    def test_one_thats_there_is_left_alone_whatever_its_capitals(self):
        apple = Apple([device(NEW.lower())])
        added, said = self.run_it([(NEW, "New iPhone")], apple)
        self.assertEqual((added, apple.posts()), (0, []))
        self.assertEqual([c[0] for c in apple.calls], ["GET"])

    def test_nothing_else_is_asked_of_apple(self):
        # One read of the list and one add: no renaming, turning off or removing, and nothing about profiles.
        apple = Apple([device(OLD)])
        self.run_it([(NEW, "New iPhone")], apple)
        self.assertEqual([(m, p.split("?")[0]) for m, p, _ in apple.calls], [("GET", "/devices"), ("POST", "/devices")])

    def test_check_adds_nothing(self):
        apple = Apple([])
        added, said = self.run_it([(NEW, "New iPhone")], apple, check=True)
        self.assertEqual((added, apple.posts()), (0, []))
        self.assertEqual(said, ["New iPhone (%s) isn't on Apple's device list: the next iPhone build adds it." % NEW])

    def test_every_page_of_apples_list_is_read(self):
        many = [device("%08X-%016X" % (i, i)) for i in range(5)] + [device(NEW)]
        apple = Apple(many, page=2)
        added, _ = self.run_it([(NEW, "New iPhone")], apple)
        self.assertEqual((added, apple.posts()), (0, []))
        self.assertEqual(len([c for c in apple.calls if c[0] == "GET"]), 3)

    def test_no_more_than_the_most_in_one_run(self):
        wanted = [("%08X-%016X" % (i, i), "Phone %d" % i) for i in range(rd.MAX_NEW + 2)]
        apple = Apple([])
        added, said = self.run_it(wanted, apple)
        self.assertEqual(added, rd.MAX_NEW)
        self.assertEqual(len(apple.posts()), rd.MAX_NEW)
        self.assertEqual(len([s for s in said if s.startswith("Couldn't add ")]), 2)

    def test_one_apple_refuses_doesnt_stop_the_next(self):
        apple = Apple([], refuse=[OLD])
        added, said = self.run_it([(OLD, "Old one"), (NEW, "New iPhone")], apple)
        self.assertEqual(added, 1)
        self.assertTrue(said[0].startswith("Couldn't add Old one (%s) to Apple's device list: " % OLD), said[0])
        self.assertIn("HTTP 403", said[0])
        self.assertEqual(said[1], "Added New iPhone (%s) to Apple's device list." % NEW)

    def test_one_added_meanwhile_isnt_a_failure(self):
        apple = Apple([], late=[NEW])
        added, said = self.run_it([(NEW, "New iPhone")], apple)
        self.assertEqual(added, 0)
        self.assertEqual(said, ["New iPhone (%s) is on Apple's device list." % NEW])

    def test_one_turned_off_at_apple_is_said_and_left(self):
        apple = Apple([device(NEW, status="DISABLED")])
        added, said = self.run_it([(NEW, "New iPhone")], apple)
        self.assertEqual((added, apple.posts()), (0, []))
        self.assertTrue(said[0].startswith("Couldn't get Family iPhone (%s) signed for" % NEW), said[0])

    def test_none_added_once_apple_has_taken_too_long(self):
        ticks = iter([0, rd.DEADLINE + 1, rd.DEADLINE + 2])
        apple = Apple([])
        added, said = self.run_it([(NEW, "New iPhone")], apple, clock=lambda: next(ticks))
        self.assertEqual((added, apple.posts()), (0, []))
        self.assertIn("took too long", said[0])


class SignedForTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="devices-test.")
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def profile(self, *udids):
        path = os.path.join(self.tmp, "embedded.mobileprovision")
        with open(path, "w") as handle:
            handle.write('<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
                         '<key>Name</key><string>iOS Team Provisioning Profile: com.blakew316.woodruff</string>'
                         '<key>UUID</key><string>5e0f1c2d-0000-4000-8000-000000000000</string>'
                         '<key>ExpirationDate</key><date>2027-11-04T05:00:00Z</date>'
                         '<key>ProvisionedDevices</key><array>%s</array></dict></plist>\n'
                         % "".join("<string>%s</string>" % u for u in udids))
        return path

    def test_says_which_the_profile_lists(self):
        said = []
        missing = rd.signed_for([(OLD, "Old one"), (NEW, "New iPhone")], self.profile(OLD), say=said.append)
        self.assertEqual(missing, [NEW])
        self.assertEqual(said[0], "Signed for Old one (%s)." % OLD)
        self.assertTrue(said[1].startswith("Not signed for New iPhone (%s): " % NEW), said[1])

    def test_a_profile_that_cant_be_read(self):
        said = []
        missing = rd.signed_for([(NEW, "New iPhone")], os.path.join(self.tmp, "none"), say=said.append)
        self.assertEqual(missing, [NEW])
        self.assertTrue(said[0].startswith("Couldn't read the profile"), said[0])


class MainTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="devices-test.")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.list = os.path.join(self.tmp, "apple-devices.txt")
        with open(self.list, "w") as handle:
            handle.write("%s New iPhone\n" % NEW)

    def main(self, *args):
        out = io.StringIO()
        with redirect_stdout(out):
            status = rd.main(["--list", self.list] + list(args))
        return status, out.getvalue()

    def test_a_mac_with_no_key_says_so_and_fails_nothing(self):
        with mock.patch.object(rd.asc, "find_key", return_value=None):
            status, out = self.main()
        self.assertEqual(status, 0)
        self.assertTrue(out.startswith("Couldn't check Apple's device list: this Mac has no App Store Connect key"), out)

    def test_apple_out_of_reach_is_only_said(self):
        def down(*_):
            raise OSError("nodename nor servname provided")
        with mock.patch.object(rd.asc, "find_key", return_value=KEY), mock.patch.object(rd.asc, "call", down):
            status, out = self.main()
        self.assertEqual(status, 0)
        self.assertEqual(out, "Couldn't check Apple's device list: nodename nor servname provided\n")

    def test_adds_with_the_key(self):
        apple = Apple([])
        with mock.patch.object(rd.asc, "find_key", return_value=KEY), mock.patch.object(rd.asc, "call", apple):
            status, out = self.main()
        self.assertEqual(status, 0)
        self.assertEqual(out, "Added New iPhone (%s) to Apple's device list.\n" % NEW)
        self.assertEqual(len(apple.posts()), 1)

    def test_an_empty_list_asks_apple_nothing(self):
        with open(self.list, "w") as handle:
            handle.write("# none yet\n")
        with mock.patch.object(rd.asc, "find_key", side_effect=AssertionError("asked for the key")):
            status, out = self.main()
        self.assertEqual((status, out), (0, ""))


if __name__ == "__main__":
    unittest.main()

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
        added, self.ready = rd.register(devices, KEY, call=apple, say=said.append, **kw)
        return added, said

    def test_adds_only_what_apples_list_doesnt_have(self):
        apple = Apple([device(OLD)])
        added, said = self.run_it([(OLD, "Old one"), (NEW, "New iPhone")], apple)
        self.assertEqual(added, 1)
        self.assertEqual(apple.posts(), [{"name": "New iPhone", "platform": "IOS", "udid": NEW}])
        self.assertEqual(said, ["Family iPhone (%s) is on Apple's device list." % OLD,
                                "Added New iPhone (%s) to Apple's device list." % NEW])
        self.assertEqual(self.ready, [OLD, NEW])   # the ones a profile can list now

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
        self.assertEqual(self.ready, [])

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
        self.assertEqual(self.ready, [NEW])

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
        self.assertEqual(self.ready, [])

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


TEAM = "D8D94SXAG6"
APP = "com.blakew316.woodruff"


def read(path):
    with open(path) as handle:
        return handle.read()


def saved(folder, uuid, udids, app=APP, team=TEAM, managed=True, platform="iOS", develop=True):
    """A profile as Xcode saves one in folder: its path."""
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, uuid + ".mobileprovision")
    kind = {"iOS": "iOS", "tvOS": "tvOS", "OSX": "Mac"}[platform]
    with open(path, "w") as handle:
        handle.write('<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
                     '<key>Name</key><string>%s Team Provisioning Profile: %s</string>'
                     '<key>UUID</key><string>%s</string>'
                     '<key>TeamIdentifier</key><array><string>%s</string></array>'
                     '<key>Platform</key><array><string>%s</string></array>'
                     '<key>IsXcodeManaged</key><%s/>'
                     '<key>ExpirationDate</key><date>2027-11-04T05:00:00Z</date>'
                     '<key>Entitlements</key><dict><key>application-identifier</key><string>%s.%s</string>'
                     '<key>get-task-allow</key><%s/></dict>'
                     '<key>ProvisionedDevices</key><array>%s</array></dict></plist>\n'
                     % (kind, app, uuid, team, platform, "true" if managed else "false", team, app,
                        "true" if develop else "false", "".join("<string>%s</string>" % u for u in udids)))
    return path


class SetAsideTests(unittest.TestCase):
    """Xcode's saved profiles for the iPhone app that don't list a device now on Apple's list."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="devices-test.")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.dir = os.path.join(self.tmp, "Provisioning Profiles")
        self.older = os.path.join(self.tmp, "MobileDevice")
        self.hold = os.path.join(self.tmp, "set aside")
        self.said = []

    def set_aside(self, ready=(OLD, NEW)):
        return rd.set_aside(list(ready), {OLD: "Old one", NEW: "New iPhone"}, TEAM, APP,
                            dirs=[self.dir, self.older], hold=self.hold, say=self.said.append)

    def put_back(self):
        return rd.put_back(self.hold, self.said.append)

    def held(self):
        return sorted(n for n in os.listdir(self.hold) if n.endswith(".mobileprovision")) \
            if os.path.isdir(self.hold) else []

    def test_a_profile_that_doesnt_list_the_new_device_is_set_aside(self):
        path = saved(self.dir, "AAAA-1", [OLD])
        self.assertEqual(self.set_aside(), [path])
        self.assertFalse(os.path.exists(path))
        self.assertEqual(self.held(), ["AAAA-1-0.mobileprovision"])
        self.assertEqual(self.said, ['Set aside Xcode\'s saved profile "iOS Team Provisioning Profile: %s": it doesn\'t '
                                     "list New iPhone (%s). Xcode fetches a new one for this build." % (APP, NEW)])
        self.assertEqual(rd.pending(self.hold), [(os.path.join(self.hold, "AAAA-1-0.mobileprovision"), path)])
        self.assertEqual(rd.tries(self.hold, NEW), 1)

    def test_one_that_lists_it_is_left(self):
        path = saved(self.dir, "AAAA-1", [OLD, NEW.lower()])
        self.assertEqual(self.set_aside(), [])
        self.assertTrue(os.path.exists(path))
        self.assertEqual((self.said, self.held()), ([], []))
        self.assertEqual(rd.tries(self.hold, NEW), 0)

    def test_the_apps_add_ons_and_both_of_xcodes_folders(self):
        paths = [saved(self.dir, "AAAA-1", [OLD]), saved(self.dir, "AAAA-2", [OLD], app=APP + ".notifications"),
                 saved(self.dir, "AAAA-3", [OLD], app=APP + ".widgets"), saved(self.older, "AAAA-1", [OLD])]
        self.assertEqual(sorted(self.set_aside()), sorted(paths))
        self.assertEqual(len(self.held()), 4)
        self.assertEqual(rd.tries(self.hold, NEW), 1)   # one build, however many profiles

    def test_nothing_else_of_xcodes_is_touched(self):
        left = [
            saved(self.dir, "TV", [OLD], app=APP + ".tv", platform="tvOS"),      # the Apple TV app's
            saved(self.dir, "MAC", [OLD], app="com.woodruff.family.mac", platform="OSX"),
            saved(self.dir, "OTHER-APP", [OLD], app="com.blakew316.woodruffremote"),
            saved(self.dir, "OTHER-TEAM", [OLD], team="ZZZZZZZZZZ"),
            saved(self.dir, "BY-HAND", [OLD], managed=False),                    # one somebody made at Apple's site
            saved(self.dir, "STORE", [], develop=False),                         # the App Store's lists no devices
            saved(self.dir, "AD-HOC", [OLD], develop=False),
        ]
        with open(os.path.join(self.dir, "notes.txt"), "w") as handle:
            handle.write("not a profile\n")
        self.assertEqual(self.set_aside(), [])
        self.assertTrue(all(os.path.exists(path) for path in left))
        self.assertEqual((self.said, self.held()), ([], []))

    def test_a_build_that_failed_gets_them_back_as_they_were(self):
        paths = [saved(self.dir, "AAAA-1", [OLD]), saved(self.older, "AAAA-1", [OLD, "X"])]
        before = [read(path) for path in paths]
        self.set_aside()
        del self.said[:]
        self.assertEqual(self.put_back(), 2)
        self.assertEqual([read(path) for path in paths], before)
        self.assertEqual(self.said, ["Put back 2 saved profiles of Xcode's: the build with new ones from Apple failed."])
        self.assertEqual((rd.pending(self.hold), self.held()), ([], []))
        self.assertEqual(self.put_back(), 0)   # and nothing a second time

    def test_putting_back_never_replaces_a_profile_thats_there(self):
        path = saved(self.dir, "AAAA-1", [OLD])
        self.set_aside()
        saved(self.dir, "AAAA-1", [OLD, NEW])   # Xcode fetched it again under the same name
        self.assertEqual(self.put_back(), 0)
        self.assertIn(NEW, read(path))
        self.assertEqual(self.held(), ["AAAA-1-0.mobileprovision"])

    def test_a_build_signed_for_it_keeps_them_aside_and_starts_the_count_again(self):
        saved(self.dir, "AAAA-1", [OLD])
        self.set_aside()
        fresh = saved(os.path.join(self.tmp, "app"), "BBBB-1", [OLD, NEW])
        self.assertEqual(rd.signed_for([(NEW, "New iPhone")], fresh, say=self.said.append, hold=self.hold), [])
        self.assertEqual(rd.pending(self.hold), [])
        self.assertEqual(self.held(), ["AAAA-1-0.mobileprovision"])   # kept, for the record
        self.assertEqual(rd.tries(self.hold, NEW), 0)
        self.assertEqual(self.put_back(), 0)

    def test_a_build_that_still_isnt_signed_for_it_counts(self):
        saved(self.dir, "AAAA-1", [OLD])
        self.set_aside()
        again = saved(os.path.join(self.tmp, "app"), "AAAA-1", [OLD])   # Apple handed back the same
        self.assertEqual(rd.signed_for([(NEW, "New iPhone")], again, say=self.said.append, hold=self.hold), [NEW])
        self.assertEqual(rd.tries(self.hold, NEW), 1)

    def test_a_device_is_left_alone_after_three_builds_that_werent_signed_for_it(self):
        path = saved(self.dir, "AAAA-1", [OLD])
        for build in range(rd.MAX_SET_ASIDE):
            self.assertEqual(self.set_aside(), [path], build)
            self.put_back()
        del self.said[:]
        self.assertEqual(self.set_aside(), [])
        self.assertTrue(os.path.exists(path))
        self.assertEqual(self.said, ["Couldn't get Xcode a profile that lists New iPhone (%s): 3 builds in a row asked "
                                     "Apple for new ones, and none was signed for it." % NEW])

    def test_one_device_given_up_on_doesnt_stop_another(self):
        other = "00008150-00AA11BB22CC33DD"
        path = saved(self.dir, "AAAA-1", [OLD])
        os.makedirs(self.hold)
        with open(rd.tries_file(self.hold, NEW), "w") as handle:
            handle.write("%d\n" % rd.MAX_SET_ASIDE)
        moved = rd.set_aside([NEW, other], {NEW: "New iPhone", other: "Another"}, TEAM, APP, dirs=[self.dir],
                             hold=self.hold, say=self.said.append)
        self.assertEqual(moved, [path])
        self.assertIn("it doesn't list Another (%s). " % other, self.said[0])
        self.assertNotIn("New iPhone", self.said[0])
        self.assertTrue(self.said[1].startswith("Couldn't get Xcode a profile that lists New iPhone"), self.said[1])
        self.assertEqual((rd.tries(self.hold, NEW), rd.tries(self.hold, other)), (rd.MAX_SET_ASIDE, 1))

    def test_whats_left_from_a_build_cut_short_goes_back_first(self):
        path = saved(self.dir, "AAAA-1", [OLD])
        self.set_aside()
        del self.said[:]
        self.assertEqual(self.set_aside(), [path])   # the next build, with nothing put back in between
        self.assertEqual(self.said[0], "Put back 1 saved profile of Xcode's: they were left set aside by a build that "
                                       "was cut short.")
        self.assertTrue(self.said[1].startswith("Set aside "), self.said[1])
        self.assertEqual(len(rd.pending(self.hold)), 1)
        self.assertEqual(self.held(), ["AAAA-1-0.mobileprovision"])

    def test_a_profile_that_cant_be_moved_is_said_and_left(self):
        path = saved(self.dir, "AAAA-1", [OLD])
        with mock.patch.object(rd.os, "replace", side_effect=OSError("Operation not permitted")):
            self.assertEqual(self.set_aside(), [])
        self.assertTrue(os.path.exists(path))
        self.assertTrue(self.said[0].startswith("Couldn't set aside Xcode's saved profile"), self.said[0])
        self.assertEqual(rd.tries(self.hold, NEW), 0)
        self.assertEqual(self.put_back(), 0)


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

    def aside(self, *args, **apple):
        """main with Xcode's folders and the holding folder in self.tmp, and one saved profile that lacks NEW."""
        folder, hold = os.path.join(self.tmp, "Provisioning Profiles"), os.path.join(self.tmp, "set aside")
        path = saved(folder, "AAAA-1", [OLD]) if not os.path.isdir(hold) else os.path.join(folder, "AAAA-1.mobileprovision")
        store = Apple(apple.get("devices", [device(NEW, "New iPhone")]))
        with mock.patch.object(rd.asc, "find_key", return_value=apple.get("key", KEY)), \
                mock.patch.object(rd.asc, "call", store), mock.patch.object(rd, "HOLD", hold), \
                mock.patch.object(rd.signing, "PROFILE_DIRS", (folder,)):
            status, out = self.main(*args)
        self.assertEqual(status, 0)
        return path, out, store

    def test_with_the_team_and_the_app_a_stale_profile_is_set_aside(self):
        path, out, _ = self.aside("--team", TEAM, "--app-id", APP)
        self.assertFalse(os.path.exists(path))
        self.assertEqual(out.splitlines()[0], "New iPhone (%s) is on Apple's device list." % NEW)
        self.assertTrue(out.splitlines()[1].startswith("Set aside Xcode's saved profile "), out)

    def test_one_just_added_counts_too(self):
        path, out, store = self.aside("--team", TEAM, "--app-id", APP, devices=[])
        self.assertEqual(len(store.posts()), 1)
        self.assertFalse(os.path.exists(path))

    def test_without_them_nothing_is_set_aside(self):
        path, out, _ = self.aside()
        self.assertTrue(os.path.exists(path))
        self.assertNotIn("Set aside", out)

    def test_check_sets_nothing_aside(self):
        path, out, _ = self.aside("--team", TEAM, "--app-id", APP, "--check")
        self.assertTrue(os.path.exists(path))

    def test_a_device_apple_has_turned_off_sets_nothing_aside(self):
        path, out, _ = self.aside("--team", TEAM, "--app-id", APP, devices=[device(NEW, "New iPhone", "DISABLED")])
        self.assertTrue(os.path.exists(path))
        self.assertIn("turned off there", out)

    def test_a_device_apple_hasnt_finished_with_sets_nothing_aside(self):
        path, out, _ = self.aside("--team", TEAM, "--app-id", APP, devices=[device(NEW, "New iPhone", "PROCESSING")])
        self.assertTrue(os.path.exists(path))
        self.assertEqual(out, "Couldn't get New iPhone (%s) signed for yet: Apple's device list has it as "
                              "\"processing\", not enabled.\n" % NEW)

    def test_put_back_asks_apple_nothing(self):
        path, _, _ = self.aside("--team", TEAM, "--app-id", APP)
        folder, hold = os.path.dirname(path), os.path.join(self.tmp, "set aside")
        with mock.patch.object(rd.asc, "find_key", side_effect=AssertionError("asked for the key")), \
                mock.patch.object(rd, "HOLD", hold), mock.patch.object(rd.signing, "PROFILE_DIRS", (folder,)):
            status, out = self.main("--put-back")
        self.assertEqual((status, out), (0, "Put back 1 saved profile of Xcode's: the build with new ones from Apple "
                                            "failed.\n"))
        self.assertTrue(os.path.exists(path))

    def test_whats_left_set_aside_goes_back_even_on_a_mac_that_has_lost_its_key(self):
        path, _, _ = self.aside("--team", TEAM, "--app-id", APP)
        self.assertFalse(os.path.exists(path))
        path, out, _ = self.aside("--team", TEAM, "--app-id", APP, key=None)
        self.assertTrue(os.path.exists(path))
        self.assertTrue(out.startswith("Put back 1 saved profile of Xcode's: they were left set aside by a build that "
                                       "was cut short.\n"), out)

    def test_an_empty_list_asks_apple_nothing(self):
        with open(self.list, "w") as handle:
            handle.write("# none yet\n")
        with mock.patch.object(rd.asc, "find_key", side_effect=AssertionError("asked for the key")):
            status, out = self.main()
        self.assertEqual((status, out), (0, ""))


if __name__ == "__main__":
    unittest.main()

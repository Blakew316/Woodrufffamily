#!/usr/bin/python3
"""Keeps the iPhones and iPads in scripts/apple-devices.txt on Apple's device list for the team, and says whether a
build is signed for them.

Run by deploy.sh on the Mac Studio (--xcode-signing): just before it builds the iPhone app, so Xcode's profile for
that build includes a device added here, and again on the built app (--signed-for), which says whether it does.
Anything that goes wrong is only said: the build never waits on Apple's list or fails for it.

It adds a device that's listed and isn't on Apple's list yet (MAX_NEW at most in one run) and changes nothing else on
the account: it never renames, turns off or removes a device, and touches no certificate, profile or app there.

Xcode goes on signing with the profile it saved on this Mac until it's asked for one it doesn't have: a device put on
Apple's list any other way than through Xcode isn't in it (Apple: "Changes you make in your developer account don't
automatically update team provisioning profiles"; build 1043 added an iPhone and was still signed with a profile of
1 December that didn't list it). So with --team and --app-id, a saved profile of Xcode's for the iPhone app or one of
its add-ons that doesn't list a device now on Apple's list is moved into HOLD, and Xcode fetches that profile afresh
for the build (-allowProvisioningUpdates). Nothing is deleted: --put-back moves them back when that build fails, so the
build is tried again as it was. A device that MAX_SET_ASIDE builds in a row did this for without being signed for it is
said and left alone from then on.

Apple's /usr/bin/python3 (3.9), standard library only. The App Store Connect key is the one the builds sign with
(AuthKey_<id>.p8 and issuer.txt in ~/Library/Application Support/Woodruff Family/AppStoreConnect); signing in with it
is testflight_notes.py's.

    register_devices.py --list scripts/apple-devices.txt                  add the ones Apple's list doesn't have
    register_devices.py --list ... --team D8D94SXAG6 --app-id com.blakew316.woodruff     and set stale profiles aside
    register_devices.py --list ... --put-back                             after a build that failed
    register_devices.py --list scripts/apple-devices.txt --check          say what would be added; add nothing
    register_devices.py --list scripts/apple-devices.txt --signed-for <app>/embedded.mobileprovision
"""

import argparse
import os
import re
import shutil
import sys
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # deploy.sh runs this with -I: no folder of its own
import signing  # noqa: E402            (reading a provisioning profile)
import testflight_notes as asc  # noqa: E402   (signing in to App Store Connect)

MAX_NEW = 5       # devices added in one run at most: a mangled list can't use up the year's places on Apple's list
MAX_PAGES = 10    # of 200 devices each, when reading Apple's list
DEADLINE = 150    # seconds a run may go on adding: the build is waiting
NAME_LENGTH = 50  # Apple's limit for a device's name
MAX_SET_ASIDE = 3   # builds in a row that set profiles aside for one device, when none comes out signed for it
HOLD = os.path.expanduser("~/Library/Application Support/Woodruff Family/Profiles set aside")
PENDING = "pending.tsv"   # in HOLD: what the build now running had set aside, and where each was
UDID = re.compile(r"^(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40})$")


def read_list(path):
    """([(identifier, name)], [what's wrong with a line]) from the list at path. A line is an identifier, then the
    name Apple's list gets for it; a # starts a comment. An identifier given twice counts once."""
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, ValueError) as e:
        return [], ["Couldn't read the list of devices (%s): %s" % (path, e)]
    devices, problems, seen = [], [], set()
    for number, raw in enumerate(lines, 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if not UDID.match(parts[0]):
            problems.append("Couldn't use line %d of the list of devices: %s isn't a device's identifier"
                            % (number, parts[0][:60]))
            continue
        if parts[0].upper() in seen:
            continue
        seen.add(parts[0].upper())
        name = " ".join(parts[1].split()) if len(parts) > 1 else ""
        devices.append((parts[0], (name or "iPhone")[:NAME_LENGTH]))
    return devices, problems


def on_apples_list(key, call):
    """Every device on the team's list, whatever its platform: {identifier in capitals: its attributes}."""
    found = {}
    path = "/devices?" + urllib.parse.urlencode({"limit": 200, "fields[devices]": "udid,name,status,platform"})
    for _ in range(MAX_PAGES):
        page = call(key, "GET", path)
        for device in page.get("data") or []:
            attributes = device.get("attributes") or {}
            if isinstance(attributes.get("udid"), str):
                found[attributes["udid"].upper()] = attributes
        path = (page.get("links") or {}).get("next")
        if not path:
            break
    return found


def add(key, call, udid, name):
    """Adds one device to Apple's list. False when Apple says it has it already (added since the list was read)."""
    try:
        call(key, "POST", "/devices",
             {"data": {"type": "devices", "attributes": {"name": name, "platform": "IOS", "udid": udid}}})
    except RuntimeError as e:
        if "HTTP 409" in str(e) and "already exists" in str(e).lower():
            return False
        raise
    return True


def register(devices, key, call=None, say=print, check=False, clock=time.monotonic):
    """Adds the devices Apple's list doesn't have, saying a line for each device. Returns (how many it added, the
    identifiers that are on Apple's list and turned on once it's done: the ones a profile can list)."""
    call = call or asc.call
    started = clock()
    listed = on_apples_list(key, call)
    added = 0
    ready = []
    for udid, name in devices:
        there = listed.get(udid.upper())
        if there is not None:
            status = str(there.get("status") or "ENABLED").upper()
            if status == "ENABLED":
                ready.append(udid)
                say("%s (%s) is on Apple's device list." % (there.get("name") or name, udid))
            elif status == "DISABLED":
                say("Couldn't get %s (%s) signed for: it's on Apple's device list but turned off there. Turn it on "
                    "at developer.apple.com, Devices." % (there.get("name") or name, udid))
            else:
                say("Couldn't get %s (%s) signed for yet: Apple's device list has it as \"%s\", not enabled."
                    % (there.get("name") or name, udid, status.lower()))
            continue
        if check:
            say("%s (%s) isn't on Apple's device list: the next iPhone build adds it." % (name, udid))
            continue
        if added >= MAX_NEW:
            say("Couldn't add %s (%s) to Apple's device list: %d were added in this run already, the most in one."
                % (name, udid, MAX_NEW))
            continue
        if clock() - started > DEADLINE:
            say("Couldn't add %s (%s) to Apple's device list: Apple took too long. The next build tries again."
                % (name, udid))
            continue
        try:
            if add(key, call, udid, name):
                added += 1
                say("Added %s (%s) to Apple's device list." % (name, udid))
            else:
                say("%s (%s) is on Apple's device list." % (name, udid))
            ready.append(udid)
        except Exception as e:   # one device Apple refuses doesn't stop the next
            say("Couldn't add %s (%s) to Apple's device list: %s" % (name, udid, one_line(e)))
    return added, ready


# MARK: The profiles Xcode saved

def ours(profile, team, app_id):
    """Whether this is a development profile Xcode made for the iPhone app or one of its add-ons: not the Apple TV's
    or a Mac's, and not one for the App Store, which lists no devices."""
    if not profile["xcode_managed"] or profile["team"] != team or profile["all_devices"] or not profile["devices"]:
        return False
    if profile["entitlements"].get("get-task-allow") is not True:
        return False
    if profile["platforms"]:
        if "iOS" not in profile["platforms"]:
            return False
    elif not profile["name"].startswith("iOS Team"):
        return False
    if not profile["app_id"].startswith(team + "."):
        return False
    own = profile["app_id"][len(team) + 1:]
    return own == app_id or own.startswith(app_id + ".")


def tries_file(hold, udid):
    return os.path.join(hold, re.sub(r"[^0-9A-Za-z-]", "", udid).upper() + ".tries")


def tries(hold, udid):
    """How many builds in a row had profiles set aside for this device and weren't signed for it."""
    try:
        with open(tries_file(hold, udid)) as handle:
            return int(handle.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def pending(hold):
    """[(where it's held, where it was)] for what a build had set aside and hasn't put back or settled."""
    try:
        with open(os.path.join(hold, PENDING), encoding="utf-8") as handle:
            rows = [line.rstrip("\n").split("\t") for line in handle]
    except (OSError, ValueError):
        return []
    return [(row[0], row[1]) for row in rows if len(row) == 2 and row[0] and row[1]]


def put_back(hold=None, say=print, why="the build with new ones from Apple failed"):
    """Moves what was set aside back to where Xcode had it (never over a file that's there). Returns how many."""
    hold = hold or HOLD
    count = 0
    for held, was in pending(hold):
        try:
            if os.path.isfile(held) and not os.path.exists(was):
                os.makedirs(os.path.dirname(was), exist_ok=True)
                os.replace(held, was)
                count += 1
        except OSError as e:
            say("Couldn't put back the profile set aside as %s: %s" % (held, e))
    settle(hold)
    if count:
        say("Put back %d saved profile%s of Xcode's: %s." % (count, "" if count == 1 else "s", why))
    return count


def settle(hold=None):
    """The build is signed: what was set aside for it stays set aside (in HOLD, for the record)."""
    try:
        os.remove(os.path.join(hold or HOLD, PENDING))
    except OSError:
        pass


def set_aside(ready, names, team, app_id, dirs=None, hold=None, say=print):
    """Moves into hold each profile Xcode saved for the iPhone app (or an add-on) that doesn't list a device in ready,
    so Xcode fetches it afresh. A device that MAX_SET_ASIDE builds in a row did this for, and weren't signed for, is
    said and left. Returns the paths it moved."""
    hold = hold or HOLD
    put_back(hold, say, "they were left set aside by a build that was cut short")
    spent = [udid for udid in ready if tries(hold, udid) >= MAX_SET_ASIDE]
    wanted = [udid for udid in ready if udid not in spent]
    moved, behind, lacking = [], [], []
    for path in signing.profile_files(dirs or signing.PROFILE_DIRS):
        profile = signing.decode_profile(path)
        if profile is None or not ours(profile, team, app_id):
            continue
        lacking += [udid for udid in signing.missing_devices(profile, spent) if udid not in lacking]
        missing = signing.missing_devices(profile, wanted)
        if not missing:
            continue
        uuid = re.sub(r"[^0-9A-Za-z-]", "", profile["uuid"]) or "unnamed"
        held = os.path.join(hold, "%s-%d%s" % (uuid, len(moved), os.path.splitext(path)[1]))
        try:
            os.makedirs(hold, exist_ok=True)
            with open(os.path.join(hold, PENDING), "a", encoding="utf-8") as handle:
                handle.write("%s\t%s\n" % (held, path))   # written first: a move cut short is still put back
            os.replace(path, held)
        except OSError as e:
            say("Couldn't set aside Xcode's saved profile \"%s\": %s" % (profile["name"], e))
            continue
        moved.append(path)
        behind += [udid for udid in missing if udid not in behind]
        say("Set aside Xcode's saved profile \"%s\": it doesn't list %s. Xcode fetches a new one for this build."
            % (profile["name"], ", ".join("%s (%s)" % (names.get(udid, "a device"), udid) for udid in missing)))
    for udid in behind:
        count = tries(hold, udid) + 1   # read before the file is opened for writing, which empties it
        try:
            with open(tries_file(hold, udid), "w") as handle:
                handle.write("%d\n" % count)
        except OSError:
            pass
    for udid in lacking:
        say("Couldn't get Xcode a profile that lists %s (%s): %d builds in a row asked Apple for new ones, and none "
            "was signed for it." % (names.get(udid, "a device"), udid, MAX_SET_ASIDE))
    return moved


def signed_for(devices, profile_path, say=print, hold=None):
    """Says whether the profile an app was signed with lists each device (the build worked, so what was set aside for it
    stays set aside). Returns the identifiers it doesn't list."""
    hold = hold or HOLD
    settle(hold)
    profile = signing.decode_profile(profile_path)
    if profile is None:
        say("Couldn't read the profile the iPhone app was signed with (%s)." % profile_path)
        return [udid for udid, _ in devices]
    missing = signing.missing_devices(profile, [udid for udid, _ in devices])
    for udid, name in devices:
        if udid in missing:
            say("Not signed for %s (%s): the profile Xcode signed this build with doesn't list it, so it can't "
                "install this build." % (name, udid))
        else:
            say("Signed for %s (%s)." % (name, udid))
            try:
                os.remove(tries_file(hold, udid))
            except OSError:
                pass
    return missing


def one_line(error, limit=300):
    return " ".join(str(error).split())[:limit]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--list", required=True, help="the list of devices (scripts/apple-devices.txt)")
    p.add_argument("--check", action="store_true", help="say what would be added, and add nothing")
    p.add_argument("--signed-for", metavar="PROFILE", help="say whether this embedded.mobileprovision lists them")
    p.add_argument("--team", help="with --app-id: set aside Xcode's saved profiles that don't list a device")
    p.add_argument("--app-id", help="the iPhone app's bundle id (its add-ons' begin with it)")
    p.add_argument("--put-back", action="store_true", help="move back what was set aside: the build failed")
    a = p.parse_args(argv)
    if a.put_back:
        try:
            put_back()
        except Exception as e:   # only ever said
            print("Couldn't put back Xcode's saved profiles: %s" % one_line(e))
        return 0
    devices, problems = read_list(a.list)
    for problem in problems:
        print(problem)
    if not devices:
        return 0
    if a.signed_for:
        signed_for(devices, a.signed_for)
        return 0
    if not a.check:
        try:   # whatever happens next, nothing stays set aside from a build that was cut short
            put_back(why="they were left set aside by a build that was cut short")
        except Exception as e:
            print("Couldn't put back Xcode's saved profiles: %s" % one_line(e))
    key = asc.find_key()
    if not key:
        print("Couldn't check Apple's device list: this Mac has no App Store Connect key (%s). A device that isn't "
              "on the list is added at developer.apple.com, Devices." % asc.ASC_DIR)
        return 0
    try:
        _, ready = register(devices, key, check=a.check)
    except Exception as e:   # only ever said: the build goes on
        print("Couldn't check Apple's device list: %s" % one_line(e))
        return 0
    if ready and a.team and a.app_id and not a.check:
        try:
            set_aside(ready, dict(devices), a.team, a.app_id)
        except Exception as e:   # only ever said: Xcode then signs with the profile it has
            print("Couldn't look through Xcode's saved profiles: %s" % one_line(e))
    return 0


if __name__ == "__main__":
    sys.exit(main())

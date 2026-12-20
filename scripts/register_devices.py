#!/usr/bin/python3
"""Keeps the iPhones and iPads in scripts/apple-devices.txt on Apple's device list for the team, and says whether a
build is signed for them.

Run by deploy.sh on the Mac Studio (--xcode-signing): just before it builds the iPhone app, so Xcode's profile for
that build includes a device added here, and again on the built app (--signed-for), which says whether it does.
Anything that goes wrong is only said: the build never waits on Apple's list or fails for it.

It adds a device that's listed and isn't on Apple's list yet (MAX_NEW at most in one run) and changes nothing else on
the account: it never renames, turns off or removes a device, and touches no certificate, profile or app.

Apple's /usr/bin/python3 (3.9), standard library only. The App Store Connect key is the one the builds sign with
(AuthKey_<id>.p8 and issuer.txt in ~/Library/Application Support/Woodruff Family/AppStoreConnect); signing in with it
is testflight_notes.py's.

    register_devices.py --list scripts/apple-devices.txt                  add the ones Apple's list doesn't have
    register_devices.py --list scripts/apple-devices.txt --check          say what would be added; add nothing
    register_devices.py --list scripts/apple-devices.txt --signed-for <app>/embedded.mobileprovision
"""

import argparse
import os
import re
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
    """Adds the devices Apple's list doesn't have, saying a line for each device. Returns how many it added."""
    call = call or asc.call
    started = clock()
    listed = on_apples_list(key, call)
    added = 0
    for udid, name in devices:
        there = listed.get(udid.upper())
        if there is not None:
            status = str(there.get("status") or "ENABLED").upper()
            if status == "ENABLED":
                say("%s (%s) is on Apple's device list." % (there.get("name") or name, udid))
            else:
                say("Couldn't get %s (%s) signed for: it's on Apple's device list but turned off there (%s). Turn it "
                    "on at developer.apple.com, Devices." % (there.get("name") or name, udid, status.lower()))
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
        except Exception as e:   # one device Apple refuses doesn't stop the next
            say("Couldn't add %s (%s) to Apple's device list: %s" % (name, udid, one_line(e)))
    return added


def signed_for(devices, profile_path, say=print):
    """Says whether the profile an app was signed with lists each device. Returns the identifiers it doesn't list."""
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
    return missing


def one_line(error, limit=300):
    return " ".join(str(error).split())[:limit]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--list", required=True, help="the list of devices (scripts/apple-devices.txt)")
    p.add_argument("--check", action="store_true", help="say what would be added, and add nothing")
    p.add_argument("--signed-for", metavar="PROFILE", help="say whether this embedded.mobileprovision lists them")
    a = p.parse_args(argv)
    devices, problems = read_list(a.list)
    for problem in problems:
        print(problem)
    if not devices:
        return 0
    if a.signed_for:
        signed_for(devices, a.signed_for)
        return 0
    key = asc.find_key()
    if not key:
        print("Couldn't check Apple's device list: this Mac has no App Store Connect key (%s). A device that isn't "
              "on the list is added at developer.apple.com, Devices." % asc.ASC_DIR)
        return 0
    try:
        register(devices, key, check=a.check)
    except Exception as e:   # only ever said: the build goes on
        print("Couldn't check Apple's device list: %s" % one_line(e))
    return 0


if __name__ == "__main__":
    sys.exit(main())

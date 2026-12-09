"""Tests for scripts/updater.py. Every command it runs goes to FakeEnv, which plays git, deploy.sh, devicectl
(the iPhones and the Apple TVs), lsappinfo, ioreg, pmset and launchctl; files go to a temporary folder. Nothing
touches this Mac's ~/Library, /Applications, launchd or the network.

Run from the repository root: python3 -m unittest discover -s scripts/tests -p 'test_*.py'
"""

import hashlib
import importlib.util
import io
import json
import os
import subprocess
import plistlib
import re
import shutil
import stat
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_spec = importlib.util.spec_from_file_location("woodruff_updater", os.path.join(SCRIPTS, "updater.py"))
updater = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(updater)
# The bash a release's deploy.sh is really checked with here (as test_deploy.py runs it): macOS's 3.2 on CI's Mac.
TEST_BASH = os.environ.get("WOODRUFF_TEST_BASH", "/bin/bash")
# A release's deploy.sh as git show gives it, for the check before a release is installed (bash -n, then --help): it
# starts as the real one does, reading HOME under set -u.
DEPLOY_SOURCE = """#!/bin/bash
set -u
ASC_DIR="$HOME/Library/Application Support/Woodruff Family/AppStoreConnect"
main() {
  case "${1:-}" in
    -h | --help) echo "Usage: scripts/deploy.sh [options] [mac] [share] [mac-shared] [iphone] [tv] [testflight]"; return 0 ;;
  esac
  echo "this deploy.sh was only to be checked" >&2
  return 99
}
main ${1+"$@"}; exit $?
"""

NEW = hashlib.sha1(b"new release").hexdigest()
OLD = hashlib.sha1(b"old release").hexdigest()
NEWER = hashlib.sha1(b"newer release").hexdigest()
P1 = "00008150-001E68E80A32401C"
P2 = "00008150-0002615C3C87801C"
P3 = "00008110-000A1B2C3D4E5F60"
TV1 = "00008110-000131602193801E"
TV2 = "00008110-000E418C1E39801E"
T0 = datetime(2026, 11, 4, 12, 0, tzinfo=timezone.utc)
STAMP = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
BUSY_ASN = "ASN:0x0-0x2b02b:"


def parse_deploy_args(args):
    opts = {"parts": [], "branch": None, "expect": None, "wait": None, "keep": None, "keep_tv": None,
            "no_launch": False, "results": None}
    i = 0
    while i < len(args):
        arg = args[i]
        if arg in ("--branch", "--expect", "--wait", "--keep-iphone", "--keep-tv", "--results"):
            opts[{"--keep-iphone": "keep", "--keep-tv": "keep_tv"}.get(arg, arg[2:])] = args[i + 1]
            i += 2
            continue
        if arg == "--no-launch":
            opts["no_launch"] = True
        else:
            opts["parts"].append(arg)
        i += 1
    return opts


def all_ok(env, opts):
    """deploy.sh when everything works: what it would install, keep and report. The iPhone app it keeps with the
    updater's WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY is installed nowhere (the updater installs it)."""
    commit, rows, parts = opts["expect"], [], opts["parts"]
    if "mac" in parts:
        env.install_mac(commit)
        rows.append(("mac-build", "ok", commit, "built and verified"))
        rows.append(("mac", "installed", commit, "installed and running, signed by ABCD (Apple Development: Blake)"))
    if "share" in parts:
        rows.append(("share", "ok", commit, "shared in iCloud Drive as Woodruff Family builds/Woodruff Family %s.zip"
                     % commit[:12]))
    if "mac-shared" in parts:
        env.install_mac(commit)
        rows.append(("mac-shared", "installed", commit, "installed and running, signed by ABCD on Mac Studio"))
    if "iphone" in parts:
        if opts["keep"]:
            env.keep_iphone(opts["keep"], commit)
        rows.append(("iphone-build", "ok", commit, "signed by ABCD (Apple Development: Blake), kept in %s"
                     % opts["keep"]))
        if not (opts["keep"] and opts.get("env", {}).get("WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY")):
            for device in env.devices:
                rows.append(("iphone", "installed", device["udid"], "%s: installed" % device["name"]))
    if "tv" in parts:
        env.keep_tv(opts["keep_tv"], commit)
        rows.append(("tv-build", "ok", commit, "signed by Xcode (team D8D94SXAG6), profile tvOS Team Provisioning "
                     "Profile: * (expires 2027-11-04), kept in %s" % opts["keep_tv"]))
    return rows


class FakeEnv(updater.Env):
    quick_looks = 0   # one check per run, as the tests expect

    def __init__(self, root, platform="darwin"):
        self.root = root
        self.repo = os.path.join(root, "repo")
        os.makedirs(os.path.join(self.repo, "scripts"))
        for name in ("deploy.sh", "signing.py", "updater.py"):
            with open(os.path.join(self.repo, "scripts", name), "w") as handle:
                handle.write("# stand-in\n")
        with open(os.path.join(self.repo, "project.yml"), "w") as handle:
            handle.write("name: WoodruffFamily\n")
        home, apps = os.path.join(root, "home"), os.path.join(root, "Applications")
        os.makedirs(home)
        os.makedirs(apps)
        updater.Env.__init__(self, home=home, applications=apps, platform=platform, uid=501,
                             script=os.path.join(self.repo, "scripts", "updater.py"),
                             environ={"PATH": "/usr/bin:/bin", "HOME": home}, launchctl="/bin/launchctl")
        self.gh = None                   # no GitHub tool unless a test gives one (the install link's)
        self.gh_view = 0                 # gh release view's status (not 0: the release isn't there yet)
        self.gh_fail = {}                # "create" or an uploaded file's name -> (status, output) to fail it
        self.gh_uploads = []             # each uploaded file's name and what was in it, in order
        self.clock = T0
        self.calls = []
        self.deploys = []
        self.slept = []
        self.release = NEW
        self.ls_remote = None            # (status, stderr) to fail; None: origin has self.release
        self.fetch_status = 0
        self.subjects = {NEW: "Pictures load once", OLD: "Settings in five categories", NEWER: "Weather on the Mac"}
        self.counts = {NEW: 1234, OLD: 1200, NEWER: 1240}
        self.tree = {"scripts/deploy.sh", "scripts/updater.py"}
        self.updater_source = "print('the released updater')\n"
        self.deploy_source = DEPLOY_SOURCE   # the release's deploy.sh, really checked with TEST_BASH
        self.deploy_check = None         # "-n" or "--help" -> (status, stderr) for that check, instead of running bash
        self.deploy_checks = []          # each check of a release's deploy.sh, in order: "-n" or "--help"
        self.show_fails = {}             # a release's file -> (status, stderr) for git show of it
        self.deploy = all_ok             # function(env, opts) -> rows
        self.deploy_status = 0
        self.devices = [{"udid": P1, "name": "Blake’s iPhone", "pairing": "paired", "tunnel": "connected"},
                        {"udid": P2, "name": "Mia's iPhone", "pairing": "paired", "tunnel": "connected"}]
        self.devices_status = 0
        self.install = {}                # UDID -> (status, output) for devicectl device install app
        self.phone_settings = {}         # UDID -> the iPhone app's settings there (where its film note is)
        self.phone_copy = {}             # UDID -> (status, output) to fail copying them off every time, or a list
        self.phone_has = {}              # UDID -> the build of the iPhone app there (None: not there; else 1200)
        self.phone_apps = {}             # UDID -> (status, output) to fail devicectl device info apps there
        self.tvs = [{"udid": TV1, "name": "Living Room", "pairing": "paired", "tunnel": "disconnected"},
                    {"udid": TV2, "name": "Extra Apple TV", "pairing": "paired", "tunnel": "disconnected"}]
        self.tvs_status = 0
        self.tv_has = {TV1: 1200, TV2: 1200}   # UDID -> the build of Woodruff Family there (None: not installed)
        self.tv_settings = {}            # UDID -> the app's settings there (where its film note is)
        self.tv_apps = {}                # UDID -> (status, output) to fail devicectl device info apps
        self.tv_copy = {}                # UDID -> (status, output) to fail devicectl device copy from every time,
                                         # or a list of them to fail that many tries (None: that try works)
        self.tv_files = {}               # UDID -> False: no settings file there; (status, output): the listing fails
        self.tv_installs = []            # (UDID, build) of each Apple TV install, in order
        self.tv_launches = []            # UDID of each Apple TV where Woodruff was opened again, in order
        self.tv_launch = {}              # UDID -> (status, output) for devicectl device process launch there
        self.front_bundle = "com.apple.finder"
        self.idle_ns = 600 * 10 ** 9
        self.lsappinfo_status = 0
        self.battery = "Now drawing from 'AC Power'\n"
        self.launchctl_status = {}       # subcommand -> status, or a list of statuses to give in turn
        self.mac_running = True          # Woodruff Family is running on this Mac (pgrep -x)
        self.mac_pid = "4242"            # its process id (what pgrep -x prints)
        self.deploy_running = False      # a deploy.sh is running on this Mac (pgrep -f)
        self.pgrep_status = None         # a status for every pgrep, to fail it
        self.open_status = 0             # open's status, when the Mac app is opened again
        self.mac_opens = []              # when the Mac app was opened again, each time
        self.mac_kills = []              # (signal, pid) of each kill of the Mac app, in order
        self.ignores_term = False        # the Mac app, frozen, doesn't quit when asked (kill -TERM)
        self.asleep = 0                  # seconds the Mac has spent asleep (the awake clock doesn't count them)
        self.script_check = None         # (status, stderr) for starting the release's scripts, instead of running them

    # ------------------------------------------------------------------ the world

    def now(self):
        return self.clock

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.clock += timedelta(seconds=seconds)

    def awake(self):
        return (self.clock - T0).total_seconds() - self.asleep

    def run(self, argv, timeout, cwd=None, env=None, output=None):
        if argv[-1] == "--help" and argv[1:2] == ["-I"] and os.path.basename(argv[2]) in ("updater.py", "signing.py"):
            # The release's scripts started, as the updater checks them: really run with this Python.
            if self.script_check is not None:
                return self.script_check[0], "", self.script_check[1]
            r = subprocess.run([sys.executable] + argv[1:], capture_output=True, text=True, timeout=30)
            return r.returncode, r.stdout, r.stderr
        if argv[0] == updater.BASH and argv[1:2] != [os.path.join(self.repo, "scripts", "deploy.sh")]:
            return self.check_deploy_sh(argv, timeout, cwd, env)
        assert isinstance(argv, list) and argv and all(isinstance(a, str) for a in argv), argv
        assert timeout and timeout > 0, ("no timeout", argv)
        self.calls.append({"argv": list(argv), "timeout": timeout, "cwd": cwd, "env": dict(env or {}),
                           "output": output})
        name = os.path.basename(argv[0])
        assert name != "deploy.sh", ("deploy.sh is run with %s, not by itself" % updater.BASH, argv)
        if name == "git":
            return self.git(argv[1:])
        if argv[0] == updater.BASH:
            return self.run_deploy(argv[1:], output, env)
        if any(a.endswith("signing.py") for a in argv):
            assert "-I" in argv, argv
            if argv[-2:] == ["--platform", "tvOS"]:
                assert argv[-3] == "devices", argv
                return self.tvs_status, json.dumps(self.tvs), "" if self.tvs_status == 0 else "devicectl failed"
            assert argv[-1] == "devices", argv
            return self.devices_status, json.dumps(self.devices), "" if self.devices_status == 0 else "devicectl failed"
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "info", "apps"] and argv[6] in (P1, P2, P3):
            # Which build of the iPhone app an iPhone has.
            assert argv[5] == "--device" and argv[7:10] == ["--bundle-id", "com.blakew316.woodruff", "--json-output"], argv
            if argv[6] in self.phone_apps:
                return self.phone_apps[argv[6]][0], self.phone_apps[argv[6]][1], ""
            build = self.phone_has.get(argv[6], 1200)
            apps = [] if build is None else [{"bundleIdentifier": "com.blakew316.woodruff", "bundleVersion": str(build),
                                              "version": "1.0", "name": "Woodruff"}]
            with open(argv[10], "w") as handle:
                json.dump({"info": {"outcome": "success"}, "result": {"apps": apps, "deviceIdentifier": "x"}}, handle)
            return 0, "Apps installed:\n", ""
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "info", "apps"]:
            # Which build of the Apple TV app an Apple TV has.
            assert argv[5] == "--device" and argv[7:10] == ["--bundle-id", updater.TV_BUNDLE_ID, "--json-output"], argv
            if argv[6] in self.tv_apps:
                return self.tv_apps[argv[6]][0], self.tv_apps[argv[6]][1], ""
            build = self.tv_has.get(argv[6])
            apps = [] if build is None else [{"bundleIdentifier": updater.TV_BUNDLE_ID, "bundleVersion": str(build),
                                              "version": "1.0", "name": "Woodruff"}]
            with open(argv[10], "w") as handle:
                json.dump({"info": {"outcome": "success"}, "result": {"apps": apps, "deviceIdentifier": "x"}}, handle)
            return 0, "Apps installed:\n", ""
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "copy", "from"] and argv[6] in (P1, P2, P3):
            # The iPhone app's settings file, copied off an iPhone.
            assert argv[5] == "--device" and argv[7:13] == [
                "--domain-type", "appDataContainer", "--domain-identifier", "com.blakew316.woodruff",
                "--source", "Library/Preferences/com.blakew316.woodruff.plist"], argv
            assert argv[13] == "--destination" and not os.path.isdir(argv[14]), argv
            failing = self.phone_copy.get(argv[6])
            if isinstance(failing, list):
                failing = failing.pop(0) if failing else None
            if failing is not None:
                return failing[0], failing[1], ""
            with open(argv[14], "wb") as handle:
                plistlib.dump(dict(self.phone_settings.get(argv[6], {}), **{"section": "watch"}), handle,
                              fmt=plistlib.FMT_BINARY)
            return 0, "File received from Device\n", ""
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "copy", "from"]:
            # The Apple TV app's settings file, copied off an Apple TV.
            assert argv[5] == "--device" and argv[7:13] == [
                "--domain-type", "appDataContainer", "--domain-identifier", updater.TV_BUNDLE_ID,
                "--source", "Library/Preferences/com.blakew316.woodruff.tv.plist"], argv
            assert argv[13] == "--destination" and not os.path.isdir(argv[14]), argv   # devicectl wants a file path
            failing = self.tv_copy.get(argv[6])
            if isinstance(failing, list):
                failing = failing.pop(0) if failing else None
            if failing is not None:
                return failing[0], failing[1], ""
            with open(argv[14], "wb") as handle:
                plistlib.dump(dict(self.tv_settings.get(argv[6], {}), **{"atv.name": "Apple TV"}), handle,
                              fmt=plistlib.FMT_BINARY)
            return 0, "File received from Device\n", ""
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "info", "files"]:
            # What's in the Apple TV app's own folder on an Apple TV.
            assert argv[5] == "--device" and argv[7:] == ["--domain-type", "appDataContainer", "--domain-identifier",
                                                           updater.TV_BUNDLE_ID, "--subdirectory", "Library"], argv
            listed = self.tv_files.get(argv[6])
            if isinstance(listed, tuple):
                return listed[0], listed[1], ""
            lines = ["Caches                                              Writable, Readable, Directory   96 bytes"]
            if listed is not False:
                lines.append("Preferences/com.blakew316.woodruff.tv.plist        Writable, Readable              55 KB")
            return 0, "\n".join(lines) + "\n", ""
        if name == "xcrun" and argv[1:5] == ["devicectl", "device", "process", "launch"]:
            # Woodruff opened again on an Apple TV.
            assert argv[5] == "--device" and argv[7:] == ["--timeout", "45", updater.TV_BUNDLE_ID], argv
            self.tv_launches.append(argv[6])
            status, out = self.tv_launch.get(argv[6], (0, "Launched application with com.blakew316.woodruff.tv\n"))
            return status, out, ""
        if name == "xcrun":
            assert argv[1:6] == ["devicectl", "device", "install", "app", "--device"], argv
            assert argv[7:9] == ["--timeout", "240"], argv
            status, out = self.install.get(argv[6], (0, "App installed:\n  bundleID: com.blakew316.woodruff\n"))
            with open(os.path.join(os.path.dirname(argv[9]), "build.json")) as handle:
                build = json.load(handle)["build"]
            if argv[6] in (TV1, TV2):
                self.tv_installs.append((argv[6], build))
                if status == 0:
                    self.tv_has[argv[6]] = build
            elif status == 0:
                self.phone_has[argv[6]] = build
            return status, out, ""
        if self.gh and argv[0] == self.gh:
            assert argv[1] == "release" and argv[argv.index("--repo") + 1] == "Blakew316/Woodrufffamily", argv
            assert env == {"GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"}, env
            if argv[2] == "view":
                assert argv[3] == updater.LINK_TAG, argv
                return self.gh_view, "", "" if self.gh_view == 0 else "release not found"
            if argv[2] == "create":
                assert argv[3] == updater.LINK_TAG and "--latest=false" in argv, argv
                failing = self.gh_fail.get("create")
                return (failing[0], "", failing[1]) if failing else (0, "", "")
            assert argv[2:4] == ["upload", updater.LINK_TAG] and argv[5] == "--clobber", argv
            base = os.path.basename(argv[4])
            failing = self.gh_fail.get(base)
            if failing:
                return failing[0], "", failing[1]
            with open(argv[4], "rb") as handle:
                self.gh_uploads.append((base, handle.read()))
            return 0, "", ""
        if name == "lsappinfo":
            if self.lsappinfo_status:
                return self.lsappinfo_status, "", "lsappinfo: no connection"
            if argv[1] == "front":
                return 0, BUSY_ASN + "\n", ""
            assert argv[1:4] == ["info", "-only", "bundleid"] and argv[4] == BUSY_ASN, argv
            return 0, '"CFBundleIdentifier"="%s"\n' % self.front_bundle, ""
        if name == "ioreg":
            assert argv[1:] == ["-c", "IOHIDSystem"], argv
            return 0, '    | |   "HIDIdleTime" = %d\n' % self.idle_ns, ""
        if name == "pmset":
            assert argv[1:] == ["-g", "batt"], argv
            return 0, self.battery, ""
        if name == "launchctl":
            status = self.launchctl_status.get(argv[1], 0)
            if isinstance(status, list):
                status = status.pop(0) if len(status) > 1 else status[0]
            return status, "", "" if status == 0 else "Boot-out failed: 3: No such process"
        if name == "pgrep":
            # Whether Woodruff Family (-x, its name) or a deploy.sh (-f, its command line) runs for this Mac's user.
            assert argv[1:3] == ["-U", "501"], argv
            if self.pgrep_status is not None:
                return self.pgrep_status, "", "pgrep: illegal option"
            if argv[3:] == ["-x", "Woodruff Family"]:
                return (0, self.mac_pid + "\n", "") if self.mac_running else (1, "", "")
            assert argv[3:] == ["-f", r"deploy\.sh"], argv
            return (0, "4343\n", "") if self.deploy_running else (1, "", "")
        if name == "kill":
            # The Mac app, stuck, quit: asked to (-TERM), then stopped outright (-KILL).
            assert len(argv) == 3 and argv[1] in ("-TERM", "-KILL") and argv[2] == self.mac_pid, argv
            self.mac_kills.append((argv[1], argv[2]))
            if argv[1] == "-KILL" or not self.ignores_term:
                self.mac_running = False
            return 0, "", ""
        if name == "open":
            # The Mac app opened again: hidden, behind whatever is in front.
            assert argv[1:] == ["-g", "-j", self.app], argv
            self.mac_opens.append(self.clock)
            if self.open_status == 0:
                self.mac_running = True
                return 0, "", ""
            return self.open_status, "", ("The application /Applications/Woodruff Family.app cannot be opened for an "
                                          "unexpected reason, error=-10810")
        raise AssertionError("unexpected command %r" % argv)

    def git(self, args):
        if args[:1] == ["-C"]:
            args = args[2:]
        sub = args[0]
        if sub == "ls-remote":
            assert args == ["ls-remote", "--exit-code", "origin", "refs/heads/release"], args
            if self.ls_remote is not None:
                return self.ls_remote[0], "", self.ls_remote[1]
            return 0, "%s\trefs/heads/release\n" % self.release, ""
        if sub == "fetch":
            assert args == ["fetch", "--quiet", "origin", "+refs/heads/release:refs/remotes/origin/release"], args
            return self.fetch_status, "", "" if self.fetch_status == 0 else "fatal: unable to access origin"
        if sub == "rev-parse":
            return 0, self.release + "\n", ""
        if sub == "log":
            return 0, self.subjects.get(args[-1], "?") + "\n", ""
        if sub == "rev-list":
            return 0, "%d\n" % self.counts.get(args[-1], 1), ""
        if sub == "cat-file":
            return (0 if args[-1].split(":", 1)[1] in self.tree else 128), "", ""
        if sub == "show":
            name = args[-1].split(":", 1)[1]
            if name in self.show_fails:
                return self.show_fails[name][0], "", self.show_fails[name][1]
            return 0, self.deploy_source if name == "scripts/deploy.sh" else self.updater_source, ""
        if sub == "remote":
            return 0, "https://github.com/Blakew316/Woodrufffamily.git\n", ""
        raise AssertionError(args)

    def check_deploy_sh(self, argv, timeout, cwd, env):
        """The release's deploy.sh checked as the updater checks it before installing a release: bash -n, then --help,
        on a copy in a temporary folder of its own, with HOME given. Really run with TEST_BASH, unless deploy_check says
        what that check gives."""
        which = "-n" if argv[1:2] == ["-n"] else argv[-1]
        path = argv[2] if which == "-n" else argv[1]
        assert len(argv) == 3 and which in ("-n", "--help"), argv
        assert os.path.basename(path) == "deploy.sh" and os.path.dirname(path) == cwd, (argv, cwd)
        assert not path.startswith(self.repo + os.sep), argv          # a copy, not the checkout's own
        assert 0 < timeout <= 60, timeout
        self.deploy_checks.append(which)
        if self.deploy_check is not None and which in self.deploy_check:
            status, err = self.deploy_check[which]
            return status, "", err.replace("DEPLOY_SH", path)
        r = subprocess.run([TEST_BASH] + argv[1:], capture_output=True, text=True, timeout=30, cwd=cwd,
                           env=dict({"PATH": "/usr/bin:/bin"}, **(env or {})))
        return r.returncode, r.stdout, r.stderr

    def run_deploy(self, argv, output, environ=None):
        """deploy.sh (argv[0]) with its arguments, as the updater runs it (with /bin/bash)."""
        opts = parse_deploy_args(argv[1:])
        opts["env"] = dict(environ or {})   # what the updater put in its environment
        self.deploys.append(argv[1:])
        rows = self.deploy(self, opts)
        with open(opts["results"], "a", encoding="utf-8") as handle:
            for row in rows:
                handle.write("\t".join(row) + "\n")
        with open(output, "a") as handle:
            handle.write("fake deploy.sh %s\n" % " ".join(argv[1:]))
        return self.deploy_status, "", ""

    # ------------------------------------------------------------------ what deploy.sh leaves behind

    def install_mac(self, commit, count=None):
        contents = os.path.join(self.app, "Contents")
        os.makedirs(contents, exist_ok=True)
        info = {"CFBundleIdentifier": "com.woodruff.family.mac",
                "CFBundleVersion": str(count or self.counts.get(commit, 1))}
        if commit:
            info["WoodruffCommit"] = commit
        with open(os.path.join(contents, "Info.plist"), "wb") as handle:
            plistlib.dump(info, handle)

    def keep_iphone(self, folder, commit, devices=None, expires="2027-11-04T05:00:00Z"):
        os.makedirs(os.path.join(folder, "Woodruff Family.app"), exist_ok=True)
        meta = {"commit": commit, "build": self.counts.get(commit, 1), "signed_at": updater.iso(self.clock),
                "identity": "ABCD", "app_profile_uuid": "19912ee9", "app_profile_expires": expires,
                "devices": [{"udid": d["udid"], "name": d["name"]} for d in (devices or self.devices)]}
        with open(os.path.join(folder, "build.json"), "w") as handle:
            json.dump(meta, handle)

    def keep_tv(self, folder, commit, devices=None, expires="2027-11-04T05:00:00Z"):
        os.makedirs(os.path.join(folder, "Woodruff Family.app"), exist_ok=True)
        meta = {"commit": commit, "build": self.counts.get(commit, 1), "signed_at": updater.iso(self.clock),
                "identity": "XCODE AUTOMATIC SIGNING", "app_profile_uuid": "5e0f1c2d", "app_profile_expires": expires,
                "devices": [{"udid": d["udid"], "name": d["name"]} for d in (self.tvs if devices is None else devices)]}
        with open(os.path.join(folder, "build.json"), "w") as handle:
            json.dump(meta, handle)

    def on_screen(self, udid, seconds_ago):
        """The Apple TV app's note that Woodruff is the app on screen there, last written that long ago."""
        self.tv_settings.setdefault(udid, {})["open.crumb"] = {
            "build": "Build 1200", "at": (self.clock - timedelta(seconds=seconds_ago)).timestamp()}

    def film(self, udid, seconds_ago, stage="playing"):
        """The Apple TV app's note of a film open there, last written that long ago."""
        self.tv_settings[udid] = {"playing.crumb": {
            "title": "Avengers - Endgame", "stage": stage, "detail": "30 s in", "build": "Build 1200",
            "at": (self.clock - timedelta(seconds=seconds_ago)).timestamp()}}

    def phone_film(self, udid, seconds_ago, stage="playing"):
        """The iPhone app's note of a film open in its player, last written that long ago (negative: ahead)."""
        self.phone_settings[udid] = {"playing.crumb": {
            "title": "Paddington 2", "stage": stage, "detail": "1200 s in", "build": "Build 783",
            "at": (self.clock - timedelta(seconds=seconds_ago)).timestamp()}}

    # ------------------------------------------------------------------ looking at it

    def names(self, since=0):
        return [os.path.basename(c["argv"][0]) for c in self.calls[since:]]


class UpdaterTest(unittest.TestCase):
    def setUp(self):
        # realpath: on macOS the temporary folder is under /var, a link to /private/var, and install resolves links
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="updater-test."))
        self.env = FakeEnv(self.tmp)
        self.support = self.env.support
        self.builds = os.path.join(self.support, "builds")
        self.results = os.path.join(self.support, "results.tsv")
        self.deploy_sh = os.path.join(self.env.repo, "scripts", "deploy.sh")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def configure(self, role="hub", fallback=False, testflight=False, appletv=False):
        updater.write_json(os.path.join(self.support, "config.json"), {
            "role": role, "build_fallback": fallback, "repo": self.env.repo, "testflight": testflight,
            "appletv": appletv,
            "remote": "https://github.com/Blakew316/Woodrufffamily.git", "branch": "release", "interval": 300})

    def main(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = updater.main(list(argv), env=self.env)
        return status, out.getvalue(), err.getvalue()

    def run_once(self, minutes=None):
        if minutes is not None:
            self.env.clock = T0 + timedelta(minutes=minutes)
        status, out, err = self.main("run")
        self.assertEqual(status, 0, out + err)
        return self.status()

    def status(self):
        with open(os.path.join(self.support, "status.json")) as handle:
            return json.load(handle)

    def state(self):
        with open(os.path.join(self.support, "state.json")) as handle:
            return json.load(handle)

    def phone(self, doc, udid):
        for phone in doc["iphones"]:
            if phone["udid"] == udid:
                return phone
        self.fail("no iPhone %s in %s" % (udid, doc["iphones"]))

    def tv(self, doc, udid):
        for tv in doc["appletvs"]:
            if tv["udid"] == udid:
                return tv
        self.fail("no Apple TV %s in %s" % (udid, doc["appletvs"]))

    def tv_args(self, commit=NEW):
        return self.deploy_args("--branch", "release", "--expect", commit, "--xcode-signing", "tv", "--keep-tv",
                                os.path.join(self.support, "tv-builds", commit))

    def log_text(self):
        with open(os.path.join(self.env.logs, "updater.log"), encoding="utf-8") as handle:
            return handle.read()

    def deploy_args(self, *middle):
        return list(middle) + ["--results", self.results]

    def deploy_calls(self, since=0):
        """Each deploy.sh run from since on: with /bin/bash, as the updater runs it on every Mac."""
        return [c for c in self.env.calls[since:] if c["argv"][:2] == ["/bin/bash", self.deploy_sh]]

    def hub_args(self, commit=NEW, iphone=True):
        args = ["--branch", "release", "--expect", commit, "--xcode-signing", "mac", "share"]
        if iphone:
            args += ["iphone", "--keep-iphone", os.path.join(self.builds, commit), "--no-launch"]
        return self.deploy_args(*args)

    def busy(self, idle_seconds=10):
        self.env.front_bundle = "com.woodruff.family.mac"
        self.env.idle_ns = idle_seconds * 10 ** 9

    def at(self, minutes):
        return updater.iso(T0 + timedelta(minutes=minutes))

    def press(self, minutes):
        """Check for Updates Now, pressed in the Mac app that many minutes on: its request file."""
        request = updater.paths(self.env)["request"]
        os.makedirs(os.path.dirname(request), exist_ok=True)
        with open(request, "w"):
            pass
        stamp = (T0 + timedelta(minutes=minutes)).timestamp()
        os.utime(request, (stamp, stamp))
        return request


# ---------------------------------------------------------------------------------------------- run: basics


class Basics(UpdaterTest):
    def test_no_release_yet(self):
        self.configure("hub")
        self.env.ls_remote = (2, "")
        doc = self.run_once()
        self.assertIsNone(doc["release"])
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(doc["mac"]["detail"], "No release yet.")
        self.assertIsNone(doc["last_error"])
        self.assertFalse(doc["running"])
        self.assertEqual(self.env.deploys, [])
        self.assertEqual(self.env.names(), ["git"])

    def test_ls_remote_failure_is_the_last_error(self):
        self.configure("follower")
        self.env.ls_remote = (128, "fatal: unable to access 'https://github.com/': Could not resolve host")
        doc = self.run_once()
        self.assertIn("git ls-remote origin refs/heads/release failed (128)", doc["last_error"])
        self.assertIn("Could not resolve host", doc["last_error"])
        self.assertEqual(self.env.deploys, [])

    def test_fetch_failure_is_the_last_error(self):
        self.configure("hub")
        self.env.fetch_status = 128
        doc = self.run_once()
        self.assertIn("git fetch of the release branch failed", doc["last_error"])
        self.assertIsNone(doc["release"])
        self.assertEqual(self.env.deploys, [])

    def test_git_runs_in_the_checkout_without_prompts(self):
        self.configure("hub")
        self.run_once()
        gits = [c for c in self.env.calls if c["argv"][0] == "git"]
        self.assertTrue(gits)
        for call in gits:
            self.assertEqual(call["cwd"], self.env.repo)
            self.assertEqual(call["timeout"], 60)
        env = self.env.child_env()
        self.assertEqual(env["GIT_TERMINAL_PROMPT"], "0")
        self.assertTrue(env["PATH"].startswith("/usr/bin:/bin:"), env["PATH"])
        self.assertIn("/opt/homebrew/bin", env["PATH"].split(":"))

    def test_config_missing(self):
        status, out, err = self.main("run")
        self.assertEqual(status, 2)
        self.assertIn("isn't installed on this Mac", err)
        self.assertIn("updater.py install --role hub|follower", err)

    def test_held_lock(self):
        self.configure("hub")
        fd = updater.take_lock(os.path.join(self.support, "updater.lock"))
        self.assertIsNotNone(fd)
        try:
            status, out, err = self.main("run")
        finally:
            os.close(fd)
        self.assertEqual(status, 0)
        self.assertEqual(self.env.calls, [])
        self.assertFalse(os.path.exists(os.path.join(self.support, "status.json")))
        with open(os.path.join(self.env.logs, "updater.log")) as handle:
            self.assertIn("another check is still running", handle.read())
        # free again: the next one runs
        self.assertEqual(self.main("run")[0], 0)
        self.assertTrue(self.env.deploys)

    def test_unexpected_error_is_recorded(self):
        self.configure("hub")

        def boom(argv, timeout, **kw):
            raise RuntimeError("something odd")
        self.env.git = lambda args: boom(args, 1)
        status, out, err = self.main("run")
        self.assertEqual(status, 1)
        doc = self.status()
        self.assertEqual(doc["last_error"], "updater.py failed: RuntimeError: something odd")
        self.assertFalse(doc["running"])

    def test_release_without_an_updater_isnt_installed(self):
        self.configure("hub")
        self.env.tree = {"scripts/deploy.sh"}
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertIn("it has no scripts/updater.py", doc["last_error"])
        self.assertEqual(doc["mac"]["state"], "failed")

    def test_release_whose_updater_doesnt_compile_isnt_installed(self):
        self.configure("follower")
        self.env.updater_source = "def broken(:\n    pass\n"
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertIn("doesn't compile with this Mac's Python", doc["last_error"])
        # checked once per release
        before = len(self.env.calls)
        self.run_once(5)
        self.assertNotIn("show", [c["argv"][1] for c in self.env.calls[before:] if c["argv"][0] == "git"])

    def test_release_whose_updater_fails_when_it_runs_isnt_installed(self):
        # Compiles, but fails as soon as it runs: a newer Python's feature, or a missing import.
        self.configure("follower")
        self.env.updater_source = "import no_such_module_anywhere\n"
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertIn("doesn't run with this Mac's Python", doc["last_error"])
        self.assertIn("installing it would stop this Mac updating", doc["last_error"])
        # That's the release's answer: kept for it, not asked again.
        self.assertTrue(self.state()["release"]["checked"])
        self.env.updater_source = "print('the released updater')\n"
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys, [])
        self.assertIn("doesn't run with this Mac's Python", doc["last_error"])

    def test_a_release_check_that_couldnt_be_done_is_done_again_at_the_next_check(self):
        # The check timed out (a busy Mac), or Python didn't start: nothing is known of the release, so it waits for
        # the next check instead of being turned down until the next release.
        self.configure("follower")
        self.env.install_mac(OLD)
        for status, err, why in ((124, "", "it took over 20 seconds"),
                                 (127, "[Errno 11] Resource temporarily unavailable",
                                  "[Errno 11] Resource temporarily unavailable")):
            self.env.script_check = (status, err)
            doc = self.run_once()
            self.assertEqual(self.env.deploys, [])
            self.assertEqual(doc["last_error"], "release %s isn't installed yet: couldn't tell whether its "
                                                "scripts/updater.py runs with this Mac's Python (%s); it's checked again "
                                                "at the next check" % (NEW[:12], why))
            self.assertFalse(self.state()["release"].get("checked"))
        self.env.script_check = None
        doc = self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEW))
        self.assertIsNone(doc["last_error"])
        self.assertTrue(self.state()["release"]["checked"])

    def test_release_whose_deploy_sh_macs_bash_cant_read_isnt_installed(self):
        # CI checks deploy.sh with Linux's bash, which takes what macOS's 3.2 refuses (&>> here). Checked out, it would
        # do every later checkout itself and stop at once: no Mac would update again, even to the fix.
        self.configure("follower")
        self.env.install_mac(OLD)
        self.env.deploy_check = {"-n": (2, "DEPLOY_SH: line 412: syntax error near unexpected token `>'\n"
                                           "DEPLOY_SH: line 412: `  printf 'x' &>>\"$log\"'\n")}
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertEqual(self.env.deploy_checks, ["-n"])
        self.assertEqual(doc["last_error"], "release %s isn't installed: its scripts/deploy.sh doesn't parse with this "
                                            "Mac's /bin/bash (scripts/deploy.sh: line 412: syntax error near unexpected "
                                            "token `>'), and installing it would stop this Mac updating" % NEW[:12])
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("failed", OLD))
        # The release's answer: kept for it, not asked again.
        self.assertTrue(self.state()["release"]["checked"])
        self.env.deploy_check = None
        doc = self.run_once(5)
        self.assertEqual((self.env.deploys, self.env.deploy_checks), ([], ["-n"]))
        self.assertIn("doesn't parse with this Mac's /bin/bash", doc["last_error"])
        # The fix, released: checked, and installed.
        self.env.release = NEWER
        doc = self.run_once(10)
        self.assertEqual(self.env.deploy_checks, ["-n", "-n", "--help"])
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEWER))

    def test_release_whose_deploy_sh_stops_as_it_starts_isnt_installed(self):
        # Parsed, but stopped at once (macOS's bash 3.2 calls an empty array unbound under set -u, say), run for real.
        self.configure("hub")
        self.env.deploy_source = "#!/bin/bash\nset -u\nsay() { echo \"$1\"; }\nsay \"$WOODRUFF_NOT_SET_ANYWHERE\"\n"
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertEqual(self.env.deploy_checks, ["-n", "--help"])
        self.assertIn("its scripts/deploy.sh doesn't start with this Mac's /bin/bash (scripts/deploy.sh: line 4: "
                      "WOODRUFF_NOT_SET_ANYWHERE: unbound variable)", doc["last_error"])
        self.assertTrue(self.state()["release"]["checked"])

    def test_release_whose_deploy_sh_doesnt_parse_at_all_isnt_installed(self):
        # Run for real: any bash refuses this one.
        self.configure("follower")
        self.env.deploy_source = "#!/bin/bash\nif then\n"
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertEqual(self.env.deploy_checks, ["-n"])
        self.assertIn("its scripts/deploy.sh doesn't parse with this Mac's /bin/bash (scripts/deploy.sh: line 2: "
                      "syntax error near unexpected token", doc["last_error"])

    def test_the_deploy_sh_of_this_checkout_passes_the_check(self):
        # What this commit's own release check gives, with the bash these tests run (macOS's 3.2 on CI's Mac).
        self.configure("hub")
        with open(os.path.join(SCRIPTS, "deploy.sh"), encoding="utf-8") as handle:
            self.env.deploy_source = handle.read()
        doc = self.run_once()
        self.assertEqual(self.env.deploy_checks, ["-n", "--help"])
        self.assertIsNone(doc["last_error"])
        self.assertEqual(self.env.deploys, [self.hub_args()])

    def test_a_deploy_sh_check_that_couldnt_be_done_is_done_again_at_the_next_check(self):
        # Nothing is known of the release then: it isn't installed, nor turned down until the next release.
        self.configure("follower")
        self.env.install_mac(OLD)
        for check, show, why in (({"-n": (124, "")}, {}, "couldn't tell whether its scripts/deploy.sh runs with this "
                                                         "Mac's /bin/bash (it took over 20 seconds)"),
                                 ({"--help": (127, "[Errno 35] Resource temporarily unavailable")}, {},
                                  "couldn't tell whether its scripts/deploy.sh runs with this Mac's /bin/bash ([Errno "
                                  "35] Resource temporarily unavailable)"),
                                 (None, {"scripts/deploy.sh": (128, "fatal: unable to read 7d1e2f3")},
                                  "couldn't read its scripts/deploy.sh (fatal: unable to read 7d1e2f3)")):
            self.env.deploy_check, self.env.show_fails = check, show
            doc = self.run_once()
            self.assertEqual(self.env.deploys, [])
            self.assertEqual(doc["last_error"], "release %s isn't installed yet: %s; it's checked again at the next "
                                                "check" % (NEW[:12], why))
            self.assertFalse(self.state()["release"].get("checked"))
        self.env.deploy_check, self.env.show_fails = None, {}
        doc = self.run_once(5)
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEW))
        self.assertTrue(self.state()["release"]["checked"])

    def test_rollback_is_installed_too(self):
        self.configure("hub")
        self.env.install_mac(NEW)     # what's installed is newer than the release
        self.env.release = OLD
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args(OLD)])
        self.assertEqual(doc["mac"]["commit"], OLD)
        self.assertEqual(doc["mac"]["build"], 1200)
        self.assertEqual(doc["mac"]["state"], "current")

    def test_new_release_starts_over(self):
        self.configure("hub")
        self.env.deploy = lambda env, opts: [("mac", "failed", opts["expect"], "the Mac app didn't build"),
                                             ("share", "skipped", opts["expect"], "not shared"),
                                             ("iphone-build", "failed", opts["expect"], "the iPhone app didn't build")]
        self.run_once()
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)        # waits 15 minutes
        self.env.release = NEWER
        self.env.deploy = all_ok
        doc = self.run_once(6)
        self.assertEqual(self.env.deploys[-1], self.hub_args(NEWER))
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(doc["release"]["seen_at"], self.at(6))


# ------------------------------------------------------------------------------------------------- the hub


class Hub(UpdaterTest):
    def test_testflight_uploads_each_release_once(self):
        self.configure("hub", testflight=True)

        def with_upload(env, opts):
            if opts["parts"] == ["--xcode-signing", "testflight"]:
                return [("testflight", "ok", opts["expect"], "Uploaded build 1234. Apple takes a few minutes to process it.")]
            return all_ok(env, opts)
        self.env.deploy = with_upload
        doc = self.run_once()
        self.assertEqual(self.env.deploys[-1], self.deploy_args("--branch", "release", "--expect", NEW,
                                                                "--xcode-signing", "testflight"))
        self.assertEqual(doc["testflight"]["state"], "ok")
        self.assertEqual(doc["testflight"]["commit"], NEW)
        before = len(self.env.deploys)
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), before)

    def test_testflight_without_an_app_looks_again_hours_later(self):
        self.configure("hub", testflight=True)

        def no_app(env, opts):
            if "testflight" in opts["parts"]:
                return [("testflight", "skipped", opts["expect"], "App Store Connect has no app for it yet")]
            return all_ok(env, opts)
        self.env.deploy = no_app
        doc = self.run_once()
        self.assertEqual(doc["testflight"]["state"], "skipped")
        before = len(self.env.deploys)
        self.run_once(60)
        self.assertEqual(len(self.env.deploys), before)
        self.run_once(6 * 60 + 1)
        self.assertEqual(len(self.env.deploys), before + 1)

    def test_testflight_failure_backs_off(self):
        self.configure("hub", testflight=True)

        def fails(env, opts):
            if "testflight" in opts["parts"]:
                return [("testflight", "failed", opts["expect"], "the upload failed: network")]
            return all_ok(env, opts)
        self.env.deploy = fails
        doc = self.run_once()
        self.assertEqual(doc["testflight"]["state"], "failed")
        self.assertIn("Next try at", doc["testflight"]["detail"])
        before = len(self.env.deploys)
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), before)
        self.run_once(16)
        self.assertEqual(len(self.env.deploys), before + 1)

    def test_new_release_runs_deploy_with_the_exact_arguments(self):
        self.configure("hub")
        doc = self.run_once()
        self.assertEqual(len(self.env.deploys), 1)
        call = self.deploy_calls()[0]
        # With macOS's bash, which its release check read it with (and which needs no execute bit on it).
        self.assertEqual(call["argv"], ["/bin/bash", self.deploy_sh, "--branch", "release", "--expect", NEW,
                                        "--xcode-signing", "mac", "share", "iphone", "--keep-iphone",
                                        os.path.join(self.builds, NEW), "--no-launch", "--results", self.results])
        self.assertEqual(call["cwd"], self.env.repo)
        self.assertEqual(call["timeout"], 3 * 3600)
        self.assertRegex(call["output"], re.escape(self.env.logs) + r"/deploy-20261104T120000Z\.log$")
        # deploy.sh may wait up to 10 minutes, just before quitting the app, for it not to be in use: counted from then
        # (after its build), and as a time for a deploy.sh from before it took that
        self.assertEqual(call["env"]["WOODRUFF_DEPLOY_IDLE_FOR"], "600")
        self.assertEqual(call["env"]["WOODRUFF_DEPLOY_IDLE_UNTIL"], str(int((T0 + timedelta(minutes=10)).timestamp())))
        self.assertEqual(call["env"]["WOODRUFF_DEPLOY_BACKGROUND"], "1")
        self.assertEqual(doc["release"], {"commit": NEW, "build": 1234, "subject": "Pictures load once",
                                          "seen_at": self.at(0)})
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(doc["mac"]["commit"], NEW)
        self.assertEqual(doc["mac"]["build"], 1234)
        self.assertEqual(doc["mac"]["updated_at"], self.at(0))
        self.assertEqual(doc["share"], {"commit": NEW, "state": "ok", "detail": "Shared in iCloud Drive."})
        self.assertEqual([(p["udid"], p["state"], p["commit"]) for p in doc["iphones"]],
                         [(P1, "current", NEW), (P2, "current", NEW)])
        self.assertEqual(self.phone(doc, P1)["name"], "Blake’s iPhone")
        self.assertIsNone(self.phone(doc, P1)["next_try"])

    def test_nothing_runs_when_everything_is_current(self):
        self.configure("hub")
        self.run_once()
        before = len(self.env.calls)
        doc = self.run_once(5)
        later = self.env.calls[before:]
        # Only the look for a release, and whether the Mac app still runs.
        self.assertEqual([c["argv"][:2] for c in later], [["git", "ls-remote"], ["pgrep", "-U"]])
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertIsNone(doc["last_error"])

    def test_results_go_into_the_status(self):
        self.configure("hub")
        self.env.devices.append({"udid": P3, "name": "Old iPad", "pairing": "paired", "tunnel": "connected"})

        def mixed(env, opts):
            commit = opts["expect"]
            env.install_mac(commit)
            env.keep_iphone(opts["keep"], commit, env.devices[:2])
            return [("iphone", "skipped", P3, "Old iPad: not installed, the provisioning profiles don't list it"),
                    ("mac", "installed", commit, "installed and running, signed by ABCD"),
                    ("share", "failed", commit, "not shared: iCloud Drive is off for this Mac's user"),
                    ("iphone-build", "ok", commit, "signed by ABCD, kept in %s" % opts["keep"]),
                    ("iphone", "installed", P1, "Blake’s iPhone: installed"),
                    ("iphone", "failed", P2, "Mia's iPhone: the install failed: ERROR: Developer Mode is disabled "
                                             "(log /tmp/x/iphone-install.log)")]
        self.env.deploy = mixed
        doc = self.run_once()
        later = updater.clock(T0 + timedelta(minutes=15))
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(doc["share"]["state"], "failed")
        self.assertEqual(doc["share"]["detail"],
                         "Not shared: iCloud Drive is off for this Mac's user. Next try at %s." % later)
        self.assertEqual(self.phone(doc, P1)["state"], "current")
        p2 = self.phone(doc, P2)
        self.assertEqual(p2["state"], "failed")
        self.assertEqual(p2["detail"], "The install failed: ERROR: Developer Mode is disabled "
                                       "(log /tmp/x/iphone-install.log). Next try at %s." % later)
        self.assertEqual(p2["next_try"], self.at(15))
        self.assertIsNone(p2["commit"])
        p3 = self.phone(doc, P3)
        self.assertEqual((p3["state"], p3["name"]), ("failed", "Old iPad"))
        self.assertEqual(p3["detail"], "Not installed, the provisioning profiles don't list it.")
        self.assertIsNone(p3["next_try"])
        # Only the share is tried again after 15 minutes, of the app already installed: nothing is rebuilt.
        self.env.deploy = all_ok
        self.run_once(10)
        self.assertEqual(len(self.env.deploys), 1)
        doc = self.run_once(15)
        self.assertEqual(self.env.deploys[-1], self.deploy_args("--branch", "release", "--expect", NEW, "share"))
        self.assertEqual(doc["share"]["state"], "ok")
        # The iPad the profiles don't list isn't tried again for this release.
        self.assertEqual(self.phone(doc, P3)["state"], "failed")

    def test_iphone_retries_backoff_and_unreachable(self):
        self.configure("hub")

        def first(env, opts):
            commit = opts["expect"]
            env.install_mac(commit)
            env.keep_iphone(opts["keep"], commit)
            return [("mac", "installed", commit, "installed and running"), ("share", "ok", commit, "shared"),
                    ("iphone-build", "ok", commit, "kept"),
                    ("iphone", "failed", P1, "Blake’s iPhone: the install failed: ERROR: Timed out waiting for the "
                                             "device to connect"),
                    ("iphone", "failed", P2, "Mia's iPhone: the install failed: ERROR: Developer Mode is disabled")]
        self.env.deploy = first
        doc = self.run_once()
        self.assertEqual((self.phone(doc, P1)["state"], self.phone(doc, P1)["next_try"]), ("unreachable", self.at(10)))
        self.assertEqual((self.phone(doc, P2)["state"], self.phone(doc, P2)["next_try"]), ("failed", self.at(15)))
        kept = os.path.join(self.builds, NEW, "Woodruff Family.app")

        def installs(since):
            return [c["argv"] for c in self.env.calls[since:] if c["argv"][1:5] == ["devicectl", "device", "install", "app"]]

        # +5: nothing is due
        mark = len(self.env.calls)
        self.run_once(5)
        self.assertEqual(self.env.names(mark), ["git", "pgrep"])
        # +11: Blake's is due, but devicectl says it's away: no install tried
        self.env.devices[0]["tunnel"] = "unavailable"
        mark = len(self.env.calls)
        doc = self.run_once(11)
        self.assertEqual(installs(mark), [])
        self.assertIn("signing.py", " ".join(self.env.calls[mark + 1]["argv"]))
        self.assertEqual((self.phone(doc, P1)["state"], self.phone(doc, P1)["next_try"]), ("unreachable", self.at(21)))
        self.assertEqual(self.phone(doc, P1)["detail"], "Not reachable from this Mac. Next try at %s."
                         % updater.clock(T0 + timedelta(minutes=21)))
        # +16: Mia's is due and fails again: 30 minutes now
        self.env.install[P2] = (1, "ERROR: Failed to install the app on the device.\n  Developer Mode is disabled\n")
        mark = len(self.env.calls)
        doc = self.run_once(16)
        self.assertEqual(installs(mark), [["xcrun", "devicectl", "device", "install", "app", "--device", P2,
                                           "--timeout", "240", kept]])
        self.assertEqual(self.phone(doc, P2)["next_try"], self.at(46))
        self.assertIn("ERROR: Failed to install the app on the device", self.phone(doc, P2)["detail"])
        # +22: Blake's is back
        self.env.devices[0]["tunnel"] = "connected"
        mark = len(self.env.calls)
        doc = self.run_once(22)
        self.assertEqual([a[6] for a in installs(mark)], [P1])
        p1 = self.phone(doc, P1)
        self.assertEqual((p1["state"], p1["commit"], p1["updated_at"], p1["next_try"]),
                         ("current", NEW, self.at(22), None))
        # Mia's: 1 h, 2 h, 4 h, then every 8 h
        when = 46
        for wait in (60, 120, 240, 480, 480):
            doc = self.run_once(when)
            self.assertEqual(self.phone(doc, P2)["next_try"], self.at(when + wait))
            when += wait
        self.assertEqual(len(self.env.deploys), 1)     # never built again for this
        # Fixed on the phone: installed at the next try
        self.env.install.pop(P2)
        doc = self.run_once(when)
        self.assertEqual(self.phone(doc, P2)["state"], "current")

    def test_check_now_retries_an_iphone_still_waiting(self):
        self.configure("hub")

        def first(env, opts):
            commit = opts["expect"]
            env.install_mac(commit)
            env.keep_iphone(opts["keep"], commit)
            return [("mac", "installed", commit, "installed and running"), ("share", "ok", commit, "shared"),
                    ("iphone-build", "ok", commit, "kept"),
                    ("iphone", "installed", P1, "Blake’s iPhone: installed"),
                    ("iphone", "failed", P2, "Mia's iPhone: the install failed: ERROR: Developer Mode is disabled")]
        self.env.deploy = first
        doc = self.run_once()
        self.assertEqual(self.phone(doc, P2)["next_try"], self.at(15))
        # +5: not due yet, but Check for Updates Now was pressed: tried at once.
        request = updater.paths(self.env)["request"]
        os.makedirs(os.path.dirname(request), exist_ok=True)
        with open(request, "w"):
            pass
        stamp = (T0 + timedelta(minutes=5)).timestamp()
        os.utime(request, (stamp, stamp))
        mark = len(self.env.calls)
        doc = self.run_once(5)
        installs = [c["argv"] for c in self.env.calls[mark:] if c["argv"][1:5] == ["devicectl", "device", "install", "app"]]
        self.assertEqual([a[6] for a in installs], [P2])
        self.assertEqual(self.phone(doc, P2)["state"], "current")

    def test_check_now_tries_a_failed_mac_install_and_iphone_build_again_at_once(self):
        self.configure("hub")

        def fails(env, opts):
            commit = opts["expect"]
            return [("mac", "failed", commit, "couldn't put the new build in place, so the old one is back"),
                    ("share", "skipped", commit, "not shared: the Mac app wasn't installed and running here"),
                    ("iphone-build", "failed", commit, "the iPhone app didn't build")]
        self.env.deploy = fails
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "failed")
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)      # each waits its 15 minutes
        # Pressed at 6: both tried again at once, in one deploy, which works this time.
        self.env.deploy = all_ok
        request = self.press(6)
        doc = self.run_once(6)
        self.assertEqual(self.env.deploys[-1], self.hub_args())
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(self.phone(doc, P1)["state"], "current")
        self.assertFalse(os.path.exists(request))       # one press, one more try

    def test_check_now_tries_a_failed_share_and_iphone_build_again_at_once(self):
        self.configure("hub")

        def fails(env, opts):
            rows = [r for r in all_ok(env, dict(opts, parts=["mac"]))]
            return rows + [("share", "failed", opts["expect"], "not shared: couldn't copy the zip into iCloud Drive"),
                           ("iphone-build", "failed", opts["expect"], "the iPhone app didn't build")]
        self.env.deploy = fails
        self.run_once()
        self.env.deploy = all_ok
        self.press(5)
        doc = self.run_once(5)
        # Only what failed: the share of the app installed here, and the iPhones' build (the app isn't built again).
        self.assertEqual(self.env.deploys[1:], [
            self.deploy_args("--branch", "release", "--expect", NEW, "share"),
            self.deploy_args("--branch", "release", "--expect", NEW, "--xcode-signing", "iphone", "--keep-iphone",
                             os.path.join(self.builds, NEW), "--no-launch")])
        self.assertEqual(doc["share"]["state"], "ok")
        self.assertEqual(self.phone(doc, P2)["state"], "current")
        # Without a press, a failure waits its time.
        self.env.release = NEWER
        self.env.deploy = fails
        self.run_once(10)
        self.run_once(20)
        self.assertEqual(len(self.env.deploys), 4)

    def test_older_builds_left_in_icloud_drive_are_said(self):
        self.configure("hub")
        why = "rm: /x/Woodruff Family builds/Woodruff Family 0123456789ab.zip: Operation not permitted"

        def stuck(env, opts):
            return [r if r[0] != "share" else ("share", "ok", r[2], r[3] + "; 3 older files couldn't be removed: " + why)
                    for r in all_ok(env, opts)]
        self.env.deploy = stuck
        doc = self.run_once()
        self.assertEqual(doc["share"], {"commit": NEW, "state": "ok",
                                        "detail": "Shared in iCloud Drive; 3 older files couldn't be removed: %s." % why})
        self.assertIn("share: 3 older files couldn't be removed: " + why, self.log_text())
        status, out, _ = self.main("status")
        self.assertIn("  Shared:     ok. Shared in iCloud Drive; 3 older files couldn't be removed: " + why, out)
        # Shared, so not shared again for it.
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)

    def test_unpaired_iphone_is_skipped(self):
        self.configure("hub")
        self.env.install[P2] = (1, "ERROR: oops")
        self.run_once()
        self.env.install.clear()
        self.env.devices = self.env.devices[:1]    # Mia's iPhone isn't paired any more
        mark = len(self.env.calls)
        doc = self.run_once(15)
        self.assertNotIn("xcrun", self.env.names(mark))
        p2 = self.phone(doc, P2)
        self.assertEqual((p2["state"], p2["detail"], p2["next_try"]), ("pending", "Not paired with this Mac.", self.at(25)))

    def test_kept_build_gone_builds_only_the_iphones(self):
        self.configure("hub")
        self.env.install[P2] = (1, "ERROR: oops")
        self.run_once()
        self.env.install.clear()
        shutil.rmtree(os.path.join(self.builds, NEW))
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys[-1], self.deploy_args("--branch", "release", "--expect", NEW, "--xcode-signing", "iphone",
                                                                "--keep-iphone", os.path.join(self.builds, NEW),
                                                                "--no-launch"))
        # Kept only: Mia's is installed from it at its next try (its wait after the failure still counts).
        self.assertEqual(self.phone(doc, P2)["state"], "failed")
        doc = self.run_once(15)
        self.assertEqual(self.phone(doc, P2)["state"], "current")
        self.assertEqual(len(self.env.deploys), 2)

    def test_no_iphones_paired_isnt_built_again(self):
        self.configure("hub")
        self.env.deploy = lambda env, opts: [r for r in all_ok(env, dict(opts, parts=["mac", "share"]))] + [
            ("iphone-build", "skipped", opts["expect"], "no iPhone is paired with this Mac")]
        doc = self.run_once()
        self.assertEqual(doc["iphones"], [])
        self.run_once(5)
        self.run_once(60)
        self.assertEqual(len(self.env.deploys), 1)

    def test_iphone_build_failure_backs_off(self):
        self.configure("hub")
        self.env.deploy = lambda env, opts: [r for r in all_ok(env, dict(opts, parts=["mac", "share"]))] + [
            ("iphone-build", "failed", opts["expect"], "The iPhone app profile expired on 2027-11-04")]
        self.run_once()
        self.run_once(14)
        self.assertEqual(len(self.env.deploys), 1)
        self.run_once(15)
        self.assertEqual(self.env.deploys[-1][3:6], [NEW, "--xcode-signing", "iphone"])
        self.run_once(44)
        self.assertEqual(len(self.env.deploys), 2)
        self.run_once(45)
        self.assertEqual(len(self.env.deploys), 3)

    def test_deploy_that_says_nothing(self):
        self.configure("hub")
        self.env.deploy = lambda env, opts: []
        self.env.deploy_status = 2
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "failed")
        self.assertIn("Deploy.sh stopped (exit 2) without saying how it went; see %s" % self.env.logs,
                      doc["mac"]["detail"])
        self.assertEqual(doc["share"]["state"], "failed")
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)

    def test_installed_but_the_app_says_otherwise(self):
        self.configure("hub")
        self.env.install_mac(OLD)

        def claims(env, opts):   # says it installed, but the app in /Applications is still the old one
            return [("mac", "installed", opts["expect"], "installed and running"), ("share", "ok", opts["expect"], "")]
        self.env.deploy = claims
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "failed")
        self.assertIn("the app says it's %s" % OLD[:7], doc["mac"]["detail"])
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)    # no rebuilding in a loop

    def test_keeps_only_the_releases_build(self):
        self.configure("hub")
        os.makedirs(os.path.join(self.builds, OLD, "Woodruff Family.app"))
        with open(os.path.join(self.builds, "notes.txt"), "w") as handle:
            handle.write("not a build\n")
        self.run_once()
        self.assertEqual(sorted(os.listdir(self.builds)), sorted([NEW, "notes.txt"]))

    def test_courtesy_postpones_the_iphones_with_the_mac(self):
        # The iPhones get a release once its Mac app built here (as the Apple TVs and TestFlight do): while the Mac
        # app is left alone, nothing is built, so they wait too, and get it with the Mac app's build.
        self.configure("hub")
        self.env.release = OLD
        self.run_once()                        # (the iPhones are known from the build before)
        self.env.release = NEW
        self.busy()
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys, [self.hub_args(OLD)])
        self.assertEqual(doc["mac"]["state"], "postponed")
        self.assertIn("Woodruff Family isn't in use", doc["mac"]["detail"])
        for udid in (P1, P2):
            self.assertEqual((self.phone(doc, udid)["state"], self.phone(doc, udid)["detail"]),
                             ("pending", "Waiting for the Mac app to build."))
        self.env.idle_ns = 300 * 10 ** 9       # nobody touched it for 5 minutes
        doc = self.run_once(10)
        self.assertEqual(self.env.deploys[1:], [self.hub_args()])
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual([(self.phone(doc, udid)["state"], self.phone(doc, udid)["commit"]) for udid in (P1, P2)],
                         [("current", NEW), ("current", NEW)])

    def test_a_release_whose_mac_app_doesnt_build_goes_to_no_iphone_nor_the_install_link(self):
        # The Mac Studio's build is the release's gate: when its Mac app doesn't build, nothing is installed anywhere.
        # The iPhone app built in the same deploy.sh run is kept, and waits with the Apple TVs and TestFlight.
        self.link_ready()
        self.configure("hub", testflight=True, appletv=True)
        made = self.env.deploy
        self.mac_builds = True

        def deploy(env, opts):
            if "testflight" in opts["parts"]:
                return [("testflight", "ok", opts["expect"], "Uploaded build %d." % env.counts[opts["expect"]])]
            if "mac" in opts["parts"] and not self.mac_builds:
                rows = made(env, dict(opts, parts=[p for p in opts["parts"] if p not in ("mac", "share")]))
                return [("mac", "failed", opts["expect"], "the Mac app didn't build or verify (log x); /Applications/"
                                                          "Woodruff Family.app wasn't touched"),
                        ("share", "skipped", opts["expect"], "not shared: the Mac app wasn't installed and running "
                                                             "here")] + rows
            return made(env, opts)
        self.env.deploy = deploy
        self.env.release = OLD
        self.run_once()                        # everything on the release before
        deploys, uploads = len(self.env.deploys), len(self.env.gh_uploads)
        self.env.release = NEW
        self.mac_builds = False
        mark = len(self.env.calls)
        doc = self.run_once(10)
        self.assertEqual(self.env.deploys[deploys:], [self.hub_args()])
        self.assertTrue(os.path.isdir(os.path.join(self.builds, NEW, "Woodruff Family.app")))   # kept
        self.assertEqual([c for c in self.env.calls[mark:] if c["argv"][1:5] == ["devicectl", "device", "install", "app"]],
                         [])
        for udid in (P1, P2):
            phone = self.phone(doc, udid)
            self.assertEqual((phone["state"], phone["commit"], phone["detail"]),
                             ("pending", OLD, "Waiting for the Mac app to build."))
        self.assertEqual(len(self.env.gh_uploads), uploads)
        self.assertEqual((doc["link"]["commit"], doc["link"]["state"]), (OLD, "ok"))
        self.assertEqual((doc["testflight"]["commit"], doc["testflight"]["state"]), (OLD, "ok"))
        self.assertEqual([(tv["state"], tv["commit"]) for tv in doc["appletvs"]], [("pending", OLD), ("pending", OLD)])
        self.assertEqual(doc["mac"]["state"], "failed")
        # A passing error: at its next try it builds, and everything gets it, the iPhones from the copy kept before.
        self.mac_builds = True
        doc = self.run_once(25)
        self.assertEqual(self.env.deploys[deploys + 1:], [
            self.hub_args(iphone=False), self.tv_args(),
            self.deploy_args("--branch", "release", "--expect", NEW, "--xcode-signing", "testflight")])
        self.assertEqual([(self.phone(doc, udid)["state"], self.phone(doc, udid)["commit"]) for udid in (P1, P2)],
                         [("current", NEW), ("current", NEW)])
        self.assertEqual((doc["link"]["commit"], doc["link"]["state"]), (NEW, "ok"))
        self.assertEqual(len(self.env.gh_uploads), uploads + 3)
        self.assertEqual([(tv["state"], tv["commit"]) for tv in doc["appletvs"]], [("current", NEW), ("current", NEW)])
        self.assertEqual((doc["testflight"]["commit"], doc["testflight"]["state"]), (NEW, "ok"))

    def test_a_rollback_reaches_iphones_that_got_the_bad_build_from_testflight(self):
        # OLD (build 1200) is good and NEW (1234) bad. Both iPhones were away while the Mac Studio had NEW, and got it
        # from TestFlight. Rolled back to OLD with them home again: their records still named OLD, so OLD's iPhone app
        # wasn't built again (its kept copy went with NEW), and they kept the bad build.
        self.configure("hub")
        self.env.release = OLD
        doc = self.run_once()
        self.assertEqual([self.phone(doc, udid)["commit"] for udid in (P1, P2)], [OLD, OLD])
        self.env.release = NEW
        for device in self.env.devices:
            device["tunnel"] = "unavailable"
        doc = self.run_once(10)
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["unreachable", "unreachable"])
        self.env.phone_has.update({P1: 1234, P2: 1234})              # TestFlight
        self.env.release = OLD
        for device in self.env.devices:
            device["tunnel"] = "connected"
        doc = self.run_once(40)
        self.assertEqual(self.env.deploys[2:], [self.hub_args(OLD)])   # the iPhones' build again, with the Mac's
        self.assertEqual(self.env.phone_has, {P1: 1200, P2: 1200})
        for udid in (P1, P2):
            phone = self.phone(doc, udid)
            self.assertEqual((phone["state"], phone["commit"], phone["detail"]), ("current", OLD, "Up to date."))
        # Up to date then: nothing more is built.
        self.run_once(45)
        self.assertEqual(len(self.env.deploys), 3)

    def test_a_rollback_leaves_an_iphone_that_has_its_build(self):
        # One of them never got the bad build: it's asked which build it has, and left as it is.
        self.configure("hub")
        self.env.release = OLD
        self.run_once()
        self.env.release = NEW
        self.env.devices[0]["tunnel"] = self.env.devices[1]["tunnel"] = "unavailable"
        self.run_once(10)
        self.env.phone_has[P2] = 1234                                 # only Mia's got it, from TestFlight
        self.env.release = OLD
        self.env.devices[0]["tunnel"] = self.env.devices[1]["tunnel"] = "connected"
        mark = len(self.env.calls)
        doc = self.run_once(40)
        installs = [c["argv"][6] for c in self.env.calls[mark:] if c["argv"][1:5] == ["devicectl", "device", "install",
                                                                                       "app"]]
        self.assertEqual(installs, [P2])
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["current", "current"])
        self.assertIn("iPhone Blake’s iPhone: already has %s" % OLD[:12], self.log_text())

    # ------------------------------------------------------------------ the install link

    def link_ready(self):
        """A hub with GitHub's tool, whose deploy.sh keeps an iPhone app that says which build it is."""
        self.configure("hub")
        self.env.gh = "/opt/homebrew/bin/gh"

        def deploy(env, opts):
            rows = all_ok(env, opts)
            if opts["keep"]:
                with open(os.path.join(opts["keep"], "Woodruff Family.app", "Info.plist"), "wb") as handle:
                    plistlib.dump({"CFBundleIdentifier": "com.blakew316.woodruff", "CFBundleVersion": "1234",
                                   "CFBundleShortVersionString": "1.0"}, handle)
            return rows
        self.env.deploy = deploy

    def gh_calls(self):
        return [c["argv"][2] for c in self.env.calls if c["argv"][0] == self.env.gh]

    def test_install_link_published(self):
        self.link_ready()
        self.env.gh_view = 1                      # its GitHub release isn't there yet: made first
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(doc["link"], {"commit": NEW, "state": "ok", "detail": "Published."})
        # The app first, then what points at it, and last the note that says a newer build is there.
        self.assertEqual([name for name, _ in self.env.gh_uploads],
                         ["WoodruffFamily.ipa", "manifest.plist", "latest.json"])
        # The .ipa is the kept app under Payload and nothing else.
        with zipfile.ZipFile(io.BytesIO(self.env.gh_uploads[0][1])) as archive:
            self.assertEqual(sorted(archive.namelist()), ["Payload/Woodruff Family.app/",
                                                          "Payload/Woodruff Family.app/Info.plist"])
        self.assertEqual(self.gh_calls(), ["view", "create", "upload", "upload", "upload"])
        item = plistlib.loads(self.env.gh_uploads[1][1])["items"][0]
        self.assertEqual(item["assets"], [{
            "kind": "software-package",
            "url": "https://github.com/Blakew316/Woodrufffamily/releases/download/install-link/WoodruffFamily.ipa"}])
        self.assertEqual(item["metadata"], {"bundle-identifier": "com.blakew316.woodruff", "bundle-version": "1.0",
                                            "kind": "software", "title": "Woodruff Family"})
        latest = json.loads(self.env.gh_uploads[2][1].decode("utf-8"))
        self.assertEqual((latest["build"], latest["commit"], latest["subject"]), (1234, NEW, "Pictures load once"))
        self.assertEqual(latest["manifest"],
                         "https://github.com/Blakew316/Woodrufffamily/releases/download/install-link/manifest.plist")
        self.assertRegex(latest["published"], STAMP)
        self.assertIn("install link: published", self.log_text())
        self.assertIn("  Link:       ok", "\n".join(updater.describe(doc)))
        # Published once for a release: not again at the next check.
        self.run_once(5)
        self.assertEqual(len(self.env.gh_uploads), 3)

    def test_install_link_release_already_there(self):
        self.link_ready()
        self.run_once()
        self.assertEqual(self.gh_calls(), ["view", "upload", "upload", "upload"])

    def test_install_link_failure_doesnt_stop_the_update(self):
        self.link_ready()
        self.env.gh_fail["WoodruffFamily.ipa"] = (1, "HTTP 502: Bad Gateway")
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertEqual(self.phone(doc, P1)["state"], "current")
        self.assertEqual(doc["link"]["state"], "failed")
        self.assertIn("Couldn't upload WoodruffFamily.ipa: HTTP 502", doc["link"]["detail"])
        self.assertIn("Next try at", doc["link"]["detail"])
        self.assertEqual(self.env.gh_uploads, [])
        self.assertIn("install link: failed", self.log_text())
        # Tried again once it's due, and published then.
        self.env.gh_fail = {}
        doc = self.run_once(120)
        self.assertEqual(doc["link"]["state"], "ok")
        self.assertEqual(len(self.env.gh_uploads), 3)

    def test_no_install_link_without_githubs_tool_or_when_turned_off(self):
        self.configure("hub")                     # no GitHub tool on this Mac
        doc = self.run_once()
        self.assertNotIn("link", doc)
        self.assertEqual(self.gh_calls(), [])
        self.assertNotIn("  Link:", "\n".join(updater.describe(doc)))

    def test_install_link_turned_off_in_config(self):
        self.link_ready()
        config = os.path.join(self.support, "config.json")
        with open(config) as handle:
            kept = json.load(handle)
        kept["install_link"] = False
        updater.write_json(config, kept)
        doc = self.run_once()
        self.assertNotIn("link", doc)
        self.assertEqual(self.gh_calls(), [])

    def test_battery_postpones_hub_builds(self):
        self.configure("hub")
        self.env.battery = "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1234)\t22%; discharging; 1:02 remaining present: true\n"
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [])
        self.assertEqual(doc["mac"]["state"], "postponed")
        self.assertIn("battery", doc["mac"]["detail"])
        self.env.battery = "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1234)\t23%; charging; present: true\n"
        self.run_once(5)
        self.assertEqual(self.env.deploys, [self.hub_args()])


# ------------------------------------------------------------------------------------ a film on an iPhone


class IPhoneFilms(UpdaterTest):
    """An install closes Woodruff on an iPhone. The hub keeps the iPhone app it builds (deploy.sh installs it nowhere)
    and installs it itself: not while a film is open in Woodruff's player there, when that can be read off the iPhone
    (the app's note, as on the Apple TVs). When it can't be read, it's installed as before: nothing holds an iPhone
    for good."""

    WAITING = "A film is playing. It installs once the film is over."

    def setUp(self):
        super().setUp()
        self.configure("hub")

    def installs(self):
        return [c["argv"][6] for c in self.env.calls if c["argv"][1:5] == ["devicectl", "device", "install", "app"]]

    def asked(self, udid):
        return len([c for c in self.env.calls if c["argv"][1:5] == ["devicectl", "device", "copy", "from"]
                    and c["argv"][6] == udid])

    def test_kept_by_deploy_sh_and_installed_by_the_updater(self):
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args()])      # deploy.sh's options as they were
        call = self.deploy_calls()[0]
        self.assertEqual(call["env"]["WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY"], "1")
        # Each iPhone is asked which build it has and for Woodruff's settings (each written to a temporary file), then
        # given the kept copy.
        kept = os.path.join(self.builds, NEW, "Woodruff Family.app")

        def ask(udid):
            return ["xcrun", "devicectl", "device", "info", "apps", "--device", udid, "--bundle-id",
                    "com.blakew316.woodruff", "--json-output"]

        def copy(udid):
            return ["xcrun", "devicectl", "device", "copy", "from", "--device", udid, "--domain-type", "appDataContainer",
                    "--domain-identifier", "com.blakew316.woodruff", "--source",
                    "Library/Preferences/com.blakew316.woodruff.plist", "--destination"]

        def install(udid):
            return ["xcrun", "devicectl", "device", "install", "app", "--device", udid, "--timeout", "240", kept]
        self.assertEqual([c["argv"][:-1] if c["argv"][-2] in ("--json-output", "--destination") else c["argv"]
                          for c in self.env.calls if c["argv"][0] == "xcrun"],
                         [ask(P1), copy(P1), install(P1), ask(P2), copy(P2), install(P2)])
        for udid in (P1, P2):
            self.assertEqual((self.phone(doc, udid)["state"], self.phone(doc, udid)["commit"]), ("current", NEW))

    def test_a_film_open_waits_then_installs_once_its_closed(self):
        self.env.phone_film(P1, 20)
        doc = self.run_once()
        p1 = self.phone(doc, P1)
        self.assertEqual((p1["state"], p1["detail"], p1["next_try"]), ("waiting", self.WAITING, self.at(4)))
        self.assertIsNone(p1["commit"])
        self.assertEqual(self.phone(doc, P2)["state"], "current")   # the other iPhone isn't held up by it
        self.assertEqual(self.installs(), [P2])
        self.assertIn("iPhone Blake’s iPhone: a film is playing; asked again at %s" % self.at(4), self.log_text())
        status, out, _ = self.main("status")
        self.assertIn("Blake’s iPhone: waiting. " + self.WAITING, out)
        # Still open five minutes on (paused, say: the app renews its note every ten seconds while it's open).
        self.env.clock = T0 + timedelta(minutes=5)
        self.env.phone_film(P1, 7)
        doc = self.run_once(5)
        self.assertEqual(self.phone(doc, P1)["state"], "waiting")
        self.assertEqual(self.installs(), [P2])
        # Closed (the app removes its note): installed at the next check, without building again.
        self.env.phone_settings.pop(P1)
        doc = self.run_once(10)
        self.assertEqual((self.phone(doc, P1)["state"], self.phone(doc, P1)["commit"]), ("current", NEW))
        self.assertEqual(self.installs(), [P2, P1])
        self.assertEqual(len(self.env.deploys), 1)

    def test_settings_that_cant_be_read_install_as_before(self):
        # A TestFlight build's settings can't be read from the Mac (nor an older build's, nor an iPhone's that doesn't
        # answer): installed as it always was, after a few tries, film or not.
        self.env.phone_film(P1, 5)
        self.env.phone_copy[P1] = (1, "ERROR: The file couldn’t be opened because you don’t have permission to view "
                                      "it. (com.apple.dt.CoreDeviceError error 3)")
        doc = self.run_once()
        self.assertEqual(self.asked(P1), 3)
        self.assertEqual(self.env.slept, [2, 2])
        self.assertEqual(self.phone(doc, P1)["state"], "current")
        self.assertEqual(self.installs(), [P1, P2])
        self.assertIn("iPhone Blake’s iPhone: couldn't ask it whether a film is playing: ERROR: The file couldn’t be "
                      "opened", self.log_text())
        self.assertIn("installed as before", self.log_text())

    def test_settings_that_dont_come_in_time_install_as_before_at_once(self):
        self.env.phone_copy[P1] = (124, "")
        doc = self.run_once()
        self.assertEqual(self.asked(P1), 1)                  # not tried again: it would only time out again
        self.assertEqual(self.env.slept, [])
        self.assertEqual(self.phone(doc, P1)["state"], "current")

    def test_a_copy_that_fails_once_still_sees_the_film(self):
        self.env.phone_copy[P1] = [(1, "ERROR: The specified file could not be transferred.")]
        self.env.phone_film(P1, 5)
        doc = self.run_once()
        self.assertEqual(self.asked(P1), 2)
        self.assertEqual(self.phone(doc, P1)["state"], "waiting")

    def test_an_old_note_or_one_that_cant_age_doesnt_hold_it(self):
        # Older than the Apple TVs' minute and a half: the app was put away or ended with a film open, and isn't
        # renewing it. Stamped over ten minutes ahead of this Mac's clock: it would never age.
        self.env.phone_film(P1, 91)
        self.env.phone_film(P2, -11 * 60)
        doc = self.run_once()
        self.assertEqual(self.installs(), [P1, P2])
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["current", "current"])

    def test_a_note_a_little_ahead_counts(self):
        self.env.phone_film(P1, -60)                         # the iPhone's clock a minute ahead of this Mac's
        doc = self.run_once()
        self.assertEqual(self.phone(doc, P1)["state"], "waiting")

    def test_check_now_doesnt_interrupt_a_film(self):
        self.env.phone_film(P1, 20)
        self.run_once()
        self.env.clock = T0 + timedelta(minutes=1)
        self.env.phone_film(P1, 5)
        self.press(1)
        doc = self.run_once(1)
        self.assertEqual(self.asked(P1), 2)                  # asked again at once, its wait skipped
        self.assertEqual(self.phone(doc, P1)["state"], "waiting")
        self.assertEqual(self.installs(), [P2])

    def test_an_iphone_build_by_itself_is_installed_in_the_same_check(self):
        self.env.install_mac(NEW)                            # (the Mac app already has the release)
        self.env.phone_film(P2, 5)
        doc = self.run_once()
        self.assertEqual(self.env.deploys[-1], self.deploy_args(
            "--branch", "release", "--expect", NEW, "--xcode-signing", "iphone", "--keep-iphone",
            os.path.join(self.builds, NEW), "--no-launch"))
        call = self.deploy_calls()[-1]
        self.assertEqual(call["env"]["WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY"], "1")
        self.assertEqual(self.phone(doc, P1)["state"], "current")
        self.assertEqual(self.phone(doc, P2)["state"], "waiting")

    def test_a_deploy_sh_from_before_installs_them_itself(self):
        # A rollback to a deploy.sh from before WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY: it installs on each iPhone itself, as
        # it always did (films or not), and they're up to date from what it says.
        self.env.deploy = lambda env, opts: all_ok(env, dict(opts, env={}))
        self.env.phone_film(P1, 5)
        doc = self.run_once()
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["current", "current"])
        self.assertEqual((self.asked(P1), self.installs()), (0, []))


class IPhoneBuilds(UpdaterTest):
    """An iPhone already on the release's build (from TestFlight, say) keeps it: installing the Mac Studio's over it
    would move it to the other push service, and its alerts would stop until Woodruff is next opened there. Each iPhone
    is asked which build it has first; one that can't say is installed as before."""

    def setUp(self):
        super().setUp()
        self.configure("hub")

    def installs(self):
        return [c["argv"][6] for c in self.env.calls if c["argv"][1:5] == ["devicectl", "device", "install", "app"]]

    def asked(self, what, udid):
        return len([c for c in self.env.calls if c["argv"][1:4] == ["devicectl", "device", what] and c["argv"][6] == udid])

    def test_one_already_on_the_releases_build_isnt_installed_again(self):
        self.env.phone_has[P1] = 1234                        # the release's build, from TestFlight
        doc = self.run_once()
        p1 = self.phone(doc, P1)
        self.assertEqual((p1["state"], p1["commit"], p1["detail"]), ("current", NEW, "Up to date."))
        self.assertEqual(self.installs(), [P2])
        self.assertEqual(self.asked("copy", P1), 0)          # nothing to install, so no film to ask about
        self.assertIn("iPhone Blake’s iPhone: already has %s" % NEW[:12], self.log_text())
        calls = len(self.env.calls)
        self.run_once(5)
        self.assertEqual(self.env.names(calls), ["git", "pgrep"])

    def test_one_on_another_build_or_without_the_app_is_installed(self):
        self.env.phone_has[P1] = 1240                        # newer: the release was rolled back
        self.env.phone_has[P2] = None                        # not there at all
        doc = self.run_once()
        self.assertEqual(self.installs(), [P1, P2])
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["current", "current"])

    def test_one_that_cant_say_which_build_it_has_is_installed_as_before(self):
        self.env.phone_apps[P1] = (1, "ERROR: The operation couldn’t be completed. (com.apple.dt.CoreDeviceError 1.)")
        self.env.phone_apps[P2] = (124, "")
        doc = self.run_once()
        self.assertEqual(self.installs(), [P1, P2])
        self.assertEqual([self.phone(doc, udid)["state"] for udid in (P1, P2)], ["current", "current"])
        log = self.log_text()
        self.assertIn("iPhone Blake’s iPhone: couldn't ask it which build it has: ERROR: The operation couldn’t be "
                      "completed. (com.apple.dt.CoreDeviceError 1.); installed as before", log)
        self.assertIn("iPhone Mia's iPhone: asking it which build it has timed out; installed as before", log)


# ------------------------------------------------------------------------------- the hub's app kept open


class HubAppOpen(UpdaterTest):
    """The hub's Woodruff Family sends the camera alerts: closed (a crash, an update that didn't start it, someone
    quitting it), it's opened again at the end of a check or at a quick look, once an earlier one at least 50 seconds
    before found it closed too, and never while a deploy.sh runs."""

    def setUp(self):
        super().setUp()
        self.configure("hub")
        self.run_once()                     # the release is installed here, and the app runs

    def looks(self, since):
        return [c["argv"] for c in self.env.calls[since:] if c["argv"][0] == "pgrep"]

    def test_running_is_left_as_it_is(self):
        mark = len(self.env.calls)
        self.run_once(5)
        self.assertEqual(self.looks(mark), [["pgrep", "-U", "501", "-x", "Woodruff Family"]])
        self.assertEqual(self.env.mac_opens, [])
        self.assertIsNone(self.state()["app_closed_since"])

    def test_opened_again_once_found_closed_50_seconds_apart(self):
        # (It was four minutes, and only full checks looked: five to ten minutes without the family's camera alerts.)
        self.assertEqual(updater.CLOSED_GRACE, 50)
        self.assertLess(updater.CLOSED_GRACE, updater.QUICK_LOOK_SECONDS)   # the look after the one that found it
        self.env.mac_running = False        # quit, or it crashed, after the first check
        mark = len(self.env.calls)
        self.run_once(5)
        self.assertEqual(self.looks(mark), [["pgrep", "-U", "501", "-x", "Woodruff Family"],
                                            ["pgrep", "-U", "501", "-f", "deploy\\.sh"]])
        self.assertEqual(self.env.mac_opens, [])            # someone may have quit it just now
        self.assertEqual(self.state()["app_closed_since"], self.at(5))
        self.assertIn("Mac: Woodruff Family isn't running; it's opened again at a look from %s if it still isn't"
                      % updater.clock(T0 + timedelta(minutes=5, seconds=50)), self.log_text())
        self.run_once(5.5)                  # (half a minute on: still not)
        self.assertEqual(self.env.mac_opens, [])
        self.run_once(6)
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=6)])
        self.assertTrue(self.env.mac_running)
        self.assertIsNone(self.state()["app_closed_since"])
        self.assertIn("Mac: Woodruff Family wasn't running (found closed at %s, and still now), so it was opened again"
                      % updater.clock(T0 + timedelta(minutes=5)), self.log_text())
        self.run_once(15)
        self.assertEqual(len(self.env.mac_opens), 1)

    def test_opened_by_someone_in_between_starts_the_wait_again(self):
        self.env.mac_running = False
        self.run_once(5)
        self.env.mac_running = True         # opened again by hand
        self.run_once(10)
        self.assertIsNone(self.state()["app_closed_since"])
        self.env.mac_running = False        # and quit again
        self.run_once(15)
        self.assertEqual(self.env.mac_opens, [])
        self.run_once(20)
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=20)])

    def test_never_while_a_deploy_runs(self):
        # deploy.sh by hand, replacing the app: it quits it on purpose, and opens it itself.
        self.env.mac_running = False
        self.env.deploy_running = True
        for minute in (5, 10, 15):
            self.run_once(minute)
        self.assertEqual(self.env.mac_opens, [])
        self.assertIn("Mac: Woodruff Family isn't running, but a deploy.sh is: left to it", self.log_text())
        # It ended without opening it: the wait starts then.
        self.env.deploy_running = False
        self.run_once(20)
        self.assertEqual(self.env.mac_opens, [])
        self.run_once(25)
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=25)])

    def test_an_update_that_didnt_start_it(self):
        def didnt_start(env, opts):
            rows = all_ok(env, opts)
            env.mac_running = False
            return [r if r[0] != "mac" else ("mac", "installed", r[2], "installed, but it didn't start, signed by ABCD")
                    for r in rows]
        self.env.deploy = didnt_start
        self.env.release = NEWER
        self.run_once(5)
        self.assertEqual(self.state()["app_closed_since"], self.at(5))
        self.run_once(10)
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=10)])

    def test_also_when_the_release_cant_be_looked_for(self):
        self.env.mac_running = False
        self.env.ls_remote = (128, "fatal: unable to access 'https://github.com/': Could not resolve host")
        self.run_once(5)
        doc = self.run_once(10)
        self.assertIn("Could not resolve host", doc["last_error"])
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=10)])

    def test_not_when_it_cant_be_told(self):
        self.env.mac_running = False
        self.env.pgrep_status = 2
        for minute in (5, 10, 15):
            self.run_once(minute)
        self.assertEqual(self.env.mac_opens, [])
        self.assertIsNone(self.state()["app_closed_since"])

    def test_one_that_doesnt_open_is_tried_again_after_another_wait(self):
        self.env.mac_running = False
        self.env.open_status = 1
        self.run_once(5)
        self.run_once(10)
        self.assertEqual(len(self.env.mac_opens), 1)
        self.assertIn("Mac: Woodruff Family isn't running, and couldn't be opened again: The application "
                      "/Applications/Woodruff Family.app cannot be opened for an unexpected reason, error=-10810",
                      self.log_text())
        self.run_once(15)
        self.assertEqual(len(self.env.mac_opens), 1)
        self.env.open_status = 0
        self.run_once(20)
        self.assertEqual(len(self.env.mac_opens), 2)
        self.assertTrue(self.env.mac_running)

    def test_nothing_without_the_app_or_on_a_follower(self):
        shutil.rmtree(self.env.app)
        self.env.mac_running = False
        self.env.ls_remote = (2, "")        # (no release: nothing installs it meanwhile)
        mark = len(self.env.calls)
        for minute in (5, 10):
            self.run_once(minute)
        self.assertEqual(self.looks(mark), [])
        self.configure("follower")
        self.env.ls_remote = None
        self.env.install_mac(NEW)
        mark = len(self.env.calls)
        for minute in (15, 20, 25):
            self.run_once(minute)
        self.assertEqual(self.looks(mark), [])
        self.assertEqual(self.env.mac_opens, [])


# ------------------------------------------------------------------------------------------ the Apple TVs


class AppleTVs(UpdaterTest):
    """The hub keeps the Apple TVs paired with it on the release: the app is built once (deploy.sh tv, kept), then
    installed on each Apple TV over the network, never while a film is on screen there."""

    def setUp(self):
        super().setUp()
        self.configure("hub", appletv=True)
        self.tv_builds = os.path.join(self.support, "tv-builds")
        self.kept_app = os.path.join(self.tv_builds, NEW, "Woodruff Family.app")

    def tv_installs(self):
        return [c["argv"] for c in self.env.calls if c["argv"][:5] == ["xcrun", "devicectl", "device", "install", "app"]
                and c["argv"][6] in (TV1, TV2)]

    def asked(self, what, udid):
        """How many times that Apple TV was asked for its build ("info") or its settings ("copy")."""
        return len([c for c in self.env.calls if c["argv"][:4] == ["xcrun", "devicectl", "device", what]
                    and c["argv"][6] == udid])

    def test_built_once_and_installed_on_each_apple_tv(self):
        # What CoreDevice keeps on this Mac of the apps it installs (to send only the changes) is left alone: macOS
        # guards that folder, and nothing here may wait for a permission nobody is there to give.
        deltas = os.path.join(self.env.home, "Library", "Containers", "com.apple.CoreDevice.CoreDeviceService", "Data",
                              "Library", "Caches", "AppInstallationBinaryDeltas", "com.blakew316.woodruff.tv")
        os.makedirs(os.path.join(deltas, "22785a11", "Stashed"))
        doc = self.run_once()
        # The Mac and the iPhones first, then the Apple TV app: built with Xcode's signing, kept, installed nowhere.
        self.assertEqual(self.env.deploys, [self.hub_args(), self.tv_args()])
        self.assertEqual(self.tv_installs(), [
            ["xcrun", "devicectl", "device", "install", "app", "--device", TV1, "--timeout", "240", self.kept_app],
            ["xcrun", "devicectl", "device", "install", "app", "--device", TV2, "--timeout", "240", self.kept_app]])
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])
        for udid, name in ((TV1, "Living Room"), (TV2, "Extra Apple TV")):
            tv = self.tv(doc, udid)
            self.assertEqual((tv["name"], tv["state"], tv["commit"], tv["detail"]), (name, "current", NEW, "Up to date."))
            self.assertEqual(tv["updated_at"], self.at(0))
            self.assertIsNone(tv["next_try"])
        self.assertTrue(os.path.isdir(os.path.join(deltas, "22785a11", "Stashed")))
        # Never opened on the Apple TV afterwards (one that's asleep stays asleep).
        self.assertFalse([c for c in self.env.calls if "launch" in c["argv"]])
        log = self.log_text()
        self.assertIn("Apple TV Living Room: installing the kept build of %s" % NEW[:12], log)
        self.assertIn("Apple TV Extra Apple TV: installed %s" % NEW[:12], log)
        # Nothing more at the next check: everything is on the release.
        calls = len(self.env.calls)
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 2)
        self.assertEqual(self.env.names(calls), ["git", "pgrep"])
        self.assertIn("up to date: %s, build 1234" % NEW[:12], self.log_text())

    def test_woodruff_on_screen_is_opened_again_after_the_update(self):
        # Installing closes the app. Living Room had Woodruff on screen ten seconds ago: it's opened again there.
        # The other Apple TV has no such note (asleep, or on another app): nothing is opened on it.
        self.env.on_screen(TV1, 10)
        doc = self.run_once()
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])
        self.assertEqual(self.env.tv_launches, [TV1])
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.tv(doc, TV2)["state"], "current")
        log = self.log_text()
        self.assertIn("Apple TV Living Room: Woodruff was on screen, so it was opened again", log)
        self.assertNotIn("Apple TV Extra Apple TV: Woodruff was on screen", log)

    def test_woodruff_put_away_a_while_ago_is_not_opened(self):
        # A note that hasn't been renewed for two minutes: Woodruff isn't the app on screen any more.
        self.env.on_screen(TV1, 120)
        self.run_once()
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])
        self.assertEqual(self.env.tv_launches, [])

    def test_an_app_that_cant_be_opened_again_is_still_up_to_date(self):
        self.env.on_screen(TV1, 5)
        self.env.tv_launch[TV1] = (1, "ERROR: The application failed to launch. (com.apple.dt.CoreDeviceError error 10002.)\n")
        doc = self.run_once()
        self.assertEqual(self.env.tv_launches, [TV1])
        tv = self.tv(doc, TV1)
        self.assertEqual((tv["state"], tv["commit"]), ("current", NEW))
        self.assertIn("Apple TV Living Room: Woodruff was on screen, but couldn't be opened again", self.log_text())

    def test_a_first_install_opens_nothing(self):
        # Never installed there: there was no Woodruff on screen to open again, whatever is read.
        self.env.tv_has[TV1] = None
        self.env.on_screen(TV1, 5)
        self.run_once()
        self.assertEqual(self.env.tv_launches, [])

    def test_left_alone_while_a_film_is_playing(self):
        self.env.film(TV1, 20)
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "waiting")
        self.assertEqual(tv["detail"], "A film is playing. It installs once the film is over.")
        self.assertEqual(tv["next_try"], self.at(4))
        self.assertIsNone(tv["commit"])
        # The other Apple TV isn't held up by it.
        self.assertEqual(self.tv(doc, TV2)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        self.assertIn("Apple TV Living Room: a film is playing", self.log_text())
        # Still playing five minutes on (the app renews its note every ten seconds): still left alone.
        self.env.clock = T0 + timedelta(minutes=5)
        self.env.film(TV1, 4)
        doc = self.run_once(5)
        self.assertEqual(self.tv(doc, TV1)["state"], "waiting")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        # The film was closed (the app removes its note): installed at the next check, without building again.
        self.env.tv_settings.pop(TV1)
        doc = self.run_once(10)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234), (TV1, 1234)])
        self.assertEqual(len(self.env.deploys), 2)

    def test_check_now_doesnt_interrupt_a_film(self):
        self.env.film(TV1, 20)
        self.run_once()
        open(os.path.join(self.support, "check-now"), "w").close()
        self.env.clock = T0 + timedelta(minutes=1)
        self.env.film(TV1, 5)
        os.utime(os.path.join(self.support, "check-now"), (self.env.clock.timestamp(), self.env.clock.timestamp()))
        doc = self.run_once(1)
        # Asked again at once (its wait is skipped), and still left alone.
        self.assertEqual(self.asked("copy", TV1), 2)
        self.assertEqual(self.tv(doc, TV1)["state"], "waiting")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    def test_a_film_being_opened_counts(self):
        self.env.film(TV1, 2, stage="opening")
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "waiting")

    def test_a_film_left_open_in_an_app_put_away_doesnt_hold_it(self):
        # (The note stays in the settings when the app is put away with a film open, but is no longer renewed.)
        self.env.film(TV1, 2259)
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])

    def test_one_already_on_the_build_is_left_as_it_is(self):
        self.env.tv_has[TV1] = 1234   # installed by hand
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.tv(doc, TV1)["commit"], NEW)
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        self.assertEqual(self.asked("copy", TV1), 0)
        self.assertIn("Apple TV Living Room: already has %s" % NEW[:12], self.log_text())

    def test_one_without_the_app_gets_it(self):
        self.env.tv_has[TV1] = None
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])
        self.assertEqual(self.asked("copy", TV1), 0)   # no app there, so no film to ask about

    def test_one_that_cant_be_reached_is_tried_every_ten_minutes(self):
        self.env.tv_apps[TV1] = (1, "ERROR: The device is unavailable. (com.apple.dt.CoreDeviceError error 1.)")
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "unreachable")
        self.assertEqual(tv["next_try"], self.at(10))
        self.assertEqual(tv["detail"], "Not reachable from this Mac. Next try at %s." % updater.clock(T0 + timedelta(minutes=10)))
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        self.run_once(5)   # not due yet: not even asked
        self.assertEqual(self.asked("info", TV1), 1)
        self.env.tv_apps.clear()
        doc = self.run_once(10)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(len(self.env.deploys), 2)

    def test_one_that_doesnt_answer_in_time(self):
        self.env.tv_apps[TV1] = (124, "")
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    TRANSFER = "ERROR: The specified file could not be transferred. (com.apple.dt.CoreDeviceError error 7000 (0x1B58))"

    def test_not_installed_when_it_cant_tell_whether_a_film_is_playing(self):
        self.env.tv_copy[TV1] = (1, self.TRANSFER)
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        # Tried three times, two seconds apart; its settings file is there, so a film may be on: left alone, and
        # asked again at the next check (not a failure to wait longer and longer after).
        self.assertEqual(self.asked("copy", TV1), 3)
        self.assertEqual(self.env.slept, [2, 2])
        self.assertEqual(tv["state"], "unreachable")
        self.assertIn("Couldn't tell whether a film is playing there. Next try at ", tv["detail"])
        self.assertEqual(tv["next_try"], updater.iso(T0 + timedelta(seconds=4) + timedelta(minutes=4)))
        self.assertIsNone(tv["commit"])
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        self.assertIn("Apple TV Living Room: couldn't ask it whether a film is playing: ERROR: The specified file could "
                      "not be transferred.", self.log_text())
        # Still the same at the next check, and the one after: the wait doesn't grow.
        doc = self.run_once(5)
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        doc = self.run_once(10)
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])
        self.env.tv_copy.clear()
        doc = self.run_once(15)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(len(self.env.deploys), 2)

    def test_a_copy_that_fails_once_is_tried_again_at_once(self):
        self.env.tv_copy[TV1] = [(1, self.TRANSFER)]
        doc = self.run_once()
        self.assertEqual(self.asked("copy", TV1), 2)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])

    def test_a_copy_that_works_the_second_time_still_sees_the_film(self):
        self.env.tv_copy[TV1] = [(1, self.TRANSFER)]
        self.env.film(TV1, 5)
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "waiting")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    def test_an_apple_tv_where_the_app_was_never_opened_has_no_film(self):
        # No settings file to copy at all: nothing can be playing in an app that never ran.
        self.env.tv_copy[TV1] = (1, self.TRANSFER)
        self.env.tv_files[TV1] = False
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])

    def test_not_installed_when_its_folder_cant_be_listed_either(self):
        self.env.tv_copy[TV1] = (1, self.TRANSFER)
        self.env.tv_files[TV1] = (1, "ERROR: The operation couldn't be completed.")
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    def test_cant_tell_because_it_cant_be_reached(self):
        self.env.tv_copy[TV1] = (1, "ERROR: The device is unavailable. (com.apple.dt.CoreDeviceError error 1.)")
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "unreachable")
        self.assertIn("Not reachable from this Mac.", tv["detail"])
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    def test_settings_that_cant_be_read_mean_no_install(self):
        real = self.env.run

        def run(argv, timeout, cwd=None, env=None, output=None):
            if argv[1:5] == ["devicectl", "device", "copy", "from"] and argv[6] == TV1:
                self.env.calls.append({"argv": list(argv), "timeout": timeout, "cwd": cwd, "env": {}, "output": output})
                with open(argv[14], "w") as handle:
                    handle.write("not a settings file")
                return 0, "File received from Device\n", ""
            return real(argv, timeout, cwd=cwd, env=env, output=output)
        self.env.run = run
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertIn("Couldn't tell whether a film is playing there.", self.tv(doc, TV1)["detail"])
        self.assertIn("couldn't read its settings to see whether a film is playing", self.log_text())
        self.assertEqual(self.env.tv_installs, [(TV2, 1234)])

    def test_the_settings_copy_is_removed(self):
        seen = []
        real = self.env.run

        def run(argv, timeout, cwd=None, env=None, output=None):
            if argv[1:5] == ["devicectl", "device", "copy", "from"]:
                seen.append(argv[14])
            return real(argv, timeout, cwd=cwd, env=env, output=output)
        self.env.run = run
        self.run_once()
        self.assertEqual(len(seen), 4)   # the two Apple TVs' settings, and the two iPhones'
        for path in seen:
            self.assertFalse(os.path.exists(os.path.dirname(path)), path)

    def test_install_failure_backs_off(self):
        self.env.install[TV1] = (1, "ERROR: The application could not be installed: the signature is not valid")
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "failed")
        self.assertIn("The install failed: ERROR: The application could not be installed", tv["detail"])
        self.assertEqual(tv["next_try"], self.at(15))
        self.assertEqual(self.tv(doc, TV2)["state"], "current")
        self.env.install.clear()
        self.run_once(10)
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])   # not due yet
        doc = self.run_once(15)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234), (TV1, 1234)])

    def test_up_to_date_only_once_the_apple_tv_says_so(self):
        real = self.env.run

        def run(argv, timeout, cwd=None, env=None, output=None):
            status, out, err = real(argv, timeout, cwd=cwd, env=env, output=output)
            if argv[1:5] == ["devicectl", "device", "install", "app"] and argv[6] == TV1:
                self.env.tv_has[TV1] = 1200   # devicectl says installed, the Apple TV still has the old build
            return status, out, err
        self.env.run = run
        doc = self.run_once()
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "failed")
        self.assertIn("Devicectl installed it, but the Apple TV says it has build 1200", tv["detail"])
        self.assertIsNone(tv["commit"])
        self.assertEqual(self.tv(doc, TV2)["state"], "current")

    def test_installed_when_it_cant_be_asked_afterwards(self):
        real = self.env.run

        def run(argv, timeout, cwd=None, env=None, output=None):
            status, out, err = real(argv, timeout, cwd=cwd, env=env, output=output)
            if argv[1:5] == ["devicectl", "device", "install", "app"] and argv[6] == TV1:
                self.env.tv_apps[TV1] = (1, "ERROR: The device is unavailable.")
            return status, out, err
        self.env.run = run
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_install_that_times_out_is_unreachable(self):
        self.env.install[TV1] = (124, "")
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertEqual(self.tv(doc, TV1)["next_try"], self.at(10))

    def test_no_apple_tv_paired(self):
        self.env.tvs = []
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args()])   # nothing is built for no Apple TV
        self.assertEqual(doc["appletvs"], [])
        self.assertIsNone(doc["last_error"])
        self.assertEqual(self.state()["tv_build"]["state"], "skipped")
        # Looked for again hours later, not at every check; meanwhile the hub is up to date.
        calls = len(self.env.calls)
        self.run_once(60)
        self.assertEqual(self.env.names(calls), ["git", "pgrep"])
        self.assertIn("up to date: %s" % NEW[:12], self.log_text())
        self.env.tvs = [{"udid": TV1, "name": "Living Room", "pairing": "paired", "tunnel": "disconnected"}]
        doc = self.run_once(6 * 60)
        self.assertEqual(self.env.deploys[-1], self.tv_args())
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_the_apple_tvs_cant_be_listed(self):
        self.env.tvs_status = 1
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args()])
        self.assertEqual(doc["last_error"], "couldn't list the Apple TVs: devicectl failed")
        self.env.tvs_status = 0
        doc = self.run_once(5)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_build_failure_backs_off_and_shows_on_each_apple_tv(self):
        def failing(env, opts):
            if "tv" in opts["parts"]:
                return [("tv-build", "failed", opts["expect"], "the Apple TV app didn't build: error: no such module")]
            return all_ok(env, opts)
        self.env.deploy = failing
        doc = self.run_once()
        self.assertEqual(self.state()["tv_build"]["state"], "failed")
        for udid in (TV1, TV2):
            tv = self.tv(doc, udid)
            self.assertEqual(tv["state"], "failed")
            self.assertIn("The Apple TV build failed: The Apple TV app didn't build: error: no such module.", tv["detail"])
            self.assertEqual(tv["next_try"], self.at(15))
        self.assertEqual(self.env.tv_installs, [])
        self.run_once(10)
        self.assertEqual(len(self.env.deploys), 2)   # not built again before its wait is over
        self.env.deploy = all_ok
        doc = self.run_once(15)
        self.assertEqual(self.env.deploys[-1], self.tv_args())
        self.assertEqual(self.tv(doc, TV2)["state"], "current")

    def test_check_now_builds_a_failed_build_again_at_once(self):
        def failing(env, opts):
            if "tv" in opts["parts"]:
                return [("tv-build", "failed", opts["expect"], "the Apple TV app didn't build: error: no such module")]
            return all_ok(env, opts)
        self.env.deploy = failing
        self.run_once()
        self.env.deploy = all_ok
        self.press(5)
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys[-1], self.tv_args())
        self.assertEqual(len(self.env.deploys), 3)
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_deploy_that_stops_without_a_result(self):
        def silent(env, opts):
            return [] if "tv" in opts["parts"] else all_ok(env, opts)
        self.env.deploy = silent
        self.env.deploy_status = 1
        doc = self.run_once()
        self.assertEqual(self.state()["tv_build"]["state"], "failed")
        self.assertIn("eploy.sh stopped (exit 1) without saying how it went", self.tv(doc, TV1)["detail"])

    def test_one_the_profile_doesnt_list(self):
        def partly(env, opts):
            if "tv" in opts["parts"]:
                env.keep_tv(opts["keep_tv"], opts["expect"], devices=[env.tvs[0]])
                return [("tv", "skipped", TV2, "Extra Apple TV: not installed, Xcode's profile doesn't list it"),
                        ("tv-build", "ok", opts["expect"], "signed by Xcode, kept")]
            return all_ok(env, opts)
        self.env.deploy = partly
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "current")
        tv = self.tv(doc, TV2)
        self.assertEqual((tv["state"], tv["detail"]), ("failed", "Not installed, Xcode's profile doesn't list it."))
        self.assertIsNone(tv["next_try"])
        self.assertEqual(self.env.tv_installs, [(TV1, 1234)])
        # It isn't tried again for this release, and doesn't keep the hub from being up to date.
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 2)

    def test_not_built_until_the_mac_app_built_here(self):
        def mac_fails(env, opts):
            if "mac" in opts["parts"]:
                return [("mac", "failed", opts["expect"], "the Mac app didn't build"),
                        ("share", "failed", opts["expect"], "nothing to share")]
            return all_ok(env, opts)
        self.env.deploy = mac_fails
        doc = self.run_once()
        self.assertEqual(len(self.env.deploys), 1)
        self.assertEqual(doc["appletvs"], [])
        self.assertEqual(self.env.tv_installs, [])

    def test_built_but_not_installed_here_still_goes_to_the_apple_tvs_and_testflight(self):
        # The Mac app built and verified, but couldn't replace the one running here (it wouldn't quit, or the copy
        # failed): the release compiles, so the Apple TVs and TestFlight get it, while the Mac's own install waits out
        # its next try.
        self.configure("hub", testflight=True, appletv=True)

        def not_installed(env, opts):
            commit = opts["expect"]
            if "mac" in opts["parts"]:
                rows = [r for r in all_ok(env, dict(opts, parts=[p for p in opts["parts"] if p not in ("mac", "share")]))]
                return rows + [("mac-build", "ok", commit, "built and verified"),
                               ("mac", "failed", commit, "Woodruff Family didn't quit when asked, so it wasn't replaced"),
                               ("share", "skipped", commit, "not shared: the Mac app wasn't installed and running here")]
            if "testflight" in opts["parts"]:
                return [("testflight", "ok", commit, "Uploaded build 1234.")]
            return all_ok(env, opts)
        self.env.deploy = not_installed
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "failed")
        self.assertEqual(self.state()["mac"]["built_commit"], NEW)
        self.assertEqual(self.env.deploys[1:], [
            self.tv_args(), self.deploy_args("--branch", "release", "--expect", NEW, "--xcode-signing", "testflight")])
        self.assertEqual(self.env.tv_installs, [(TV1, 1234), (TV2, 1234)])
        self.assertEqual(doc["testflight"]["state"], "ok")

    def test_an_older_deploy_sh_that_says_nothing_of_the_build_waits_for_the_install(self):
        # A deploy.sh from before mac-build (a rollback) says only that the install failed: as before, nothing goes to
        # the Apple TVs until the Mac app is installed here.
        def older(env, opts):
            if "mac" in opts["parts"]:
                return [("mac", "failed", opts["expect"], "Woodruff Family didn't quit when asked, so it wasn't replaced")]
            return all_ok(env, opts)
        self.env.deploy = older
        self.run_once()
        self.assertIsNone(self.state()["mac"]["built_commit"])
        self.assertEqual(len(self.env.deploys), 1)
        self.assertEqual(self.env.tv_installs, [])

    def test_kept_build_whose_profile_expired_is_built_again(self):
        self.run_once()
        self.env.keep_tv(os.path.join(self.tv_builds, NEW), NEW, expires="2026-11-04T11:00:00Z")
        state = self.state()
        state["appletvs"][0].update(commit=OLD, state="pending")
        updater.write_json(os.path.join(self.support, "state.json"), state)
        self.run_once(5)
        self.assertEqual(self.env.deploys[-1], self.tv_args())
        self.assertEqual(len(self.env.deploys), 3)

    def test_a_new_release_is_built_again_and_the_old_build_removed(self):
        self.run_once()
        self.assertTrue(os.path.isdir(os.path.join(self.tv_builds, NEW)))
        self.env.release = NEWER
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys[-1], self.tv_args(NEWER))
        self.assertEqual(self.env.tv_installs[-2:], [(TV1, 1240), (TV2, 1240)])
        self.assertEqual(self.tv(doc, TV1)["commit"], NEWER)
        self.assertFalse(os.path.exists(os.path.join(self.tv_builds, NEW)))
        self.assertTrue(os.path.isdir(os.path.join(self.tv_builds, NEWER)))
        self.assertIn("removed the kept Apple TV build %s" % NEW[:12], self.log_text())

    def test_a_new_release_while_one_waits_for_a_film(self):
        self.env.film(TV1, 20)
        self.run_once()
        self.env.release = NEWER
        self.env.clock = T0 + timedelta(minutes=5)
        self.env.film(TV1, 3)
        doc = self.run_once(5)
        tv = self.tv(doc, TV1)
        self.assertEqual(tv["state"], "waiting")
        self.assertEqual(self.env.tv_installs, [(TV2, 1234), (TV2, 1240)])
        self.env.tv_settings.clear()
        doc = self.run_once(10)
        self.assertEqual(self.env.tv_installs[-1], (TV1, 1240))   # straight to the newest
        self.assertEqual(self.tv(doc, TV1)["commit"], NEWER)

    def test_one_no_longer_paired_is_forgotten_at_the_next_build(self):
        self.run_once()
        self.env.tvs = [self.env.tvs[0]]
        self.env.release = NEWER
        doc = self.run_once(5)
        self.assertEqual([tv["udid"] for tv in doc["appletvs"]], [TV1])

    def test_one_unpaired_between_the_build_and_the_install(self):
        def unpair(env, opts):
            rows = all_ok(env, opts)
            if "tv" in opts["parts"]:
                env.tvs[1]["pairing"] = "unpaired"
            return rows
        self.env.deploy = unpair
        doc = self.run_once()
        tv = self.tv(doc, TV2)
        self.assertEqual((tv["state"], tv["detail"]), ("pending", "Not paired with this Mac."))
        self.assertEqual(self.env.tv_installs, [(TV1, 1234)])

    def test_tunnel_unavailable(self):
        self.env.tvs[0]["tunnel"] = "unavailable"
        doc = self.run_once()
        self.assertEqual(self.tv(doc, TV1)["state"], "unreachable")
        self.assertEqual(self.asked("info", TV1), 0)

    def test_off_in_config(self):
        self.configure("hub", appletv=False)
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args()])
        self.assertEqual(doc["appletvs"], [])

    def test_on_unless_config_says_otherwise(self):
        config = updater.read_json(os.path.join(self.support, "config.json"))
        del config["appletv"]   # as on a Mac Studio set up before the Apple TVs were kept current
        updater.write_json(os.path.join(self.support, "config.json"), config)
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.hub_args(), self.tv_args()])
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_a_follower_has_no_apple_tvs(self):
        self.configure("follower", appletv=True)
        doc = self.run_once()
        self.assertEqual(doc["appletvs"], [])
        self.assertFalse([d for d in self.env.deploys if "tv" in d])

    def test_state_from_before_the_apple_tvs(self):
        self.configure("hub", appletv=False)
        self.run_once()
        state = self.state()
        del state["appletvs"], state["tv_build"]   # state.json as an older updater.py left it
        updater.write_json(os.path.join(self.support, "state.json"), state)
        self.configure("hub", appletv=True)
        doc = self.run_once(5)
        self.assertEqual(self.env.deploys[-1], self.tv_args())
        self.assertEqual(self.tv(doc, TV1)["state"], "current")

    def test_status_shows_the_apple_tvs(self):
        self.env.film(TV1, 20)
        self.run_once()
        status, out, _ = self.main("status")
        self.assertEqual(status, 0)
        self.assertIn("  Apple TVs:  Living Room: waiting. A film is playing. It installs once the film is over.", out)
        self.assertIn("              Extra Apple TV: current. Up to date.", out)


# -------------------------------------------------------------------------------------------- the followers


class Follower(UpdaterTest):
    def waiting(self, env, opts):
        assert opts["parts"] == ["mac-shared"], opts
        return [("mac-shared", "waiting", opts["expect"], "no complete build of %s is in iCloud Drive yet"
                 % opts["expect"][:12])]

    def shared_args(self, commit=NEW):
        return self.deploy_args("--branch", "release", "--expect", commit, "mac-shared", "--wait", "0")

    def build_args(self, commit=NEW):
        return self.deploy_args("--branch", "release", "--expect", commit, "mac", "share")

    def test_installs_the_shared_build(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.shared_args()])
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEW))
        self.assertEqual(doc["iphones"], [])
        self.assertEqual(doc["share"], {"commit": None, "state": None, "detail": ""})
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)

    def test_waiting_then_builds_after_30_minutes_with_fallback(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)
        self.env.deploy = self.waiting
        for minute in (0, 5, 10, 29):
            doc = self.run_once(minute)
            self.assertEqual(doc["mac"]["state"], "waiting")
            self.assertEqual(doc["mac"]["detail"], "Waiting for build 1234 to arrive in iCloud Drive.")
        self.assertEqual(self.env.deploys, [self.shared_args()] * 4)

        def waiting_then_build(env, opts):
            if opts["parts"] == ["mac-shared"]:
                return self.waiting(env, opts)
            return all_ok(env, opts)
        self.env.deploy = waiting_then_build
        doc = self.run_once(30)
        self.assertEqual(self.env.deploys[-2:], [self.shared_args(), self.build_args()])
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEW))
        self.run_once(35)
        self.assertEqual(len(self.env.deploys), 6)

    def test_without_fallback_keeps_waiting(self):
        self.configure("follower", fallback=False)
        self.env.install_mac(OLD)
        self.env.deploy = self.waiting
        for minute in (0, 31, 120, 600):
            doc = self.run_once(minute)
            self.assertEqual(doc["mac"]["state"], "waiting")
        self.assertEqual(self.env.deploys, [self.shared_args()] * 4)

    def test_unusable_shared_build(self):
        self.configure("follower", fallback=False)
        self.env.install_mac(OLD)
        why = ("the shared build is signed by 'Apple Development: Someone (X)' but the installed app by "
               "'Apple Development: Blake (Y)', and installing it would sign this Mac out of the TVs")
        self.env.deploy = lambda env, opts: [("mac-shared", "failed", opts["expect"], why)]
        doc = self.run_once()
        self.assertEqual(doc["mac"]["state"], "failed")
        self.assertTrue(doc["mac"]["detail"].startswith("The shared build is signed by"), doc["mac"]["detail"])
        self.assertTrue(doc["mac"]["detail"].endswith("Next try at %s." % updater.clock(T0 + timedelta(minutes=15))))
        self.run_once(10)
        self.assertEqual(len(self.env.deploys), 1)
        self.run_once(15)
        self.assertEqual(len(self.env.deploys), 2)

    def test_unusable_shared_build_with_fallback_builds_here_at_once(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)

        def unusable_then_build(env, opts):
            if opts["parts"] == ["mac-shared"]:
                return [("mac-shared", "failed", opts["expect"], "The shared build can't be used: it was signed for "
                                                                 "team ZZZZZZZZZZ, not D8D94SXAG6")]
            return all_ok(env, opts)
        self.env.deploy = unusable_then_build
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.shared_args(), self.build_args()])
        self.assertEqual(doc["mac"]["state"], "current")

    def test_failed_build_here_backs_off(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)

        def nothing_works(env, opts):
            if opts["parts"] == ["mac-shared"]:
                return self.waiting(env, opts)
            return [("mac", "failed", opts["expect"], "the Mac app didn't build or verify")]
        self.env.deploy = nothing_works
        self.run_once(0)
        doc = self.run_once(30)
        self.assertEqual(self.env.deploys[-1], self.build_args())
        self.assertEqual(doc["mac"]["state"], "failed")
        self.run_once(35)
        self.assertEqual(self.env.deploys[-1], self.shared_args())   # still looks for the shared build
        self.run_once(45)
        self.assertEqual(self.env.deploys[-1], self.build_args())
        builds = [d for d in self.env.deploys if d == self.build_args()]
        self.assertEqual(len(builds), 2)

    def test_check_now_looks_for_the_shared_build_again_at_once(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.env.deploy = lambda env, opts: [("mac-shared", "failed", opts["expect"], "couldn't unzip the shared build")]
        self.run_once()
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 1)      # its 15 minutes
        self.env.deploy = all_ok
        self.press(6)
        doc = self.run_once(6)
        self.assertEqual(self.env.deploys, [self.shared_args()] * 2)
        self.assertEqual(doc["mac"]["state"], "current")

    def test_check_now_builds_here_again_at_once_after_a_failed_build(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)

        def nothing_works(env, opts):
            if opts["parts"] == ["mac-shared"]:
                return self.waiting(env, opts)
            return [("mac", "failed", opts["expect"], "the Mac app didn't build or verify")]
        self.env.deploy = nothing_works
        self.run_once(0)
        self.run_once(30)       # no shared build within 30 minutes: built here, which fails (next try at 45)
        self.run_once(35)
        self.assertEqual(self.env.deploys[-1], self.shared_args())   # only looked for the shared build

        def builds(env, opts):
            return self.waiting(env, opts) if opts["parts"] == ["mac-shared"] else all_ok(env, opts)
        self.env.deploy = builds
        self.press(36)
        doc = self.run_once(36)
        self.assertEqual(self.env.deploys[-2:], [self.shared_args(), self.build_args()])
        self.assertEqual(doc["mac"]["state"], "current")

    def test_courtesy_postpones_for_at_most_6_checks_in_a_row(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.busy(idle_seconds=10)
        for minute in (0, 5, 10, 15, 20, 25):
            doc = self.run_once(minute)
            self.assertEqual(doc["mac"]["state"], "postponed")
            self.assertEqual(doc["mac"]["detail"], "Waiting until Woodruff Family isn't in use.")
        self.assertEqual(self.env.deploys, [])
        doc = self.run_once(30)   # still in use, but that was the 7th check in a row: no more waiting
        self.assertEqual(self.env.deploys, [self.shared_args()])
        call = self.deploy_calls()[0]
        self.assertNotIn("WOODRUFF_DEPLOY_IDLE_UNTIL", call["env"])
        self.assertNotIn("WOODRUFF_DEPLOY_IDLE_FOR", call["env"])
        self.assertEqual(doc["mac"]["state"], "current")

    def test_courtesy_counts_checks_not_time_asleep(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.busy(idle_seconds=10)
        self.run_once(0)
        doc = self.run_once(600)   # ten hours later (asleep in between): only its second check while in use
        self.assertEqual(doc["mac"]["state"], "postponed")
        self.assertEqual(self.env.deploys, [])

    def test_check_now_skips_the_courtesy_wait(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.busy(idle_seconds=10)
        request = updater.paths(self.env)["request"]
        os.makedirs(os.path.dirname(request), exist_ok=True)
        with open(request, "w"):
            pass
        os.utime(request, (T0.timestamp(), T0.timestamp()))
        doc = self.run_once(0)
        self.assertEqual(self.env.deploys, [self.shared_args()])
        call = self.deploy_calls()[0]
        self.assertNotIn("WOODRUFF_DEPLOY_IDLE_UNTIL", call["env"])
        self.assertNotIn("WOODRUFF_DEPLOY_IDLE_FOR", call["env"])
        self.assertEqual(doc["mac"]["state"], "current")
        self.assertFalse(os.path.exists(request))

    def test_idle_or_unknown_isnt_in_use(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.busy(idle_seconds=121)
        self.run_once()
        self.assertEqual(len(self.env.deploys), 1)
        self.env.install_mac(OLD)
        self.env.release = NEWER
        self.busy(idle_seconds=1)
        self.env.lsappinfo_status = 1    # lsappinfo can't tell: not in use
        self.run_once(5)
        self.assertEqual(len(self.env.deploys), 2)
        self.env.install_mac(OLD)
        self.env.release = NEW
        self.env.lsappinfo_status = 0
        self.env.front_bundle = "com.apple.Safari"
        self.run_once(10)
        self.assertEqual(len(self.env.deploys), 3)

    def test_battery_postpones_builds_but_not_shared_installs(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)
        self.env.battery = "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=99)\t12%; discharging;\n"
        self.env.deploy = self.waiting
        self.run_once(0)                                             # first sees the release
        doc = self.run_once(31)
        self.assertEqual(self.env.deploys, [self.shared_args()] * 2)   # looked for the shared build, didn't build
        self.assertEqual(doc["mac"]["state"], "postponed")
        self.assertIn("battery", doc["mac"]["detail"])
        self.env.deploy = all_ok                                     # the shared build arrives: installed on battery
        doc = self.run_once(36)
        self.assertEqual(self.env.deploys[-1], self.shared_args())
        self.assertEqual(doc["mac"]["state"], "current")

    def test_no_app_installed_at_all(self):
        self.configure("follower")
        doc = self.run_once()
        self.assertEqual(self.env.deploys, [self.shared_args()])
        self.assertEqual(doc["mac"]["commit"], NEW)

    def test_app_without_a_commit_uses_what_was_installed_last(self):
        self.configure("follower")
        self.env.install_mac(None)      # an app built before builds said their commit
        self.run_once()
        self.assertEqual(len(self.env.deploys), 1)
        self.env.deploy = lambda env, opts: (env.install_mac(None), [("mac-shared", "installed", NEW, "ok")])[1]
        self.env.release = NEWER
        doc = self.run_once(5)
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEWER))
        self.run_once(10)
        self.assertEqual(len(self.env.deploys), 2)


# ----------------------------------------------------------------------------------------- the quick looks


class QuickLooks(UpdaterTest):
    """After its check a run stays a few minutes, looking every minute for a new release, or for the shared build a
    follower waits for, or for Check for Updates Now (launchd starts no other run while it's alive)."""

    def setUp(self):
        super().setUp()
        self.during = {}                # quick look (1, 2, 3) -> what happens during it
        self.looks = 0
        real = self.env.sleep

        def sleep(seconds):
            real(seconds)
            if seconds == updater.QUICK_LOOK_SECONDS:
                self.looks += 1
                if self.looks in self.during:
                    self.during[self.looks]()
        self.env.sleep = sleep

    def shared_args(self, commit=NEW):
        return self.deploy_args("--branch", "release", "--expect", commit, "mac-shared", "--wait", "0")

    def press_now(self):
        request = self.press(0)
        stamp = self.env.clock.timestamp()
        os.utime(request, (stamp, stamp))

    def looking(self, minutes, looks=3):
        """One run, from that many minutes on, with its quick looks."""
        self.env.quick_looks = looks
        try:
            return self.run_once(minutes)
        finally:
            self.env.quick_looks = 0

    def test_a_press_during_a_quick_look_checks_at_once(self):
        # Mac Studio 2's shared build failed to copy, so its next try is 15 minutes on. Pressed during the run that
        # started 5 minutes on, it did nothing for minutes: the run never looked at the press again, and judged it by
        # the time its check began, so one more than a minute later never counted.
        self.configure("follower")
        self.env.install_mac(OLD)
        self.env.deploy = lambda env, opts: [("mac-shared", "failed", opts["expect"], "copying the zip failed")]
        self.run_once()
        self.env.deploy = all_ok
        self.during[2] = self.press_now
        doc = self.looking(5)
        self.assertEqual(self.env.deploys, [self.shared_args()] * 2)
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEW))
        self.assertEqual(self.env.slept, [60, 60, 60])
        self.assertFalse(os.path.exists(updater.paths(self.env)["request"]))   # one press, one more try

    def test_a_press_the_check_answered_starts_no_other(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        self.env.deploy = lambda env, opts: [("mac-shared", "failed", opts["expect"], "copying the zip failed")]
        self.run_once()
        self.press(5)
        doc = self.looking(5)
        self.assertEqual(len(self.env.deploys), 2)        # the press's try, and no more
        self.assertEqual(doc["mac"]["state"], "failed")
        self.assertFalse(os.path.exists(updater.paths(self.env)["request"]))

    def test_a_new_release_seen_in_a_quick_look_is_installed_at_once(self):
        self.configure("follower")
        self.run_once()

        def released():
            self.env.release = NEWER
        self.during[1] = released
        doc = self.looking(5)
        self.assertEqual(self.env.deploys[-1], self.shared_args(NEWER))
        self.assertEqual((doc["mac"]["state"], doc["mac"]["commit"]), ("current", NEWER))

    def closes(self):
        self.env.mac_running = False

    def test_the_hubs_app_found_closed_at_a_quick_look_is_opened_at_the_next(self):
        # The hub's app sends the family's camera alerts. Closed, it was seen only at a full check and opened at the
        # one after: five to ten minutes without alerts, and what came meanwhile arrived late and silent.
        self.configure("hub")
        self.run_once()
        self.during[1] = self.closes
        self.looking(5)
        # Seen at the first look (6 minutes), left for that one (someone may have quit it just now), opened at the
        # second.
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=7)])
        self.assertTrue(self.env.mac_running)
        self.assertIsNone(self.state()["app_closed_since"])
        self.assertEqual(self.env.slept, [60, 60, 60])

    def test_one_found_closed_at_the_last_look_is_opened_by_the_next_check(self):
        self.configure("hub")
        self.run_once()
        self.during[3] = self.closes
        self.looking(5)
        self.assertEqual(self.env.mac_opens, [])
        self.assertEqual(self.state()["app_closed_since"], self.at(8))
        self.run_once(10)
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=10)])

    def test_a_running_app_costs_one_look_each_time_and_nothing_is_written(self):
        self.configure("hub")
        self.run_once()
        before = self.status()["updated_at"]
        mark = len(self.env.calls)
        self.looking(5)
        looks = [c["argv"] for c in self.env.calls[mark:] if c["argv"][0] == "pgrep"]
        self.assertEqual(looks, [["pgrep", "-U", "501", "-x", "Woodruff Family"]] * 4)   # the check's, and each look's
        self.assertEqual(self.status()["updated_at"], self.at(5))
        self.assertNotEqual(before, self.at(5))

    def test_a_look_that_cant_tell_stops_nothing(self):
        self.configure("hub")
        self.run_once()
        self.during[1] = self.closes
        real = self.env.run

        def run(argv, timeout, cwd=None, env=None, output=None):
            if argv[0] == "pgrep" and self.looks:
                raise OSError("pgrep: no such file")
            return real(argv, timeout, cwd=cwd, env=env, output=output)
        self.env.run = run
        self.looking(5)
        self.assertEqual(self.env.mac_opens, [])
        self.assertEqual(self.env.slept, [60, 60, 60])
        self.assertIn("Mac: couldn't see whether Woodruff Family is running: OSError: pgrep: no such file", self.log_text())
        # A follower's looks don't look at the app at all.
        self.configure("follower")
        mark = len(self.env.calls)
        self.env.run = real
        self.looking(15)
        self.assertEqual([c["argv"] for c in self.env.calls[mark:] if c["argv"][0] == "pgrep"], [])


# ------------------------------------------------------------------------------------------- status.json


class StatusFile(UpdaterTest):
    MAC_STATES = {"current", "updating", "waiting", "postponed", "failed"}
    PHONE_STATES = {"current", "pending", "unreachable", "failed", "waiting"}   # waiting: a film is open there
    TV_STATES = PHONE_STATES

    def check_time(self, value, nullable=True):
        if value is None and nullable:
            return
        self.assertIsInstance(value, str)
        self.assertRegex(value, STAMP)

    def check_sha(self, value):
        if value is not None:
            self.assertRegex(value, r"^[0-9a-f]{40}$")

    def check(self, doc):
        self.assertEqual(sorted(doc), sorted(["format", "updated_at", "role", "running", "release", "mac", "iphones",
                                              "appletvs", "share", "testflight", "last_check", "last_error"]))
        self.assertEqual(doc["format"], 1)
        self.check_time(doc["updated_at"], nullable=False)
        self.assertIn(doc["role"], ("hub", "follower"))
        self.assertIsInstance(doc["running"], bool)
        if doc["release"] is not None:
            self.assertEqual(sorted(doc["release"]), ["build", "commit", "seen_at", "subject"])
            self.check_sha(doc["release"]["commit"])
            self.assertIsInstance(doc["release"]["build"], int)
            self.assertIsInstance(doc["release"]["subject"], str)
            self.check_time(doc["release"]["seen_at"], nullable=False)
        mac = doc["mac"]
        self.assertEqual(sorted(mac), ["build", "commit", "detail", "state", "updated_at"])
        self.check_sha(mac["commit"])
        self.assertTrue(mac["build"] is None or isinstance(mac["build"], int))
        self.check_time(mac["updated_at"])
        self.assertIn(mac["state"], self.MAC_STATES)
        self.assertIsInstance(mac["detail"], str)
        self.assertIsInstance(doc["iphones"], list)
        for phone in doc["iphones"]:
            self.assertEqual(sorted(phone), ["commit", "detail", "name", "next_try", "state", "udid", "updated_at"])
            self.assertIsInstance(phone["udid"], str)
            self.assertIsInstance(phone["name"], str)
            self.check_sha(phone["commit"])
            self.check_time(phone["updated_at"])
            self.assertIn(phone["state"], self.PHONE_STATES)
            self.assertIsInstance(phone["detail"], str)
            self.check_time(phone["next_try"])
        self.assertIsInstance(doc["appletvs"], list)
        for tv in doc["appletvs"]:
            self.assertEqual(sorted(tv), ["commit", "detail", "name", "next_try", "state", "udid", "updated_at"])
            self.assertIsInstance(tv["udid"], str)
            self.assertIsInstance(tv["name"], str)
            self.check_sha(tv["commit"])
            self.check_time(tv["updated_at"])
            self.assertIn(tv["state"], self.TV_STATES)
            self.assertIsInstance(tv["detail"], str)
            self.assertNotIn("\n", tv["detail"])
            self.check_time(tv["next_try"])
        self.assertEqual(sorted(doc["share"]), ["commit", "detail", "state"])
        self.check_sha(doc["share"]["commit"])
        self.assertIn(doc["share"]["state"], ("ok", "failed", None))
        self.assertIsInstance(doc["share"]["detail"], str)
        self.assertEqual(sorted(doc["testflight"]), ["commit", "detail", "state"])
        self.check_sha(doc["testflight"]["commit"])
        self.assertIn(doc["testflight"]["state"], ("ok", "uploading", "skipped", "failed", None))
        self.assertIsInstance(doc["testflight"]["detail"], str)
        self.check_time(doc["last_check"], nullable=False)
        self.assertTrue(doc["last_error"] is None or isinstance(doc["last_error"], str))
        for text in [mac["detail"], doc["share"]["detail"]] + [p["detail"] for p in doc["iphones"]]:
            self.assertNotIn("\n", text)
            self.assertNotIn("\t", text)

    def test_matches_the_contract_in_every_situation(self):
        self.configure("hub")
        self.env.ls_remote = (2, "")
        self.check(self.run_once())
        self.env.ls_remote = None

        def mixed(env, opts):
            commit = opts["expect"]
            env.install_mac(commit)
            env.keep_iphone(opts["keep"], commit)
            return [("mac", "installed", commit, "installed and running"),
                    ("share", "failed", commit, "not shared:\tiCloud Drive is off"),
                    ("iphone-build", "ok", commit, "kept"),
                    ("iphone", "failed", P1, "Blake’s iPhone: the install failed: ERROR: device is locked"),
                    ("iphone", "installed", P2, "Mia's iPhone: installed")]
        self.env.deploy = mixed
        doc = self.run_once()
        self.check(doc)
        self.assertEqual(self.phone(doc, P1)["state"], "unreachable")
        self.assertEqual(doc["mac"]["updated_at"], self.at(0))
        self.assertEqual(doc["last_check"], self.at(0))
        self.assertEqual(doc["updated_at"], self.at(0))
        self.configure("follower")
        self.busy()
        self.env.release = NEWER
        self.check(self.run_once(5))

    def test_matches_the_contract_with_an_iphone_waiting_for_a_film(self):
        self.configure("hub")
        self.env.phone_film(P2, 10)
        doc = self.run_once()
        self.check(doc)
        self.assertEqual([p["state"] for p in doc["iphones"]], ["current", "waiting"])

    def test_matches_the_contract_with_apple_tvs(self):
        self.configure("hub", appletv=True)
        self.env.film(TV1, 10)
        self.env.tv_apps[TV2] = (1, "ERROR: The device is unavailable.")
        doc = self.run_once()
        self.check(doc)
        self.assertEqual([tv["state"] for tv in doc["appletvs"]], ["waiting", "unreachable"])
        self.env.tv_settings.clear()
        self.env.tv_apps.clear()
        self.env.install[TV2] = (1, "ERROR: The application could not be installed.")
        doc = self.run_once(10)
        self.check(doc)
        self.assertEqual([tv["state"] for tv in doc["appletvs"]], ["current", "failed"])

    def test_running_while_deploying(self):
        self.configure("hub")
        seen = {}

        def look(env, opts):
            seen.update(json.load(open(os.path.join(self.support, "status.json"))))
            return all_ok(env, opts)
        self.env.deploy = look
        doc = self.run_once()
        self.assertTrue(seen["running"])
        self.assertEqual(seen["mac"]["state"], "updating")
        self.assertEqual(seen["mac"]["detail"], "Building and installing build 1234.")
        self.assertFalse(doc["running"])

    def test_written_atomically(self):
        self.configure("hub")
        self.run_once()
        leftovers = [n for n in os.listdir(self.support) if n.endswith(".tmp")]
        self.assertEqual(leftovers, [])


# ---------------------------------------------------------------------------------------- logs and builds


class Logs(UpdaterTest):
    def test_one_line_per_decision_and_rotation(self):
        self.configure("hub")
        log = os.path.join(self.env.logs, "updater.log")
        os.makedirs(self.env.logs)
        with open(log, "w") as handle:
            handle.write("x" * (2 * 1024 * 1024 + 10) + "\n")
        self.run_once()
        self.assertTrue(os.path.getsize(log + ".1") > 2 * 1024 * 1024)
        with open(log) as handle:
            lines = handle.read().splitlines()
        self.assertTrue(lines)
        for line in lines:
            self.assertRegex(line, r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ \S")
        text = "\n".join(lines)
        self.assertIn("new release %s (build 1234): Pictures load once" % NEW[:12], text)
        self.assertIn("running deploy.sh --branch release --expect %s --xcode-signing mac share iphone" % NEW, text)

    def test_launchds_log_of_the_runs_is_kept_short_too(self):
        # What launchd keeps of each run's own output (a traceback at every run, when something keeps failing).
        self.configure("hub")
        launchd_log = os.path.join(self.env.logs, "updater-launchd.log")
        os.makedirs(self.env.logs)
        with open(launchd_log, "w") as handle:
            handle.write("Traceback (most recent call last):\n" * 70000)
        big = os.path.getsize(launchd_log)
        self.assertGreater(big, 2 * 1024 * 1024)
        self.run_once()
        self.assertEqual(os.path.getsize(launchd_log + ".1"), big)
        self.assertFalse(os.path.exists(launchd_log))   # launchd starts a new one with the next run
        with open(launchd_log, "w") as handle:
            handle.write("a line\n")
        self.run_once(5)
        self.assertEqual(os.path.getsize(launchd_log + ".1"), big)
        with open(launchd_log) as handle:
            self.assertEqual(handle.read(), "a line\n")

    def test_keeps_the_newest_ten_deploy_logs(self):
        self.configure("follower")
        self.env.install_mac(OLD)
        os.makedirs(self.env.logs)
        for n in range(12):
            path = os.path.join(self.env.logs, "deploy-20261101T0000%02dZ.log" % n)
            with open(path, "w") as handle:
                handle.write("old\n")
            os.utime(path, (1700000000 + n, 1700000000 + n))
        self.run_once()
        logs = sorted(n for n in os.listdir(self.env.logs) if n.startswith("deploy-"))
        self.assertEqual(len(logs), 10)
        self.assertIn("deploy-20261104T120000Z.log", logs)
        self.assertNotIn("deploy-20261101T000000Z.log", logs)
        self.assertNotIn("deploy-20261101T000002Z.log", logs)

    def test_two_deploys_in_one_second_get_two_logs(self):
        self.configure("follower", fallback=True)
        self.env.install_mac(OLD)
        self.env.deploy = lambda env, opts: ([("mac-shared", "waiting", NEW, "not yet")] if "mac-shared" in opts["parts"]
                                             else all_ok(env, opts))
        self.run_once(0)
        mark = len(self.env.calls)
        self.run_once(30)     # looks for the shared build, then builds: two deploy.sh runs in the same second
        outputs = [c["output"] for c in self.deploy_calls(mark)]
        self.assertEqual(len(outputs), 2)
        self.assertEqual(len(set(outputs)), 2)
        self.assertTrue(outputs[1].endswith("deploy-20261104T123000Z-2.log"), outputs)


# ---------------------------------------------------------------------------------------------- commands


class Commands(UpdaterTest):
    def test_install_writes_config_and_plist(self):
        status, out, err = self.main("install", "--role", "follower", "--build-fallback", "--interval", "600")
        self.assertEqual(status, 0, out + err)
        with open(os.path.join(self.support, "config.json")) as handle:
            config = json.load(handle)
        self.assertEqual(config, {"role": "follower", "build_fallback": True, "repo": self.env.repo,
                                  "remote": "https://github.com/Blakew316/Woodrufffamily.git", "branch": "release",
                                  "interval": 600})
        plist_path = os.path.join(self.env.home, "Library/LaunchAgents/com.woodruff.family.updater.plist")
        with open(plist_path, "rb") as handle:
            plist = plistlib.load(handle)
        launchd_log = os.path.join(self.env.home, "Library/Logs/Woodruff Family/updater-launchd.log")
        self.assertEqual(plist, {
            "Label": "com.woodruff.family.updater",
            "ProgramArguments": ["/usr/bin/python3", "-I", os.path.join(self.env.repo, "scripts", "updater.py"), "run"],
            "StartInterval": 600,
            "RunAtLoad": True,
            "StandardOutPath": launchd_log,
            "StandardErrorPath": launchd_log,
            "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                                     "LANG": "en_US.UTF-8"},
            "ProcessType": "Standard",
        })
        self.assertEqual([c["argv"] for c in self.env.calls if c["argv"][0] == "/bin/launchctl"], [
            ["/bin/launchctl", "bootout", "gui/501/com.woodruff.family.updater"],
            ["/bin/launchctl", "bootstrap", "gui/501", plist_path]])
        self.assertIn("Installed the Woodruff Family updater on this Mac.", out)
        self.assertIn("Role:     follower: installs the hub's shared build, or builds here", out)
        self.assertIn(self.env.repo, out)
        self.assertIn("every 10 minutes", out)
        self.assertIn(os.path.join(self.support, "status.json"), out)
        self.assertIn(os.path.join(self.env.logs, "updater.log"), out)
        self.assertIn("python3 scripts/updater.py uninstall", out)

    def test_install_defaults_and_hub(self):
        status, out, _ = self.main("install", "--role", "hub", "--build-fallback")
        self.assertEqual(status, 0)
        self.assertIn("--build-fallback is for a follower", out)
        with open(os.path.join(self.support, "config.json")) as handle:
            config = json.load(handle)
        self.assertEqual((config["role"], config["build_fallback"], config["interval"]), ("hub", False, 300))
        with open(os.path.join(self.env.agents, "com.woodruff.family.updater.plist"), "rb") as handle:
            self.assertEqual(plistlib.load(handle)["StartInterval"], 300)

    def test_installing_again_keeps_what_was_added_to_config_json(self):
        # The README turns the install link and TestFlight off in config.json: installing again (as the README's set-up
        # says) wrote it afresh, and the next release was published and uploaded again.
        self.assertEqual(self.main("install", "--role", "hub")[0], 0)
        config = os.path.join(self.support, "config.json")
        added = dict(updater.read_json(config), install_link=False, testflight=False, appletv=False)
        updater.write_json(config, added)
        status, out, _ = self.main("install", "--role", "follower", "--build-fallback", "--interval", "600")
        self.assertEqual(status, 0, out)
        self.assertEqual(updater.read_json(config), {
            "role": "follower", "build_fallback": True, "repo": self.env.repo,
            "remote": "https://github.com/Blakew316/Woodrufffamily.git", "branch": "release", "interval": 600,
            "install_link": False, "testflight": False, "appletv": False})
        # One that can't be read is written afresh.
        with open(config, "w") as handle:
            handle.write("{not json")
        self.assertEqual(self.main("install", "--role", "hub")[0], 0)
        self.assertEqual(sorted(updater.read_json(config)), ["branch", "build_fallback", "interval", "remote", "repo",
                                                             "role"])

    def test_install_retries_bootstrap_and_says_when_it_cant(self):
        self.env.launchctl_status = {"bootout": 3, "bootstrap": [5, 0]}
        status, out, _ = self.main("install", "--role", "hub")
        self.assertEqual(status, 0, out)
        self.assertEqual(self.env.slept, [2])
        self.env.launchctl_status = {"bootstrap": [5]}
        status, out, _ = self.main("install", "--role", "hub")
        self.assertEqual(status, 1)
        self.assertIn("launchctl couldn't start it", out)
        self.assertIn("starts at the next login", out)

    def test_install_refuses_off_macos_and_while_updating(self):
        self.env.platform = "linux"
        status, out, _ = self.main("install", "--role", "hub")
        self.assertEqual(status, 1)
        self.assertIn("run it on one of the family's Macs", out)
        self.assertEqual(self.env.calls, [])
        self.env.environ[updater.TESTING] = "1"
        self.assertEqual(self.main("install", "--role", "hub")[0], 0)
        self.env.platform = "darwin"
        fd = updater.take_lock(os.path.join(self.support, "updater.lock"))
        try:
            status, out, _ = self.main("install", "--role", "hub")
        finally:
            os.close(fd)
        self.assertEqual(status, 1)
        self.assertIn("An update is running right now", out)
        self.assertEqual(self.main("install", "--role", "hub", "--interval", "5")[0], 2)

    def test_uninstall(self):
        self.main("install", "--role", "hub")
        self.configure("hub")
        self.run_once()
        with open(os.path.join(self.env.logs, "updater-launchd.log.1"), "w") as handle:
            handle.write("an older run's output\n")
        plist = os.path.join(self.env.agents, "com.woodruff.family.updater.plist")
        status, out, _ = self.main("uninstall")
        self.assertEqual(status, 0)
        self.assertFalse(os.path.exists(plist))
        self.assertTrue(os.path.isdir(self.support))
        self.assertEqual(self.env.calls[-1]["argv"], ["/bin/launchctl", "bootout", "gui/501/com.woodruff.family.updater"])
        status, out, _ = self.main("uninstall", "--purge")
        self.assertEqual(status, 0)
        self.assertFalse(os.path.exists(self.support))
        self.assertFalse(os.path.exists(self.env.logs))
        self.assertTrue(os.path.isdir(os.path.dirname(self.support)))   # the app's own folder stays

    def test_now(self):
        status, out, _ = self.main("now")
        self.assertEqual(status, 0)
        self.assertEqual(self.env.calls[-1]["argv"], ["/bin/launchctl", "kickstart", "gui/501/com.woodruff.family.updater"])
        self.assertIn("Checking for an update now", out)
        self.env.launchctl_status = {"kickstart": 113, "print": 113}
        status, out, _ = self.main("now")
        self.assertEqual(status, 1)
        self.assertIn("isn't loaded on this Mac", out)
        self.assertNotIn("-k", [a for c in self.env.calls for a in c["argv"]])

    def test_status(self):
        status, out, _ = self.main("status")
        self.assertEqual(status, 1)
        self.assertIn("No status yet", out)
        self.configure("hub")
        self.env.install[P2] = (1, "ERROR: Timed out")   # Mia's iPhone is away
        self.run_once()
        status, out, _ = self.main("status")
        self.assertEqual(status, 0)
        self.assertIn("Woodruff Family updater (hub)", out)
        self.assertIn('Release:    build 1234 (%s) "Pictures load once"' % NEW[:7], out)
        self.assertIn("This Mac:   current, build 1234 (%s)" % NEW[:7], out)
        self.assertIn("Shared:     ok. Shared in iCloud Drive.", out)
        self.assertIn("Blake’s iPhone: current. Up to date.", out)
        self.assertIn("Mia's iPhone: unreachable. Not reachable from this Mac.", out)
        self.assertIn("Last error: none", out)
        self.assertIn("Agent:      loaded", out)
        self.assertIn("lines of %s" % os.path.join(self.env.logs, "updater.log"), out)
        self.assertIn("new release %s" % NEW[:12], out)
        status, out, _ = self.main("status", "--json")
        self.assertEqual(json.loads(out), self.status())

    def test_wait_idle(self):
        self.busy(idle_seconds=5)
        until = int((T0 + timedelta(minutes=1)).timestamp())
        status, out, _ = self.main("wait-idle", "--until", str(until))
        self.assertEqual(status, 0)
        self.assertEqual(self.env.slept, [15, 15, 15, 15])
        self.assertIn("waiting while someone is using Woodruff Family", out)
        self.env.slept = []
        self.env.front_bundle = "com.apple.finder"
        self.assertEqual(self.main("wait-idle", "--until", str(until + 600))[0], 0)
        self.assertEqual(self.env.slept, [])


# ------------------------------------------------------------------------------------------------- helpers


class AppleTVAnswers(unittest.TestCase):
    """What an Apple TV says through devicectl, read."""

    APPS = {"info": {"outcome": "success"}, "result": {"apps": [{
        "appClip": False, "builtByDeveloper": True, "bundleIdentifier": "com.blakew316.woodruff.tv",
        "bundleVersion": "596", "containerAccessible": True, "defaultApp": False, "hidden": False, "internalApp": False,
        "name": "Woodruff", "removable": True, "url": "file:///private/var/containers/Bundle/Application/AA331B2F/",
        "version": "1.0"}], "deviceIdentifier": "6D6A", "matchingBundleIdentifier": "com.blakew316.woodruff.tv"}}
    TABLE = ("Apps installed:\nName       Bundle Identifier           Version   Bundle Version\n"
             "Woodruff   com.blakew316.woodruff.tv   1.0       596\n")

    def test_build_from_the_json(self):
        self.assertEqual(updater.tv_app_build(self.APPS), (True, 596))

    def test_build_from_the_table_when_the_json_says_nothing(self):
        self.assertEqual(updater.tv_app_build(None, self.TABLE), (True, 596))
        self.assertEqual(updater.tv_app_build({"result": {}}, self.TABLE), (True, 596))

    def test_not_installed(self):
        self.assertEqual(updater.tv_app_build({"result": {"apps": []}}, "Apps installed:\n"), (False, None))
        other = {"result": {"apps": [{"bundleIdentifier": "com.apple.TVWatchList", "bundleVersion": "9"}]}}
        self.assertEqual(updater.tv_app_build(other), (False, None))

    def test_the_iphone_apps_build(self):
        phone = {"result": {"apps": [{"bundleIdentifier": "com.blakew316.woodruff", "bundleVersion": "783"}]}}
        self.assertEqual(updater.tv_app_build(phone, "", "com.blakew316.woodruff"), (True, 783))
        self.assertEqual(updater.tv_app_build(phone), (False, None))            # not the Apple TV app
        self.assertEqual(updater.tv_app_build(self.APPS, "", "com.blakew316.woodruff"), (False, None))
        table = "Woodruff   com.blakew316.woodruff   1.0       783\n"
        self.assertEqual(updater.tv_app_build(None, table, "com.blakew316.woodruff"), (True, 783))
        self.assertEqual(updater.tv_app_build(None, self.TABLE, "com.blakew316.woodruff"), (False, None))

    def test_a_build_that_isnt_a_number(self):
        doc = {"result": {"apps": [{"bundleIdentifier": "com.blakew316.woodruff.tv", "bundleVersion": "1.0b"}]}}
        self.assertEqual(updater.tv_app_build(doc), (True, None))
        self.assertEqual(updater.tv_app_build({"result": {"apps": [{"bundleIdentifier": "com.blakew316.woodruff.tv"}]}}),
                         (True, None))

    def note(self, seconds_ago, **more):
        note = {"title": "Avengers - Endgame", "stage": "playing", "detail": "", "build": "Build 596",
                "at": (T0 - timedelta(seconds=seconds_ago)).timestamp()}
        note.update(more)
        return {"playing.crumb": note, "atv.name": "Apple TV"}

    def test_app_on_screen(self):
        def open_note(seconds_ago):
            return {"open.crumb": {"build": "Build 655", "at": (T0 - timedelta(seconds=seconds_ago)).timestamp()}}
        self.assertTrue(updater.app_on_screen(open_note(0), T0))
        self.assertTrue(updater.app_on_screen(open_note(45), T0))
        self.assertTrue(updater.app_on_screen(open_note(-10), T0))     # the clocks a little apart
        self.assertFalse(updater.app_on_screen(open_note(61), T0))
        self.assertFalse(updater.app_on_screen(open_note(-120), T0))   # far ahead: not trusted
        self.assertFalse(updater.app_on_screen({}, T0))
        self.assertFalse(updater.app_on_screen(None, T0))
        self.assertFalse(updater.app_on_screen({"open.crumb": {"at": True}}, T0))
        self.assertFalse(updater.app_on_screen({"open.crumb": "yes"}, T0))
        self.assertFalse(updater.app_on_screen(self.note(0), T0))      # a film's note isn't this one

    def test_film_on_screen(self):
        self.assertTrue(updater.film_on_screen(self.note(0), T0))
        self.assertTrue(updater.film_on_screen(self.note(12), T0))
        self.assertTrue(updater.film_on_screen(self.note(89), T0))
        self.assertTrue(updater.film_on_screen(self.note(3, stage="opening"), T0))

    def test_film_left_open_in_an_app_put_away(self):
        self.assertFalse(updater.film_on_screen(self.note(90), T0))
        self.assertFalse(updater.film_on_screen(self.note(2259), T0))   # what an Apple TV really had

    def test_no_film(self):
        self.assertFalse(updater.film_on_screen({"atv.name": "Apple TV"}, T0))
        self.assertFalse(updater.film_on_screen({}, T0))
        self.assertFalse(updater.film_on_screen(None, T0))

    def test_a_note_from_a_clock_ahead_counts_as_on_screen(self):
        self.assertTrue(updater.film_on_screen(self.note(-400), T0))

    def test_an_iphones_note_that_couldnt_age_doesnt_count(self):
        ahead = updater.IPHONE_FILM_AHEAD
        self.assertTrue(updater.film_on_screen(self.note(-60), T0, ahead=ahead))
        self.assertTrue(updater.film_on_screen(self.note(-ahead), T0, ahead=ahead))
        self.assertFalse(updater.film_on_screen(self.note(-ahead - 1), T0, ahead=ahead))
        self.assertFalse(updater.film_on_screen(self.note(90), T0, ahead=ahead))
        self.assertTrue(updater.film_on_screen(self.note(89), T0, ahead=ahead))
        self.assertTrue(updater.film_on_screen(self.note(-ahead - 1), T0))   # an Apple TV's, as it was

    def test_a_note_without_a_time(self):
        self.assertFalse(updater.film_on_screen({"playing.crumb": {"title": "x"}}, T0))
        self.assertFalse(updater.film_on_screen({"playing.crumb": {"at": "soon"}}, T0))
        self.assertFalse(updater.film_on_screen({"playing.crumb": {"at": True}}, T0))
        self.assertFalse(updater.film_on_screen({"playing.crumb": "playing"}, T0))


class InstallLinkIpa(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="updater-ipa."))
        self.app = os.path.join(self.tmp, "Woodruff Family.app")
        os.makedirs(os.path.join(self.app, "PlugIns", "Widgets.appex"))
        os.makedirs(os.path.join(self.app, "Empty"))
        for name, text in (("Info.plist", "info"), ("Woodruff Family", "the program"), ("PlugIns/Widgets.appex/Info.plist", "w")):
            with open(os.path.join(self.app, name), "w") as handle:
                handle.write(text)
        os.chmod(os.path.join(self.app, "Woodruff Family"), 0o755)
        os.chmod(os.path.join(self.app, "Info.plist"), 0o644)
        os.symlink("Info.plist", os.path.join(self.app, "Link"))
        self.ipa = os.path.join(self.tmp, "app.ipa")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_the_ipa_is_the_app_and_nothing_else(self):
        updater.make_ipa(self.app, self.ipa)
        self.assertIsNone(updater.ipa_problem(self.ipa))
        with zipfile.ZipFile(self.ipa) as archive:
            self.assertIsNone(archive.testzip())
            infos = dict((i.filename, i) for i in archive.infolist())
            base = "Payload/Woodruff Family.app/"
            self.assertEqual(sorted(infos), sorted([
                base, base + "Empty/", base + "Info.plist", base + "Link", base + "PlugIns/",
                base + "PlugIns/Widgets.appex/", base + "PlugIns/Widgets.appex/Info.plist", base + "Woodruff Family"]))
            self.assertEqual(archive.read(base + "Woodruff Family"), b"the program")
            # The program stays a program, a link stays a link, and every entry says it's a Unix file.
            self.assertEqual(infos[base + "Woodruff Family"].external_attr >> 16, stat.S_IFREG | 0o755)
            self.assertEqual(infos[base + "Info.plist"].external_attr >> 16, stat.S_IFREG | 0o644)
            self.assertEqual(stat.S_IFMT(infos[base + "Link"].external_attr >> 16), stat.S_IFLNK)
            self.assertEqual(archive.read(base + "Link"), b"Info.plist")
            self.assertTrue(all(i.create_system == 3 for i in infos.values()))

    def test_a_macs_stray_files_are_refused(self):
        # What ditto and Archive Utility add: iOS unpacks them as files the app's signature doesn't cover.
        for stray in ("Payload/Woodruff Family.app/._Info.plist", "__MACOSX/Payload/._Woodruff Family.app"):
            with zipfile.ZipFile(self.ipa, "w") as archive:
                archive.writestr("Payload/Woodruff Family.app/Info.plist", "info")
                archive.writestr(stray, "x")
            self.assertIn("signature doesn't cover", updater.ipa_problem(self.ipa))

    def test_not_an_app(self):
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr("Woodruff Family.app/Info.plist", "info")
        self.assertIn("one app under Payload", updater.ipa_problem(self.ipa))
        with open(self.ipa, "w") as handle:
            handle.write("not a zip")
        self.assertIn("can't be read", updater.ipa_problem(self.ipa))


class Helpers(unittest.TestCase):
    def test_repo_slug(self):
        self.assertEqual(updater.repo_slug("https://github.com/Blakew316/Woodrufffamily.git\n"), "Blakew316/Woodrufffamily")
        self.assertEqual(updater.repo_slug("https://github.com/Blakew316/Woodrufffamily"), "Blakew316/Woodrufffamily")
        self.assertEqual(updater.repo_slug("git@github.com:Blakew316/Woodrufffamily.git"), "Blakew316/Woodrufffamily")
        self.assertIsNone(updater.repo_slug("https://example.com/a/b.git"))
        self.assertIsNone(updater.repo_slug(""))

    def test_parse_results(self):
        rows = updater.parse_results("mac\tinstalled\t%s\tinstalled and running\n\nnonsense\n"
                                     "iphone\tfailed\t%s\tMia's iPhone: the install failed: x\ty\n"
                                     "share\tok\t%s\n" % (NEW, P2, NEW))
        self.assertEqual(rows, [
            {"part": "mac", "status": "installed", "target": NEW, "detail": "installed and running"},
            {"part": "iphone", "status": "failed", "target": P2, "detail": "Mia's iPhone: the install failed: x\ty"},
            {"part": "share", "status": "ok", "target": NEW, "detail": ""}])

    def test_iphone_name_in_details(self):
        self.assertEqual(updater.name_in("Mia's iPhone: installed"), "Mia's iPhone")
        self.assertIsNone(updater.name_in("installed"))
        self.assertEqual(updater.without_name("Blake: Pro: the install failed: x", "Blake: Pro"),
                         "the install failed: x")
        self.assertEqual(updater.without_name("Mia's iPhone: installed", None), "installed")
        self.assertEqual(updater.without_name("installed", "Mia's iPhone"), "installed")

    def test_backoff_ladder(self):
        self.assertEqual([updater.backoff(n) for n in range(1, 9)],
                         [900, 1800, 3600, 7200, 14400, 28800, 28800, 28800])

    def test_battery(self):
        self.assertTrue(updater.battery_is_low("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t29%; discharging;"))
        self.assertFalse(updater.battery_is_low("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t30%; discharging;"))
        self.assertFalse(updater.battery_is_low("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t5%; charging;"))
        self.assertFalse(updater.battery_is_low("Now drawing from 'AC Power'\n"))   # a Mac Studio: no battery
        self.assertFalse(updater.battery_is_low(""))

    def test_courtesy_parsing(self):
        self.assertEqual(updater.front_asn('"LSDisplayName"="x"\nASN:0x0-0x1d01d:\n'), "ASN:0x0-0x1d01d:")
        self.assertIsNone(updater.front_asn(""))
        self.assertEqual(updater.bundle_id_in('"CFBundleIdentifier"="com.woodruff.family.mac"'), "com.woodruff.family.mac")
        self.assertIsNone(updater.bundle_id_in("[ NULL ]"))
        self.assertEqual(updater.hid_idle_seconds('  |   "HIDIdleTime" = 2500000000\n'), 2.5)
        self.assertIsNone(updater.hid_idle_seconds("nothing"))

    def test_real_env_runs_without_stdin_and_stops_at_the_timeout(self):
        env = updater.Env(home=tempfile.gettempdir())
        status, out, err = env.run([sys.executable, "-c", "import sys; print(repr(sys.stdin.read()))"], 30)
        self.assertEqual((status, out.strip()), (0, "''"))
        status, out, err = env.run([sys.executable, "-c", "import time; time.sleep(60)"], 1)
        self.assertEqual(status, 124)
        status, out, err = env.run(["/nonexistent/tool"], 5)
        self.assertEqual(status, 127)
        with tempfile.TemporaryDirectory() as folder:
            log = os.path.join(folder, "out.log")
            status, _, _ = env.run([sys.executable, "-c", "import sys; print('out'); print('err', file=sys.stderr)"],
                                   30, output=log)
            with open(log) as handle:
                self.assertEqual(sorted(handle.read().split()), ["err", "out"])

    def test_no_shell_anywhere(self):
        with open(os.path.join(SCRIPTS, "updater.py")) as handle:
            source = handle.read()
        self.assertNotIn("shell=True", source)
        self.assertNotIn("os.system(", source)
        self.assertNotIn("-allowProvisioningUpdates", source)   # only deploy.sh --xcode-signing, on the hub


# ------------------------------------------------------------------------------- the hub's app, open but stuck


class HubAppStuck(UpdaterTest):
    """The hub's Woodruff Family open but frozen sends no alert and serves no camera, and "is it running" said yes.
    It writes the time every 20 seconds from its main thread: one seen alive before that has written nothing for
    three minutes, at two looks about a minute apart, is quit and opened again."""

    def setUp(self):
        super().setUp()
        self.configure("hub")
        self.run_once()                     # the release is installed here, and the app runs

    def wrote(self, minutes, text=None):
        """The app's word that it's alive, last written that many minutes after the start."""
        path = updater.paths(self.env)["alive"]
        with open(path, "w") as handle:
            handle.write("%d 4242\n" % (T0 + timedelta(minutes=minutes)).timestamp() if text is None else text)

    def test_one_that_writes_is_left_alone(self):
        for minute in (5, 10, 15):
            self.wrote(minute - 0.2)
            self.run_once(minute)
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.env.mac_opens, [])
        self.assertTrue(self.state()["app_alive_seen"])
        self.assertIsNone(self.state()["app_stuck_since"])

    def test_one_that_stopped_writing_is_quit_and_opened_again(self):
        self.assertEqual(updater.STUCK_AFTER, 180)
        self.wrote(5)
        self.run_once(5)
        self.run_once(7)                    # two minutes without a word: not yet
        self.assertIsNone(self.state()["app_stuck_since"])
        self.run_once(9)                    # four: found so, and looked at once more before anything is done
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.state()["app_stuck_since"], self.at(9))
        self.assertIn("Mac: Woodruff Family is running but has written nothing since %s; it's quit and opened again "
                      "at a look from %s if it still hasn't"
                      % (updater.clock(T0 + timedelta(minutes=5)), updater.clock(T0 + timedelta(minutes=9, seconds=50))),
                      self.log_text())
        self.run_once(9.5)                  # (half a minute on: too soon)
        self.assertEqual(self.env.mac_kills, [])
        self.run_once(10)
        self.assertEqual(self.env.mac_kills, [("-TERM", "4242")])
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=10, seconds=3)])
        self.assertTrue(self.env.mac_running)
        self.assertIn("Mac: Woodruff Family was running but stuck (nothing written since %s), so it was quit and "
                      "opened again" % updater.clock(T0 + timedelta(minutes=5)), self.log_text())
        # The one opened is alive again: nothing more.
        self.wrote(10.5)
        self.run_once(11)
        self.run_once(16)
        self.assertEqual(len(self.env.mac_kills), 1)
        self.assertEqual(len(self.env.mac_opens), 1)

    def test_one_that_doesnt_quit_when_asked_is_stopped_outright(self):
        self.env.ignores_term = True
        self.wrote(5)
        self.run_once(5)
        self.run_once(9)
        self.run_once(10)
        self.assertEqual(self.env.mac_kills, [("-TERM", "4242"), ("-KILL", "4242")])
        self.assertEqual(self.env.mac_opens, [T0 + timedelta(minutes=10, seconds=4)])
        self.assertTrue(self.env.mac_running)

    def test_one_that_still_writes_nothing_after_is_not_quit_over_and_over(self):
        # (An app that can't write its word, though it runs: quit once, never again until it's seen alive.)
        self.wrote(5)
        self.run_once(5)
        self.run_once(9)
        self.run_once(10)
        for minute in (14, 15, 20, 21, 60, 61):
            self.run_once(minute)
        self.assertEqual(len(self.env.mac_kills), 1)
        self.assertEqual(len(self.env.mac_opens), 1)
        self.assertFalse(self.state()["app_alive_seen"])

    def test_one_never_seen_alive_is_left_alone(self):
        # A build from before the app wrote it: no file at all.
        for minute in (5, 9, 10):
            self.run_once(minute)
        # Or a file left from long ago, by an app that has never been seen writing.
        self.wrote(-600)
        for minute in (15, 19, 20):
            self.run_once(minute)
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.env.mac_opens, [])

    def test_a_rollback_to_a_build_that_never_writes_quits_nothing(self):
        # The release goes back to a build from before the app wrote its word. The newer app's last word, written as
        # deploy.sh quit it, is minutes old by the end of the deploy, and the older app (another process) writes
        # nothing: it was taken for stuck a minute on, and quit and opened again with nothing wrong.
        self.wrote(4.8)
        self.run_once(5)
        self.assertTrue(self.state()["app_alive_seen"])
        self.env.release = OLD

        def rolled_back(env, opts):
            if "mac" in opts["parts"]:
                self.wrote(6)                           # the newer app's last word (it says 4242)
                env.mac_pid = "5151"                    # the older build runs now, and never writes
                env.clock += timedelta(minutes=5)       # the iPhone build, and the rest of the deploy
            return all_ok(env, opts)
        self.env.deploy = rolled_back
        self.env.quick_looks = 3
        self.run_once(6)
        self.assertEqual(self.state()["mac"]["commit"], OLD)
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.env.mac_opens, [])
        self.assertEqual(self.env.slept, [60, 60, 60])      # each quick look looked, and none waited on a quit
        self.assertFalse(self.state()["app_alive_seen"])
        self.assertIsNone(self.state()["app_stuck_since"])

    def test_one_that_froze_just_after_an_update_is_still_quit_and_opened_again(self):
        # The new app writes its first word the moment it starts, and freezes in its start. That word is its own
        # (its process id), and minutes old by the end of the deploy: stuck, a minute on.
        self.wrote(4.8)
        self.run_once(5)
        self.env.release = NEWER

        def updated(env, opts):
            if "mac" in opts["parts"]:
                env.mac_pid = "5151"                    # the new build's process
                self.wrote(0, "%d 5151\n" % (T0 + timedelta(minutes=6)).timestamp())   # its first word, and its last
                env.clock += timedelta(minutes=5)       # the iPhone build, and the rest of the deploy
            return all_ok(env, opts)
        self.env.deploy = updated
        self.env.quick_looks = 3
        self.run_once(6)
        self.assertEqual(self.state()["mac"]["commit"], NEWER)
        self.assertEqual(self.env.mac_kills, [("-TERM", "5151")])
        self.assertEqual(len(self.env.mac_opens), 1)

    def test_what_it_wrote_that_cant_be_read_is_nothing_to_go_by(self):
        self.wrote(5)
        self.run_once(5)
        for text in ("", "soon\n", "1e999 4242\n"):
            self.wrote(0, text)
            self.run_once(9)
            self.run_once(10)
        self.assertEqual(self.env.mac_kills, [])

    def test_looks_far_apart_start_over(self):
        # The Mac slept between them: awake, the first look finds what was written before it slept.
        self.wrote(5)
        self.run_once(5)
        self.run_once(9)
        self.run_once(200)                  # hours on, just woken
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.state()["app_stuck_since"], self.at(200))
        self.wrote(200.2)                   # the app wrote again within 20 seconds
        self.run_once(201)
        self.assertEqual(self.env.mac_kills, [])
        self.assertIsNone(self.state()["app_stuck_since"])

    def test_a_mac_asleep_between_two_looks_gave_it_no_time_to_write(self):
        # Woken for a moment, twice, a minute apart: each look finds what was written before it slept.
        self.wrote(5)
        self.run_once(5)
        self.run_once(9)
        self.env.asleep += 55               # asleep for all but five seconds of the next minute
        self.run_once(10)
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.state()["app_stuck_since"], self.at(10))
        self.env.asleep += 58
        self.run_once(11)
        self.assertEqual(self.env.mac_kills, [])
        # Awake from here: a minute on and still nothing written, it's stuck.
        self.run_once(12)
        self.assertEqual(self.env.mac_kills, [("-TERM", "4242")])

    def test_a_mac_started_again_between_two_looks_starts_over(self):
        self.wrote(5)
        self.run_once(5)
        self.run_once(9)
        self.env.asleep += 9 * 60           # (its awake clock starts from nothing again)
        self.run_once(10)
        self.assertEqual(self.env.mac_kills, [])
        self.assertEqual(self.state()["app_stuck_since"], self.at(10))

    def test_never_while_a_deploy_runs(self):
        self.wrote(5)
        self.run_once(5)
        self.env.deploy_running = True      # a build keeps the Mac busy, and the app is replaced
        for minute in (9, 10, 11):
            self.run_once(minute)
        self.assertEqual(self.env.mac_kills, [])
        self.assertIsNone(self.state()["app_stuck_since"])
        self.env.deploy_running = False
        self.run_once(12)
        self.assertEqual(self.env.mac_kills, [])
        self.run_once(13)
        self.assertEqual(self.env.mac_kills, [("-TERM", "4242")])

    def test_only_on_the_hub(self):
        self.wrote(5)
        self.run_once(5)
        self.configure("follower")
        for minute in (9, 10, 11):
            self.run_once(minute)
        self.assertEqual(self.env.mac_kills, [])


if __name__ == "__main__":
    unittest.main()

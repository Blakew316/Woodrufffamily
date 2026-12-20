"""Runs scripts/deploy.sh with /bin/bash (macOS's bash 3.2 on CI) against stand-in tools, for its options and
--results lines on the way that ends before anything is built, for the iPhone build's and the TestFlight
archive's retries when Apple refuses an entitlement (a stand-in xcodebuild that refuses the one asked), and for the
Apple TV part from the build to the kept copy or the installs. Nothing real is built, signed or installed: every tool
it would call first in PATH is a stand-in in a temporary folder, and the checkout is a copy.

Run from the repository root: python3 -m unittest discover -s scripts/tests -p 'test_*.py'
"""

import glob
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.dirname(SCRIPTS)   # the checkout these tests are in
BASH = os.environ.get("WOODRUFF_TEST_BASH", "/bin/bash")   # macOS's is 3.2, like the family's Macs
HEAD = hashlib.sha1(b"checked out").hexdigest()
WANT = hashlib.sha1(b"asked for").hexdigest()

LOG = '_l=$(basename "$0"); for a in "$@"; do _l="$_l [$a]"; done; printf \'%s\\n\' "$_l" >>"$FAKE/calls.log"\n'

FAKES = {
    # Fetching a branch origin doesn't have fails like git does; with $FAKE/has-branch it works and HEAD is $HEAD.
    "git": LOG + r'''
case "$1" in
  config) exit 1 ;;
  fetch)
    case "$*" in
      *refs/heads/*) [ -f "$FAKE/has-branch" ] || { echo "fatal: couldn't find remote ref refs/heads/release" >&2; exit 128; } ;;
    esac
    exit 0 ;;
  checkout) exit 0 ;;
  rev-parse) echo "$HEAD" ;;
  rev-list) echo 412 ;;
  log) echo "abc1234 Weather on the Mac" ;;
  status) exit 0 ;;
  *) echo "unexpected git $*" >&2; exit 99 ;;
esac
''',
    "security": LOG + 'echo "     0 valid identities found"\n',
}
STUBS = ("xcodebuild", "codesign", "ditto", "osascript", "pgrep", "open", "xcrun", "xcodegen", "notifyutil", "pkill")


class DeployHarness(unittest.TestCase):
    """The stand-in tools and the copy of the checkout, for the tests below (it has none of its own)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="deploy-test.")
        self.repo = os.path.join(self.tmp, "repo")
        self.fake = os.path.join(self.tmp, "fake")
        self.bin = os.path.join(self.tmp, "bin")
        for folder in (os.path.join(self.repo, "scripts"), self.fake, self.bin, os.path.join(self.tmp, "home"),
                       os.path.join(self.tmp, "t"), os.path.join(self.tmp, "elsewhere")):
            os.makedirs(folder)
        for name in ("deploy.sh", "signing.py"):
            shutil.copy2(os.path.join(SCRIPTS, name), os.path.join(self.repo, "scripts", name))
        with open(os.path.join(self.repo, "project.yml"), "w") as handle:
            handle.write("name: WoodruffFamily\n")
        for name, body in FAKES.items():
            self.tool(name, body)
        for name in STUBS:
            self.tool(name, LOG + 'echo "VIOLATION $(basename "$0") ran" >>"$FAKE/violations"; exit 1\n')
        self.tool("python3", 'exec "%s" "$@"\n' % sys.executable)   # the python3 deploy.sh finds: this one

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def tool(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w") as handle:
            handle.write("#!/bin/sh\n" + body)
        os.chmod(path, 0o755)

    def deploy(self, *args, **kw):
        env = {"PATH": self.bin + ":/usr/bin:/bin", "HOME": os.path.join(self.tmp, "home"), "FAKE": self.fake,
               "TMPDIR": os.path.join(self.tmp, "t"), "HEAD": HEAD, "LANG": "C"}
        env.update(kw.get("env", {}))   # what the updater adds
        proc = subprocess.run([BASH, os.path.join(self.repo, "scripts", "deploy.sh")] + list(args),
                              cwd=kw.get("cwd", self.tmp), env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
        out = proc.stdout.decode("utf-8", "replace")
        self.assertFalse(os.path.exists(os.path.join(self.fake, "violations")),
                         open(os.path.join(self.fake, "violations")).read() if os.path.exists(
                             os.path.join(self.fake, "violations")) else "")
        return proc.returncode, out

    def calls(self):
        path = os.path.join(self.fake, "calls.log")
        if not os.path.exists(path):
            return []
        with open(path) as handle:
            return handle.read().splitlines()

    def rows(self, path):
        with open(path, encoding="utf-8") as handle:
            return [line.rstrip("\n").split("\t") for line in handle if line.strip()]


@unittest.skipUnless(os.path.exists(BASH), "needs " + BASH)
class DeployOptions(DeployHarness):
    def test_branch_origin_doesnt_have(self):
        results = os.path.join(self.tmp, "results.tsv")
        status, out = self.deploy("--branch", "release", "--expect", WANT, "mac", "share", "iphone", "--keep-iphone",
                                  os.path.join(self.tmp, "kept"), "--no-launch", "--results", results)
        self.assertEqual(status, 1, out)
        why = "origin has no branch release (--branch release), so nothing was built"
        self.assertIn("PROBLEM: " + why, out)
        self.assertEqual(self.rows(results), [["mac", "failed", WANT, why], ["share", "failed", WANT, why],
                                              ["iphone-build", "failed", WANT, why]])
        self.assertIn("git [fetch] [origin] [+refs/heads/release:refs/remotes/origin/release]", self.calls())
        self.assertFalse(any(line.startswith("git [checkout]") for line in self.calls()))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "kept")))

    def test_nothing_built_says_so_for_the_apple_tvs_too(self):
        results = os.path.join(self.tmp, "results.tsv")
        status, out = self.deploy("--branch", "release", "--expect", WANT, "--xcode-signing", "tv", "--keep-tv",
                                  os.path.join(self.tmp, "kept-tv"), "--results", results)
        self.assertEqual(status, 1, out)
        why = "origin has no branch release (--branch release), so nothing was built"
        self.assertEqual(self.rows(results), [["tv-build", "failed", WANT, why]])
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "kept-tv")))

    def test_expect_mismatch_stops_before_the_checkout_moves(self):
        # origin/release moved on (a newer release) while the updater asked for this one: the newer one isn't checked
        # out, so its deploy.sh and updater.py never run here before the updater has checked them.
        open(os.path.join(self.fake, "has-branch"), "w").close()
        status, out = self.deploy("--branch", "release", "--expect", WANT, "mac-shared", "--wait", "0", "--results",
                                  "r.tsv", cwd=os.path.join(self.tmp, "elsewhere"))
        self.assertEqual(status, 1, out)
        why = "origin/release is at %s, not %s (--expect), so nothing was built" % (HEAD, WANT)
        self.assertIn("PROBLEM: " + why, out)
        rows = self.rows(os.path.join(self.tmp, "elsewhere", "r.tsv"))   # a relative path is from where it ran
        self.assertEqual(rows, [["mac-shared", "failed", WANT, why]])
        self.assertIn("git [fetch] [origin] [+refs/heads/release:refs/remotes/origin/release]", self.calls())
        self.assertFalse(any(line.startswith(("git [checkout]", "git [pull]")) for line in self.calls()), self.calls())
        self.assertNotIn("at abc1234 Weather on the Mac", out)

    def test_expect_that_matches_checks_out(self):
        # Asked for by a prefix in capitals: the checkout moves to it, and the deploy goes on (here to mac-shared, which
        # has no iCloud Drive to look in).
        open(os.path.join(self.fake, "has-branch"), "w").close()
        results = os.path.join(self.tmp, "results.tsv")
        status, out = self.deploy("--branch", "release", "--expect", HEAD[:12].upper(), "mac-shared", "--wait", "0",
                                  "--results", results)
        self.assertIn("git [checkout] [--detach] [refs/remotes/origin/release]", self.calls())
        self.assertIn("at abc1234 Weather on the Mac (build 412)", out)
        self.assertIn("matches --expect %s" % HEAD[:12].upper(), out)
        self.assertEqual([r[:3] for r in self.rows(results)], [["mac-shared", "failed", HEAD]])
        self.assertIn("iCloud Drive isn't on", self.rows(results)[0][3])

    def test_nothing_built_says_so_for_testflight_too(self):
        # It said nothing before, and the updater could only say "deploy.sh stopped without saying how it went".
        open(os.path.join(self.fake, "has-branch"), "w").close()
        results = os.path.join(self.tmp, "results.tsv")
        status, out = self.deploy("--branch", "release", "--expect", WANT, "--xcode-signing", "testflight",
                                  "--results", results)
        self.assertEqual(status, 1, out)
        self.assertEqual(self.rows(results), [
            ["testflight", "failed", WANT, "origin/release is at %s, not %s (--expect), so nothing was built"
             % (HEAD, WANT)]])

    def test_appends_to_results(self):
        results = os.path.join(self.tmp, "results.tsv")
        with open(results, "w") as handle:
            handle.write("earlier\tline\n")
        self.deploy("--branch", "release", "--expect", WANT, "--results=" + results)
        self.assertEqual([r[0] for r in self.rows(results)], ["earlier", "mac"])

    def test_bad_options(self):
        for args in (["--wait", "soon", "mac-shared"], ["--wait"], ["--branch", "-x"], ["--branch", "a b"],
                     ["--branch", "a..b"], ["--keep-iphone="], ["--expect", "xyz!"], ["frobnicate"],
                     ["--keep-tv="], ["--keep-tv"], ["tv"], ["tv", "--keep-tv", "kept"],   # tv needs --xcode-signing
                     ["--results", os.path.join(self.tmp, "no", "such", "folder", "r.tsv")],
                     ["mac", "mac-shared"]):
            status, out = self.deploy(*args)
            self.assertEqual(status, 2, (args, out))
        self.assertEqual(self.calls(), [])   # nothing ran for any of them

    def test_help(self):
        status, out = self.deploy("--help")
        self.assertEqual(status, 0)
        for option in ("--branch <name>", "--wait <seconds>", "--keep-iphone <dir>", "--no-launch",
                       "--results <file>", "--expect <commit>", "--keep-tv <dir>", "[tv]"):
            self.assertIn(option, out)

    def test_syntax(self):
        proc = subprocess.run([BASH, "-n", os.path.join(SCRIPTS, "deploy.sh")], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT)
        self.assertEqual(proc.returncode, 0, proc.stdout)


APP = "App/iOS/WoodruffFamily.entitlements"
APP_PUSH = "App/iOS/WoodruffFamilyPush.entitlements"
APP_BASIC = "App/iOS/WoodruffFamilyBasic.entitlements"
APP_NO_PUSH = "App/iOS/WoodruffFamily-NoPush.entitlements"
WIDGETS = "App/Widgets/WoodruffWidgets.entitlements"
WIDGETS_PUSH = "App/Widgets/WoodruffWidgetsPush.entitlements"
NOTIFY = "App/NotificationService/WoodruffNotifications.entitlements"
APP_GROUP = "com.apple.security.application-groups"
TIME_SENSITIVE = "com.apple.developer.usernotifications.time-sensitive"
UDID = "00008110-001A2B3C4D5E801E"
NEW_UDID = "00008140-00112233445566AA"   # an iPhone in scripts/apple-devices.txt that isn't paired with this Mac
# App Store Connect, stood in for where a test wants this Mac to have a key: testflight_notes.py's two calls. Apple's
# device list is the identifiers in $FAKE/apple-devices, all enabled, and nothing can be added to it.
APPLE = '''import os

ASC_DIR = "/nowhere"


def find_key():
    return ("/nowhere/AuthKey_TEST.p8", "TEST", "issuer")


def call(key, method, path, body=None):
    with open(os.path.join(os.environ["FAKE"], "apple-calls"), "a") as handle:
        handle.write("%s %s\\n" % (method, path.split("?")[0]))
    if method != "GET":
        raise RuntimeError("%s %s: HTTP 403" % (method, path))
    with open(os.path.join(os.environ["FAKE"], "apple-devices")) as handle:
        udids = handle.read().split()
    return {"data": [{"attributes": {"udid": udid, "name": "New iPhone", "status": "ENABLED", "platform": "IOS"}}
                     for udid in udids], "links": {}}
'''
TS_REFUSED = "Apple refused Time Sensitive Notifications for com.blakew316.woodruff (camera alerts through Sleep and Focus)"

# Builds and archives like xcodebuild, signing with the entitlements files it's given (else project.yml's; the
# checkout's own copies) and refusing what $FAKE/refuse names: "widgets-push" (push in the widgets' entitlements),
# "notify-group" (the notification extension's app group), "time-sensitive" (Time Sensitive in the app's: the error
# names the app group too, as Xcode's does for a profile that has neither), "app-group" (the app group in the app's),
# "compile-error" (every build, a compile error that names timeSensitive). $FAKE/flaky: how many more builds fail as
# Apple's servers sometimes make them, naming no entitlement. Like xcodebuild, it prints every target's entitlements, so
# push, the app group and Time Sensitive are named in every log. An archive that fails leaves part of itself with
# $FAKE/partial-archive; an export (the upload) leaves the exported app, and fails with $FAKE/export-fails. The app it
# builds says it's com.blakew316.woodruff, or what $FAKE/iphone-bundle-id says.
XCODEBUILD = LOG + r'''
ents=App/iOS/WoodruffFamily.entitlements
wents=App/Widgets/WoodruffWidgetsPush.entitlements
nents=App/NotificationService/WoodruffNotifications.entitlements
action=build
archive=""
export=""
prev=""
for a in "$@"; do
  case "$a" in
    WOODRUFF_ENTITLEMENTS=*) ents=${a#*=} ;;
    WOODRUFF_WIDGET_ENTITLEMENTS=*) wents=${a#*=} ;;
    WOODRUFF_NOTIFY_ENTITLEMENTS=*) nents=${a#*=} ;;
    archive) action=archive ;;
    -exportArchive) action=export ;;
  esac
  if [ "$prev" = -archivePath ]; then archive=$a; fi
  if [ "$prev" = -exportPath ]; then export=$a; fi
  prev=$a
done
if [ "$action" = export ]; then
  mkdir -p "$export/Woodruff Family.ipa"
  if [ -f "$FAKE/export-fails" ]; then echo "error: Failed to upload: the network connection was lost"; echo "** EXPORT FAILED **"; exit 70; fi
  echo "** EXPORT SUCCEEDED **"
  exit 0
fi
echo "ProcessProductPackaging $ents"
echo 'Entitlements:'
echo '    "aps-environment" = development;'
echo '    "com.apple.security.application-groups" = ("group.com.woodruff.family");'
echo '    "com.apple.developer.usernotifications.time-sensitive" = 1;'
refused=""
if grep -q widgets-push "$FAKE/refuse" 2>/dev/null && [ "$wents" = App/Widgets/WoodruffWidgetsPush.entitlements ]; then
  echo "error: Provisioning profile \"iOS Team Provisioning Profile: com.blakew316.woodruff.widgets\" doesn't include the aps-environment entitlement. (in target 'WoodruffWidgets' from project 'WoodruffFamily')"
  refused=1
fi
if grep -q notify-group "$FAKE/refuse" 2>/dev/null && [ -n "$nents" ]; then
  echo "error: Provisioning profile \"iOS Team Provisioning Profile: com.blakew316.woodruff.notifications\" doesn't include the com.apple.security.application-groups entitlement. (in target 'WoodruffNotifications' from project 'WoodruffFamily')"
  refused=1
fi
if grep -q time-sensitive "$FAKE/refuse" 2>/dev/null && grep -q usernotifications.time-sensitive "$ents" 2>/dev/null; then
  echo "error: Provisioning profile \"iOS Team Provisioning Profile: com.blakew316.woodruff\" doesn't include the com.apple.developer.usernotifications.time-sensitive and com.apple.security.application-groups entitlements. (in target 'WoodruffFamily' from project 'WoodruffFamily')"
  refused=1
fi
if grep -q app-group "$FAKE/refuse" 2>/dev/null && grep -q application-groups "$ents" 2>/dev/null; then
  echo "error: Provisioning profile \"iOS Team Provisioning Profile: com.blakew316.woodruff\" doesn't include the com.apple.security.application-groups entitlement. (in target 'WoodruffFamily' from project 'WoodruffFamily')"
  refused=1
fi
if grep -q compile-error "$FAKE/refuse" 2>/dev/null; then
  echo "/repo/App/Shared/NestAlerts.swift:555:42: error: type 'UNNotificationInterruptionLevel' has no member 'timeSensitive'"
  refused=1
fi
if [ -f "$FAKE/flaky" ] && [ "$(cat "$FAKE/flaky")" -gt 0 ]; then
  echo $(($(cat "$FAKE/flaky") - 1)) >"$FAKE/flaky"
  echo "error: Communication with Apple failed: the request timed out, so automatic signing couldn't update the provisioning profile. (in target 'WoodruffFamily' from project 'WoodruffFamily')"
  refused=1
fi
word=BUILD
if [ "$action" = archive ]; then word=ARCHIVE; fi
if [ -n "$refused" ]; then
  if [ "$action" = archive ] && [ -f "$FAKE/partial-archive" ]; then mkdir -p "$archive/Products"; fi
  echo "** $word FAILED **"
  exit 65
fi
if [ "$action" = archive ]; then mkdir -p "$archive"; else
  app="build/Build/Products/Release-iphoneos/Woodruff Family.app"
  mkdir -p "$app"
  id=com.blakew316.woodruff
  if [ -f "$FAKE/iphone-bundle-id" ]; then id=$(cat "$FAKE/iphone-bundle-id"); fi
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
    "<key>CFBundleIdentifier</key><string>$id</string>" '</dict></plist>' >"$app/Info.plist"
  if [ -f "$FAKE/iphone-profile" ]; then   # the devices Xcode's profile for this build lists, one a line
    {
      echo '<?xml version="1.0" encoding="UTF-8"?>'
      echo '<plist version="1.0"><dict>'
      echo '<key>Name</key><string>iOS Team Provisioning Profile: com.blakew316.woodruff</string>'
      echo '<key>UUID</key><string>5e0f1c2d-0000-4000-8000-000000000001</string>'
      echo '<key>ExpirationDate</key><date>2027-11-04T05:00:00Z</date>'
      echo '<key>ProvisionedDevices</key><array>'
      while read -r udid; do
        if [ -n "$udid" ]; then echo "<string>$udid</string>"; fi
      done <"$FAKE/iphone-profile"
      echo '</array></dict></plist>'
    } >"$app/embedded.mobileprovision"
  fi
fi
echo "** $word SUCCEEDED **"
'''

# One iPhone paired, and every install works.
XCRUN = LOG + r'''
case "$1 $2 $3" in
  "devicectl list devices")
    out=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = --json-output ]; then out=$a; fi
      prev=$a
    done
    printf '%s\n' '{"result": {"devices": [{"hardwareProperties": {"udid": "''' + UDID + r'''", "platform": "iOS", "reality": "physical"}, "deviceProperties": {"name": "Family iPhone"}, "connectionProperties": {}}]}}' >"$out"
    ;;
  "devicectl device install") ;;
  *) echo "unexpected xcrun $*" >&2; exit 99 ;;
esac
'''


@unittest.skipUnless(os.path.exists(BASH), "needs " + BASH)
class SigningRetries(DeployHarness):
    """With --xcode-signing, a build or archive Apple won't sign with everything is tried again without only what it
    refused: the widgets' push, the notification extension's app group, or both; the app group everywhere only once
    Apple refused it. Never without Time Sensitive: when Apple refuses that, nothing is built without it or the app
    group, and nothing is installed or uploaded."""

    def setUp(self):
        super().setUp()
        open(os.path.join(self.fake, "has-branch"), "w").close()
        self.tool("xcodebuild", XCODEBUILD)
        self.tool("xcrun", XCRUN)
        self.tool("xcodegen", LOG)
        self.tool("codesign", LOG)
        self.tool("sleep", LOG)   # the pause before a build is tried once more: said, not waited for
        webrtc = os.path.join(self.repo, "scripts", "fetch_webrtc.sh")
        with open(webrtc, "w") as handle:
            handle.write('#!/bin/sh\necho "WebRTC already here"\n')
        os.chmod(webrtc, 0o755)
        # The checkout's own entitlements files: the stand-in xcodebuild refuses what they carry.
        for folder in ("App/iOS", "App/Widgets", "App/NotificationService"):
            os.makedirs(os.path.join(self.repo, folder))
            for name in os.listdir(os.path.join(SOURCE, folder)):
                if name.endswith(".entitlements"):
                    shutil.copy2(os.path.join(SOURCE, folder, name), os.path.join(self.repo, folder, name))
        self.results = os.path.join(self.tmp, "results.tsv")

    def refuse(self, *what):
        with open(os.path.join(self.fake, "refuse"), "w") as handle:
            handle.write("\n".join(what) + "\n")

    def flaky(self, builds):
        with open(os.path.join(self.fake, "flaky"), "w") as handle:
            handle.write("%d\n" % builds)

    def failed(self, *part):
        """deploy.sh with --xcode-signing and part, which fails: its output."""
        status, out = self.deploy("--branch", "release", "--xcode-signing", *(part + ("--results", self.results)))
        self.assertEqual(status, 1, out)
        return out

    def xcodebuilds(self):
        """Each xcodebuild run: what it did, and the app's, the widgets' and the notification extension's
        entitlements it was given (None: project.yml's)."""
        out = []
        for line in self.calls():
            if not line.startswith("xcodebuild "):
                continue
            args = line[len("xcodebuild "):][1:-1].split("] [")
            given = dict(a.split("=", 1) for a in args if a.startswith("WOODRUFF_") and "=" in a)
            action = "export" if "-exportArchive" in args else args[-1]
            out.append((action, given.get("WOODRUFF_ENTITLEMENTS"), given.get("WOODRUFF_WIDGET_ENTITLEMENTS"),
                        given.get("WOODRUFF_NOTIFY_ENTITLEMENTS")))
        return out

    def iphone(self):
        status, out = self.deploy("--branch", "release", "--xcode-signing", "iphone", "--no-launch",
                                  "--results", self.results)
        self.assertEqual(status, 0, out)
        self.assertEqual([r[:3] for r in self.rows(self.results)], [["iphone-build", "ok", HEAD],
                                                                    ["iphone", "installed", UDID]])
        return out

    def upload(self):
        status, out = self.deploy("--branch", "release", "--xcode-signing", "testflight", "--results", self.results)
        self.assertEqual(status, 0, out)
        self.assertEqual([r[:2] for r in self.rows(self.results)], [["testflight", "ok"]])
        return out

    def keep(self, works=True, **environ):
        """deploy.sh iphone --keep-iphone: its results, and where it kept the app."""
        kept = os.path.join(self.tmp, "kept")
        status, out = self.deploy("--branch", "release", "--xcode-signing", "iphone", "--keep-iphone", kept,
                                  "--no-launch", "--results", self.results, env=environ)
        self.assertEqual(status, 0 if works else 1, out)
        return self.rows(self.results), kept, out

    def iphone_installs(self):
        return [line for line in self.calls() if line.startswith("xcrun [devicectl] [device] [install]")]

    def test_iphone_kept_for_the_updater_when_it_asks(self):
        # With WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY (the updater), the kept copy is installed nowhere: the updater installs
        # it on each iPhone once no film is open there (an install closes the app).
        self.tool("ditto", LOG + 'cp -R "$1" "$2"\n')
        rows, kept, out = self.keep(WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY="1")
        self.assertEqual([r[:3] for r in rows], [["iphone-build", "ok", HEAD]])
        self.assertTrue(rows[0][3].endswith(", kept in " + kept), rows[0][3])
        self.assertEqual(self.iphone_installs(), [])
        self.assertIn("installed nowhere: the updater installs it on each iPhone once no film is open there", out)
        self.assertTrue(os.path.isdir(os.path.join(kept, "Woodruff Family.app")))
        with open(os.path.join(kept, "build.json")) as handle:
            meta = json.load(handle)
        self.assertEqual((meta["commit"], meta["build"]), (HEAD, 412))
        self.assertEqual(meta["devices"], [{"udid": UDID, "name": "Family iPhone"}])

    def test_iphone_kept_and_installed_without_it(self):
        # --keep-iphone by itself is as it was: kept, and installed here too.
        self.tool("ditto", LOG + 'cp -R "$1" "$2"\n')
        rows, kept, out = self.keep()
        self.assertEqual([r[:3] for r in rows], [["iphone-build", "ok", HEAD], ["iphone", "installed", UDID]])
        self.assertEqual(len(self.iphone_installs()), 1)
        self.assertTrue(os.path.isdir(os.path.join(kept, "Woodruff Family.app")))

    def test_iphone_that_couldnt_be_kept_is_installed_here_as_always(self):
        # Asked to keep it only, but it couldn't be kept: the updater would have nothing to install, so it's installed
        # here, as always, and the iPhones still update.
        self.tool("ditto", LOG + 'echo "ditto: No space left on device" >&2; exit 1\n')
        rows, kept, out = self.keep(works=False, WOODRUFF_DEPLOY_KEEP_IPHONE_ONLY="1")
        self.assertIn("PROBLEM: couldn't keep the signed iPhone app in " + kept, out)   # said, as before
        self.assertEqual([r[:3] for r in rows], [["iphone-build", "ok", HEAD], ["iphone", "installed", UDID]])
        self.assertIn(", but couldn't be kept in " + kept, rows[0][3])
        self.assertEqual(len(self.iphone_installs()), 1)

    def listed_devices(self, profile):
        """The checkout lists a new iPhone in scripts/apple-devices.txt, as the Mac Studio's does, and Xcode's profile
        for the build lists the devices in profile."""
        for name in ("register_devices.py", "testflight_notes.py"):
            shutil.copy2(os.path.join(SCRIPTS, name), os.path.join(self.repo, "scripts", name))
        with open(os.path.join(self.repo, "scripts", "apple-devices.txt"), "w") as handle:
            handle.write("# the family's\n%s  New iPhone\n" % NEW_UDID)
        with open(os.path.join(self.fake, "iphone-profile"), "w") as handle:
            handle.write("\n".join(profile) + "\n")

    def test_iphone_listed_devices_are_looked_up_before_the_build(self):
        # A Mac with no App Store Connect key (this one) can't add the new iPhone: said, and the build goes on as ever.
        self.listed_devices([UDID])
        out = self.iphone()
        looked, built = out.index("==> iPhone: Apple's device list"), out.index("==> iPhone: building")
        self.assertLess(looked, built)
        self.assertIn("    Couldn't check Apple's device list: this Mac has no App Store Connect key", out)
        self.assertIn("    Not signed for New iPhone (%s): " % NEW_UDID, out)
        self.assertEqual(len(self.iphone_installs()), 1)

    def test_iphone_build_says_its_signed_for_a_listed_device(self):
        self.listed_devices([UDID, NEW_UDID])
        out = self.iphone()
        self.assertIn("    Signed for New iPhone (%s)." % NEW_UDID, out)
        self.assertNotIn("Not signed for", out)

    def test_iphone_with_no_list_of_devices_asks_nothing(self):
        out = self.iphone()
        self.assertNotIn("Apple's device list", out)
        self.assertNotIn("igned for", out)

    def apple_lists(self, *udids):
        """This Mac has an App Store Connect key, and Apple's device list has these."""
        with open(os.path.join(self.repo, "scripts", "testflight_notes.py"), "w") as handle:
            handle.write(APPLE)
        with open(os.path.join(self.fake, "apple-devices"), "w") as handle:
            handle.write("\n".join(udids) + "\n")

    def saved_profile(self, *udids):
        """The profile Xcode saved on this Mac for the iPhone app, listing udids: its path."""
        folder = os.path.join(self.tmp, "home", "Library", "Developer", "Xcode", "UserData", "Provisioning Profiles")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "5e0f1c2d-0000-4000-8000-000000000000.mobileprovision")
        with open(path, "w") as handle:
            handle.write('<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
                         '<key>Name</key><string>iOS Team Provisioning Profile: com.blakew316.woodruff</string>'
                         '<key>UUID</key><string>5e0f1c2d-0000-4000-8000-000000000000</string>'
                         '<key>TeamIdentifier</key><array><string>D8D94SXAG6</string></array>'
                         '<key>Platform</key><array><string>iOS</string></array><key>IsXcodeManaged</key><true/>'
                         '<key>ExpirationDate</key><date>2027-11-04T05:00:00Z</date>'
                         '<key>Entitlements</key><dict><key>application-identifier</key>'
                         '<string>D8D94SXAG6.com.blakew316.woodruff</string><key>get-task-allow</key><true/></dict>'
                         '<key>ProvisionedDevices</key><array>%s</array></dict></plist>\n'
                         % "".join("<string>%s</string>" % udid for udid in udids))
        return path

    def set_aside(self):
        """What's in the folder Xcode's saved profiles are set aside in."""
        hold = os.path.join(self.tmp, "home", "Library", "Application Support", "Woodruff Family", "Profiles set aside")
        return sorted(os.listdir(hold)) if os.path.isdir(hold) else []

    def test_iphone_saved_profile_that_lacks_a_listed_device_is_set_aside_for_the_build(self):
        # Build 1043 put a new iPhone on Apple's list, and Xcode signed with the profile it had saved on 1 December,
        # which didn't list it. The saved one is out of Xcode's way before the build, so Xcode fetches it afresh.
        self.listed_devices([UDID, NEW_UDID])   # what Xcode signs with once it has fetched
        self.apple_lists(UDID, NEW_UDID)
        saved = self.saved_profile(UDID)
        out = self.iphone()
        aside, built = out.index("    Set aside Xcode's saved profile "), out.index("==> iPhone: building")
        self.assertLess(aside, built)
        self.assertFalse(os.path.exists(saved))
        self.assertEqual(self.set_aside(), ["5e0f1c2d-0000-4000-8000-000000000000-0.mobileprovision"])   # kept
        self.assertIn("    Signed for New iPhone (%s)." % NEW_UDID, out)
        self.assertNotIn("Put back", out)
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None)])
        with open(os.path.join(self.fake, "apple-calls")) as handle:   # one read of Apple's list, and nothing else
            self.assertEqual(handle.read(), "GET /devices\n")

    def test_iphone_build_that_fails_with_profiles_set_aside_gets_them_back_first(self):
        # Whatever is tried after a build that failed is tried with the profiles this Mac had, as it always was.
        self.listed_devices([UDID])
        self.apple_lists(UDID, NEW_UDID)
        saved = self.saved_profile(UDID)
        with open(saved) as handle:
            before = handle.read()
        self.flaky(1)
        out = self.iphone()
        back, again = out.index("    Put back 1 saved profile of Xcode's: "), out.index("building it the same way again")
        self.assertLess(out.index("    Set aside Xcode's saved profile "), back)
        self.assertLess(back, again)
        with open(saved) as handle:
            self.assertEqual(handle.read(), before)
        self.assertEqual(self.set_aside(), ["%s.tries" % NEW_UDID.upper()])   # one build tried for it, so far
        self.assertIn("    Not signed for New iPhone (%s): " % NEW_UDID, out)
        self.assertEqual(len(self.xcodebuilds()), 2)

    def test_iphone_saved_profile_that_lists_every_device_stays(self):
        self.listed_devices([UDID, NEW_UDID])
        self.apple_lists(UDID, NEW_UDID)
        saved = self.saved_profile(UDID, NEW_UDID)
        out = self.iphone()
        self.assertTrue(os.path.exists(saved))
        self.assertNotIn("Set aside", out)
        self.assertEqual(self.set_aside(), [])
        self.assertIn("    Signed for New iPhone (%s)." % NEW_UDID, out)

    def test_iphone_device_apples_list_doesnt_have_sets_nothing_aside(self):
        # It couldn't be added (said), so no profile Apple hands out would list it: Xcode's saved one stays.
        self.listed_devices([UDID])
        self.apple_lists(UDID)
        saved = self.saved_profile(UDID)
        out = self.iphone()
        self.assertIn("    Couldn't add New iPhone (%s) to Apple's device list: " % NEW_UDID, out)
        self.assertTrue(os.path.exists(saved))
        self.assertEqual(self.set_aside(), [])

    def test_iphone_without_the_widgets_push(self):
        self.refuse("widgets-push")
        self.iphone()
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None), ("build", APP, WIDGETS, NOTIFY)])
        # Its result says what it went without (it read as any other build that worked).
        self.assertTrue(self.rows(self.results)[0][3].endswith("; built without the widgets' push"),
                        self.rows(self.results)[0][3])

    def test_iphone_without_the_notification_group_keeps_the_widgets_push(self):
        # (Nothing is built without the widgets' push first: Apple didn't refuse it.)
        self.refuse("notify-group")
        self.iphone()
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None), ("build", APP, WIDGETS_PUSH, "")])

    def test_iphone_without_either(self):
        self.refuse("widgets-push", "notify-group")
        self.iphone()
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None), ("build", APP, WIDGETS, NOTIFY),
                                              ("build", APP, WIDGETS_PUSH, ""), ("build", APP, WIDGETS, "")])

    def test_testflight_without_the_widgets_push(self):
        self.refuse("widgets-push")
        out = self.upload()
        self.assertIn("archiving again without it", out)
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None), ("archive", None, WIDGETS, None),
                                              ("export", None, None, None)])

    def test_testflight_without_the_notification_group_keeps_the_widgets_push(self):
        # Every log names aps-environment (the entitlements it prints): only an error about the widgets' push counts.
        self.refuse("notify-group")
        out = self.upload()
        self.assertNotIn("archiving again without it", out)
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None), ("archive", None, WIDGETS_PUSH, ""),
                                              ("export", None, None, None)])

    def test_testflight_without_either(self):
        self.refuse("widgets-push", "notify-group")
        self.upload()
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None), ("archive", None, WIDGETS, None),
                                              ("archive", None, WIDGETS, ""), ("export", None, None, None)])

    def test_iphone_time_sensitive_refused(self):
        # Its error names the app group too: no build goes without it or without Time Sensitive, and the Mac's own
        # profiles aren't tried either (that copy would go without the camera add-on). The iPhones keep their build.
        self.refuse("time-sensitive")
        out = self.failed("iphone", "--no-launch")
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None)])
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["iphone-build", "failed", HEAD]])
        self.assertTrue(rows[0][3].startswith(TS_REFUSED + ", so the iPhones keep the build they have (log "), rows)
        self.assertIn("hint: turn on Time Sensitive Notifications for com.blakew316.woodruff at developer.apple.com", out)
        self.assertNotIn("choosing the signing identity and profiles", out)
        self.assertFalse(any(line.startswith("xcrun [devicectl] [device]") for line in self.calls()))

    def test_iphone_without_the_app_group_once_apple_refused_it(self):
        # The app's group: the widgets' push stays in every build (Apple never refused it).
        self.refuse("app-group")
        self.iphone()
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None), ("build", APP, WIDGETS_PUSH, ""),
                                              ("build", APP_PUSH, "", "")])

    def sleeps(self):
        return [line for line in self.calls() if line.startswith("sleep ")]

    def test_iphone_after_one_glitch_is_built_again_with_everything(self):
        # A build fails as Apple's servers can make it fail, naming no entitlement (the log names push and the app group
        # only among the entitlements it prints): the same build once more, half a minute on, which works, and ships
        # with nothing left out. (Built again without the widgets' push, it shipped without it; going to the Mac's own
        # profiles instead would leave out the camera add-on, the alerts' pictures.)
        self.flaky(1)
        out = self.iphone()
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None)] * 2)
        self.assertEqual(self.sleeps(), ["sleep [30]"])
        self.assertIn("the iPhone build failed with nothing refused; building it the same way again in 30 seconds", out)
        self.assertNotIn("without the", out)
        self.assertNotIn("this Mac's own certificate and profiles", out)
        self.assertEqual(len(self.iphone_installs()), 1)

    def test_iphone_after_two_glitches_goes_to_the_macs_own_profiles(self):
        # Built once more, and that fails the same way: nothing is built without anything Apple didn't refuse, and the
        # Mac's own profiles are tried next (there are none here); the updater tries again later.
        self.flaky(2)
        out = self.failed("iphone", "--no-launch")
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None)] * 2)
        self.assertEqual(self.sleeps(), ["sleep [30]"])
        self.assertNotIn("without the", out)
        self.assertIn("signing it with this Mac's own certificate and profiles instead", out)
        self.assertEqual([r[:2] for r in self.rows(self.results)], [["iphone-build", "failed"]])
        self.assertEqual(self.iphone_installs(), [])

    def test_iphone_not_without_the_widgets_push_after_a_glitch_once_the_add_ons_group_was_refused(self):
        # Apple refused the camera add-on's group (so the first build isn't tried as it was again); the build without
        # it then failed as Apple's servers can make it fail. Building without the widgets' push as well (both) would
        # only drop what Apple never refused.
        self.refuse("notify-group")
        self.flaky(2)   # the first build and the one after it
        self.failed("iphone", "--no-launch")
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None), ("build", APP, WIDGETS_PUSH, "")])
        self.assertEqual(self.sleeps(), [])
        self.assertEqual([r[:2] for r in self.rows(self.results)], [["iphone-build", "failed"]])

    def test_iphone_compile_error_isnt_a_refusal(self):
        # It names timeSensitive, but it's no signing error: not said to be Apple's refusal, and nothing is built
        # without an entitlement for it (it's built as it was once more, as a passing glitch at Apple would be).
        self.refuse("compile-error")
        out = self.failed("iphone", "--no-launch")
        self.assertEqual(self.xcodebuilds(), [("build", None, None, None)] * 2)
        self.assertNotIn("Apple refused", out)
        self.assertNotIn("Apple refused", self.rows(self.results)[0][3])

    def test_iphone_with_another_bundle_id_goes_nowhere(self):
        # Signed by Xcode, it was kept, installed and published without the check the copy signed here has: another
        # id would lose the TVs' pairings.
        self.tool("ditto", LOG + 'cp -R "$1" "$2"\n')
        with open(os.path.join(self.fake, "iphone-bundle-id"), "w") as handle:
            handle.write("com.blakew316.woodruff.dev")
        rows, kept, out = self.keep(works=False)
        self.assertEqual([r[:3] for r in rows], [["iphone-build", "failed", HEAD]])
        self.assertEqual(rows[0][3], "the built app is 'com.blakew316.woodruff.dev', not com.blakew316.woodruff")
        self.assertEqual(self.iphone_installs(), [])
        self.assertFalse(os.path.exists(kept))

    def test_testflight_time_sensitive_refused(self):
        self.refuse("time-sensitive")
        out = self.failed("testflight")
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None)])
        rows = self.rows(self.results)
        self.assertEqual([r[:2] for r in rows], [["testflight", "failed"]])
        self.assertTrue(rows[0][3].startswith(TS_REFUSED + ", so nothing was uploaded (log "), rows)
        self.assertIn("hint: turn on Time Sensitive Notifications", out)

    def test_testflight_time_sensitive_refused_with_the_widgets_push(self):
        self.refuse("widgets-push", "time-sensitive")
        self.failed("testflight")
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None)])
        self.assertTrue(self.rows(self.results)[0][3].startswith(TS_REFUSED))

    def test_testflight_without_the_app_group_once_apple_refused_it(self):
        self.refuse("app-group")
        self.upload()
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None), ("archive", None, WIDGETS_PUSH, ""),
                                              ("archive", APP_PUSH, "", ""), ("export", None, None, None)])

    def test_testflight_never_without_an_app_group_for_another_failure(self):
        # The archive named the app group only among the entitlements it prints: it isn't archived without one.
        self.flaky(1)
        self.failed("testflight")
        self.assertEqual(self.xcodebuilds(), [("archive", None, None, None)])
        self.assertEqual([r[:2] for r in self.rows(self.results)], [["testflight", "failed"]])

    def run_folder(self):
        """The temporary folder the run kept its logs in."""
        folders = glob.glob(os.path.join(self.tmp, "t", "woodruff-deploy.*"))
        self.assertEqual(len(folders), 1, folders)
        return folders[0]

    def nothing_kept_but_logs(self, *logs):
        folder = self.run_folder()
        self.assertFalse(os.path.exists(os.path.join(folder, "Woodruff Family.xcarchive")))
        self.assertFalse(os.path.exists(os.path.join(folder, "export")))
        for log in logs:
            self.assertTrue(os.path.isfile(os.path.join(folder, log)), log)

    def test_testflight_keeps_no_archive_once_uploaded(self):
        # Kept for days with each run's logs, a busy day's archives filled the disk: they go once the upload's outcome
        # is known, and the logs stay.
        self.upload()
        self.nothing_kept_but_logs("testflight-archive.log", "testflight-upload.log")

    def test_testflight_keeps_no_archive_after_an_upload_that_failed(self):
        open(os.path.join(self.fake, "export-fails"), "w").close()
        self.failed("testflight")
        rows = self.rows(self.results)
        self.assertEqual([r[:2] for r in rows], [["testflight", "failed"]])
        self.assertIn("the upload failed: error: Failed to upload", rows[0][3])
        self.nothing_kept_but_logs("testflight-archive.log", "testflight-upload.log")

    def test_testflight_keeps_none_of_an_archive_that_failed(self):
        open(os.path.join(self.fake, "partial-archive"), "w").close()
        self.flaky(1)
        self.failed("testflight")
        self.nothing_kept_but_logs("testflight-archive.log")
        self.refuse("time-sensitive")
        shutil.rmtree(self.run_folder())
        self.failed("testflight")
        self.nothing_kept_but_logs("testflight-archive.log")


class EntitlementFiles(unittest.TestCase):
    """The iPhone app's entitlements files deploy.sh signs with: each has Time Sensitive (the camera alerts through
    Sleep and Focus), so a build without the app group or push still has it, and each goes without only what it's
    for."""

    @staticmethod
    def load(name):
        with open(os.path.join(SOURCE, name), "rb") as handle:
            return plistlib.load(handle)

    def test_each_has_time_sensitive_and_goes_without_only_its_own(self):
        full = self.load(APP)
        self.assertIs(full.get(TIME_SENSITIVE), True)
        for name, without in ((APP_PUSH, (APP_GROUP,)), (APP_BASIC, (APP_GROUP, "aps-environment")),
                              (APP_NO_PUSH, (APP_GROUP, "aps-environment"))):
            self.assertEqual(self.load(name), dict((k, v) for k, v in full.items() if k not in without), name)


TV1 = "00008110-000131602193801E"
TV2 = "00008110-000E418C1E39801E"

# Builds the Apple TV app like xcodebuild with Xcode's signing: the app, its Info.plist and the profile it was signed
# with (listing the Apple TVs named in $FAKE/profile-devices, one per line). With $FAKE/tv-fails, the build fails.
TV_XCODEBUILD = LOG + r"""
case "$*" in
  *"-scheme WoodruffFamilyTV "*) ;;
  *) echo "unexpected xcodebuild $*" >&2; exit 99 ;;
esac
if [ -f "$FAKE/tv-fails" ]; then
  echo "/repo/App/TV/TVFilmScreen.swift:12:8: error: no such module 'Missing'"
  echo "** BUILD FAILED **"
  exit 65
fi
app="build/Build/Products/Release-appletvos/Woodruff Family.app"
mkdir -p "$app"
id=com.blakew316.woodruff.tv
if [ -f "$FAKE/tv-bundle-id" ]; then id=$(cat "$FAKE/tv-bundle-id"); fi
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<plist version="1.0"><dict>'
  echo "<key>CFBundleIdentifier</key><string>$id</string>"
  echo '<key>CFBundleVersion</key><string>412</string>'
  echo '</dict></plist>'
} >"$app/Info.plist"
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<plist version="1.0"><dict>'
  echo '<key>Name</key><string>tvOS Team Provisioning Profile: *</string>'
  echo '<key>UUID</key><string>5e0f1c2d-0000-4000-8000-000000000000</string>'
  echo '<key>ExpirationDate</key><date>2027-11-04T05:00:00Z</date>'
  echo '<key>ProvisionedDevices</key><array>'
  while read -r udid; do
    if [ -n "$udid" ]; then echo "<string>$udid</string>"; fi
  done <"$FAKE/profile-devices"
  echo '</array></dict></plist>'
} >"$app/embedded.mobileprovision"
echo "** BUILD SUCCEEDED **"
"""

# The Apple TVs named in $FAKE/paired ("udid name" lines) are paired, next to an iPhone; an install works unless the
# Apple TV is named in $FAKE/install-fails.
TV_XCRUN = LOG + r"""
case "$1 $2 $3" in
  "devicectl list devices")
    out=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = --json-output ]; then out=$a; fi
      prev=$a
    done
    {
      printf '{"result": {"devices": [{"hardwareProperties": {"udid": "00008150-001E68E80A32401C", "platform": "iOS", "reality": "physical"}, "deviceProperties": {"name": "Family iPhone"}}'
      while read -r udid name; do
        if [ -n "$udid" ]; then
          printf ', {"hardwareProperties": {"udid": "%s", "platform": "tvOS", "reality": "physical"}, "deviceProperties": {"name": "%s"}, "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected"}}' "$udid" "$name"
        fi
      done <"$FAKE/paired"
      printf ']}}\n'
    } >"$out"
    ;;
  "devicectl device install")
    for a in "$@"; do
      if grep -q "^$a\$" "$FAKE/install-fails" 2>/dev/null; then echo "ERROR: The device is unavailable."; exit 1; fi
    done
    echo "App installed:"
    ;;
  "devicectl device process") ;;
  *) echo "unexpected xcrun $*" >&2; exit 99 ;;
esac
"""


@unittest.skipUnless(os.path.exists(BASH), "needs " + BASH)
class AppleTV(DeployHarness):
    """The Apple TV part: built with Xcode's signing, then kept for the updater (installed nowhere) or installed on
    every Apple TV the profile lists."""

    def setUp(self):
        super().setUp()
        open(os.path.join(self.fake, "has-branch"), "w").close()
        self.tool("xcodebuild", TV_XCODEBUILD)
        self.tool("xcrun", TV_XCRUN)
        self.tool("xcodegen", LOG)
        self.tool("codesign", LOG)
        self.tool("ditto", LOG + 'cp -R "$1" "$2"\n')
        webrtc = os.path.join(self.repo, "scripts", "fetch_webrtc.sh")
        with open(webrtc, "w") as handle:
            handle.write('#!/bin/sh\necho "WebRTC already here"\n')
        os.chmod(webrtc, 0o755)
        self.results = os.path.join(self.tmp, "results.tsv")
        self.kept = os.path.join(self.tmp, "kept-tv")
        self.paired("%s Living Room" % TV1, "%s Extra Apple TV" % TV2)
        self.listed(TV1, TV2)

    def paired(self, *lines):
        with open(os.path.join(self.fake, "paired"), "w") as handle:
            handle.write("".join(line + "\n" for line in lines))

    def listed(self, *udids):
        with open(os.path.join(self.fake, "profile-devices"), "w") as handle:
            handle.write("".join(udid + "\n" for udid in udids))

    def tv(self, *more):
        return self.deploy("--branch", "release", "--xcode-signing", "tv", "--results", self.results, *more)

    def installs(self):
        return [line for line in self.calls() if line.startswith("xcrun [devicectl] [device] [install]")]

    def launches(self):
        return [line for line in self.calls() if line.startswith("xcrun [devicectl] [device] [process] [launch]")]

    def kept_build(self):
        with open(os.path.join(self.kept, "build.json")) as handle:
            return json.load(handle)

    def test_kept_for_the_updater_and_installed_nowhere(self):
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 0, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "ok", HEAD]])
        self.assertEqual(rows[0][3], "signed by Xcode (team D8D94SXAG6), profile tvOS Team Provisioning Profile: * "
                                     "(expires 2027-11-04), kept in " + self.kept)
        self.assertEqual(self.installs(), [])
        self.assertEqual(self.launches(), [])
        self.assertTrue(os.path.isfile(os.path.join(self.kept, "Woodruff Family.app", "Info.plist")))
        meta = self.kept_build()
        self.assertEqual((meta["commit"], meta["build"]), (HEAD, 412))
        self.assertEqual(meta["devices"], [{"udid": TV1, "name": "Living Room"},
                                           {"udid": TV2, "name": "Extra Apple TV"}])
        self.assertEqual(meta["app_profile_expires"], "2027-11-04T05:00:00Z")
        # Built for any Apple TV, signed by Xcode's account, with this commit's build number.
        build = [line for line in self.calls() if line.startswith("xcodebuild ")]
        self.assertEqual(len(build), 1)
        for arg in ("[-scheme] [WoodruffFamilyTV]", "[-destination] [generic/platform=tvOS]",
                    "[-configuration] [Release]", "[DEVELOPMENT_TEAM=D8D94SXAG6]", "[CODE_SIGN_STYLE=Automatic]",
                    "[-allowProvisioningUpdates]", "[CURRENT_PROJECT_VERSION=412]", "[WOODRUFF_COMMIT=%s]" % HEAD,
                    "[build]"):
            self.assertIn(arg, build[0])
        self.assertIn("Apple TV: built and kept in", out)

    def test_installed_on_each_apple_tv_and_opened(self):
        # (What CoreDevice keeps on this Mac of the apps it installs is left alone.)
        deltas = os.path.join(self.tmp, "home", "Library", "Containers", "com.apple.CoreDevice.CoreDeviceService",
                              "Data", "Library", "Caches", "AppInstallationBinaryDeltas", "com.blakew316.woodruff.tv")
        os.makedirs(os.path.join(deltas, "22785a11", "Stashed"))
        status, out = self.tv()
        self.assertEqual(status, 0, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "ok", HEAD], ["tv", "installed", TV1],
                                                 ["tv", "installed", TV2]])
        self.assertEqual(rows[1][3], "Living Room: installed and opened")
        self.assertEqual(len(self.installs()), 2)
        self.assertIn("[--device] [%s] [--timeout] [300]" % TV1, self.installs()[0])
        self.assertTrue(self.installs()[0].endswith("/build/Build/Products/Release-appletvos/Woodruff Family.app]"))
        self.assertEqual(len(self.launches()), 2)
        self.assertTrue(self.launches()[1].endswith("[--device] [%s] [--timeout] [45] [com.blakew316.woodruff.tv]"
                                                     % TV2))
        self.assertTrue(os.path.isdir(os.path.join(deltas, "22785a11", "Stashed")))

    def test_not_opened_with_no_launch(self):
        status, out = self.tv("--no-launch")
        self.assertEqual(status, 0, out)
        self.assertEqual(len(self.installs()), 2)
        self.assertEqual(self.launches(), [])
        self.assertEqual(self.rows(self.results)[2][3], "Extra Apple TV: installed")

    def test_an_install_that_fails(self):
        with open(os.path.join(self.fake, "install-fails"), "w") as handle:
            handle.write(TV1 + "\n")
        status, out = self.tv()
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "ok", HEAD], ["tv", "failed", TV1],
                                                 ["tv", "installed", TV2]])
        self.assertIn("Living Room: the install failed: ERROR: The device is unavailable.", rows[1][3])

    def test_an_apple_tv_the_profile_doesnt_list(self):
        self.listed(TV1)
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 0, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv", "skipped", TV2], ["tv-build", "ok", HEAD]])
        self.assertEqual(rows[0][3], "Extra Apple TV: not installed, Xcode's profile doesn't list it")
        self.assertEqual(self.kept_build()["devices"], [{"udid": TV1, "name": "Living Room"}])

    def test_a_profile_that_lists_none_of_them(self):
        self.listed("00008110-0000000000000000")
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "failed", HEAD]])
        self.assertIn("lists none of the Apple TVs paired with this Mac", rows[0][3])
        self.assertFalse(os.path.exists(self.kept))

    def test_no_apple_tv_paired(self):
        self.paired()
        status, out = self.tv("--keep-tv", self.kept)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "skipped", HEAD]])
        self.assertIn("no Apple TV is paired with this Mac", rows[0][3])
        self.assertFalse(any(line.startswith("xcodebuild ") for line in self.calls()))   # nothing is built for none

    def test_a_build_that_fails(self):
        open(os.path.join(self.fake, "tv-fails"), "w").close()
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "failed", HEAD]])
        self.assertIn("the Apple TV app didn't build: /repo/App/TV/TVFilmScreen.swift:12:8: error: no such module",
                      rows[0][3])
        self.assertEqual(self.installs(), [])
        self.assertFalse(os.path.exists(self.kept))

    def test_another_apps_build_is_refused(self):
        with open(os.path.join(self.fake, "tv-bundle-id"), "w") as handle:
            handle.write("com.blakew316.woodruff")
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["tv-build", "failed", HEAD]])
        self.assertIn("the built app is 'com.blakew316.woodruff', not com.blakew316.woodruff.tv", rows[0][3])

    def test_the_copy_kept_before_is_replaced(self):
        os.makedirs(os.path.join(self.kept, "Woodruff Family.app", "Old"))
        with open(os.path.join(self.kept, "build.json"), "w") as handle:
            handle.write("{}")
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 0, out)
        self.assertFalse(os.path.exists(os.path.join(self.kept, "Woodruff Family.app", "Old")))
        self.assertTrue(os.path.isfile(os.path.join(self.kept, "Woodruff Family.app", "embedded.mobileprovision")))
        self.assertEqual(self.kept_build()["build"], 412)

    def test_only_the_apple_tv_app_is_built(self):
        status, out = self.tv("--keep-tv", self.kept)
        self.assertEqual(status, 0, out)
        self.assertEqual([line for line in self.calls()
                          if line.startswith("xcodebuild ") and "WoodruffFamilyTV" not in line], [])


# Woodruff Family runs while $FAKE/running is there, and the helper while $FAKE/helper-running is, each from its app in
# $FAKE_APPS: pgrep finds the app, deploy.sh's quit notification ends it, pkill ends either as macOS's does (-x compares
# the kernel's name for a process, cut to 16 characters; -f the whole command line), open starts either (one already
# running isn't started again: open says so in $FAKE/helper-already-running). ditto copies (or, with -c, makes the
# zip), and fails with $FAKE/ditto-fails. mv refuses to move the installed app aside ($FAKE/mv-refuses says "aside") or
# the new one into place ("in"); rm refuses the files named in $FAKE/rm-refuses, as macOS can in iCloud Drive.
PKILL = LOG + r'''
exact=""
pattern=""
while [ $# -gt 0 ]; do
  case "$1" in
    -x) exact=$2; shift 2 ;;
    -f) pattern=$2; shift 2 ;;
    -U) shift 2 ;;
    *) shift ;;
  esac
done
matches() {  # $1 = the program's name, $2 = its command line
  if [ -n "$exact" ]; then [ "$(printf '%.16s' "$1")" = "$exact" ]; else printf '%s\n' "$2" | grep -qE -- "$pattern"; fi
}
found=1
if [ -f "$FAKE/running" ] && matches "Woodruff Family" "$FAKE_APPS/Woodruff Family.app/Contents/MacOS/Woodruff Family"; then
  rm -f "$FAKE/running"
  found=0
fi
if [ -f "$FAKE/helper-running" ] &&
  matches "Woodruff Home Helper" "$FAKE_APPS/Woodruff Home Helper.app/Contents/MacOS/Woodruff Home Helper"; then
  rm -f "$FAKE/helper-running"
  found=0
fi
exit $found
'''
# notifyutil -p posts a Darwin notification, which reaches this user's Woodruff ($FAKE/running) and another user's on the
# same Mac ($FAKE/other-user-running, user 4242): each listens to the quit notification with its user's id on the end,
# or, an app from before that ($FAKE/app-is-old, $FAKE/other-app-is-old), to the plain name.
NOTIFYUTIL = LOG + r'''
[ "$1" = -p ] || exit 1
plain=com.woodruff.family.mac.quit-for-update
if [ -f "$FAKE/app-is-old" ]; then mine=$plain; else mine="$plain.$(id -u)"; fi
if [ -f "$FAKE/other-app-is-old" ]; then theirs=$plain; else theirs="$plain.4242"; fi
if [ "$2" = "$mine" ]; then rm -f "$FAKE/running"; fi
if [ "$2" = "$theirs" ]; then rm -f "$FAKE/other-user-running"; fi
exit 0
'''
SWAP_TOOLS = {
    "pgrep": LOG + 'case "$*" in *"-x Woodruff Family") [ -f "$FAKE/running" ] ;; *) exit 1 ;; esac\n',
    "notifyutil": NOTIFYUTIL,
    "pkill": PKILL,
    "open": LOG + r'''
case "$*" in
  *"Woodruff Home Helper.app")
    if [ -f "$FAKE/helper-running" ]; then touch "$FAKE/helper-already-running"; fi
    touch "$FAKE/helper-running"
    ;;
  *) touch "$FAKE/running" ;;
esac
''',
    "ditto": LOG + r'''
if [ -f "$FAKE/ditto-fails" ]; then echo "ditto: No space left on device" >&2; exit 1; fi
if [ "$1" = -c ]; then
  for a in "$@"; do last=$a; done
  echo "a zip" >"$last"
  exit 0
fi
cp -R "$1" "$2"
''',
    "mv": LOG + r'''
case "$(cat "$FAKE/mv-refuses" 2>/dev/null)" in
  aside) case "$2" in *.old.app) echo "mv: rename $1 to $2: Permission denied" >&2; exit 1 ;; esac ;;
  in) case "$1" in *.new.app) echo "mv: rename $1 to $2: Permission denied" >&2; exit 1 ;; esac ;;
esac
exec /bin/mv "$@"
''',
    "rm": r'''
for a in "$@"; do
  if [ -f "$FAKE/rm-refuses" ] && grep -qxF -- "$a" "$FAKE/rm-refuses"; then
    echo "rm: $a: Operation not permitted" >&2
    exit 1
  fi
done
exec /bin/rm "$@"
''',
    "codesign": LOG,
    "killall": LOG,
    "osascript": LOG,
}


@unittest.skipUnless(os.path.exists(BASH), "needs " + BASH)
class DeployFunctions(DeployHarness):
    """deploy.sh's own functions, each run by itself in bash (the script read in without running main), with what they
    call standing in: the Mac app's install and the Apple Home helper's, tidying up the builds shared in iCloud Drive,
    the wait before the app is quit, and the TestFlight notes' log. A whole run can't get to them without this Mac's
    /Applications and iCloud Drive."""

    def setUp(self):
        super().setUp()
        with open(os.path.join(self.repo, "scripts", "deploy.sh")) as handle:
            lines = handle.read().rstrip("\n").split("\n")
        self.assertEqual(lines[-1], 'main ${1+"$@"}; exit $?')   # the one line left out: the run itself
        self.functions = os.path.join(self.tmp, "functions.sh")
        with open(self.functions, "w") as handle:
            handle.write("\n".join(lines[:-1]) + "\n")
        self.apps = os.path.join(self.tmp, "Applications")
        self.logs = os.path.join(self.tmp, "logs")
        self.share = os.path.join(self.tmp, "home", "Library", "Mobile Documents", "com~apple~CloudDocs",
                                  "Woodruff Family builds")
        for folder in (self.apps, self.logs, self.share):
            os.makedirs(folder)
        self.results = os.path.join(self.tmp, "results.tsv")
        self.installed = os.path.join(self.apps, "Woodruff Family.app")
        self.helper = os.path.join(self.apps, "Woodruff Home Helper.app")
        for name, body in SWAP_TOOLS.items():
            self.tool(name, body)

    def bash(self, script, **environ):
        """Runs script in bash after deploy.sh's functions, set up as main sets them here: (status, output)."""
        setup = "\n".join([
            '. "%s"' % self.functions,
            'ROOT="%s"' % self.repo,
            'SIGNING="$ROOT/scripts/signing.py"',
            'LOGDIR="%s"' % self.logs,
            'RESULTS="%s"' % self.results,
            'COMMIT="$HEAD"',
            'MAC_INSTALLED="%s"' % self.installed,
            'HELPER_INSTALLED="%s"' % self.helper,
            ""])
        env = {"PATH": self.bin + ":/usr/bin:/bin", "HOME": os.path.join(self.tmp, "home"), "FAKE": self.fake,
               "TMPDIR": os.path.join(self.tmp, "t"), "HEAD": HEAD, "LANG": "C", "FAKE_APPS": self.apps}
        env.update(environ)
        proc = subprocess.run([BASH, "-c", setup + script], cwd=self.repo, env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
        self.assertFalse(os.path.exists(os.path.join(self.fake, "violations")))
        return proc.returncode, proc.stdout.decode("utf-8", "replace")

    def app(self, path, which, bundle="com.woodruff.family.mac"):
        """An app at path, and which one it is."""
        os.makedirs(os.path.join(path, "Contents"))
        with open(os.path.join(path, "Contents", "Info.plist"), "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": bundle}, handle)
        with open(os.path.join(path, "Contents", "which"), "w") as handle:
            handle.write(which)

    def which(self, path):
        with open(os.path.join(path, "Contents", "which")) as handle:
            return handle.read()

    def flag(self, name, text=""):
        with open(os.path.join(self.fake, name), "w") as handle:
            handle.write(text)

    def flagged(self, name):
        return os.path.exists(os.path.join(self.fake, name))

    def forget(self, *paths):
        """Removes what a subtest before left: files and folders."""
        for path in paths:
            if os.path.isdir(path):
                shutil.rmtree(path)
            elif os.path.exists(path):
                os.remove(path)

    def opened(self, path):
        return [line for line in self.calls() if line.startswith("open ") and line.endswith("[%s]" % path)]

    # ------------------------------------------------------------------ the Mac app

    def install(self):
        """install_mac with the old app installed (and running unless the test stopped it) and a new build."""
        self.app(self.installed, "old")
        product = os.path.join(self.tmp, "build", "Woodruff Family.app")
        self.app(product, "new")
        return self.bash('MAC_PART=mac\ninstall_mac "%s" "signed by ABCD"' % product)

    def test_the_app_quit_for_an_install_that_fails_is_opened_again(self):
        # Quit, then the install fails: the copy next to it, moving the old one aside, or putting the new one in place.
        # The old one is still (or again) in place, and it's opened again at once: the Mac Studio's sends the family's
        # camera alerts, and it would stay closed until a later deploy worked.
        for how, flag, why in (
                ("copy", "ditto-fails", "copying the new build next to %s failed" % self.installed),
                ("aside", "mv-refuses", "couldn't move the old %s aside, so it wasn't replaced" % self.installed),
                ("in", "mv-refuses", "couldn't put the new build in place, so the old one is back")):
            with self.subTest(how):
                self.forget(self.installed, os.path.join(self.tmp, "build"), self.results,
                            os.path.join(self.fake, "calls.log"), os.path.join(self.fake, "ditto-fails"),
                            os.path.join(self.fake, "mv-refuses"))
                self.flag(flag, how)
                self.flag("running")
                status, out = self.install()
                self.assertEqual(status, 1, out)
                self.assertIn("notifyutil [-p] [com.woodruff.family.mac.quit-for-update]", self.calls())
                self.assertEqual(self.which(self.installed), "old")
                self.assertEqual(self.opened(self.installed), ["open [-g] [%s]" % self.installed])
                self.assertTrue(self.flagged("running"))
                self.assertIn("opening the Woodruff Family that was there again", out)
                rows = self.rows(self.results)
                self.assertEqual([r[:3] for r in rows], [["mac", "failed", HEAD]])
                self.assertTrue(rows[0][3].startswith(why), rows[0][3])

    def test_the_quit_notification_is_for_this_users_app_only(self):
        # A Darwin notification reaches every user's Woodruff on a Mac, and only this user's is opened again: this
        # user's name first, which only this user's Woodruff listens to, then the plain one for an app from before that.
        # Such an app quits at once as it always did, another user's too until it has the update.
        self.tool("id", LOG + 'echo 501\n')
        name = "com.woodruff.family.mac.quit-for-update"
        for old, other_old, other_quits in ((False, False, False), (True, False, False), (False, True, True)):
            with self.subTest(this_users_app_is_old=old, other_users_app_is_old=other_old):
                self.forget(os.path.join(self.fake, "calls.log"), os.path.join(self.fake, "app-is-old"),
                            os.path.join(self.fake, "other-app-is-old"))
                self.flag("running")
                self.flag("other-user-running")
                if old:
                    self.flag("app-is-old")
                if other_old:
                    self.flag("other-app-is-old")
                status, out = self.bash('quit_mac_app "$LOGDIR/quit.log"')
                self.assertEqual(status, 0, out)
                self.assertEqual([line for line in self.calls() if line.startswith("notifyutil ")],
                                 ["notifyutil [-p] [%s.501]" % name, "notifyutil [-p] [%s]" % name])
                self.assertFalse(self.flagged("running"))
                self.assertEqual(self.flagged("other-user-running"), not other_quits)
                self.assertFalse([line for line in self.calls() if line.startswith(("osascript ", "pkill "))])

    def test_an_app_that_wasnt_running_isnt_opened_by_a_failed_install(self):
        self.flag("ditto-fails")
        status, out = self.install()
        self.assertEqual(status, 1, out)
        self.assertEqual(self.which(self.installed), "old")
        self.assertEqual(self.opened(self.installed), [])
        self.assertFalse(self.flagged("running"))

    MAC_BUILD = LOG + r'''
app="build/Build/Products/Release/Woodruff Family.app/Contents"
mkdir -p "$app"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
  '<key>CFBundleIdentifier</key><string>com.woodruff.family.mac</string>' '</dict></plist>' >"$app/Info.plist"
echo "** BUILD SUCCEEDED **"
'''

    def test_a_mac_build_that_verifies_is_said_before_it_installs(self):
        # The updater sends a release to the Apple TVs and TestFlight once it builds here: said as soon as it's built
        # and verified, even when it then can't replace the app installed here.
        self.tool("xcodebuild", self.MAC_BUILD)
        self.app(self.installed, "old")
        self.flag("ditto-fails")
        status, out = self.bash("XCODE_SIGNING=1\ndeploy_mac")
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["mac-build", "ok", HEAD], ["mac", "failed", HEAD]])
        self.assertEqual(rows[0][3], "built and verified")
        self.assertTrue(rows[1][3].startswith("copying the new build next to"), rows[1][3])

    def test_a_mac_build_that_fails_says_nothing_of_a_build(self):
        self.tool("xcodebuild", LOG + 'echo "error: no such module"; echo "** BUILD FAILED **"; exit 65\n')
        self.app(self.installed, "old")
        status, out = self.bash("XCODE_SIGNING=1\ndeploy_mac")
        self.assertEqual(status, 1, out)
        rows = self.rows(self.results)
        self.assertEqual([r[:3] for r in rows], [["mac", "failed", HEAD]])
        self.assertTrue(rows[0][3].startswith("the Mac app didn't build or verify"), rows[0][3])

    # ------------------------------------------------------------------ the Apple Home helper

    def put_helper(self):
        self.app(self.helper, "old", "com.woodruff.family.homehelper")
        new = os.path.join(self.tmp, "build-helper", "Woodruff Home Helper.app")
        self.app(new, "new", "com.woodruff.family.homehelper")
        self.flag("helper-running")
        return self.bash('put_helper "%s"' % new)

    def killed(self):
        return [line for line in self.calls() if line.startswith("pkill ")]

    def test_the_helper_is_swapped_and_started(self):
        status, out = self.put_helper()
        self.assertEqual(status, 0, out)
        self.assertEqual(self.which(self.helper), "new")
        self.assertFalse(os.path.exists(os.path.join(self.apps, "Woodruff Home Helper.old.app")))
        self.assertFalse(os.path.exists(os.path.join(self.apps, "Woodruff Home Helper.new.app")))
        self.assertEqual(len(self.killed()), 1)
        self.assertEqual(self.opened(self.helper), ["open [-g] [-j] [%s]" % self.helper])
        # Quit only once the new copy was ready next to it.
        calls = self.calls()
        self.assertLess(max(i for i, line in enumerate(calls) if line.startswith("ditto ")),
                        min(i for i, line in enumerate(calls) if line.startswith("pkill ")))

    def test_a_helper_copy_that_fails_leaves_the_running_one_alone(self):
        self.flag("ditto-fails")
        status, out = self.put_helper()
        self.assertEqual(status, 1, out)
        self.assertEqual(self.which(self.helper), "old")
        self.assertEqual(self.killed(), [])
        self.assertTrue(self.flagged("helper-running"))
        self.assertIn("couldn't copy Woodruff Home Helper into /Applications", out)

    def test_a_helper_swap_that_fails_puts_the_old_one_back_and_starts_it(self):
        # It was deleted before the new one went in: when that failed, there was no helper at all, and the Mac app
        # (which starts it) had none to start.
        for how, said in (("aside", "couldn't move the old Woodruff Home Helper aside, so it wasn't replaced"),
                          ("in", "couldn't put the new Woodruff Home Helper in /Applications, so the old one is back")):
            with self.subTest(how):
                self.forget(self.helper, os.path.join(self.tmp, "build-helper"), os.path.join(self.fake, "calls.log"))
                self.flag("mv-refuses", how)
                status, out = self.put_helper()
                self.assertEqual(status, 1, out)
                self.assertEqual(self.which(self.helper), "old")
                self.assertEqual(len(self.killed()), 1)
                self.assertEqual(self.opened(self.helper), ["open [-g] [-j] [%s]" % self.helper])
                self.assertTrue(self.flagged("helper-running"))
                self.assertIn(said, out)
                self.assertFalse(os.path.exists(os.path.join(self.apps, "Woodruff Home Helper.new.app")))

    def killed_by_path(self):
        return "pkill [-U] [%d] [-f] [%s/Contents/MacOS/]" % (os.getuid(), self.helper)

    def test_the_running_helper_is_quit_by_its_path(self):
        # macOS's pkill -x compares a process's name cut to 16 characters ("Woodruff Home He"): by its whole name the
        # helper was never quit, so the new one didn't start, and the old one ran on from a bundle deleted under it.
        self.flag("running")
        status, out = self.put_helper()
        self.assertEqual(status, 0, out)
        self.assertEqual(self.killed(), [self.killed_by_path()])
        self.assertFalse(self.flagged("helper-already-running"))   # quit before the new one was opened
        self.assertTrue(self.flagged("helper-running"))             # which runs now
        self.assertTrue(self.flagged("running"))                    # and the Mac app is left alone

    def test_a_helper_this_mac_wont_open_is_quit_by_its_path_and_taken_out(self):
        # (On a Mac that installs the shared builds: one its signing profile doesn't list.)
        self.app(self.helper, "old", "com.woodruff.family.homehelper")
        self.flag("helper-running")
        self.flag("running")
        self.shared("Woodruff Home Helper %s.zip" % HEAD[:12], "a zip")
        status, out = self.bash("helper_runs_here() { return 1; }\nicloud_here() { return 1; }\nsleep() { :; }\n"
                                "install_shared_helper")
        self.assertEqual(status, 0, out)
        self.assertEqual(self.killed(), [self.killed_by_path()])
        self.assertFalse(self.flagged("helper-running"))
        self.assertFalse(os.path.exists(self.helper))
        self.assertTrue(self.flagged("running"))
        self.assertIn("still coming down from iCloud Drive", out)

    # ------------------------------------------------------------------ the builds shared in iCloud Drive

    def shared(self, name, text="old"):
        path = os.path.join(self.share, name)
        with open(path, "w") as handle:
            handle.write(text)
        return path

    # share-manifest reads the app's signature: stood in for here, with the rest of signing.py as it is.
    SHARE = """
signing() {
  if [ "$1" = share-manifest ]; then
    while [ $# -gt 0 ]; do if [ "$1" = --out ]; then echo '{}' >"$2"; fi; shift; done
    return 0
  fi
  python3 -I "$SIGNING" "$@"
}
MAC_OK=1
share_mac
"""

    def test_sharing_removes_the_older_builds(self):
        self.app(self.installed, "this one")
        older = [self.shared("Woodruff Family %s.%s" % (sha, ext)) for sha in ("aaaaaaaaaaaa", "bbbbbbbbbbbb")
                 for ext in ("zip", "json")]
        status, out = self.bash(self.SHARE)
        self.assertEqual(status, 0, out)
        for path in older:
            self.assertFalse(os.path.exists(path), path)
        self.assertEqual(sorted(os.listdir(self.share)), ["Woodruff Family %s.json" % HEAD[:12],
                                                          "Woodruff Family %s.zip" % HEAD[:12]])
        self.assertEqual(self.rows(self.results), [
            ["share", "ok", HEAD, "shared in iCloud Drive as Woodruff Family builds/Woodruff Family %s.zip" % HEAD[:12]]])

    def test_older_builds_that_cant_be_removed_are_said(self):
        # Removing them was never checked, and the share said "ok" all the same: 250 builds piled up in iCloud Drive.
        self.app(self.installed, "this one")
        stuck_zip = self.shared("Woodruff Family aaaaaaaaaaaa.zip")
        gone_json = self.shared("Woodruff Family aaaaaaaaaaaa.json")
        gone_zip = self.shared("Woodruff Family bbbbbbbbbbbb.zip")
        stuck_json = self.shared("Woodruff Family bbbbbbbbbbbb.json")
        self.flag("rm-refuses", stuck_zip + "\n" + stuck_json + "\n")
        status, out = self.bash(self.SHARE)
        self.assertEqual(status, 0, out)
        self.assertTrue(os.path.exists(stuck_zip) and os.path.exists(stuck_json))
        self.assertFalse(os.path.exists(gone_zip) or os.path.exists(gone_json))
        why = "rm: %s: Operation not permitted" % stuck_json
        self.assertEqual(self.rows(self.results), [
            ["share", "ok", HEAD, "shared in iCloud Drive as Woodruff Family builds/Woodruff Family %s.zip; 2 older files "
                                  "couldn't be removed: %s" % (HEAD[:12], why)]])
        self.assertIn("WARNING: 2 older files in %s couldn't be removed" % self.share, out)
        with open(os.path.join(self.logs, "mac-share.log")) as handle:
            self.assertEqual(handle.read().splitlines(), ["rm: %s: Operation not permitted" % stuck_zip, why])

    def test_the_helpers_older_zips_that_cant_be_removed_are_counted(self):
        # The helper's sharing (after the Mac app's build, on the Mac Studio): it put rm's errors nowhere.
        self.tool("xcodebuild", LOG + 'mkdir -p "build-helper/Build/Products/Release-maccatalyst/Woodruff Home Helper.app"\n')
        self.app(self.helper, "old", "com.woodruff.family.homehelper")
        stuck = self.shared("Woodruff Home Helper 111111111111.zip")
        gone = self.shared("Woodruff Home Helper 222222222222.zip")
        self.flag("rm-refuses", stuck + "\n")
        status, out = self.bash('build_install_helper\necho "stuck: $SHARE_STUCK ($SHARE_STUCK_WHY)"')
        self.assertEqual(status, 0, out)
        self.assertTrue(os.path.exists(stuck))
        self.assertFalse(os.path.exists(gone))
        self.assertTrue(os.path.exists(os.path.join(self.share, "Woodruff Home Helper %s.zip" % HEAD)))
        why = "rm: %s: Operation not permitted" % stuck
        self.assertIn("WARNING: 1 older file of Woodruff Home Helper in iCloud Drive couldn't be removed: " + why, out)
        self.assertIn("stuck: 1 (%s)" % why, out)
        with open(os.path.join(self.logs, "helper-build.log")) as handle:
            self.assertIn(why, handle.read())

    # ------------------------------------------------------------------ the wait before the app is quit

    def wait_until(self, **environ):
        """The time wait_until_idle has updater.py wait-idle wait until at the latest, or None when it doesn't."""
        with open(os.path.join(self.repo, "scripts", "updater.py"), "w") as handle:
            handle.write("import sys\nprint('wait-idle', ' '.join(sys.argv[1:]))\n")
        start = int(time.time())
        status, out = self.bash("wait_until_idle", **environ)
        self.assertEqual(status, 0, out)
        found = re.findall(r"wait-idle wait-idle --until (\d+)", out)
        return (int(found[0]), start) if found else (None, start)

    def test_the_wait_is_counted_from_just_before_the_app_is_quit(self):
        # From the updater, how long (counted from now: its build may have taken half an hour); from an older one, a
        # time (counted from the deploy's start).
        for given in ("600", "0600"):
            until, start = self.wait_until(WOODRUFF_DEPLOY_IDLE_FOR=given, WOODRUFF_DEPLOY_IDLE_UNTIL="1700000000")
            self.assertTrue(start + 600 <= until <= int(time.time()) + 600, (given, until, start))
        self.assertEqual(self.wait_until(WOODRUFF_DEPLOY_IDLE_UNTIL="1700000000")[0], 1700000000)
        self.assertEqual(self.wait_until(WOODRUFF_DEPLOY_IDLE_FOR="10m", WOODRUFF_DEPLOY_IDLE_UNTIL="1700000000")[0],
                         1700000000)
        self.assertIsNone(self.wait_until()[0])
        self.assertIsNone(self.wait_until(WOODRUFF_DEPLOY_IDLE_FOR="soon")[0])

    # ------------------------------------------------------------------ the TestFlight notes' log

    @unittest.skipUnless(os.path.exists("/usr/bin/python3"), "deploy.sh runs the notes with /usr/bin/python3")
    def test_the_testflight_notes_log_is_kept_short(self):
        with open(os.path.join(self.repo, "scripts", "testflight_notes.py"), "w") as handle:
            handle.write("import sys\nprint('notes for build', sys.argv[2])\n")
        logs = os.path.join(self.tmp, "home", "Library", "Logs", "Woodruff Family")
        os.makedirs(logs)
        log = os.path.join(logs, "testflight-notes.log")
        with open(log, "w") as handle:
            handle.write("x" * (1024 * 1024 + 1))
        status, out = self.bash("BUILD_NUMBER=412\ntestflight_notes_later\nwait")
        self.assertEqual(status, 0, out)
        self.assertEqual(os.path.getsize(log + ".1"), 1024 * 1024 + 1)
        with open(log) as handle:
            self.assertEqual(handle.read(), "notes for build 412\n")
        # Under a megabyte: added to.
        status, out = self.bash("BUILD_NUMBER=413\ntestflight_notes_later\nwait")
        with open(log) as handle:
            self.assertEqual(handle.read(), "notes for build 412\nnotes for build 413\n")
        self.assertEqual(os.path.getsize(log + ".1"), 1024 * 1024 + 1)


if __name__ == "__main__":
    unittest.main()

# Woodruff Family

Native SwiftUI apps for iPhone, iPad and Mac (iOS 26, macOS 26) that control the family's TVs and smart home.
All work happens on `claude/native-apps`; `README.md` explains the apps, the build and how the devices update.

## Shipping

Every feature request or bug fix ends with exactly one release:

1. The final commit of the request has `[release]` in its message and is pushed to `claude/native-apps`.
2. CI (`.github/workflows/build.yml`) runs the quick `check` job (the script tests and the alert rules' Swift
   tests, a minute or two); once it passes, the `release` job fast-forwards the `release` branch to that commit. The
   full `build` job still runs alongside for the record, but nothing waits for it: the Mac Studio's own build is the
   gate, and when it fails nothing is installed anywhere (so parse-check every changed Swift file before pushing a
   `[release]` commit).
3. Every device then updates itself. Each Mac's updater (`scripts/updater.py`, within about a minute) sees the new
   `release`: the Mac Studio builds and installs the Mac app, installs the iPhone app on both iPhones and shares
   its Mac build in iCloud Drive; the other Macs install that build, or build it themselves. The Mac Studio then
   builds the Apple TV app and installs it on both Apple TVs over the home network, each once no film is on screen
   there (it looks again at every check).

- When the owner reports something broken or says to fix it, fix it and ship it in the same turn. Don't end by
  asking whether to ship, and don't offer the fix as an option: the answer is always yes.
- Never deploy through remote sessions, and never ask the user to run `scripts/deploy.sh` on each device. The
  release is the deploy, for the Apple TVs too: no install commands to paste.
- GitHub keeps the code, the releases and the files. It isn't the family's test bench, and the owner isn't made to
  wait on it (his words, 21 December 2026, twice: "we're not waiting on that GitHub", "no testing there"). Run what
  `check` runs yourself before a `[release]` push (the script tests anywhere; `swift test` in `Packages/AlertRules`
  where there's a Swift: Foundation only, silent; a cloud session can unpack swift.org's 6.0.3 for Ubuntu 24.04 in its
  scratch folder, which runs them and `swiftc -parse` too), and when GitHub is slow or refusing jobs move `release`
  yourself (`git push origin <sha>:release`, a fast-forward): the Mac Studio builds at once. Its
  jobs still run on every push. Hold nothing for them and bring them up only when one is red, with one exception he
  hasn't been asked to drop: the cameras' simulator check (Rules, below) is still read before a release that touches
  the cameras' views, since nothing else catches the black big view.
- Never put `[release]` on a work-in-progress commit. Any commit whose message contains it (in any case, anywhere
  in the message) ships to the whole family once it builds, so don't mention it in other commit messages either.
  Commits without it are built but not shipped.
- After pushing, check that the `release` job in that commit's Actions run went green (for example
  `gh run list --branch claude/native-apps`, then `gh run watch <id>`), and tell the user so: "Released abc1234
  (build 412)". The apps show the same build in Settings > General. If the Mac Studio's build failed (its status
  says so), nothing was installed: fix it and push a new `[release]` commit. If the `release` job failed for a one-off reason such as a network error,
  re-run it (`gh run rerun <id> --failed`).
- Only the alert rules' Swift tests (`Packages/AlertRules`, Foundation only, run on Linux in `check`) hold a release.
  The other Swift tests don't (they need a Mac, and nothing waits for the `build` job). So also look at that
  run's `build` job once it ends: when its "WoodruffKit tests" step is red, fix it and ship again in the same turn.
- If the `release` job says GitHub won't let its token move `release` past a change to `.github/workflows`, push
  it yourself once the build job is green: `git push origin <sha>:release` (a fast-forward, never `--force`).
- To ship a commit that's already pushed: Actions > Build apps > Run workflow on `claude/native-apps` with "Ship
  this commit to every device" ticked, or `gh workflow run build.yml --ref claude/native-apps -f release=true`.
- Rollback: `git push --force origin <good sha>:release`. Every device goes back to that build, and the next
  `[release]` push moves `release` forward again.

## Rules

- The team (D8D94SXAG6) is a paid Apple Developer account. Only the Mac Studio signs: `scripts/deploy.sh
  --xcode-signing` (which its updater uses) lets Xcode's signed-in account sign the apps (Mac, iPhone, Apple TV) and renew a
  revoked or expired certificate and the profiles by itself. No other Mac signs with `-allowProvisioningUpdates`, and nothing
  creates, revokes, imports or exports certificates or keychain items by hand or adds `keychain-access-groups`.
- The install link is the owner's choice and stays: after each release the Mac Studio publishes the iPhone app
  as the GitHub release `install-link` on this (public) repository, and the `gh-pages` branch is the one-button page
  that installs it (README, "The install link"). Nothing else from here is published: no other release, page, link
  or upload without the owner saying so for Woodruff by name. (The owner runs other apps' sessions too, and a
  request meant for one of those has landed here before.)
- The iPhone app's bundle id is always `com.blakew316.woodruff` (`scripts/deploy.sh` sets it). Another id loses
  the TVs' pairings. The Apple TV app's is `com.blakew316.woodruff.tv`.
- A new iPhone or iPad: the owner gives its Identifier (UDID), it goes in as a line of `scripts/apple-devices.txt`,
  and the release does the rest: the Mac Studio adds it to Apple's device list before it builds
  (`scripts/register_devices.py`), sets aside the profiles Xcode saved without it so Xcode fetches new ones, and the
  build's log says whether it's signed for it ("Signed for …": until that line is there it isn't, whatever was
  added). The owner isn't sent to developer.apple.com, and nobody adds a device to Apple's list by hand with the Mac
  Studio's key. README, "Adding an iPhone or iPad", has what's left for the device itself (the install link,
  Developer Mode, the family code).
- The Apple TV app keeps `playing.crumb` in its settings while a film is open (`PlayCrumb`), renewed every ten
  seconds. The Mac Studio's updater reads it off each Apple TV to leave a film alone: keep it written that way.
  It keeps `open.crumb` the same way while Woodruff is the app on screen (`OpenCrumb`): the updater opens Woodruff
  again after an update only where that note is fresh.
- Swift 5.10 with `SWIFT_STRICT_CONCURRENCY: minimal`, iOS 26 and macOS 26 SDKs. Parse-check every changed Swift
  file (`swiftc -parse`) and treat CI as the real compile.
- `scripts/deploy.sh` runs under macOS's `/bin/bash` 3.2: no associative arrays, `mapfile`, `${x,,}`, `&>>` or
  `wait -n`. `scripts/updater.py` and `scripts/signing.py` run under Apple's `/usr/bin/python3` (3.9): standard
  library only, no 3.10+ syntax. The Macs run the released `updater.py`, so a broken one stops every Mac from
  updating, even to the fix. Run `python3 -m unittest discover -s scripts/tests -p 'test_*.py'` after changing a
  script; CI runs it too, and a failure there blocks the release.
- The Apple TV's DTS and Dolby TrueHD decoder is `Packages/FilmSound/FilmSound.xcframework` (FFmpeg's decoders, LGPL;
  README, "How it's built"). GitHub builds it, never the family's Macs: change `scripts/build_filmsound.sh` or
  `Packages/FilmSound/Sources`, push, wait for "Build FilmSound" to go green, then copy the framework,
  `BUILD-INFO.txt` and `COPYING.LGPLv2.1` from the branch `filmsound-built` into `Packages/FilmSound` and commit them.
  It stays linked weakly (`project.yml`): the app must start without it.
- `Packages/FilmHeights` (overhead sound for TrueHD Atmos and DTS:X on the Apple TV) is mostly other people's work
  under their own licences: AetherEngine's code, LibTrueHD's library and, in `Packages/FilmSound/patches`,
  FFmpegBuild's patch. The owner approved those three by name. Its `README.md` says what comes from where: keep it
  true, keep the licence files with it, and bring in nothing else from outside without the owner saying so.
- The LG TV goes with the group, always. Its app is the webOS port of the Google TVs' app (`Blakew316/woodrufffiles`),
  in the private repository `Blakew316/woodrufffiles-webos` (`webos/`). Whatever changes in the Google TVs' app goes
  into the webOS port in the same request, and that request isn't done until both have their release (a push to the
  port's `main` publishes `webos-N`). Nobody presses anything: the Mac app on a Mac that can reach the LG over SSH
  installs a newer `webos-N` by itself (`WebOSAutoUpdate`, half a minute after the app opens, every ten minutes, and
  as an LG that was off comes on; what it did and why it couldn't is in
  `~/Library/Logs/Woodruff Family/lg-updates.log`). No SSH key or token goes into a repository.
  Since 21 December 2026 GitHub refuses to run the port's jobs (its notice: the account's payments or spending limit;
  the port is the family's only private repository), so a push to its `main` publishes nothing. `webos-64` was built
  on the Mac Studio instead: a fresh clone of `main` in a temporary folder, `npm ci`, the version set in
  `app/appinfo.json` as the workflow sets it, `npm run package` (a build, silent), then that Mac's own `gh`
  (`gh release create webos-N --target <sha> --title "Woodruff Family for webOS 2.0.N" --notes "" --latest` with the
  five files the workflow uploads). A cloud session can't create a release itself. Number it above every `webos-N`
  out and not above GitHub's latest run number for the port, so GitHub's own numbers are still ahead when it runs the
  jobs again (a run numbered below the newest one out publishes nothing). The same steps in a cloud session rebuilt
  `webos-63` byte for byte as GitHub built it, so a second build there is a fair check of the Mac's: only `control`
  differs between the two.
- A Mac-only request doesn't change the iOS app.
- No decorative icons in menus or rows. Keep UI text plain and short.
- Don't ask the user to review screenshots.
- On the iPhone a camera's one picture view is put in its frame by `StageHost` (`NestCameras.swift`) and nothing
  else: the big view's frame has it while it's up. Any other code that moves it brings back the black big view with
  "Live" on it (every iPhone, up to build 1036; build 1034 was a fix for a cause nobody had seen). GitHub opens the
  app's tile into its big view in a simulator on every push and prints where the picture's view ended up
  (`camera-view.yml`, `CameraStageCheck`): read those lines before a release that touches the cameras' views.
- Nothing run on one of the family's Macs to check something makes a sound or touches its volume. The Mac Studio is
  the owner's own computer and he's at it. The film player's tests (`Packages/WoodruffKit`) played their films' sound
  out of its speakers twice (the second time on 11 December 2026, after a note about the first kept in a session's
  memory hadn't reached the next session): they're muted now, and they're GitHub's to run (`build`), not the Mac
  Studio's. A simulator plays through the Mac's speakers too. What's run there for a check is a compile, or something
  known to be silent; anything else is said to the owner before it starts, not after he hears it.

## Films from Google Drive

Every device in the family shares one daily download allowance from Google Drive, and as far as anyone can tell
Google counts what a request asks for, not what is taken. A player that asks for a film "from here to the end" (every
stock one does: AVPlayer, Media3, a `<video>`, ffmpeg) uses it up within a few starts and skips, and then no device in
the house plays anything for up to a day ("downloadQuotaExceeded"). It was fixed app by app and brought back by the
next new one: the Google TVs and the LG on 17 November 2026; then the Mac Pro's app (`Blakew316/macproshows`), its
converter and the Android tablet's app (`Blakew316/woodrufffamilyandroid`), all written on 28 November straight at
Drive with stock players.

- Nothing reads a film from Drive except in pieces that name their end (64 MB at most), each with the sign-in of the
  moment. Here that is `App/Shared/Drive/DriveStream.swift`; the TVs' is `player/DriveRanges.kt`, the LG's
  `webos/service/src/drive.js`, the Mac Pro's `Sources/DriveDoor.swift` and `relay/relay.py`, the tablet's
  `DrivePieces.kt`. No player and no ffmpeg is ever handed Google's address.
- The same goes for anything new anywhere in the family (an app, a tool, a script, a converter, a new repository):
  before its first release it has a test that counts what it asks of Google, and none of its requests is open-ended.
- Tests against a stand-in show the code does what it should. Only the device shows it's fixed. Say which of the two
  has been seen, and never call a fix confirmed that hasn't run on the device.
- Published isn't installed: say which build each device is on from what the device itself reports, not from what was
  released.

## The updater on each Mac

The user sets it up once per Mac, in Terminal in the repository folder:

- Mac Studio (it builds, and the iPhones and Apple TVs are paired with it): `python3 scripts/updater.py install --role hub`
- MacBook Pro: `python3 scripts/updater.py install --role follower --build-fallback`
- Mac Studio 2 (Apple revoked its certificate, so it can't build): `python3 scripts/updater.py install --role follower`

To see how a Mac is doing: `python3 scripts/updater.py status` (the Mac app's Settings window, ⌘, then General, shows
the same).
When a device doesn't update, that status says why. The updater's logs are in `~/Library/Logs/Woodruff Family/`
on each Mac.

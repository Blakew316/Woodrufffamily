# Woodruff Family for iPhone, iPad and Mac

One native app for every TV in the house. It replaces the bookmarked phone page: it's the remote for every TV,
shows what's playing and how each TV is doing, sends messages, manages Family Memories and the Drive library,
and pushes updates to every TV.

It talks to the TVs exactly as the phone page does, through the `/api` routes of
[woodrufffiles](https://github.com/Blakew316/woodrufffiles) (Android TV / Google TV) and
[woodrufffiles-webos](https://github.com/Blakew316/woodrufffiles-webos) (LG). The TVs need no changes.

## What it does

It looks and works like the Woodruff phone page, rebuilt natively with Liquid Glass (iOS 26 and macOS 26 Tahoe):
the same five sections, as tabs on iPhone and a sidebar on the Mac.

| | |
|---|---|
| **Remote** | One remote for every TV. The TV name at the top switches TVs, or **All TVs** sends each key to every TV that's on. Round clickpad (tap, swipe, hold to repeat, hold OK for Menu), Back, Home, Play/Pause, Mute, a volume rocker that repeats while held, Netflix and YouTube, and typing into the TV's text box. On LG TVs connected directly, and on Google TV and Android TV sets paired with the Android TV remote (the TV's page, Remote for Every App: the TV shows a code), it reaches every app, not just Woodruff, and Power turns the TV on and off. On the Mac, the keyboard is the remote. |
| **Watch** | Movies and TV Shows from the TV's Google Drive, like the Apple TV app: a featured billboard, Continue Watching, Recently Added, grids with sort/genre/unwatched, search, title sheets with seasons and episodes. Play on the remote's TV, **Play On** any TV, or **Watch Together on All TVs**. What's playing rides above the tab bar with ↺10, Play/Pause and 30↻. |
| **Send** | A message to TV screens and phones, or kept on every TV's Home; Photos & Files on the TV; Open a Link; Start Photo Slideshow. |
| **Memories** | Family Memories edge to edge. Add from Photos (shrunk to the TV's size, keeping when each was taken). Full-screen viewer; **Show on TV** follows as you swipe. |
| **Settings** | Five rows (and Send, on iPhone, where it has no tab). **TVs**: every TV's state, what's playing and health (each TV's page has its screen, controls, every problem with its fix, sign-ins, updates, Link Again, LG direct control), **Software Update** (every TV's version against the newest release, Update All, and Check Now, which has every TV look for itself too; the Mac installs LG updates over SSH), and Pause, Mute or Woodruff Home on all of them. **Smart Home**: speakers, lights, cameras, devices and the Wi‑Fi, each renamed, given its room and signed in on its own page. **Notifications**: this device's alerts, the doorbell and cameras, Instant iPhone Alerts (set up on a Mac), recent messages. **Accounts**: what the TVs sign in to: Google Drive, Movie Posters, Nest Cameras, Mail. **General**: Away From Home, Shortcuts, Sync Across Devices, the TV's last crash (and the Mac's key click). |

Try it without a TV: run with the launch argument `-demo YES` (sample TVs, library and photos).

## Pairing

The app finds Woodruff TVs on the Wi-Fi by itself (Bonjour `_woodruff._tcp`). To pair, scan the QR code on a
TV's **Phone connection** screen (iPhone), paste its link (`http://…/?k=…`), or pick the TV from the list and
type its key. **Pairing one TV is enough**: every TV linked to it appears too, and is controlled through it.
Pair a second TV so the rest stay reachable when the first is off.

## Build and install

**For the family's own Macs and iPhones, don't follow these steps:** they update themselves (see
[Deploying to the family's devices](#deploying-to-the-familys-devices)). The family iPhones always keep the bundle
identifier `com.blakew316.woodruff` (another one loses the TV pairings), and nobody needs to sign in to Xcode
(Xcode's automatic signing is what made new certificates and broke the other Macs' signing).

You need a Mac with Xcode 16 or newer and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
git clone https://github.com/Blakew316/Woodrufffamily && cd Woodrufffamily
git checkout claude/native-apps
xcodegen generate
open WoodruffFamily.xcodeproj
```

**iPhone (by cable):** plug the iPhone in and unlock it. In Xcode:
1. Choose the **WoodruffFamily** scheme and your iPhone.
2. Under the target's **Signing & Capabilities**, pick your team (Xcode → Settings → Accounts → add your Apple ID) and change the bundle identifier to something unique, e.g. `com.yourname.woodruff`.
3. Press **Run**.

The first time, turn on Developer Mode on the iPhone (Settings → Privacy & Security), and trust your Apple ID
under Settings → General → VPN & Device Management. With a free Apple ID the app has to be reinstalled every
7 days; a paid developer account makes that a year.

**Mac:** choose the **WoodruffFamilyMac** scheme and **My Mac**, then press Run, or copy the built app to /Applications.

Every push builds both apps on GitHub's macOS runners (`.github/workflows/build.yml`): it checks the deploy
scripts (`deploy.sh`'s syntax and the tests in `scripts/tests`), runs WoodruffKit's tests and builds the iOS app for
the simulator and for devices (unsigned), and the Mac app. Builds are attached to each run. When the commit is a
release, it then ships it to every device (see below).

## Deploying to the family's devices

The family's Macs, iPhones and Apple TVs update themselves. Once each Mac is set up, nobody has to run anything on
them, and nothing needs a remote session.

**How a release happens.** A commit pushed to `claude/native-apps` with `[release]` in its message is a release.
CI's quick check runs the scripts' tests and the alert rules' tests (`Packages/AlertRules`), and only if they pass
does it move the `release` branch to that commit; the Mac Studio's own build is the gate after that. Commits
without `[release]` are built but not shipped. To ship a commit that's already pushed, open **Build apps** in the
repository's Actions tab, choose **Run workflow** and tick **Ship this commit to every device**. To go back to an
earlier build, move `release` back to it: `git push --force origin <commit>:release`.

**What each Mac does.** Every 5 minutes, and when its user logs in, each Mac's updater (`scripts/updater.py`)
looks at `release` and brings that Mac up to date when it isn't. `scripts/deploy.sh` does every build:

- **The Mac Studio** builds and installs the Mac app, and shares that build in iCloud Drive for the other Macs. It
  also builds and signs the iPhone app once, and installs it on each iPhone paired with it; and the Apple TV app
  once, for each Apple TV paired with it.
- **Mac Studio 2** can't sign (Apple revoked its certificate), so it installs the build the Mac Studio shared. It
  depends on iCloud Drive: it needs iCloud Drive on, with the same Apple ID as the Mac Studio, and it gets each
  update only once the Mac Studio has shared it.
- **The MacBook Pro** installs the Mac Studio's build too. If none it can use has arrived 30 minutes after it first
  saw the release, it builds its own.

A Mac doesn't replace Woodruff Family while someone is using it (the app is in front and the keyboard or mouse was
used in the last 2 minutes). It waits, but no longer than 30 minutes after it first saw the release. A Mac on
battery below 30% puts off building; installing a shared build still goes ahead.

**The iPhones** get each release from the Mac Studio when they're on the home Wi-Fi while the Mac Studio is awake.
The Mac Studio keeps trying until both have it, and it doesn't open the app on them. So keep the Mac Studio awake
with its user logged in (a locked screen is fine). Like the Apple TVs, TestFlight and the install link, they get a
release only once its Mac app has built on the Mac Studio: a release whose Mac app doesn't build there goes nowhere.

**The Apple TVs** get each release from the Mac Studio too, over the home network (no cable, awake or asleep).
Installing closes the app on an Apple TV, so the Mac Studio first asks each one whether a film is on screen (the app
keeps a note of the film in its settings, renewed every ten seconds), and leaves that Apple TV alone until the film
is closed or the app is put away, looking again at every check. It doesn't open the app afterwards, so an Apple TV
that's asleep stays asleep; one with the app open on a page other than a film sees it close, and has the new build
when it's opened again. An Apple TV already on the build (installed by hand) is left as it is, and one is called up
to date once it says itself that it has the build. The Apple TVs are paired with the Mac Studio once, in Xcode's
Devices window, as the iPhones are.

**Settings → General** shows which build a device has ("Build 412 · e7d8293"). On a Mac, the app's own Settings
window (Woodruff Family > Settings…, ⌘,) has the rest under General: the remote's key click, and how its updates are
going (on the Mac Studio, each iPhone's and Apple TV's too), with **Check for Updates Now** (**Check for Updates…** in the Woodruff
Family menu does the same). Its Notifications tab has the alerts that Mac shows.

**Setting up a Mac (once).** In Terminal, in the repository folder, run the line for that Mac:

```sh
python3 scripts/updater.py install --role hub                        # the Mac Studio
python3 scripts/updater.py install --role follower --build-fallback  # the MacBook Pro
python3 scripts/updater.py install --role follower                   # Mac Studio 2
```

On Mac Studio 2 and the MacBook Pro, which install the Mac Studio's build from iCloud Drive, also give Python Full
Disk Access (System Settings > Privacy & Security > Full Disk Access, add `Python.app` from
`python3 -c 'import sys; print(sys.executable)'`'s framework). macOS lets Terminal read iCloud Drive but not the
updater when it runs by itself; without this, `status` says so and the Mac waits until someone runs it by hand.

It saves its settings (running it again keeps what was added to its `config.json` by hand, such as
`"testflight": false`), adds a LaunchAgent for that Mac's user
(`~/Library/LaunchAgents/com.woodruff.family.updater.plist`), starts it and says what it did. If the checkout
doesn't have `scripts/updater.py` yet, get it first with
`git fetch origin claude/native-apps && git checkout claude/native-apps && git pull --ff-only origin claude/native-apps`.

On a Mac with the updater:

- `python3 scripts/updater.py status` says what `release` is at, what this Mac has and, on the Mac Studio, what
  each iPhone and Apple TV has, with the end of its log. Add `--json` for the status file the app reads.
- `python3 scripts/updater.py now` checks right away instead of waiting up to 5 minutes.
- `python3 scripts/updater.py uninstall` stops it on that Mac. Add `--purge` to also delete its status, kept builds
  and logs.

**Logs** are in `~/Library/Logs/Woodruff Family/`: `updater.log` says what the updater did and why, and there's a
`deploy-<time>.log` for each update (the newest 10 are kept).

**Signing.** Nothing here asks for an Apple ID, makes, imports, revokes or changes certificates or profiles, or runs
`-allowProvisioningUpdates`, so one Mac's update can't break another's signing. When the iPhone profiles or a Mac's
signing certificate expire, or the certificate is revoked, the update says so and skips what it can't sign; only
then does someone need to sign in to Xcode once on that Mac. The same goes for an iPhone the profiles don't list
yet. The current iPhone profiles expire on November 4, 2027; each Mac's certificate has its own date, and
`deploy.sh` warns 30 days ahead.

Woodruff Home Helper (Apple Home on the Macs) is development-signed by the Mac Studio, so it opens only on Macs
registered under Devices at developer.apple.com. A Mac that isn't registered skips the shared helper; once it's
registered, the Mac Studio's next build includes it.

### Adding an iPhone or iPad

The app runs on iPhone and iPad (iOS and iPadOS 26). To add one:

1. Its Identifier (UDID) and a name go in as a line of `scripts/apple-devices.txt`. Finder shows the Identifier under
   the device's name when that line is clicked, on any Mac it's plugged into; so does Xcode's Devices and Simulators
   window. Nobody goes to developer.apple.com: before each iPhone build the Mac Studio adds the devices in that file
   that Apple's device list doesn't have (`scripts/register_devices.py`, with its App Store Connect key), and the
   build's log says whether Xcode signed the build for each of them ("Signed for …", or "Not signed for …"). Only a
   Mac Studio without that key says it couldn't; then it's registered by hand at developer.apple.com → Certificates,
   IDs & Profiles → Devices → + (platform iOS, its Identifier).
2. The next release's iPhone build is the one that can be signed for it; Check for Updates Now alone doesn't do it
   (the build it reuses was signed before the device was on Apple's list). Xcode goes on signing with the profile it
   saved on the Mac Studio, which doesn't list a device added this way (build 1043 added an iPhone and was signed with
   a profile of 1 December). So before that build the Mac Studio also moves Xcode's saved profiles for the iPhone app
   that lack the device into `~/Library/Application Support/Woodruff Family/Profiles set aside`, and Xcode fetches
   them afresh. A build that fails gets them back before it's tried again, and after three builds in a row that
   weren't signed for a device it's left alone and the log says so. "Signed for …" in that build's log is the only
   thing that says it worked.
3. On the device, the install link below puts that release's app on it, with nothing plugged in. The app opens once
   Settings → Privacy & Security → Developer Mode is on (the device restarts); iOS shows that switch once such an app
   is on the device or the device has been plugged into a Mac with Xcode.
4. For the Mac Studio to install every release on it from then on: plug it into the Mac Studio once, unlock it and
   tap Trust (in Xcode, Window → Devices and Simulators shows it; tick "Connect via network"). The release after that
   includes it.
5. In the app: the family code, on its first screen.

### Updates away from home (TestFlight)

The Mac Studio installs the iPhone app directly only while a phone is on the home Wi‑Fi. So that every iPhone and
iPad updates anywhere, on Wi‑Fi or cellular, it also archives each release and uploads it to TestFlight
(`scripts/deploy.sh --xcode-signing testflight`, run by its updater). Set up once:

1. At [App Store Connect](https://appstoreconnect.apple.com) choose Apps, +, New App: iOS, name Woodruff Family,
   bundle ID `com.blakew316.woodruff`, any SKU.
2. In the app's TestFlight tab, add an internal testing group and add each family member's Apple Account (they must
   be users of the team in Users and Access).
3. On each iPhone and iPad, install TestFlight from the App Store, accept the invite, open Woodruff Family there,
   and turn on Automatic Updates.

The camera alerts' notification extension (`com.blakew316.woodruff.notifications`) needs the App Groups capability
with `group.com.woodruff.family` on its identifier at developer.apple.com (Identifiers, the id, App Groups,
Configure). Without it the build leaves the group off the extension alone: alerts then show the small picture the
Mac puts in the push, but can't fetch the full clip.

The widgets (`com.blakew316.woodruff.widgets`) need Push Notifications on their identifier, which Xcode's signing on
the Mac Studio normally turns on by itself (else at developer.apple.com: Identifiers, the id, Push Notifications). A
moment after an alert from a camera they show (the doorbell and the driveway), the Mac Studio then sends a push that
has iOS reload the camera widgets, even with Woodruff closed. Without it the build leaves push off the widgets alone:
they then update from the alert itself, which iOS can put off once a widget has used its reloads for the day.

The camera alerts ("Person seen", "Someone's at the door") are Time Sensitive, so they come through Sleep and the
other Focuses as Google Home's do: the Mac's push asks for it on each first alert (its quiet updates stay passive),
and so does an iPhone's own alert when the push didn't come. The app (`com.blakew316.woodruff`) needs the Time
Sensitive Notifications capability on its identifier, which Xcode's signing on the Mac Studio normally turns on by
itself (else at developer.apple.com: Identifiers, the id, Time Sensitive Notifications). No build goes without it:
when Apple refuses it, the iPhone build and the TestFlight upload fail and say so, even if the error names the app
group too, and the iPhones keep the build they have. A retry without the app group comes only after an error that
names the group.

An alert held down on an iPhone or iPad has **Live**, which opens the camera on its stream; a tap on it opens the
moment as before. On the Mac the alert's picture stays in a corner of the camera's window once the stream is on (a
click makes it the whole window, another goes back to live). The Apple TV plays two soft notes when the doorbell rings
and Woodruff is on screen; while an alert's card is up there, Play/Pause on the remote opens its camera (the card
says so).

The Mac Studio sends the pushes. When it can't be found from home (off, asleep or off the network), another of the
family's Macs sends in its place until it's back (`PushStandIn`): about three minutes after a Mac Studio that stopped
cleanly, up to about eight after one that dropped off the network without a word. That Mac is at home (behind a
router it was behind while it heard the Mac Studio, or with a TV answering it), has the push key and has Send from
This Mac on. A desktop goes before a MacBook off its charger, and the Mac that has the job keeps it; a MacBook that
had it and is opened on another network stops at once. The Macs hear each other on the Wi‑Fi
(`_woodruffrelay._tcp`, which the Mac app must list among its Bonjour services in `project.yml`: without it none
heard another, and none stood in). While another Mac sends, an iPhone's alert has the push's small picture, and
vehicle alerts, the Apple TVs' alerts and the pictures on the TVs' cards wait for the Mac Studio. A Mac Studio whose
Woodruff is open but frozen is quit and opened again by its updater: the app writes the time and its process id every
20 seconds from the moment it starts (`AliveNote`), and one that has written nothing for three minutes, at two looks
in a row, is taken for stuck. The updater goes only by what the process now running wrote, so a healthy app isn't
quit after a rollback to a build that writes nothing. When three alerts in a row reach an iPhone without a push (they
came late, and only because Woodruff was open there), Settings on that iPhone says so under Needs Attention, with
what it found when it looked (said for an hour after): the Mac Studio not answering, or on and sending nothing (those
alerts turned off there, or Send from This Mac off).

The alert's picture is cleared of fog on the Mac before it goes out (`PictureTone`). It is judged by its body, all
but its darkest and lightest 3%: one dark thing and one bright thing in a picture grey all over (a room under night
vision) used to make it count as clear. Somebody in the porch's shade against a sunlit street is brought out too,
by the close-up's own part of the picture, when the person was found in the picture. It is held back when the
close-up round them isn't bright or their head is lit: dark clothes in the sun aren't shade. An alert that came with
a picture too small for its place (the push's own)
has it replaced by the full-size one as soon as that arrives, on the iPhone's alert and on a TV's card. The event's
video is cleared the same way as it plays (`ClipTone`: one curve for the whole clip, so it doesn't flicker; the file
stays as the camera made it).

Google allows the family about ten camera commands a minute. The TVs count theirs together (`POST
/api/camera-commands`, each device's own, as ages), and the Mac tells every TV its own, so a TV waits rather than
start a stream Google would refuse. An iPhone or iPad tells the TVs its own too. The ones its notification add-on
sends with Woodruff closed (a snapshot for an alert's picture) can't reach a TV from there: they're told when
Woodruff is next opened on that iPhone, if that's within the minute.

Until the app exists in App Store Connect the upload says "Not Set Up" in the Mac app's Settings window (⌘,) under
General and is tried again every 6 hours (or at Check for Updates Now). To turn uploads off, add `"testflight": false` to the
updater's `config.json`. TestFlight builds use Apple's production push service, so Instant iPhone Alerts need a push
key enabled for Sandbox & Production.

### The install link (no TestFlight, no home network)

A third way for an iPhone or iPad to get the newest build, for when it's away from home and TestFlight can't be
used. On the device, open <https://blakew316.github.io/Woodrufffamily/> in Safari and tap Install; iOS asks, then
puts the newest build in the app's place.

- After each release the Mac Studio's updater publishes the iPhone app it has just built (once the release's Mac app
  has built there too) as the files of one GitHub release, `install-link`, on this repository: `WoodruffFamily.ipa`,
  `manifest.plist` (what iOS reads to install an app from a web address) and `latest.json` (which build it is). The
  page is the `gh-pages` branch: one button whose address is `itms-services://?action=download-manifest&url=`
  followed by the manifest's address. (That address can't be tapped in a chat or a note, which is why there's a page.)
- It needs GitHub's command-line tool on the Mac Studio, signed in with an account that can write to this repository
  (`brew install gh`, then `gh auth login`). Without it nothing is published and nothing else changes.
- The app is the one the Mac Studio installs at home: signed for the devices registered with the team, and it
  installs on no other. The repository is public, so the file can be downloaded by anyone; it carries the team's name
  and the registered devices' identifiers, as every such build does. The owner chose this.
- The .ipa is written by `updater.py` itself, file by file (`make_ipa`). A zip made with `ditto` or Archive Utility
  carries each file's extended attributes as `._` files; iOS unpacks them as files the app's signature doesn't cover
  and throws the install away, with nothing said: the phone just stays on the build it had.
- `python3 scripts/updater.py status` says how the last publishing went (Link), and the updater's log has a line
  for each. To turn it off, add `"install_link": false` to the updater's `config.json`.

### By hand

`scripts/deploy.sh` is what the updater runs. It also works by hand, in Terminal from the repository folder:

- `scripts/deploy.sh mac` updates the checkout to the newest `claude/native-apps`, builds the Mac app and replaces
  `/Applications/Woodruff Family.app` with it (only once the new build's signature checks out).
- `scripts/deploy.sh mac iphone`, on the Mac the iPhones are paired with, also signs the iPhone app with the
  profiles already there and installs it on every paired iPhone.
- `scripts/deploy.sh --xcode-signing tv`, on the Mac Studio, builds the Apple TV app and installs it on every Apple
  TV paired with it, at once (it doesn't ask about a film: that's the updater's care), and opens it there.
- `share` (with `mac`) then puts a zip of the build and a manifest in iCloud Drive, in "Woodruff Family builds", for
  a Mac that can't sign. On that Mac, `scripts/deploy.sh mac-shared` waits up to 20 minutes for the zip of the
  commit it's at (give both Macs the same `--expect <commit>`), and installs it only if it matches the manifest and
  is signed by a certificate with the same name and team as the installed app, which is what lets the new app read
  the TVs' pairings from the keychain.
- `--expect <commit>` stops unless the checkout is at that commit. `--branch <name>` deploys `origin/<name>`,
  checked out detached, instead of the newest `claude/native-apps`; with both, it stops before the checkout moves
  unless `origin/<name>` is at that commit.

The updater keeps each Mac on the `release` build, so on a Mac that has it, deploy that by hand:
`scripts/deploy.sh --branch release mac`. `scripts/deploy.sh --help` lists every option. A run by hand ends with a
summary of what was installed where, and names the temporary folder its logs are in.

## How it's built

- `Packages/AlertRules`: the alert rules every Apple device runs, on Foundation alone: which Mac sends the pushes
  (`PushStandIn`), what's decided about a camera event Google sends (`AlertEventRules`: what's old news, what's one
  alert, a second ring) and the Mac's picture message to the TVs (`TVPictureMessage`, tested against the one message
  the Google TVs' and the LG's own tests read). GitHub's quick check runs its `swift test` on Linux, so a failing
  rule holds a release. WoodruffKit hands the package on to the apps.
- `Packages/WoodruffKit`: everything that isn't UI (shared by both apps, unit-tested with `swift test`).
  - `Transport.swift`: HTTP to a TV. The key goes in the URL, the `tvx` cookie and `X-Tvx`, so both Android and webOS accept it.
  - `Models.swift`: the TVs' JSON, field for field.
  - `TVClient.swift`: every route. A TV paired here is called directly; a linked TV goes through its hub's `/api/tvs/*` relays.
  - `Fleet.swift`: the observable state: paired hubs, every TV merged from all hubs, polling, health, inbox, releases, LG remotes.
  - `Discovery.swift`: Bonjour browsing and Wake-on-LAN. `LGRemote.swift`: LG's SSAP WebSocket remote.
  - `Releases.swift`: GitHub releases and version numbers. `WebOSInstaller.swift`: SSH install on LG TVs (Mac). `WebOSAutoUpdate.swift`: the Mac installs a newer LG build by itself. A TV that doesn't answer is taken for behind from the version last seen on it (kept between launches), or looked at over SSH when none was; one whose Woodruff has stopped is started again there, at most once an hour. A TV that was off is knocked at every half minute, so it takes a newer build within a minute or two of being switched on. The Mac Studio puts it on; another Mac that can get into the TV waits two minutes first and finds it done, so the TV isn't given the same build twice. A TV where a film starts while the package comes down is left for the next look. What it did and why it couldn't is in `lg-updates.log`.
  - `FilmStartWatch.swift`: how long each film takes to start on a TV's own player, worked out from the TV's answers
    (when its player opened, when it knew the film's length, when it began to play). Each start is a "Playback" line
    in `~/Library/Logs/Woodruff Family/diagnostics.log` on the Macs: the TV app times its starts only in Android's log.
  - `FilmFreeze.swift`: tells a film that has frozen in Apple's player (iPhone, iPad, Mac, Apple TV) from one waiting
    on a slow connection. Still with its next part in hand, it's told to play; with nothing moving and nothing more
    arriving from Google for 20 seconds (15 on an iPhone or iPad), with the player taking in nothing more of it for
    two minutes, or with its item failed part-way, it's opened again at the same place (five times, then it's said
    why). A film someone paused stays paused. `NativePlayer.lookForFreeze` and `MacPlayer.look` in
    `App/Shared/PhonePlayer.swift`; each step is a "Playback" line in `diagnostics.log`, as are memory warnings and
    every stop during a film on an iPhone or iPad.
    A film Apple's player can't be trusted with goes on in the app's own player, from where it was, and starts there
    from then on (`App/iOS/PhoneFilmPlayer.swift`: `PhoneOwnPlayer` and its touch screen, `PhoneFilmScreen`): one it
    reads from two places far apart, one that froze or failed with its stream sound, one that stopped to wait three
    times on a connection twice as fast as the film. On an iPad every Drive film starts in the app's own player
    from the first; on an iPhone, after two such films that the app's own player then played for a minute or more.
    With the connection gone the film stays in Apple's player and is opened again there. The Mac does the same in a
    window of its own (`App/macOS/MacFilmPlayer.swift`: `MacOwnPlayer`, `MacFilmView`), film by film; the Apple TV,
    which plays every Drive film in its own player already, does it for the films that player had handed to Apple's.
    A film the app's own player can't go on with is opened again there once, then handed back to Apple's player.
    On an iPad a Drive film Apple's player hasn't started in half a minute, with everything it asked for handed to
    it, goes to the app's own player too; if that one can't start it either, it says so on the film's screen and
    doesn't pass it back. A film that won't open from the index kept on the device has that index read from Google
    again first. Whatever a player says ("Can't Play This Here") waits for the player to finish coming up: UIKit
    refuses a note put up over a screen that's still sliding in, and the player stayed up, empty, with nothing said.
    Each Play of a Drive film on an iPad is a "Playback" line in `diagnostics.log` saying which player has it and why.
    The sound track, the subtitles and the speed chosen go with a film from one player to the other, and on the Mac
    the film stays in the window it was in (`MacPlayer.giveWindow`, `MacOwnPlayer.giveWindow`: in full screen it
    stays in full screen), unless Apple's picture has left that window (picture in picture).
  - A film started on an iPhone, iPad, Mac or Apple TV asks the family's other devices where they had got to in it
    as it starts (`PhonePlayback.catchUp`), and moves there if one had got further; where it is isn't kept until
    that's known, nor before it has moved from where it was started.
  - `App/Shared/PhoneFilmCheck.swift`: plays a film in the iPhone, iPad or Apple TV app with nobody watching, in the
    simulator (launch arguments only), and prints how its players and stream get on. `App/macOS/MacFilmCheck.swift`
    does the same in the Mac's film window, in a second copy of the app that keeps nothing
    (`-demo YES -macFilmCheck …`); its steps can put the window in full screen, hand the film to the app's own
    player, open it again and hand it back, and each line says whether the window is still the same one.
  - `FilmRuns.swift`, `FilmTrack.swift`, `FilmPlayer.swift`, `FilmIndexFile.swift`: the app's own film player (Apple TV).
    Apple's player can't play a film whose sound and picture are stored far apart: it hops between the two hundreds of
    times a second and stops every twenty seconds or so. This one has Apple's reader say where each sample is, reads each
    track straight on from its own place (as the Android TVs' player does) and hands the samples to Apple's decoders on
    one clock. The film's index is kept in a small file on the device, so it's read from Google once. `swift test` plays
    three small films with it on a Mac. `App/TV/TVFilmScreen.swift` is its screen, laid out as Apple's player's, and
    `App/TV/TVFilmPlayer.swift` runs a film on it. It has the films Apple's player stutters on, or every film
    (Settings, Watch on the Apple TV). On a Mac, `open -a "Woodruff Family" --args -filmCheck "own:<film>"` plays a film
    with it and writes how it went to `~/Library/Logs/Woodruff Family/film-check.log`.
  - `FilmSoundDecoding.swift`, `FilmHiddenSound.swift`: DTS, DTS-HD and Dolby TrueHD sound in that player. The Apple TV
    has no decoder for them, so the player decodes them itself: `App/TV/TVFilmSound.swift` hands it FFmpeg's decoders
    (`Packages/FilmSound`), and their plain samples go to the sound renderer like any other sound, 5.1 and 7.1 as they
    are (Atmos and DTS:X objects aren't decoded: their 5.1 or 7.1 bed is). FFmpeg and HandBrake write DTS in a way
    Apple's reader leaves out of the film's tracks altogether; in the index kept on the device such a track is named
    the way a file names DTS outright (four bytes, in the kept copy only), so it's a track again. A track the decoder
    can make nothing of gives way to the film's next sound. The Macs' log says which sound was decoded here. iPhone and
    Mac are unchanged: they have no decoder, and such sound isn't played there.
- `Packages/FilmHeights`: the overhead sounds of Dolby TrueHD Atmos and DTS:X in that player. A TrueHD track with Atmos
  is decoded by LibTrueHD, which also reads where each sound sits; a DTS:X track by the DTS decoder below, which also
  reads its four overhead channels. AetherEngine's regression then builds 7.1 with four overhead channels (7.1.4) out
  of the film's own 7.1, and the Apple TV sends that on as Dolby Atmos (a silent Atmos clip is played beside the film
  so the sound system stays in Atmos). Where it can't be done for a film, its 7.1 plays. Settings, Watch on the Apple
  TV has the switch. Nearly all of the package is other people's work under their own licences, which the owner
  approved by name: its `README.md` says what comes from where. `swift test` there runs AetherEngine's tests of the
  regression and the app's of its glue.
- `Packages/FilmSound`: `FilmSound.xcframework`, FFmpeg's DTS, TrueHD and MLP decoders (nothing else of FFmpeg) behind
  a small C bridge, `Sources/wfsound.h`. `scripts/build_filmsound.sh` builds it from FFmpeg's source (the version and
  its checksum are in the script, with FFmpegBuild's patch for DTS:X's overhead channels from `patches/`) and first
  checks on the Mac that a tone put in every channel comes out of the right one. GitHub runs it when the script or the bridge change (`.github/workflows/filmsound.yml`) and keeps what it built
  on the branch `filmsound-built`; the copy in this folder is the one the Apple TV app is built with, linked weakly so
  the app starts without it too. FFmpeg is under the LGPL 2.1 or later: its text, where the source is and how it was
  built are beside the framework (`COPYING.LGPLv2.1`, `BUILD-INFO.txt`).
- `App/Shared`: the SwiftUI screens, the same on iPhone (tabs), iPad (tabs along the top, or their sidebar) and Mac (sidebar). `AndroidTVRemote.swift` is Android's
  own TV remote protocol (v2, as Google's TV remote app): pairing on port 6467, keys on 6466, over TLS with one client
  certificate built into the app (so a TV paired once takes every family device), the TV's certificate pinned per address. `App/iOS`: the QR scanner. `App/macOS`: the menu bar and commands.
  - A Google camera's live picture is drawn by Google's WebRTC library's view on the Mac and by the app's own view
    on the iPhone and iPad (`CameraPicture.swift`), which writes how the frames were drawn, and where its view is,
    into the iPhone's "Timing" lines in `diagnostics.log` ("Google’s picture on screen, drawn … frames …, its view in
    the big view 374×210").
  - On the iPhone and iPad a camera has one picture view, in one frame at a time: a tile's, the big view's card, or
    full screen. `StageHost` (`NestCameras.swift`) alone says which has it: the big view's while one is up. Before it,
    each frame took the picture whenever SwiftUI made it or drew it again, so a tile took it back from the big view
    opening over it, let go of its frame a moment later, and nothing gave the picture back: the big view was black
    with "Live" on it, every time, on every iPhone (up to build 1036). Build 1034 changed the view that draws the
    frames instead, for a cause that was never seen on a device (the library's view does skip frames that share a
    time stamp, but the cameras' frames don't): it changed nothing.
    `CameraStageCheck.swift` opens the app's own tile into its own big view in a simulator, with a camera that doesn't
    exist, and prints where the picture's view ended up; GitHub runs it for every push
    (`.github/workflows/camera-view.yml`), never one of the family's Macs. On the code as released in build 1034 it
    printed "the picture’s view is in no frame" each time the camera was opened; with `StageHost`, "in the big view".
    `CameraPictureCheck.swift` shows a made-up stream in the library's view and the app's.
- `project.yml`: the Xcode project (XcodeGen), so there's no `.xcodeproj` to merge.
- `scripts`: `updater.py`, the updater on each Mac; `deploy.sh`, which builds, signs and installs; `signing.py`, its
  signing checks; and their tests in `scripts/tests`.

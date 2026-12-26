# Dayhand for macOS: distribution and what is left

The app itself (what it does, how it is built and tested) is described in
[macos/README.md](../macos/README.md). This page is about shipping it to other Macs, its updates, and the rest
of the Android app's features.

## Distribution

No signed version is published yet. `macos/scripts/build-app.sh` makes `macos/dist/Dayhand.app` for the Mac that
built it; `macos/scripts/release-app.sh` makes one that other Macs accept: signed with a Developer ID and the hardened
runtime, notarized by Apple, for Apple silicon and Intel, with its entry in the update list. It publishes nothing.
What it needs comes from the maintainer and never goes into the repository:

| Step | What it needs | Where the secret lives |
|---|---|---|
| Developer ID signature | a *Developer ID Application* certificate of the Apple Developer team | the maintainer's login Keychain |
| Notarization | an App Store Connect API key | the login Keychain, as a `notarytool` profile |
| [Updates](#updates) with Sparkle | an EdDSA key pair | the private key in the login Keychain, with a backup; the public key goes into the app |

macOS shows the app as **Dayhand Planner** (the file, the menu bar, the Dock, notifications), so it is not mistaken for
[another DayHand](rename.md#known-risk-another-dayhand). Its windows say Dayhand, and its bundle id, data
folder and Keychain item are the same as before, so tasks and the sign-in stay.

Signing needs an app built with Xcode 27 or later: its build system lets the packages find their resources in
`Contents/Resources`, where a signature can seal them. An app built with Xcode 26 runs on the Mac that built it, but
`codesign` refuses it.

Still missing: an `AppIcon.icns` (the app shows the generic icon) and a Homebrew cask. Before the first release also
decide when to stop registering `helm://` next to `dayhand://` (`dayhand pair` prints `dayhand://` links; `helm://` is
only there for codes printed by older versions).

## Updates

Dayhand updates itself with [Sparkle](https://sparkle-project.org) 2 (2.10.0, MIT-style licence), the way most
Mac apps outside the App Store do. Sparkle reads an **appcast** (an RSS file listing the versions), compares
`sparkle:version` with the app's build number (`CFBundleVersion`), downloads the newer archive, checks its
**EdDSA signature** against the public key in the app, and installs it after the app quits, then starts the new
version. Dayhand draws its own screens for it (Sparkle's user driver in `DayhandUpdates`):

- **The update button**: a round blue button with a download arrow at the bottom left of the shared task sidebar
  ([sidebar layout](../macos/README.md)). It shows only while a newer version is known; its tooltip names the version.
- **The update window** (a popover on the button): "Dayhand 0.2.0 is available", the running version, the release
  notes as plain text, **Later** and **Update and Relaunch**; then the download with its progress, the signature
  check, "Dayhand will quit and open again"; a failure in plain words (offline, unreadable list, broken download,
  failed signature, cannot replace itself) with **Try Again**; "Dayhand is up to date" after a check.
- **Dayhand Planner → Check for Updates…** opens the window over the button and checks.
- **Settings → Updates**: the version and build, **Check for updates automatically** (on by default, once a
  day, `SUEnableAutomaticChecks`), **Include preview versions** (off by default; the appcast's `preview`
  channel), **Check for Updates**, the last check, and the outcome of the last install.
- **After an install**: just before Sparkle quits the app, Dayhand notes the version it installs. At the next
  start the running build tells whether it went in; if not, Settings and the update window say so and the offer
  stays.

**Without the key, nothing happens.** The key and the appcast address are written into `Info.plist` by
`scripts/build-app.sh` from `DAYHAND_SPARKLE_PUBLIC_KEY` and `DAYHAND_APPCAST_URL`. A build without the key (every
local build, and `swift run`) never creates Sparkle's updater, so it fetches nothing, and Settings says
"Updates aren't available in this build" with the reason. The appcast must be HTTPS (plain HTTP only to
`127.0.0.1`/`localhost`, for trying an update locally). Nothing in the code changes when the key is added.

Default appcast address: `https://github.com/maiarowsky/dayhand/releases/download/dayhand-macos-appcast/appcast.xml`,
the `appcast.xml` asset of one release tagged `dayhand-macos-appcast`, which also holds the archives; `appcast.xml`
is replaced at every macOS release (the repository's "latest release" can be a CLI release, so `releases/latest`
would not work). Until the first macOS release this address is not called by anything.

### Releasing

Once, by the maintainer:

1. Create the *Developer ID Application* certificate (only the team's Account Holder can) and install it in the login
   Keychain. `security find-identity -v -p codesigning` prints its name.
2. Create an App Store Connect API key with the Developer role and save it as a profile:
   `xcrun notarytool store-credentials <profile> --key <file>.p8 --key-id <key id> --issuer <issuer id>`.
3. Run `macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys` (the folder appears after `swift build` in
   `macos/`). It keeps the private key in the login Keychain and prints the public key. Back the private key up:
   `generate_keys -x dayhand-sparkle-private.key`, store the file in the password manager, delete it from disk.
   **Losing it means the installed apps can never be updated again.**
4. Create the release that holds the appcast: `gh release create dayhand-macos-appcast --latest=false --title "Dayhand for macOS appcast" --notes "Update feed of Dayhand for macOS."`.

Every release, from a clean checkout of `main` (the build number is the commit count):

```sh
cd macos
export DAYHAND_VERSION=X.Y.Z
export DAYHAND_SIGN_IDENTITY="Developer ID Application: <name> (<team>)"
export DAYHAND_NOTARY_PROFILE=<profile>
export DAYHAND_SPARKLE_PUBLIC_KEY=<public key>      # not secret
scripts/release-app.sh                              # "Ready in …/dist/release-X.Y.Z (…, signed and notarized)"
# Publishing: the archive first, so that the list never names a file that is not there.
gh release upload dayhand-macos-appcast "dist/release-X.Y.Z/Dayhand-Planner-X.Y.Z.zip"
gh release upload dayhand-macos-appcast dist/release-X.Y.Z/appcast.xml --clobber
```

The script reads the published appcast first and adds the new version to it. It stops, and leaves no
`dist/release-X.Y.Z`, when something is missing, the signature is not valid, Apple or Gatekeeper refuses the app, the
private key does not match the public one, or the build or version is not newer than the published ones. To turn a
preview into a stable release, build it again from a later commit with its own version.

`DAYHAND_RELEASE_NOTES=<file>` (`.html`, `.md` or `.txt`) adds release notes, which the window shows as plain text, up
to about 600 characters. `DAYHAND_CHANNEL=preview` makes a preview: only Macs with **Include preview versions** see it.
A preview needs a build number of its own, newer than the release before it: Sparkle ignores a `-preview.1` suffix
when it compares versions.

**Rehearsal.** `DAYHAND_VERSION=X.Y.Z scripts/release-app.sh --rehearsal` goes through the same steps without a
certificate, Apple or the Keychain: an ad hoc signature and a throwaway EdDSA key. The rehearsal app has its own
bundle id and data folder, so it does not touch your Dayhand, and it needs no server. To try an update, make two
rehearsals with `DAYHAND_APPCAST_URL=http://127.0.0.1:<port>/appcast.xml` and rising `DAYHAND_BUILD` numbers, open the
older app and serve the newer one's folder at that address. With `DAYHAND_APPCAST_URL` set, the address has to answer
during every rehearsal (404 is fine), as it does for a release.

### What the scripts and the app do (no secrets)

- `scripts/release-app.sh`: signs, notarizes, packs and lists a release, as above.
- `scripts/build-app.sh`: copies `Sparkle.framework` into `Contents/Frameworks` (the binary's rpath points there),
  writes `SUFeedURL` and, only when given, `SUPublicEDKey` into `Info.plist`, and refuses a key that is not 32
  bytes of base64.
- `DayhandUpdates` (`macos/Sources/DayhandUpdates`): reads the configuration (`UpdateConfiguration`), keeps the
  state machine (`UpdateState`: checking, available, downloading with progress, extracting, ready, installing,
  failed, up to date), turns release notes into text (`ReleaseNotes`), keeps the install note (`InstallRecord`), and
  drives Sparkle (`Updater`). Sparkle itself is used only from here, so `DayhandCore` stays free of it.
- `swift test` checks it without the network outside this Mac: the real Sparkle reads appcasts from a server on
  `127.0.0.1` (a newer build with its notes, numeric build order, a too-new macOS skipped, the preview channel, up
  to date, an unreadable appcast, a server that is down, a download that breaks halfway with its progress, and no
  request at all without a key), with a throwaway key pair made in memory; plus the state machine, the
  configuration, the notes, the error texts and the install note.

A full install and relaunch needs a signed bundle, so it is checked with two rehearsals (above), not by `swift test`.
The first release should also try it from the previous version before it is announced.

## Offline repeating

Completing a repeating task shows its next occurrence at once, with or without a network.

**Paired Mac** (a server is connected, reachable or not): the server still creates the next occurrence. The Mac
shows its own copy straight away and queues only the completion, with the local day (`completedOn`, backend
0.14.1). When the server answers, the copy becomes the server's occurrence: the next snapshot fills in the
server's fields, criteria and plan included, also when an agent changed them in the meantime. A
completion-anchored rule counts from the day the task was done on the Mac, not from the day it syncs. Until then
the copy can be edited and completed like any task; those changes are sent after the completion. When the server
creates no occurrence (another device completed the same occurrence first), the copy and the changes made to it go,
and the server's occurrence is kept: one completion, one next occurrence. When the server refuses the completion
(the task was trashed or purged elsewhere), the copy goes too, with the copies made from it. A server older than
0.14.1 refuses `completedOn`; the completion is then sent again without it and counted from the sync day.

**Without a server** (**Not now**, disconnected or signed out): the Mac creates the next occurrence itself. It
clears the completed task's rule before sending completion, then uploads the locally created occurrence, so
connecting a server later does not also generate an occurrence for that completion. Retries reuse the queued
occurrence's `clientId`. If the parent add, rule-clear or completion is permanently refused, its unsent generated
occurrences are discarded.

Known limitations:

- Without a server, a locally created next occurrence does not copy agent work (criteria, plan, proof,
  dependencies, blocked reason, claim): those fields are read-only on the Mac.
- Without a server, completing the same cached occurrence on two devices before sync can yield two next
  occurrences, as on Android.

## Agent work and settings on the Mac

Since 0.3.0 the Mac shows agent work read-only and edits the notification settings. What it does is described in
[macos/README.md](../macos/README.md); the edges:

- The agent fields (criteria, plan, proof, dependencies, blocked reason, claim holder and end, the task's number)
  come only from snapshots and always take the server's copy. A dependency shows its title only when the task is on
  this Mac; a proposal or a purged task reads "A task not on this Mac".
- The plan health in Today's sentence shows the last report the server sent and is read a second after the tasks change, when a
  server connects, whenever Today appears, on Sync Now and on a synced poll once a minute has passed. While Today
  stays open, these age-based reads check approval requests and proposals even when no task changes. Without a
  server the plan health is not read; the last report stays (also after **Not now**) until **Disconnect** or a sign-out
  by the server.
- **Review** reads the waiting approval requests and proposals when it opens and keeps nothing: offline it says
  they could not be read. Known limitation: `app:listApprovals` returns only the newest 50 pending requests, with
  no pagination on the Mac. When plan health counts more pending requests than the list shows, the header labels
  them as the newest subset. For a larger batch, use the CLI's [approval list options](cli.md#dayhand-approvals).
  Deciding, pausing agents, tool policies and ending a claim stay on the phone and with `dayhand`.
- A settings change made without a server waits in the outbox and goes to the server the plan came from. On a Mac
  that never had a server it goes to the first one. Until a server has sent its settings, the time zone stays this
  Mac's at the moment of the change.
- When the server was put back to an older copy of the same plan, the newer tasks on the Mac go to it again. The task
  comes back, while a project created after the backup has to be created again. When the server has none of the two or
  more tasks the Mac had from it, nothing is removed or sent, the status line says so, and every change waits until the
  server lists one of those tasks again. Only the round that finds this out may still send changes that were already
  waiting.

## What is left for parity with the Android app

The implemented features, including the trash and change history, are described in
[macos/README.md](../macos/README.md). The lists are done: All Tasks, No Project and each project are
places in the sidebar, each as a list, a board or a week plan, next to Done and Archived and the trash
([Projects](projects.md)). The research estimated 80 to 110 hours for full parity; what remains,
by screen:

- **Board**: the now task first in In progress; the Mac's board keeps the order of the list.
- **Calendar**: the plan has the week and a single day, the hour grid, blocks and drag to a day and time; missing are
  later dates of a repeating task (`Recurrence.occurrences` is ported) and Undo after a drag.
- **Details**: an editor for links, a date picker and moving checklist items.
- **Agents**: deciding approval requests and proposals, pausing agents, tool policies and **End the claim**; the
  read-only list behind **Review** is the start.
- **Settings**: appearance (the Mussh palettes and fonts of
  [design.md](design.md)); export as Markdown or JSON; the calendar address; **agent connections** (approve a
  connection by the code its sign-in page shows, list and disconnect).
- **Date phrases in other languages**: the screens speak eight languages, but quick add and the date field read
  English phrases only ("fri 2pm"), as `dayhand` does; "pt 14:00" or "jutro" would need the grammar in each language.
- **Reminders**: macOS may deliver a notification late after sleep; the Android app drops a reminder more than
  15 minutes late. Dayhand could withdraw stale pending ones when the Mac wakes.
- **Live updates (coming soon)**: active polling starts at 60 seconds and doubles after every three unchanged
  merges, up to 300 seconds; background or hidden windows poll no faster than every 300 seconds. Local changes
  still sync immediately; foreground return, interaction, waking the Mac or a changed merge resets the active
  interval to 60 seconds, reading at once only when the last read is at least that old, time asleep included. A read
  that finds no network (just after waking) is retried after 5 seconds, at most three times. See [sync details](../macos/README.md#how-it-works). A Convex WebSocket subscription would make
  changes elsewhere appear at once; `convex-swift` needs a binary framework, so this would be a small client of the Convex sync
  protocol, or the Rust core if a binary is accepted.
- **UI tests**: current screen and layout checks are described in [macos/README.md](../macos/README.md#tests);
  clicks through the real app (XCUITest) need an Xcode project.

The same core (`DayhandCore`) is meant to carry the iOS app later: it has no AppKit or SwiftUI in it.

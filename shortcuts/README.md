# Shortcuts

Written as code in [Cherri](https://github.com/electrikmilk/cherri) instead of
being assembled in the Shortcuts editor. Every push that changes this folder
compiles and signs them (`.github/workflows/shortcuts.yml`) and publishes them
on the `shortcuts` pre-release. To install one, open its link on the iPhone.

## The tracker

Two automations that call the TimeTracker app directly, plus one optional shortcut:

| Piece | What it does |
| --- | --- |
| "App is opened" automation | Get Current App → TimeTracker **Log App Opened**. Nothing else. |
| "App is closed" automation | Get Current App → TimeTracker **Log App Closed** (locking counts as a close). Nothing else. |
| [TT-Watch.shortcut](https://github.com/gtholiveri/TimeTrackerOne/releases/download/shortcuts/TT-Watch.shortcut) | Optional, started by hand. Polls lock state and the current app every ~2 s and logs changes, plus a heartbeat with the battery level about once a minute. Keeps lines in memory while locked and hands them to the app (Log TT Lines) at the unlock. Runs until iOS stops it, or stops itself when the app says a newer copy took over. Asks nothing when you add it. |

**The automations never run TT Watch** (since 2026-12-06). They used to: Log
App Opened/Closed answered "needs starting" and an If ran TT Watch. Run
Shortcut waits for the shortcut it runs, TT Watch never ends, and since
2026-11-25 iOS kills an automation after about 4 minutes of that and shows
"Automation failed ... took too long to run", then throttles the automation,
which drops opens and closes. So the two actions now always answer false, and
an automation is done the moment its line is saved on the phone. An old If /
Run Shortcut left in an automation never fires; delete it when convenient.
Never put Run Shortcut **TT-Watch** in an automation.

Without TT Watch the phone still records every open and close (each with
`lk=`, SpringBoard's lock state, and `pda=`, data protection), and the app
itself writes a `kind=lockstate` line (`lk=1` locked, `lk=0` unlocked) when
the lock state changes while its process is running. Open/close lines also
carry `build=` and `watch=` (what a hand-started TT Watch looks like: alive,
dead, after-lock, locked, old-watcher); `start=` is always 0. If two TT
Watches ever run, Log TT Lines answers "stop" to the older one and it leaves.

Nothing here touches a file or the network. The app (`ios/`) queues every
line and uploads it when there's network, so nothing shows an error banner.
TT Watch has to stay a shortcut: only Shortcuts can read Device Is Locked and
the app in front.

How the relay combines them: [`docs/fusion.md`](../docs/fusion.md).

### Setup

You need the relay running ([`server/README.md`](../server/README.md)) and
the TimeTracker app from TestFlight.

1. The app needs the relay URL once, in its Setup tab:
   `https://<your relay>/tt/ingest?key=<the key>` (already there if an older
   TT Watch ever ran). TT Watch is optional: add it from the link and tap it
   to start it; that also gives the app the phone's name.
2. Shortcuts → Automation → **+** → **App** → *Choose* → every app → tick
   **Is Opened** only → **Run Immediately** → *Next* → **New Blank
   Automation**. Add **Get Current App**, then **Log App Opened** (under
   TimeTracker); its Current App is filled in with Get Current App's result.
   If it isn't, tap the field and pick *Current App*. That is the whole
   automation: no If, no Run Shortcut.
3. Same again with **Is Closed** only and **Log App Closed**.
4. Turn off *Notify When Run* on both.
5. Delete TT Sync, TT App Opened, TT App Closed and the old test shortcuts if
   you still have them (replace the actions in any old automations first).

`https://<your relay>/tt/state?key=<TT_KEY>` should show your phone and its
current app; `/tt/lines` shows exactly what arrived. The app's *Waiting to
upload* drops to 0 when online.

The retired experiments are in [`test-harness/shortcuts/`](../test-harness/shortcuts).

## Notes on writing them

- `tt-actions.cherri` declares Get Current App, Get Device Details and
  Append to Text File with the identifiers and settings the Shortcuts app uses,
  and the TimeTracker app's actions. The pinned Cherri wraps an app action's
  `AppIntentDescriptor` as a Shortcuts dictionary, which iOS doesn't accept,
  so CI compiles unsigned, runs `fix-app-intents.py`, and signs with HubSign
  itself.
  Cherri's built-in versions lack Device Is Locked and Make New Line.
- Cherri reads `{...}` inside strings as variables, so the lines are key=value
  pairs, not JSON.
- Cherri only gives an action an ID (UUID) when its output is used, but iOS
  seems to remember "Always Allow" per action ID. So every app action captures
  its output (`const logged = logLines(...)`), and CI compiles with
  `--derive-uuids` so the IDs stay the same across rebuilds.
- The "Nothing" actions in the compiled shortcuts are Cherri's: they stop one
  action's output from flowing into the next as unintended input. Harmless.
- Join a list before handing it on (`joinText`): Append to Text File given a list
  asks "Choose an item" and writes only the one you pick. Pass the separator
  explicitly; `joinText(@list)` crashes the pinned Cherri.
- iOS names an imported shortcut after its file, and CI turns the spaces in
  file names into dashes (GitHub would turn them into dots). So the shortcuts
  arrive as TT-Watch, TT-App-Opened and so on; `run(...)` would have to use
  those names.
- Secrets never go in the source: the release is public. TT Watch passes no
  relay URL; the app keeps the one it was given.
- To find the identifiers for another action, build it once on the phone, share
  the shortcut as an iCloud link, and read
  `https://www.icloud.com/shortcuts/api/records/<id>`: its `shortcut` field
  points to the unsigned plist.

Compile locally (signing needs network access to `hubsign.routinehub.services`):

```sh
cherri shortcuts/tt-watch.cherri --skip-sign --derive-uuids
python3 shortcuts/fix-app-intents.py 'shortcuts/TT Watch_unsigned.shortcut' /tmp/tt-watch.plist
```

# How the phone's timeline is reconstructed

The relay (`server/ttserver/fusion.py`) turns the iPhone's raw log lines into
one timeline: for every moment, was the phone **in an app** (which one), **on
the Home Screen**, or **locked**? The Safari extension adds which page was on
screen while Safari was in front (`server/ttserver/web.py`). This page explains
the rules, why they're there, and how wrong the result can be.

## What the phone sends

**The watcher (TT Watch)** loops every ~2.3 s. Each tick it reads two things:
`Device Is Locked` (Yes/No) and `Get Current App` (the app's name, or empty on
the Home Screen). It writes a line only when one of them changed since the
previous tick, plus a heartbeat (`kind=beat`) every 150 ticks (about 6
minutes) so that a quiet stretch can be told apart from a watcher that died.

- Trial 2 showed this loop keeps running while the phone is locked (109 ticks
  in a row over 4 minutes, one every 2.28 s) and sees the unlock within one
  tick.
- It can't write files while the phone is locked (TT Lock Direct died doing
  that). So it keeps the locked lines in memory and writes them right after
  the unlock. They arrive late but carry their own timestamps.
- While locked, `Get Current App` keeps reporting the last app. Only
  `Device Is Locked` says the phone is locked.
- It loops until iOS stops it. TT Lock Watch ran 48 minutes without slowing
  down, locked or not (2.3 s per tick). How long iOS allows, and how to
  relaunch it, is still being measured.

**The open/close automations** log one line the instant
any app opens or closes, with the app's name. They're reliable: T1b found that
closes fire even on a straight power-off. But they have blind spots:

- Locking the phone fires a close. Unlocking fires nothing, so unlocking
  straight back into the same app is invisible to them.
- They can't tell the Home Screen from the Lock Screen: both are just "after
  a close, before the next open".
- Swiping along the bottom edge from one app to the next fires a close for
  the app left, and no open for the next one. On the phone the automation
  passes no input, so the close names no app itself; its Get Current App
  already names the app swiped to. (Seen on the phone, 2026-10-21.)

**TT Sync** uploads after every open and close, and TT Watch runs it after
writing a locked stretch. So the relay hears about every app switch within a
second or two. But TT Sync runs the moment the automation fires, and the
watcher only notices the change on its next tick. So the newest automation
event usually arrives *before* the watcher line describing it. The fusion
rules below are built around that lag.

## The algorithm

### 1. The watcher's timeline

Walk the watcher's lines in time order. Each `change` (or `beat`) line says
the phone's state at that moment: `locked` if Is Locked was Yes, otherwise
the app it names, or `home` if the app was empty. A state lasts until the
next line that reports a different one.

- **Gaps:** if no watcher line arrives for more than 15 minutes (`SILENCE`,
  2.5 heartbeats), the watcher wasn't running. The state in force ends one
  tick after the last line, and nothing is claimed for the gap.
- **End of a run:** a `kind=end` line closes the state.
- The newest state is left **open**: the watcher hasn't said it ended.

Accuracy: each transition is known to within one tick (≈2.3 s) after it
happened.

### 2. Snap transitions to automation events

Each watcher transition is moved back to the automation event that caused it,
if one is close enough. An event can only cause a transition if it came at
most one tick and a margin before the watcher saw the change
(`SNAP` = 4 s), and at most 0.5 s after it (the automation's own timestamp is
taken a moment after the app actually opened).

- Into an app: the `open` of that same app. Failing that, after a swipe, the
  `close` whose Get Current App already names that app.
- Out of an app, into home or locked: the `close`.

Snapped transitions are exact to the automation's timing (well under a
second).

### 3. The automations' timeline

Separately, build a timeline from the automation events alone:

- `open(X)`: X from then on.
- A `close` followed within `SNAP` by an `open` is an app switch. The open
  does the work, so there's no Home Screen sliver between the two apps.
- A `close` that is a swipe out of the current app (its Get Current App names
  another app) counts as an `open` of that app.
- A `close` whose input names some other app than the current one is a late
  echo of an earlier switch, and is ignored.
- Any other `close` starts a stretch outside apps. If the next open came within
  20 s (`HOME_MAX`), it was the **Home Screen**; if later, the phone was
  **locked**. Nobody sits on the Home Screen for long, but an unlocked phone
  left alone also ends up locked.
- The newest close, with nothing after it, counts as Home Screen for its
  first 6 s (`LOCK_INFER`), then as locked. Had the phone stayed unlocked,
  opening the next app would have synced within seconds. Sitting on the Home
  Screen longer than that does get mislabelled as locked, until the next
  sync corrects it.

### 4. Combine

- The watcher's open last state ends at the first automation event after the
  watcher's last line. That's where the automations know more. If there is no
  such event, it runs on to now.
- The watcher's timeline is used wherever it exists. The automations'
  timeline fills everything else: gaps when the watcher wasn't running, and
  the stretch after the watcher's newest line.
- Back-to-back pieces with the same state are merged.

### 5. The app's lock lines win

Since build 20261206.1556 (first line 2026-12-10), locking the phone no longer
logs a close: 3 closes with `lk=1` in two weeks, against 14 to 93 a day before.
So the automations can't see a lock at all, and steps 3 and 4 kept the app in
front running through every locked stretch. Measured on 2026-12-24, 69% of the
phone app time since 12-10 (119 of 171 h) fell inside locked stretches.

The TimeTracker app writes its own lock lines: `LockState.watch()` subscribes
to SpringBoard's `com.apple.springboard.lockstate` notification and writes a
`kind=lockstate` line with `lk=1` (locked) or `lk=0` each time it changes, while
the app's process runs (an automation calling its action starts it; the
location track keeps it alive in the background). A suspended app hears the
change when it next runs, so a lockstate line can come a little late.

- A lock lasts from its `lk=1` line to the first line that shows the phone
  unlocked: `lk=0`, an open or close with `lk=0`, or the watcher reading Is
  Locked = No. A close up to 15 s (`LOCK_CLOSE`) before the `lk=1` line is the
  lock itself, so the lock starts there.
- The lock replaces whatever steps 1 to 4 said for that stretch.
- The close+open of the same app right after an unlock is then just the
  unlock: the app resumes after the locked stretch, as it did on the phone.
- A lock with nothing after it runs to now, provisional (24 h cap).

### 6. Silence ends a claim

When the phone logs nothing at all (no app event, lock line, location or
motion), either one app held the screen or the phone was put down and none of
its lock signals got through (the app wasn't running). So:

- No line for more than 10 min (`QUIET_AWAY`) while Gabe was provably
  elsewhere (a laptop's not-afk time in ActivityWatch, or a WHOOP sleep): from
  10 min after the last line, the overlap is not claimed.
- No line for more than 90 min (`QUIET_MAX`) with no evidence either way: not
  claimed from 90 min after the last line. The longest plausible single-app
  stretches seen with no line were 76 min.

What isn't claimed is left as a gap (no event), not called locked.

A TT Watch that died (iOS kills automation-started ones at about 4 min) ends
one tick after its last line when nothing follows within `SILENCE`, instead of
running on to the next automation event (up to 9 hours before 2026-12-26).

### 7. The live tail

The newest state is extended to the present and marked `provisional`. It's a
best guess, replaced as soon as more lines arrive. It's capped at 3 hours for
an app or the Home Screen and 24 hours for locked, so a phone that died
doesn't look like it's been in Safari all week.

## Confidence labels

Every interval carries one, and it's copied into ActivityWatch as
`tt_confidence`:

| Label | Meaning | Typical error |
| --- | --- | --- |
| `exact` | Its start is an automation event | < 1 s |
| `tick` | From the watcher | ≤ 1 tick (≈2.3 s) |
| `session` | An app's open..close from the automations, the watcher had no data | < 1 s at both ends |
| `inferred` | Home Screen or locked, guessed from the gap after a close | the label can be wrong; the times are right |
| `provisional` | Still ongoing, extended to now | until the next sync |
| `lockstate` | Locked, from the app's own lock lines | the lock can start a moment late if the app was suspended |

## Safari pages

The extension's content script reports, for each page:

- when it becomes visible or hidden;
- URL changes, including single-page-app navigation;
- title changes;
- a beat every 15 s while visible.

A page counts as on screen from its first visible report until it's hidden,
another page becomes visible, or its beats stop (40 s, `STALE`).

The page can't tell when the phone locks or Safari leaves the screen. So the
page timeline is clipped to the intervals where the fused phone timeline says
Safari was in front. Those pieces go to the `aw-watcher-web-safari_<phone>`
bucket. The page title also becomes the Safari window title in
`aw-watcher-window_<phone>`, just like browser window titles on a desktop.

## How ActivityWatch is kept in step

Late lines change history: a locked stretch arrives after the unlock, and the
live tail keeps moving. So the relay doesn't append to ActivityWatch. After
each upload, and every 20 s:

- It re-derives the timeline from the earliest new line (at least the last 6
  hours, and always including the newest interval).
- It makes ActivityWatch's events in that range equal to the derived ones: it
  deletes the events that are no longer right and inserts the missing ones.
  Running it twice changes nothing.

## Known limits

- **Lock-time closes are missing since 2026-12-10** (build 20261206.1556).
  The app code that writes them didn't change; the cause is on the phone (the
  automations, iOS, or the new build). The lock lines cover it while the app's
  process runs; when it doesn't, only silence (step 6) ends the claim.
- **An unlocked phone left in one app** with no laptop use and no sleep keeps
  counting for up to 90 minutes.

Tests still needed (2026-12-26):

- **Lock-time closes:** install build 20261202.0145 from TestFlight, lock the
  phone in an app for 30 s, unlock. A close with `lk=1` means the 1206 build
  is the cause; none means iOS or the automations. Also check the iOS version
  history around 2026-12-09 and the "Is Closed" automation's steps.
- **Lock line lag and misses:** run a hand-started TT Watch for an hour beside
  the lock lines and compare against its Is Locked reads.
- **Missed locks vs a phone left unlocked:** check the Auto-Lock setting; with a
  short one, an hour "unlocked" with nothing logged is a missed lock.
- **False silence cuts:** after a week live, check each cut against TT Safari
  page beats inside it.

- **Home Screen vs. locked** is a guess whenever the watcher has no data for
  that moment (see step 3).
- **The watcher isn't always running.** iOS eventually stops it, and how to
  relaunch it is still open. Without it, unlocking back into the same
  app is invisible, so that time counts as locked until the next app switch.
- **Offline** the lines wait in the TimeTracker app's queue and go up with
  the next upload that works; nothing on the phone fails.
- **One device name per phone.** Lines carry the name Shortcuts reports
  (TT Watch hands it to the app), so an iPad shows up as its own device.
- **Picture-in-picture and audio in the background** count as the app that
  was in front, not the one playing.

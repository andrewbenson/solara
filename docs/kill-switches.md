# Kill switches

A speed change people can feel ships behind a switch, so it can be turned off for a bench, a bisect or a Mac where it
misbehaves. `apps/browser/src/lib/killSwitches.ts` is the registry. The app never fetches a switch file: Solara has no
switches URL, and the remote check was removed with the port off React Native. A switch's value comes
from `SOLARA_SWITCHES`, else from `switches-cache.json` in the data dir (written only by tests and benches), else on.

## Rules

- **At most 8 switches live** (`MAX_SWITCHES`). `killSwitches.test.mjs` fails above 8, and for any switch past its
  `removeBy` date: delete the switch and its old path, or move the date and say why in the commit.
- Every switch is **on by default**, has an `owner` (an area) and an `about` line, and falls back to the behavior from
  before the change when off, with a unit test of both paths.
- A switch is **`live`** when it's read where it's used (each call, never held in state), so a change to the cache
  applies at once. Otherwise it's read once at launch and a change applies at the next one.
- Reads are synchronous (`switchOn(name)`) and never re-render anything.

## For a bench or a test instance

`SOLARA_SWITCHES="newTabPrewarm=off,focusedWindowFirst=off"` sets a launch's values over everything else (the app and
the updater both read it).

## The switches (see `SWITCHES` for owners and dates)

| Switch | Off means | Live |
|---|---|---|
| `newTabPrewarm` | a New Tab page's tab is made by Enter, as before the prewarm | yes |
| `updatePrewarm` | a staged update waits for the quit without the hidden first run (read natively: `KillSwitch` in `Updater.swift`) | yes |
| `launchTab` | session.json keeps no launch hint and a launch claims nothing: the restored page loads once its window's content mounts, and the early window stays off (it also has its own environment switch, `SOLARA_EARLY_WINDOW=off`) | no |
| `focusedWindowFirst` | a launch opens every window at once, the focused one last | no |
| `sidebarSlide` | hiding or showing the sidebar jumps instead of sliding (it stays mounted either way); with the address bar in the sidebar, a hidden sidebar's bar moves to a toolbar on the card and the peek is Dia's | yes |
| `sidebarSlideLean` | every step of the slide lays the traffic lights out (AppKit then rewalks the window's views); read natively, once a launch: `ChromeWindows.swift` | no |

## Environment-only switches (launch and new tab, 2026-10-19)

Read once at launch from the environment, for a bench or a bisect; each falls back to the behavior before it.

| Variable | Off means |
|---|---|
| `SOLARA_NATIVE_WINDOW_LAYOUT=0` | Browser windows use the legacy layout for this launch. The native layout is on by default in development and distribution builds with the required shell and pane capabilities. |
| `SOLARA_EARLY_WINDOW_FIRST=off` | the launch tab starts before the early window is made, as before (`SolaraCoreHost.mm`) |
| `SOLARA_LAUNCH_SPARE_RENDERER=off` | no spare renderer is started for the launch tab; its navigation launches one |
| `SOLARA_SCRIPT_LOADER_AT_ONCE=off` | a content-script loader made after extensions are ready waits one task to start (engine) |
| `SOLARA_SCRIPTS_WAIT_AT_RESPONSE=off` | a navigation waits for content scripts before its request, not before its commit (engine) |
| `SOLARA_SCROLL_FULL_RATE=off` | as in 0.2.38: main frames drop to 60 Hz during a scroll and right after input on a 120 Hz display (the engine's `solara_full_rate_after_input` is 0 s), and on battery Battery Saver's 30 Hz cap holds through scrolling and typing (no input monitor); `SOLARA_MAIN_FRAME_THROTTLE=off` turns the whole 60 Hz throttle off |
| `SOLARA_WALLET_PASSES=on` | Chrome's `AutofillAiWalletPrivatePasses` stays on, and every new tab asks LocalAuthentication about Touch ID |
| `SOLARA_SYSTEM_FONTS=on` | expo-constants lists every font family at launch (`patches/expo-constants@18.0.14.patch`) |
| `SOLARA_EARLY_NAVIGATE=off` | a navigation is sent to the engine by its view's effect after React re-renders, not by the store action (`lib/earlyNavigate.ts`) |

## React Native (0.4.11)

For the native window layout, Solara defaults to a Swift browser window without React Native. The sidebar, top
strip, toolbar and pane slots use the native workspace and page pool. `SOLARA_REACT_NATIVE=1` starts React Native
alongside the native layout. `SOLARA_NATIVE_WINDOW_LAYOUT=0` restores the legacy layout and defaults to React Native.
`SOLARA_REACT_NATIVE=0` skips the React Native factory, host and bundle load in either layout, in Debug and Release.
The launch log records when React Native is off. The expected failures in `apps/browser/scripts/rn-off-test.mjs`
and the inventory track the remaining dependencies.

## Sync (0.4.11)

From 0.4.11 every build, stable and nightly, Debug and Release, runs sync on the Swift engine.
`SOLARA_NATIVE_SYNC=0` runs it on the JavaScript engine stable builds used through 0.4.10 instead, in Debug and Release
alike: a supported fallback control, not a test seam. Anything else, or the variable unset, runs Swift sync.
`NativeSyncSelection` in SolaraSync reads it once at launch, and the JS engine takes the same answer from it, so the
two never disagree.

Switching either way keeps the sync folder, the device, the key and the saved state, and loses nothing: Swift takes
over the JS engine's saved state, outbox and journalled batches at its first claim (the path 0.4.10 stable Macs take
when they update), and JS takes over from Swift the way a nightly Mac switched back to stable did (Swift marks the
batches it makes `publication: 1`, and JS sends a marked batch again only when the folder doesn't hold it). One case
can write a batch twice: a JS batch Swift republished, then a kill before Swift's checkpoint, then a fallback to JS.
The copy has the same device, seq and operations, so other Macs apply it once (marking it instead would break Swift's
own exact-match check, `NativeSyncJournal.receipts`). Macs on either engine sync with each other.

A launch whose local sync state is damaged (a batch or delta file that is empty or won't open, a gap in the deltas, a
state that won't read) is repaired by Swift in that launch, with React Native on or off, the way JS's load always
repaired it. Before sync starts, `decideSyncEngine` checks the saved state off the main thread, read only; when it's
damaged and Swift can repair it, the launch keeps Swift, logs "damaged local state: Swift repairs it this launch" and
the `sync.status` probe reports `swiftRepair: "pending"`. The first cycle removes what JS's load removes (a batch that
won't open or isn't this device's, a delta of another device or more than one compaction old, and every delta when the
state won't read), rebuilds every scope after a gap or a lost state behind the same guard JS uses, publishes the
journalled batches once, and its checkpoint is the compaction; then it removes the deltas JS's compaction would, logs
"damaged local state: Swift repaired it" and reports `swiftRepair: "repaired"`. A kill at any point leaves files the
next launch repairs the same way. Swift refuses a repair, and the launch runs JS as before, when a file it would remove
opens in the other seal format, a file opens but its JSON won't parse in Swift (JS's parser accepts some text Swift's
refuses, so Swift never deletes such a file), or a read fails: then the repair launch logs
"damaged local state: this launch runs JS sync to repair it" and `sync.status` reports `repair`. A locked key, sync off,
a pending checkpoint or anything else uncertain keeps Swift without a repair. So does an unreadable legacy
`sync-journal.nns`, which JS ignores and Swift refuses to admit: such a Mac stalls on Swift (a known gap). The choice is made once and holds for the
launch: whatever reads the engine first fixes it, so a JS repair decided too late changes nothing and logs "JS repair
refused". Damage that appears after a launch's first checkpoint still stalls until the next launch. With the
development-only `SOLARA_SYNC_REDESIGN` on, JS holds unreadable batches instead of removing them, so neither engine
repairs there. One rare case remains, as with a manual `=0`: if a batch Swift had just published (before its
checkpoint) is the file that gets damaged, the repair removes it and can reuse its seq for different edits, which Macs
that already applied the first batch skip.
With React Native off (`SOLARA_REACT_NATIVE=0`) only Swift sync runs: a launch that chooses the fallback, or a damaged
state Swift refuses to repair, syncs nothing, logs "sync needs React Native this launch" and shows sync as unavailable.
To fall back on a Mac where Swift sync misbehaves: `launchctl setenv SOLARA_NATIVE_SYNC 0`, then quit and reopen
Solara; `launchctl unsetenv SOLARA_NATIVE_SYNC` and a relaunch go back to Swift.

## Developer flags (off by default, debug builds only)

Read through `launchEnvironment`, so a release build never sees them. A prototype lives here until the owner decides.

| Variable | On means |
|---|---|
| `SOLARA_WEBKIT_SIGN_IN=on` | moving a Chromium page to WebKit first copies the cookies that page's own address gets (HttpOnly included, partitioned ones left out) into the profile's WebKit store, so a cookie sign-in (Netflix, Spotify…) comes along; at most 1.5 s, then the move goes ahead either way (`lib/engineSignIn.ts`, `WebKitCookieImport.swift`) |

## Staged rollout

A release can also reach people in steps: `scripts/release.sh <version> --phased <seconds>` and the release skill's step 5b.

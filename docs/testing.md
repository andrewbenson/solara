# Testing

## Landing checks

Run this check on the combined landing tree before landing each slice.

```sh
scripts/agent/build-app --as release-gate --config Release --compile-only
```

Require `RELEASE COMPILE CHECK SUCCEEDED` alongside the slice's Debug and test checks. This uses the Release
configuration of the full app workspace, including the app's Swift targets and packages, with `SOLARA_PROBES` off.
It compiles and links against the staged engine and skips engine and extension embedding,
and app signing. Reuse the gate's build directory for incremental checks.

To verify a complete Release bundle, run `scripts/agent/build-app --config Release` and then
`scripts/agent/probe-scan <Release app>` on the path it prints.

## Unit tests

Use the Node version in `.nvmrc` and the Bun version in `package.json`. From the root run

```sh
bun install --frozen-lockfile
bun run typecheck
bun run test
```

Bun runs the workspace scripts. Node runs tooling, browser and Raycast tests.
Typecheck covers Raycast. The root test runs the workspaces below and the
explicit list of tooling and Raycast tests in `package.json`. The native probes need C and C++20 compilers.
Linux skips the Mac suites. Use a Mac for SwiftPM, AppKit, Foundation,
the native fixture programs and the property list check. Run the full SolaraKit and host suites separately. The macOS Settings workspace runs both hosts below as part of `bun run test`.

| Package | Command | Coverage |
| --- | --- | --- |
| Browser | `bun run --cwd apps/browser test` | Native host checks, frozen data and page scripts |
| Omnibox | `swift test --filter SolaraOmniboxTests` in `native/SolaraKit` | Parsing, suggestions and frozen differential cases |
| Sync | `bun run --cwd packages/sync test` | Swift package tests on macOS |
| Import | `bun run --cwd packages/import test` | Swift |
| Shell | `bun run --cwd packages/shell test` | Swift |
| SolaraCore | `bun run --cwd packages/solaracore test` | PiP, tab and window behavior, agent tools and Node tests |
| Raycast | `bun run --cwd extras/raycast-solara test` | Raycast CLI transport, search paging, deduplication and legacy script fixtures |
| `native/SolaraKit` | `scripts/agent/test-solara-kit` from the repo root (includes `-DSOLARA_PROBES`) | every suite |
| Settings | `bun run --cwd packages/settings test` or `scripts/agent/host-harnesses --only selection-host,onboarding-host` | No browser or visible window required. Selection checks two real overlay slots, input, replacement and cleanup. Onboarding runs 30 cases covering window binding, startup, import cancellation, folder choice and durable join recovery across remounts. |
| All native hosts | `scripts/agent/host-harnesses` shares SolaraKit's SwiftPM build. Use `--list` for names and `--only name,name` for a subset. Logs go to `.hill/host-harnesses/logs` or use `--scratch <outside-repo-dir>`. | Required for stable releases, optional for nightly. Includes pairing, side panel, sheet, bookmark, overlay and notice hosts. |
| New Tab notices | `node apps/browser/scripts/newtab-notices-test.mjs <Debug app> <scratch directory>` | A due seven-day check-in and explicitly queued 1.0 release notes in hidden windows: native-only banner/postcard/page, light/dark rest and hover captures, keyboard/AX close, New Tab field text/selection restoration, focus moved elsewhere, navigation, profile and window fences. The native hosts also send inactive-window mouse events: feedback rejects the activation click, while a deliberate later click emits feedback once. Compare the six PNGs and matching state JSON files in `captures/` at the same display scale, window size and layout. The driver checks settled motion and state. It has no pixel baseline. `scripts/agent/host-harnesses --only check-in-host,postcard-host,personalize-host --scratch <scratch directory>` exercises native input and lifetime paths. Inspection hooks are Debug-only; `scripts/agent/probe-scan <Release app>` checks their absence. |
| Native overlay hosts | `scripts/agent/host-harnesses --only sad-tab-host,selection-host,swipe-host,frozen-page-host,area-recovery-host,favicon-host --scratch <outside-repo-dir>` | Actual Swift hosting/state mapping, actions, replacement, current receipts and unmount; swipe also covers native New Tab marks. Recovery and Search controls cover explicit keyboard traversal, Space/Return/keypad Enter, AX press, preserved page focus on presentation and inactive first clicks through AppKit with a rejecting first-mouse control |
| Main-process memory soak | `node apps/browser/scripts/main-process-memory-soak.mjs <Debug app> <new scratch directory> [--repetitions 600] [--max-growth-mib 28]` on the workhorse VM | Opens and closes 600 fixture tabs in a hidden native-only instance after a 100 s settle and fails if the main process's `phys_footprint` grows past the bound (main before the closed-tab replay fix: +38 MiB; after: +19 MiB). A measurement, not a landing gate: idle transients reach about 35 MiB, so read the trend, and `PagePatchRingTests` is the deterministic guard |
| Closed tabs free their page views | `node apps/browser/scripts/closed-page-views-test.mjs <Debug app> <new scratch directory> [--closes 8]` | Opens and closes fixture tabs in a hidden Debug instance and fails unless every closed tab's `WebContentsViewCocoa` deallocates within 10 s (`page.driver` `closedPageViews`). Debug-only bookkeeping such as `NoteEvent`'s event log must not keep a closed page alive, or Debug memory soaks report leaks Release doesn't have |
| Sync pin apply corpus | `swift test --filter SyncPinsApplyReplayTests` in `native/SolaraKit` | Four frozen representative fixtures replay under both native configurations |

Use `RelaunchPersistenceTests` for restoration from disk. The sync fixtures' `simulateReload`
checks convergence in memory. See [the store guide](store-api.md) for the writer and quit path.

For the full SolaraKit suite, run `scripts/agent/test-solara-kit` in a checkout with no other build using
`native/SolaraKit/.build`. It builds once and runs XCTest, then runs timing checks for bookmark lookup,
concurrent reads, catalog replacement and persistence flushes before starting seven Swift Testing processes. Each process
runs its tests serially. This keeps the profile width sweep and sidebar viewport tests on separate main
threads, prevents overlapping changes to app-wide accessibility settings and limits concurrent database
writes. Each stage has a nine-minute deadline. The command prints each group's log and exits nonzero if
any group fails.

For a focused check, use `scripts/agent/swift-test-bounded --package native/SolaraKit -- -Xswiftc -DSOLARA_PROBES --filter SuiteName`.
Without the define, `SolaraProbesTests` compiles to nothing.

Give a Swift package's tests a deadline with `scripts/agent/swift-test-bounded --timeout SECS --package DIR -- <swift test
arguments>`, never `timeout swift test`: `timeout` ends swift-test but leaves its `swiftpm-testing-helper` running a hung
test, holding the main thread and the UI gate (`--help`).

Horizontal profile placement: `top-strip-test.mjs <Debug app> --only=trailing --keep-data` checks actual native
frames across window widths, acted Spaces fullscreen, profile switches, long and one-letter names, and a hidden
single-profile name. The visible name leads the first tab, follows windowed traffic lights and reserves at least
84 pt for the fullscreen island; a hidden name reserves zero. Downloads remains inside the 8 pt right inset and
overflowing tabs retain their 96 pt minimum. Use the default native layout. The former layout switch no longer selects a fallback.
Swift coverage is in `StripControlsTests`, `StripPeekRowTests`
and `WindowLayoutContractTests`. These placement changes require VM verification; no app or Swift checks ran on
the owner's main Mac.

The strip driver reads its window's screen `visibleFrame` through the Debug-only
`SolaraTopStrip.devScreenVisibleFrame` helper before sizing. It caps the ordinary fixture at 1600 × 800 within
that frame, verifies the actual bounds, and derives sampling points and capture crops from the selected size.
The trailing matrix records widths that exceed the screen and tests the available maximum. A screen too small
for the ordinary fixture's complete item comparison is recorded as a skip. Wait failures name the unsatisfied
conditions and preserve their final snapshot. `state.snapshot` accepts up to four `stripPoints` pairs, with
optional boolean `stripLabels` and `topStrip`, but rejects points outside the actual window. The Debug
`SolaraTopStrip.devResizeWindow` helper works with either rendering path. Geometry checks read layout ownership
and fullscreen state from `SolaraWindowShell.describe`; the probe's `windows.shell.contract` carries the bounds.

A test instance holds the uitest lock for as long as it runs, and the UI gate quits one that has held it 60 minutes. A
longer run (a soak) sets `AC_UITEST_MAX_HOLD=<minutes>` before it launches and runs off-hours, when nobody needs UI
tests: every other agent's UI test waits for it.

Run the CLI tests from the repository root with `PYTHONPATH=apps/cli python3 -m unittest discover -s apps/cli/tests`.
Run `node --test apps/cli/tests/page-elements.mjs` for the built-in action expression.
After rebuilding the engine and Debug app together, run
`TMPDIR="$SCRATCH" scripts/agent/agents-listener "$APP" Listener.test_04_page_references`.
This launches a hidden scratch instance and loopback fixture and exercises CLI and bundled MCP access,
node identity, truncation, hostile strings, form events, scroll positions and history boundaries.
Use a short, absolute scratch path for the Terminal socket. Run
`node apps/browser/scripts/cli-commands-test.mjs "$APP" --scratch="$SCRATCH"` and
`TMPDIR="$SCRATCH" node apps/browser/scripts/cli-sidebar-test.mjs "$APP"` with a Debug app.
Run `node packages/solaracore/scripts/acceptance.mjs "$APP" "$SCRATCH/upgrade" retired-control`
to check an upgraded profile without a debugging port. See [CLI tests](cli.md#test) for installer checks.

### Comparing New Tab notices

Use a fresh scratch directory per launch. The first two windows must expose Personalize before the driver
queues notices. Check `dark-rest`, `light-rest`, both hover states and both release pages in `captures/`.
Each PNG has a JSON file with window coordinates, display scale, glass frame and notice motion. The PNG
is an in-process view capture. Inspect the separate Metal artifacts for the shader layers.

The postcard enters at 2° and the open page ends at −1°. A fixed delay can catch the postcard still
dropping or the page partway through its spring. Even the last timer tick varies slightly. The driver
waits for natural settlement, then samples the page at four seconds of animation time through the Debug
probe. Compare like crops and state before attributing individual edge or glyph pixels to layout.
The original comparison is in `a393ed67e`, with the restored-tab fix and pixel analysis in `0fb379ede`.

## Running a single test

From the root, run `node --test apps/browser/test-fixtures/lib/pageScriptTheme.test.mjs`.
For Swift, run `swift test --filter ReplayTests` in `native/SolaraKit` on a Mac.
Archived guest tests require an older app with its own bundle.

The recorded JSON, compressed cases and generated Swift are frozen. Review expected-data changes alongside the Swift behavior they cover. Historical source hashes in `SolaraSyncTests/sources.json` describe the original recorders. For live catalog updates run `node native/SolaraKit/Scripts/bang-list.mjs --help` or `node native/SolaraKit/Scripts/icon-catalog.mjs --help`.

## End-to-end checks

End-to-end checks need a built app and are run by hand. Each runs hidden instances through `scripts/lib/instance.mjs`
and prints one line per check (PASS/FAIL, ms), a failure's first lines, then a summary with the path of the log that
holds the rest.

Compare drivers and bisect only on fresh builds of the trees being compared, each with its own derived data. A Debug app
built incrementally over several other trees can fail checks that a fresh build of the same tree passes: one such app
failed three pane-prompts legs (2026-11-01) that every fresh build, before and after, passed.

A URL handed to a hidden instance (`SOLARA_BACKGROUND=1`) is forwarded to the owner's running app, or the default
browser, unless the instance runs with `SOLARA_ACCEPT_EXTERNAL_URLS=1`. `launch({ urls })` sets it and refuses to
hand URLs to an instance whose env turns it off; any other way of handing an instance a URL must set it too.

| Check | Run | Guards |
| --- | --- | --- |
| Release smoke test | `.claude/skills/release/scripts/smoke.sh` (the `release` skill) | Every release, whole |
| Shortcuts | `node apps/browser/scripts/shortcuts-test.mjs <Debug app> matrix`, then `… presses` and `… precedence` | `matrix`: every shortcut in every focus, dry (0.2.8: ⌘1–9 were swallowed outside a page). `presses`: real presses, ⌘T/⌘L/⌘F focus handoffs, ⌘Q. `precedence`: a Sheets-like page editor that preventDefaults every ⌘/⌃ key; checks Prefer Solara (⌥⌘↓, ⌥⌘→, ⌘1, ⇧⌘], and default ⌘L/⌃F5 act before the page sees them), Use Both (one ⌘F/⌘S, or explicitly chosen ⌘L, stays with the page, a second within the double-click interval goes to Solara) and Prefer Website, default and chosen. About 6 and 4 min; native snapshot cross-checks registered menu entries, dispatch results, active tabs, panels, sidebar visibility, find state and focus handoff traces. Both layouts also check remapped, cleared and conflicting bindings. Precedence follows the remapped Find key on a page that handles it. |
| Bookmarks bar | `node apps/browser/scripts/bookmarks-bar-test.mjs <Debug app> [--keep-data]` | A fresh hidden instance under the uitest lock, using scratch bookmarks and local pages: it launches without a bookmarks-bar override, requires the hosted kind `bookmarksBar` and verifies that React Native never started; native visible frames, overflow and Other, current/background/foreground/window/split modifier presses, folder/overflow/Other and context menus, exact native menu models and choice effects (DEBUG hooks choose without showing a menu and capture Copy Link without using the system clipboard), cancelled drag, reorder, move into a folder, folder to pinned sidebar group, empty import/hint, and New Tab Only visibility. The Debug bookmark bar probes inspect layout and drive native interaction without moving the pointer or activating the app; x is local to the bar and modifier bits are AppKit flags. Run it in layouts 0 and 1. Add Folder drives the native sheet and checks placement relative to the menu item. The native menu hooks `devBookmarksBarMenu(windowId, trigger, id)` and `devBookmarksBarChoose(windowId, trigger, id, choiceId)` return JSON; triggers are `item`, `folder`, `overflow`, `other`, `blank` and `import`. `devBookmarksBarKey(windowId, key, id, modifiers, fullKeyboardAccess)` sends a key through the bar's real key handling as if that control were focused and returns `accepted`, `focusedId`, `keyViews` and any `menu` it opened; `devBookmarksBarAccessibility(windowId)` returns the bar's accessibility tree (role, label, and per control role, role description, label, help and actions in visual order). It checks arrow, Home/End, Return, ⌘Return, Down, ⇧F10 and Escape handling, the Full Keyboard Access gate, and the accessibility tree. `devBookmarksBarDrop(windowId, x, folderId, payload)` runs a link or tab payload through the bar's real drop validation and event; it also drops links between items, into a folder and into Other, refuses javascript:, file: and plain text, and drags real tabs through the sidebar onto its own window's bar, onto a second window’s bar in the same profile (the link is copied and the tab stays in its window and index) and as an about:blank tab (no bookmark). The choice hook returns `accepted` and captures `copyText` only for that invocation. Hooks are absent from Release. |
| Developer Mode toolbar | `node apps/browser/scripts/developer-toolbar-test.mjs <Debug app>` | The native toolbar on a 127.0.0.1 page, light and dark: Chromium's NONE and no not-secure badge, the URL not moving when editing starts (1 px at 2x), ⌘L editing in place with Return going and Escape keeping the URL. The native snapshot also checks the selected tab’s final URL against the expected result. About 1 min |
| Profile swipes | `node apps/browser/scripts/profile-swipe-test.mjs <Debug app>` | Window-level swipes exercise pager races, including a renderer hit outside its frame. The driver checks profile order, window selection, acknowledgments, routing, timing, navigation, haptic counts and captures against native snapshots. It identifies completed traces by start time and sequence. |
| Profile dots at launch | `node apps/browser/scripts/profile-dots-launch-test.mjs <Debug app> <scratch directory>` | A hidden default-native-layout window restored on Work, second of four profiles, as in the release smoke fixture. Before any swipe or profile switch, checks the native footer's dot order and opacities against the restored selection and saves JSON and an in-process PNG. |
| Tab dragging | `node apps/browser/scripts/tab-drag-test.mjs <Debug app>` | Dragging in the top tab strip moves the tab, never the window (0.2.18); the empty strip moves it over its whole height and a double-click zooms (0.2.25); the empty sidebar under the rows moves it too, and a double-click there still opens a tab; native snapshot cross-checks drag workspace order, ownership, pin/folder/group/split membership, stored frames, sidebar drag geometry, window drag counts, file drags and zero performed haptics |
| Sidebar tab moves between profiles | `scripts/agent/locked uitest -- node apps/browser/scripts/profile-drag-test.mjs <Debug app> --out=<snapshot directory>` | Hidden AppKit drags with cycle and number shortcuts, both edges, repeated holds, cancellation including the warning, placement between rows and in pins, same-profile reorder, split, tear-off, single-profile and private windows. Omit `--out` to skip snapshots. |
| Drag carry | `node apps/browser/scripts/drag-carry-test.mjs <Solara.app> <scratch directory> --matrix --in-process` | Release-compatible original-session destination proof: real CG source drags and mid-drag input, native spring targets, Chromium destination callbacks, unchanged pasteboard identity, trusted image/link payloads, exact text-field insertion and cancellation restoration. `--matrix` covers all numbered tab/profile shortcuts, both cycle keys and began/may-begin swipes. `--only=controls` checks image/link controls; `--only=inputs --matrix` tests input/cancel separately. The opt-in native adapter (`--in-process`) exists only in Debug builds; on Release run `--only=inputs --matrix`, which carries every input mid-drag and checks cancellation restoration without a drop. `profile-swipe-cancel` presses Escape 160 ms after a swipe and checks the original selection holds 1.5 s later. Evidence records actual source operation and rollback; it does not claim WindowServer hit-testing or automatic AppKit spring dwell. Omit `--in-process` for the strict drawn automatic path. |
| Native top strip | `node apps/browser/scripts/top-strip-test.mjs <Debug app>` | Two fresh native launches exercise the same pinned tabs, groups, splits and downloads. The driver compares chip geometry, hit spans, tooltips, pixels and animation samples, and checks the native traces against the expected motion curves. |
| Dock timing | `node apps/browser/scripts/top-strip-test.mjs <Debug .app> --only=dock` | Command-driven hide, show and mid-flight reversal exercise the dock slide at 30, 60 and 120 Hz. Use `node apps/browser/scripts/native-layout-test.mjs <Debug .app> --dock` to compare sidebar frames and Chromium layout cost on old and new builds. Checks cover strip, card and button endpoints, settling, velocity retention and the handoff to peek. The driver saves samples in `dock-motion.json`. |
| PiP window policy | `timeout 240 scripts/agent/locked uitest --as p33 -- node apps/browser/scripts/pip-window-test.mjs <Debug app> <output-directory>` | Local canvas-stream video and document PiP (document first); inactive pinch via CG-backed `NSEvent` began/changed/ended sequences sent to `NSWindow.sendEvent`, with decoded payload, frame-root hit-view ancestry, recognizer reattachment before dispatch, delegate/action traces and effective size limits; simulated global-routing hit decisions, ⌘-scroll, disabled/foreign-window guards and recognizer setup; levels, Spaces/full-screen/tiling flags, AX role/subrole and observed external geometry setter outcomes with frame restoration, Windows-menu exclusion, hidden/focus guards, Keep on Top, chosen display and delayed frame retention after simulated Space, activation and display notifications. Uses the second display when connected; reports its absence. The caption legs use local native WebVTT, YouTube and Netflix fixtures to check CC toggles, cue changes, gaps and markup changes. Pass `--captions-only` to run just those legs. Real full-screen Spaces and external tilers remain owner checks. |
| Windowing | `node apps/browser/scripts/windowing-test.mjs <Debug app>` | Window frames and what the screen shows in passing; the native snapshot cross-checks initial window/tab ownership and the tab transfer after the drop |
| Hidden panes | `node apps/browser/scripts/hidden-pane-test.mjs <Debug app>` | What changes while a tab is hidden (URL, title, loading, zoom, find bar, a permission prompt) is on screen the moment it is shown; native snapshots cross-check hosted prompt capability, selection, hidden navigation/title/zoom, shown native toolbar loading/zoom labels and the permission prompt |
| Hover layout | `node apps/browser/scripts/hover-shift-test.mjs <Debug app>` | Checks native sidebar, strip and download frames before and during hover. |
| Shell hover | `node apps/browser/scripts/shell-hover-test.mjs <Debug app>` | With `SOLARA_NATIVE_SHELL=1`: the native sidebar's rows hover, a native view in the shell's overlay slot stops them hovering, a row under a still pointer leaves when the native view arrives and enters when it goes, a native view over the peeking sidebar takes its hover too, and finding the layer under the pointer takes under 40 µs with `SOLARA_SHELL_MAIN_TOP=0`; with the main root on top (the default) the lookup takes under 120 µs and runs at most once a frame (a 120 Hz pointer stream costs at most one lookup per frame and 3% of a core at 60 Hz) and hover enter and leave land within a frame of the move; the native snapshot cross-checks hovered row ids and the same raw lookup, stream and latency measurements |
| Peek while inactive | `node apps/browser/scripts/left-edge-active-test.mjs <Debug app>` | The hidden sidebar peeks from the window's left edge only while Solara is the active app (dev activity override, `devLeftEdgeAppActive`): no peek at or beside the edge with another app in front, a peek that is out slides away when Solara stops being active, and no system-wide pointer monitor in the background, even at the screen's left edge. Under a minute |
| Sidebar chrome | `node apps/browser/scripts/sidebar-chrome-test.mjs <Debug app>` | With the shell and native top strip on, the native column's header and footer: the blank header drags the window and a double-click acts as the titlebar's (so does the thin margin above and beside the page while the address bar is in the sidebar), the address bar sits in the header's slot through toggles and a reload and opens its dropdown, both downloads buttons open the list, the resize handle drags live, keeps the width on release and resets on a double-click, the profile dots switch profiles, drops on the header and footer open tabs under the native glow, and top tabs take the column away. A profile-dot click after every check makes sure clicks still land; the native snapshot cross-checks the column and address bar, window frame, downloads, profile switching, dropped tabs and column dismissal; the native snapshot also cross-checks the header drag counter and the live, committed and reset widths. A fresh two-window session commits a width and icons-only through the store and checks both native sidebar frames: only the target window changes, while the other keeps its pinned width and icons-only value |
| Tab number hints | `node apps/browser/scripts/tab-number-hints-test.mjs <Debug app> <scratch directory>` | The Debug tab-number probe holds Command for 250 ms and inspects rendered bindings on tiles, pinned rows, groups, splits and list rows. The driver checks all nine selections, remapping, unbinding, cancellation, Caps Lock, the setting, rail, top strip and Little Solara exclusions. It saves PNG and JSON captures under the scratch directory. |
| Sidebar rail | `node apps/browser/scripts/sidebar-rail-test.mjs <Debug app> [--shots <dir>]` | The icons-only rail under the native shell: View › Icons-Only Sidebar narrows the native column to 84 pt and back to the saved full width, which the rail never overwrites; in the rail the footer's downloads button and profile dots sit in separate bands inside the column, and a pending update is a round 34 pt button inside it; Settings › Tabs' switch is the same setting. `--shots` writes in-process snapshots (see `devSnapshotWindow` below for what they can't show) |
| Update pill | `node apps/browser/scripts/update-pill-test.mjs <Debug app>` | With a pending update simulated by the Debug-only `devSimulatePendingUpdate` (no feed, no Sparkle): the sidebar pill sits above the footer and the last of 40 tabs scrolls clear and accepts a click, a click asks the updater to install, the app menu shows Restart to Update only while one is pending, top tabs show clickable full and compact toolbar pills, including when an update arrives after switching layouts, clearing it removes all three, and an install that quits goes through the normal quit and the tabs come back on relaunch. The real Sparkle install and relaunch is an owner check |
| Window close and mute | `node apps/browser/scripts/window-close-and-mute-test.mjs <Debug app>` | ⌘W through every regular tab of a window with a pinned tile leaves it on a New Tab page with the tile kept; with no pins, ⌘W on the New Tab page left by the last tab closes the window; New Window opens on the profile of the window it's chosen in; a real page notification from a local site is delivered with sound until the site is muted, then without (`sound` on the memory adapter's delivered row; the system adapter's sound is an owner check). The private-window release leg checks deallocation through a weak-window observation and advances the AppKit event loop on the surviving window while the closed window is allocated. |
| Closing a window with two profiles | `node packages/solaracore/scripts/profile-close-test.mjs <Debug app> <scratch directory> [repetitions]` | An extension's `windows.remove` and a title-bar close both ask about the second profile's unsaved page; Cancel keeps every tab in order, an empty New Tab included, with the typed text; Leave closes them. DevTools answers the prompts, so the sheet itself isn't checked |
| Sidebar and strip closes | `node apps/browser/scripts/sidebar-close-test.mjs <Debug app> [--no-sheets]` | Through AppKit's event path: a row's close button closes a background tab and keeps the active one; on the active row it hands over to the store's successor. A middle click closes a list row. A pinned row's button first unloads it, then removes it with a "Removed Pinned Tab" toast whose Undo brings it back. A middle click on a pinned tile unloads it. The top strip's button closes its tab. Closing the last list tab beside pinned tabs asks nothing and keeps the window. A window's only tab asks first in a sheet on its window, with the profile's own name; a second press adds no second sheet, Escape keeps the tab and Return closes it with its window. Closing a window's last tab of one profile asks with each profile's count, closing one that has a sibling in its profile asks nothing, and Move Tab to Profile asks in a sheet whose Escape leaves the tab where it was. Every sheet is the real one (`alertSheets:1`), answered through its keys. The native snapshot agrees after each. Use `--no-sheets` to skip sheet cases. |
| Sidebar clicks | `node apps/browser/scripts/sidebar-click-test.mjs <Debug app>` | One click opens a tab or pinned tile: in the frame its hover card appears, under another tile's appearing card, after a New Tab and after closing a pinned tab (0.2.39-nightly.5: tabs needed two clicks); the native snapshot cross-checks each clicked tab ID as the window’s active tab and confirms a closed pinned tile remains in its tab list |
| Page clicks while the page moves | `node packages/shell/scripts/page-click-test.mjs <Debug app> <scratch directory>` | A click sent while the toolbar, sidebar or sharing bar is moving reaches the control drawn under it, within 1 px. The probe reads where the page is on screen just before it clicks; without the fix, clicks land 10 to 41 px off |
| Sidebar bulk changes | `node apps/browser/scripts/sidebar-bulk-test.mjs <Debug app>` | Duplicating 8 tabs, opening 8 and closing 6 at once leaves no slide stuck part way, the rows in store order at a 37 pt pitch, and the hovered row the one drawn at the pointer's y; the native snapshot cross-checks the window’s ordered tab IDs after each bulk mutation against the measured native rows |
| New Tab Personalize | `node apps/browser/scripts/personalize-test.mjs <Debug app> [--keep-data]`; `scripts/agent/host-harnesses --only personalize-host --scratch <scratch>` | Native hosted palette button/panel and shared Swift onboarding pickers; current-profile and private-window fencing, selected-layout no-op, theme/layout receipts, outside dismissal, keyboard/AX presses, inactive first clicks, remount and two-window isolation. In-process light/dark captures; Debug-only `SolaraHosted.devPersonalize(windowId, action, argument)` inspection. |
| Onboarding | `node apps/browser/scripts/onboarding-test.mjs <Debug app>` | No text field sits behind the onboarding card, a click on the first row's checkbox toggles it, another window keeps its New Tab field meanwhile, and the New Tab field is back and focused once it ends, in a bar of the same height (the hidden New Tab field took the first row's cursor and its checkbox clicks); advancing from source through passwords and layout ends with the outro saved. Also run PasswordManagerSetupTests and render the onboarding snapshots. In a scratch profile verify store approval, cancellation, return to the guide, pin visibility and saving and filling in two profiles. The native overlay, through `devOnboarding`; the native snapshot cross-checks the onboarding step, checkbox state, window focus and dismissal; the native snapshot also cross-checks each window’s accessibility text-field count |
| Report a Bug | `node apps/browser/scripts/report-bug-test.mjs <Debug app> <fresh output directory>` | Help › Report a Bug… (through the real menu item), the command bar's Report a Bug row and a Little Solara window each open one new foreground tab in the main window with the form's fields filled (version, macOS, Mac model, layout, Top tabs after the switch) and no page URL, title or home folder in it. With a fixture reports folder (`SOLARA_DEV_CRASH_REPORTS_DIR`, Debug only): the first run seeds the last-seen mark and never prompts; a new report of ours (a helper's and another app's beside it) prompts once over the window without becoming key, Report fills the crash field (exception, queue, binary, top 15 frames, no home folder or page data) and selects the .ips in Finder (recorded, not opened, in a hidden instance), a relaunch doesn't prompt again, and Not Now on a newer one opens nothing. Writes `crash-prompt.png` (the prompt) and `crash-prompt-window.png`. About 2 min |
| Tool tour | `node apps/browser/scripts/tool-tour-test.mjs <Debug app>` | In a fresh 1360×860 window the native tour finds every anchor, a click in the spotlight reaches the page and one on the dim does nothing, Next and Back step (Next on the split stop’s card, which sits inside the spotlight), Done ends it, and a skipped tour is still gone 1.5 s later. Native snapshots check the host’s visible stop index and anchor ids after each step. Button clicks use measured native control frames, with the split-stop button still required inside the spotlight. Use `--stale-mirror` to force compatibility layout and pause its profile and window mirror while driving the same Help entry point |
| Settings layout | `node apps/browser/scripts/settings-shift-test.mjs <Debug app>` | Nothing in a Settings pane moves, appears or changes after its first frame, on every pane; search: ⌘F focuses, typing finds the row, Return opens its pane with the row in view and highlighted, Escape clears. Through `devSettingsSwitch` and `devSettings("search")`; the native probe snapshot (`instance.snapshot()`) also reports the Settings window, first and settled view and switch counts, stability, search results, highlighted row and viewport, and cleared query |
| Settings reopen | `node packages/settings/scripts/settings-reopen-test.mjs <app>` | The native Settings window, opened, closed and opened again, is key, has its title and back/forward, and takes typing (the reused pre-built view lost its toolbar and kept a switch focused, so a reopened window took no keys) |
| Internal pages | `node apps/browser/scripts/pages-test.mjs <Debug app>` | The native pages, driven by clicks and keys: Downloads lists the window's downloads, search filters and Escape clears, ✕ removes one, Clear All keeps the running ones; History groups by day, search filters, hover shows a row's checkbox, click and shift-click select, Cancel clears, and Clear Browsing Data… clears and closes; Bookmarks opens folders from the tree, searches across folders, selects with click, ⌘-click and shift-click, deletes with an Undo toast, and moves a dragged row; the ⌘D popover and the bookmark editor: Return, Esc, a click outside, the folder picker, Remove, and no Save without a URL; Create a Profile: Return creates, a preset shares data, Esc and a click outside create nothing; the calendar preview lists the fixture's events (`SOLARA_CALENDAR_FIXTURE=1`) and a row shows the calendar tab; the meeting alert's Join opens the meeting and Ignore dismisses it; its inline fallback now hosts `MeetingAlertFrameView` for native motion and natural height (`LiveCardFrameTests` covers height/event/state routing; VM execution pending); the page prompts (permission, password, autofill, external app, engine offer, device chooser, blocked pop-ups) open in a native `PopoverView`; Esc or a click on the page leaves the first six unanswered and closes the pop-ups list, and a pop-up's row opens just that one; under the native shell the meeting alert is a native frame in `shell.overlay` at the measured position (300 wide, 52 from the top), Join opens the meeting and ✕ dismisses it; the native snapshot cross-checks page models and control frames, bookmark catalog changes, downloads, profile creation and sharing, pane prompts, calendar selection and meeting-window geometry; bookmark drags require zero performed haptics. |
| History mutations | `node apps/browser/scripts/history-mutations-test.mjs <Debug app>` | Two isolated profiles with the same seed URLs. Switch profiles while the native Remove sheet is pending and confirm the stale sheet. Both profiles retain the selected URL. On the current History tab, selected and single removal delete only the originating profile's URLs. A history-only last-hour clear retains the older visit and a Chromium cookie. |
| History clear and import retry | `node apps/browser/scripts/history-clear-retry-test.mjs <Debug app> reimport`, `hooks`, or `large-import [50000\|150000]` | Import Safari history, clear All time in Profiles, relaunch, and confirm the same file restores both engine visits. The large import checks the receipt and engine visits across a timestamp tie. The default 50,000-row case also checks that a repeat adds zero new URLs and no duplicate visits. The 150,000-row case exercises the scaled History write deadline. The hooks check loads a scratch configuration and verifies that both clear paths remove both log files and the cleared profile picture. Use `--history-only` with `pages-test.mjs` for its History and Clear Data checks. |
| Native group panel | `node apps/browser/scripts/group-panel-test.mjs <Debug app> <scratch> --shell=0` (repeat with `--shell=1`) | Native card with native rows, 264 × 194.5 pt fixture, pointer-to-search focus, typed filter and Return, row activation, and matched all/filtered in-process captures. Focused `SidebarGroupCardTests` cover origin/selection restoration, detach, row keys and AX. |
| Folder panel | `node apps/browser/scripts/folder-panel-test.mjs <Debug app>` | The native pinned-folder panel has three 34 pt member rows at a 37 pt pitch. Clicked through the window, on opening and every reopen, its measured card sits 6 pt inside the measured sidebar and 6 pt below the freshly measured tile, with width equal to the sidebar width minus 12 pt; member rows sit 6.5 pt inside the card, have its width minus 13 pt and stay inside all four card edges, with the last row 9.5 pt above the card bottom (within 0.5 pt). The native snapshot with `tabDrag: true` supplies the card frame and cross-checks the folder id, visibility and member row frames against fresh window measurements within the same bounded poll. A row shows its tab and closes the panel; reopening succeeds; a page click, second tile click and Escape each close it; native snapshots cross-check selection and dismissal |
| Refused workspace fallbacks | `node apps/browser/scripts/fallback-refused-test.mjs <Debug app> <fresh output directory>` | Freezes a seeded store. Refused controls must preserve the workspace and open no panel, menu or sheet. |
| Sidebar scroll | `node apps/browser/scripts/sidebar-scroll-test.mjs <Debug app>` | The pinned tiles hold still while the tabs scroll (Dia's dock), with the address field in the sidebar and without: a row dragged onto a tile after a scroll pins it there, selecting a tile while scrolled leaves the list put, and a dock too tall for the window scrolls with the tabs; the native snapshot cross-checks the Chrome window number, selected tile, and pinned tile ids and order |
| Sync | `node packages/sync/scripts/e2e.mjs <Debug app>` | Two and three Swift peers through one scratch folder, driven by native probes (`docs/sync.md`) |
| Synced password changes | `node packages/sync/scripts/password-replace-e2e.mjs <Debug app> <fresh scratch> [--sealed]` | Two Swift peers with their own notes on each login: a change lands on that site's row only, linked logins and notes stay, competing edits converge, an edit during a replacement survives a restart, idle copies write nothing |
| Remove from Sync | `node packages/sync/scripts/remove-from-sync-e2e.mjs <Debug app>` | Two hidden instances through one scratch folder: every remote row carries a removal and an owner's names its dependents, a profile on the Mac isn't offered, a stale token is refused, removing a profile deleted elsewhere hides its row at once, the other Mac gets the `prof:` tombstone and keeps its other profiles, and the request settles. It opens Settings › Sync and tries a window capture of each (fails while the screen is locked; the button and sheet look is a visual check) |
| Sync pairing | `node packages/sync/scripts/pairing-e2e.mjs <Debug app> [--require-all]`; scanner: `node --test packages/sync/scripts/pairing-scan.test.mjs` | Two hidden instances through one scratch folder, driven by probes: discovery, mailbox tamper/replay/flood isolation, pair/deny/not me/cancel/crash up to Allow, and a privacy scan of the folder, logs and data for the root key, phrase, code and names (`docs/sync.md` › Tests). Pairing refuses on a locked screen, so the pairing cases fail at once there; Allow is an owner check, never a skip. Pending: a full `--require-all` run on an unlocked screen (12/12 locked-screen-safe passed 2026-11-02) |
| Sync handover | `node packages/sync/scripts/upgrade-handover-e2e.mjs <source Debug app> <upgraded Debug app> <fresh scratch>` | Two Swift peers. The upgraded app publishes each edit from the source app’s durable journal once. Both peers converge after relaunch and recovery from unreadable local state or a damaged batch. |
| Sync pairing and recovery | `node packages/sync/scripts/pairing-e2e.mjs <nightly Debug app> <work dir> --joining-app=<stable Debug app> --mixed --only=mixedPairing,cancelWhileComparingReturnsToFound`; `node packages/sync/scripts/native-installation-recovery-e2e.mjs <Debug app> <fresh scratch>` | Nightly and stable both pair on Swift using the Debug sync probes. Native installation recovery interrupts durable create, join, stop and removal boundaries and checks recovery on restart |
| Import | `node packages/settings/scripts/import-e2e.mjs <Debug app> <scratch dir>` | Native-route assertion plus cookies, addresses and cards from a fake Chrome home (`packages/import/README.md`) |
| Import sources | `node packages/settings/scripts/import-sources.mjs <Debug app> <fresh scratch> [case,...]` | The Swift-only importer against owned fixtures, one hidden instance per case (35): Dia (both, pinned, open, two profiles, empty), Safari (export zip and folder, direct, no cookies, bad file, no Full Disk Access), an HTML file sequence, Firefox and 22 Chromium-family browsers. Each checks the exact counts, error and notes, no script routing, an empty vault, unchanged source profiles and the exact workspace and bookmark library once pending writes reach zero. Replaces the retired dia, safari and html parity drivers |
| Native profile deletion | `node apps/browser/scripts/profile-delete-e2e.mjs <Debug app> [--passkey-cleanup] [check…]` (`--list`) | Each check uses a fresh hidden instance with a mock keychain. Run without the flag on the current engine. With a saved Touch ID selector, cleanup deliberately refuses and the test checks that the selector survives and deletion stays queued. Without a selector, unloaded deletion can finish. `--passkey-cleanup` selects success assertions only. It cannot enable Keychain access. The following success cases require a fixture that supports cleanup. Real-device verification still needs a signed build and disposable Touch ID credentials in two profiles. Check that deleting a loaded or unloaded profile and resetting Default each remove only the target’s credentials. `delete-loaded` deletes A with Chromium and WebKit pages open, requires immediate store removal, permanent identity retirement and a queued Chromium orphan pending restart, but immediate WebKit removal; a graceful relaunch drains the queue automatically and removes both engine directories, and a second relaunch checks no resurrection. `delete-unloaded` materializes A in launch 1, closes its tabs before quitting, then uses a gated pre-engine startup hook to dispatch the production deleteProfile command before history and bookmark services can load A in launch 2 and requires queue drainage and directory removal in that session; another relaunch checks no resurrection. Both retain B and Default cookies and localStorage and reject retired id/data id reuse. `crash-before-relaunch` reloads A with both engines live, deletes it, then the app exits itself through the gated `SOLARA_TEST_PROFILE_DELETE_CRASH=pending-restart` hook immediately after cleanup records only Chromium pending restart. After exit, the check requires the target pending-restart log and crash marker, a durable queued orphan and absent profile in read-only SQLite, a retired ledger identity, Chromium still on disk and WebKit gone. Its first unarmed launch must drain the orphan, remove both engine directories and retain B and Default cookies/localStorage before any quit; another relaunch checks no resurrection and retired identity reuse is rejected. `crash-after-tombstone` exits after durable ledger reservation and before engine deletion, then recovers through unloaded cleanup on an unarmed launch. `default` preserves shared Default data, then clears its final reference through deleteDefault while retaining Chromium/Default and removing its WebKit store. Crash opt-in requires scratch data, exact re-key test opt-in, the file/mock keychain, background mode, TestBuild and no distribution signature through the existing SolaraCore test gate; no new pod dependency. Only the app deletes profile storage; the test never removes WebKit fixtures through a module or filesystem API. After each check, surviving WebKit directories (including newly created profile identities) are logged one exact absolute path per `[profile-delete] leftover <path>` line and listed by check in the terminal/log summary and `results.json`, on passes and failures. Passing checks remove only their own scratch data directory; failed scratch data stays for diagnosis. |
| Safe Storage re-key | `node apps/browser/scripts/rekey-e2e.mjs fixture <Debug app> <dir>` once, then `… run <Debug app> <dir> [check…]` (`--list`) | Option D on scratch dirs and the file keychain only (`SOLARA_TEST_KEYCHAIN=file`, `SOLARA_TEST_REKEY=1`): the fixture is two profiles made on the mock key (persistent, session and HttpOnly cookies, passwords with notes, cards, IBANs, a Chrome search engine, history), read-only, with a manifest of every plaintext; the re-key leaves no dialog, every value reads back through Chrome (notes and IBANs decrypted under the key in the file keychain), nothing mock-keyed (prefs' encrypted hashes included), no tracked preference reset (every tracked value in `Secure Preferences` unchanged, no `prefs.preference_reset_time`, the unpacked extension the fixture installed and turned off still off), Login Data unchanged but for its ciphertexts (meta rows, every login's dates), one "add created" (an update after option A), and the next launch of the same version leaves no staging and keeps the originals in `.rekey-old`; every `SOLARA_TEST_REKEY_CRASH` point the build logs, and a truncated staged file, recover to that state or the abort message with the dir intact; an item already there, a denied or locked keychain, a fresh dir, data under another key, a `SingletonLock` held by a live process from inside a copy of the app, an unknown mock-keyed column (falls back to A), a v10-looking title in History (logged, migrated), and a failure after the key (`SOLARA_TEST_REKEY_FAIL_AFTER_KEY=1`: undone to A, data readable) with each undo crash point; `sync-reads`: sync's own password read decrypts every password with the key file's bytes; `sync-ledger`: the re-key, then the first sealed ledger (`SOLARA_SYNC_REDESIGN=1`): each profile's Login Data mark equals its ledger's `L@t`, nothing held, Login Data otherwise unchanged, and a second Mac joining gets exactly the fixture's passwords; `sync-pause`: with the key replaced after the re-key (a reset or Start Over), sync's read is nil, a sealed sync cycle logs the pause, and no login or note is deleted. `a-crash`: from A, a crash after keying, after the update and after keyed recovers with an update and no add; `version-change`: a copy with another `CFBundleVersion` (ad hoc re-signed), with and without a crash at `before-cleanup`, removes `.rekey-old` and writes nothing to the keychain; `rare-points`: the crash points the fixture alone never logs, each reached, crashed and recovered: `after-discard-N` (a planted `GCM Store`), `after-restage-keyed` (a truncated staged Login Data fails verify) and `after-undo-N` (the key gone mid-swap: undone to A); `key-overwrite`: after the re-key the key file is overwritten with another valid key; it checks that logins, notes, cards and IBANs stay on disk under the first key, sync pauses and no dialog shows, and reports (today: yes) whether tracked prefs reset, the off extension is lost and cookies are deleted; `off-mode`: a re-key stopped at `staged`, then a build that can't re-key (the mock keychain, no test mode) quits with the "can't finish moving" message and touches nothing, and the test build then finishes it; `test-refused`: `SOLARA_TEST_REKEY=1` without the file keychain, and `SOLARA_TEST_REKEY=yes`, are refused and logged with no re-key (the gate's other refusals, distribution signing and no scratch dir, are unit tests only: an e2e would point at the installed dir); `rollback`: the manual rollback (originals back from `.rekey-old`, item and journal deleted) re-keys again on the next launch; `leftover-old`: a `.rekey-old` with no journal is logged and left alone and the A item added. Each run dir is deleted once its check passes. `baseline-a` and `today` run on any build: the seeded `mock_password` item reads everything, no item shows the dialog |
| Safe Storage ACL | `apps/browser/scripts/rekey-acl/check.sh [identity]` | The re-key's keychain queries (`RekeyLoginKeychain`'s, plus `kSecUseKeychain` / `kSecMatchSearchList` and their own service names) on a throwaway keychain in a temp dir, never the login keychain: a binary signed with the team identity adds the item (the D path), and `security add-generic-password -T` makes it with and without the `teamid:555T74U353` partition list (the A path); in each, that binary probes, reads and updates with no prompt, and an ad hoc copy can't read it (-25293). It also prints that the ad hoc copy can probe and overwrite the value: `SecItemAdd`'s default ACL lets any app encrypt, as with Chrome's own item. The search list and default keychain are checked unchanged, and the keychain is deleted. The app binary itself on the login keychain is left to the owner's first launch |
| Media controls | `node apps/browser/scripts/media-ui-test.mjs <Debug app> [--shell \| --prompts]` | Native sidebar and hover players keep their play, pause and Back to Tab behavior, and the sidebar player's ✕ ("Close and Pause") pauses without moving to the tab; cast and share pickers keep their frames and answer controls. The sidebar player is native in every mode. Swift owns the Cast picker and mounts it in the pane overlay or the inline host. All modes use native pooled pages. `--prompts` adds capture fixtures. Native snapshots cross-check kinds, placement, frames, selection and tab ownership. Stable native media rows also cross-check state, overflow and control labels against `SolaraMedia.probe`, and a decoded `view.capture` checks ink inside the visible sidebar player controls. |
| Little Solara | `node apps/browser/scripts/little-solara-test.mjs <Debug app>` | The small window on a local page: the field at 144, 5, 28 high and the buttons at the right, a field click opens the command panel, which grows natively from the small bar field to the dropdown frame (max(350, field + 137) wide, bounded by the window, radius 12), keeps a click on its field inside the bar and closes on a click on the card, a click on the bar's blank part leaves the window alone, Open in Solara moves the tab to the main window, and a relaunch handed a link as another app hands it (`SOLARA_ACCEPT_EXTERNAL_URLS=1`: a hidden instance otherwise passes outside links on to another copy or the default browser) opens it in Little Solara, not the main window, through the early link window (the Debug-only `engineInfo().earlyLinkWindow` is `shown`, or the reason it was skipped). The AppKit shell provides backdrop, bar, page and overlay slots in that order, and places the card 6 pt in from the sides below the 38 pt bar. `SmallWindowPageHost` clips the pooled or internal page to the 10 pt card and sizes it as the window resizes. The driver checks light/dark fill, native frames/radius/owner, content hosting, passive decoration hit/focus/AX flags, retained page context, close while playback continues and in-process PNGs (`--keep-data` retains them); `SmallWindowCardTests` covers translucent colors, resizing, fullscreen/invalid-state clearing and retained page ancestry. The native snapshot cross-checks the small window frame, kind, URL and tab ownership through Open in Solara |
| Little Solara controls | `node apps/browser/scripts/little-controls-test.mjs <Debug app> <snapshot directory>` | Hidden PID-targeted GURL with no window, a regular window and simulated full screen. Tests focus return intent, history hold and traversal, pin and Window menu, swipe, zoom routing, live promotion, and Carbon registration against a competing process. Uses Control-Option-Command-J/K briefly. On a real Mac repeat from a full-screen sender with no window, a window on another desktop, and a full-screen window. Verify the sender stays visible and closing returns directly to it. Check trackpad cancellation, page-owned scrolling and pinch zoom, Reduce Motion and the shortcut from another app. |
| Little Solara new-tab links | `node apps/browser/scripts/little-solara-links-test.mjs <Debug app>` | Settings › General › Open new-tab links from Little Solara in: with Little Solara chosen, a target=_blank rel=opener link opens a second Little Solara, not a main-window tab, and once it has settled there its window.opener.postMessage still reaches the page that opened it; with Main Window (default) it opens as a main-window tab, opener intact. Under a minute |
| Hooks | `node apps/browser/scripts/hooks-test.mjs <Debug app> <evidence directory> [links|downloads|commands|reload|camera|pages]` | `hooks.json` (docs/hooks.md) with a scratch `SOLARA_CONFIG_DIR` and download folder on local pages. `links`: links from other apps (the Debug-only `SolaraSettings.devHooks("openURLs", …)` seam names the sender; one real `open -a` Apple event too) are blocked and never fetched, rewritten same-origin without approval and cross-origin only once approved (the original never fetched), and sent to the Work profile by the sender's bundle id, others and an unknown sender to Personal. `downloads`: a finished download stays put while its folder outside Downloads is unapproved, is filed once approved with its Downloads row following it, and a second file of the same name gets ` (1)`. `commands`: a page-loaded command doesn't run until approved, then runs with the URL only in its environment and stdin, without Solara's environment, and an edit to the rule revokes it. `reload`: a save reloads live, an invalid file keeps the last good rules with one error, removing the file turns every hook off. `camera`: on an ad hoc copy without device entitlements, a matching site's camera request is denied with no prompt. `pages` (skipped unless the engine has the navigation hook): a link click, a `target=_blank` link, a redirect and a typed address to a blocked host aren't fetched, and a link is rewritten before it is. `devHooks("status")` returns the rules, approvals and the decisions made; `approve`/`revoke` stand in for the Settings click (Debug builds, scratch data dirs only) |
| Pinned-tab links | `node apps/browser/scripts/pinned-links-test.mjs <Debug app> <evidence directory> [main|lifetimes|beforeunload|split|strict]` | Links from pinned tabs and Top Apps to another site (local pages on 127.0.0.1 and localhost, CDP clicks): a plain link on a pinned tile or row opens a Peek while the pinned page keeps its document, typed text and Chrome target, and every routed link (a single-use one too) reaches the server once; a normal tab's link and a same-site link navigate in place; target=_blank and noopener links peek with no tab; a download link downloads and a 204 link answers nothing, and neither leaves a Peek; a slow page stays in its Peek; a prevented click and a script navigation keep Chrome's behaviour; a download from inside the Peek; Open as Tab keeps the same target, after its source, in front; closing a Peek records nothing in Recently Closed; the New tab and Little Solara choices. `lifetimes`: closing the pinned tab or its window with a Peek open, or while its Peek waits on the response, leaves no tab or page behind and no crash. `strict` (`SOLARA_PEEK_STRICT`): a click without a native mouse-up isn't routed, a plain app-queued mouse-up is, a ⌘ one isn't. `beforeunload` records whether a page's leave-site prompt shows first. Needs an engine with the pinned-link throttle. |
| Popup window paint | `node apps/browser/scripts/popup-paint-test.mjs <Debug app>` | A window.open popup shows its page in the window itself: an in-process capture of the popup window (Debug dev action `popupPixels`: uniformity and an 8 × 6 colour grid over the page's rect) has the page's background under the origin strip, not the window background, for a popup on its first page and one that navigates cross-site to a COOP page. CDP alone can't see this: the blank sign-in popups of 0.1.4 were visible and drawing |
| Sad tab | `node apps/browser/scripts/sad-tab-test.mjs <Debug app> [--keep-data]` | Existing native SadTabView in inline no-shell, browser-shell, pooled and Little Solara hosts. Crash takes precedence; Reload, Wait and Exit Page act through the native controls and clear state. Inline/browser/pool frames agree within one pixel. Real pooled crash/hang and cross-window move remain covered; in-process snapshots and native probes cross-check frames/state. |
| Shared-pin handoff | `node apps/browser/scripts/pin-handoff-test.mjs <Debug app> [--keep-data]` | Native FrozenPageView snapshots and 40% white / 25% black washes in light/dark appearances. A real click pulls the page back; Chrome target, document marker and edited input survive. Native ownership, full page frames and in-process PNGs are cross-checked. Adapter and native host tests cover stale receipts, same-image replacement and unmount. |
| Pane prompts | `node apps/browser/scripts/pane-prompts-test.mjs <Debug app> [--defaults | --inline | --safe] [--presenter]` | `--presenter` checks the one native credential presenter on the pooled, inline and Safe Mode hosts: a real password and address offer each draw exactly one native card in the expected host and save through it, and input held across a same-document change or a window round trip on the same IDs is refused while the freshly drawn card saves; ten round trips in a row each draw the card once (no late redraw) and a click right after each saves; a card dismissed, and an update card declined, just before a move stays closed. Swift permission and blocked-pop-up receipts alongside the existing save-offer paths: a real form submission's password prompt is native, 350 wide 8 points from the pane's top right, Save (after the input guard) saves the login, and a navigation to another page drops a pending prompt. Autofill (a pooled save-card prompt sent with `devPageEvent`, 350 wide at the top right, decline and a closed event take it down) is native too, and so is the blocked pop-ups prompt (a real `window.open` without a gesture, 360 wide at the top right, Only Once opens the tab, a click outside dismisses it and keeps the list), the permission prompt (real notification and location requests queue; native shows the store's current request by id, Don't Allow denies it in the page, a navigation drops the next) and the WebKit engine offer (a protected-video page message; Stay on Page takes it down and the site isn't offered again). External app (a real link to an unhandled scheme, 340 wide, OK closes it) and Chrome's Bluetooth chooser (`--solara-test-bluetooth-chooser`; Cancel closes it in the engine) use Swift receipts in pooled and inline panes. Navigation retires the requesting document’s receipt, and Bluetooth rescan rejects stale option IDs. `--defaults` runs with no prerequisite switch env, at the app's own defaults: run it before each stable; the native snapshot cross-checks every prompt’s frame, controls, ids, dismissal and tab ownership in each window; a scoped native snapshot query also confirms the saved origin and username exist without returning login inventories or secrets |
| Extension sheets | `node packages/solaracore/scripts/acceptance.mjs <Debug app> <scratch dir> extension-sheet-native extension-prompt-closed extension-prompts` | The native install card is 380 pt wide and centred in the window. Scrim clicks and Escape cancel CRX installs, a scrim click closes Pin Extensions, and focus returns to the shown page. Answering a native install request removes the sheet and lets clicks reach the page again. A requesterless optional-permission prompt appears in its action popup's window. Approving it grants the permission, and closing the popup cancels a pending request. |
| Extension menus | `node apps/browser/scripts/extension-menu-test.mjs <Debug app> <scratch dir>` | Native extension button context and overflow menus: inspect the actual NSMenu rows and invoke enabled native targets through a Debug-only, hidden-isolated-instance seam. Covers pin/unpin, options, side-panel toggle, enable, disabled-row refusal, overflow entries and the native pin sheet; saves native toolbar captures. ToolbarPressTests covers keyboard, AX press/show-menu, Control-click and extension-only first-mouse parity. Real VoiceOver speech and menu tracking remain owner checks. |
| Little Solara extension popups | `node apps/browser/scripts/little-extension-popup-test.mjs <Debug app> <scratch dir>` | The existing Swift popup frame in main and Little Solara windows: matched native and renderer captures, small-bar anchor through live window resize and real renderer hit/click delivery, grow/shrink, page dismissal/focus, toggle, navigation, Escape, inactive API refusal, dismiss-first chrome clicks, source expansion and window-close cleanup. Uses a hidden instance and Debug inspection of the Swift popup coordinator. |
| Mini player stack | `node apps/browser/scripts/media-stack-test.mjs <Debug app> [--pool]` | Two normal windows in different profiles and a private window: both normal windows show the same cross-profile stack, newest first, and each hides only the card for the tab it shows; private windows (two of them) show only the private video; a fourth video drops the oldest card. A click on the front card's play at rest reaches it without opening the stack or switching profiles; a card's art goes to its tab in its profile. The ✕ in one window pauses the video and removes its card in every window, and playing again brings it back. Motion is sampled from the cards' presentation layers and judged at 60 fps: the 7 pt peek, the 150 ms open delay, the 280 ms rise with its 30 ms stagger and curve, the 400 ms close hold, the 24 pt ✕ slide-out over 200 ms; hovering one window's stack doesn't open the other's, and a click on the peeking edge opens it and Escape closes it. A video's card opens the PiP without switching tabs or changing play state (playing and paused), both windows' cards then show Minimize and "In PiP", Minimize closes it, and a minimize from elsewhere flips the button back. When the median sample gap is over one frame, the motion checks report "not measurable" instead of judging. `--pool` runs the pages in the native page pool |
| Side panel | `node apps/browser/scripts/side-panel-test.mjs <Debug app>` (`--legs native,pool,split`) | A fixture extension's side panel in the native window shell, with the page pool off, on and in a split: its native frame follows the shell card and reserved room, its width matches the saved width, and its page gets the viewport size; both split panes stay inside the shrunk card without overlapping the panel. Opening must pass through an intermediate room unless Reduce Motion is on, and opening and closing must stop the display link within one second of settling. Grip drags save the width and a double-click resets it to 360; `window.close()` closes the panel and an immediate reopen loads a fresh page; `window.open()` opens a tab. Closing a focused panel by the ✕ or toolbar toggle, or replacing it, restores page focus. Twelve cycles, a closed window and a disabled extension leave no extra panel page, native web view or renderer. Native snapshots cross-check hosted kinds, pool presence, extension identity, viewport geometry, width, focus, opened tabs and cleanup, and require zero performed haptics after grip drags. |
| Zoom popover | `node apps/browser/scripts/zoom-popover-test.mjs <Debug app>` | Checks native card placement, zoom controls and dismissal. |
| History popover | `node apps/browser/scripts/history-popover-test.mjs <Debug app>` | Checks the Back menu, row order, anchor, navigation and dismissal. |
| Selection search bar | `node apps/browser/scripts/selection-popover-test.mjs <Debug app> [--keep-data]` | Existing SelectionBarView in inline no-shell, browser-shell, pooled and Little Solara paths: 150 ms show delay, native fade, bar 6 above the selection or below near the top, clamped 8 inside the page, matching frames within half a point. Native Search clicks use the local custom engine and dismiss; presentation preserves the page renderer and focused page element; in-process PNGs and probes cross-check state. |
| Calendar permission off the main thread | `swiftc -O -parse-as-library packages/shell/ios/Calendar.swift packages/shell/scripts/calendar-authorization-test.swift -o <scratch>/calendar-test && <scratch>/calendar-test` | EventKit's five permission states, answered by stand-ins, each map to our name for it and none is read on the main thread |
| Native probe gate | `node apps/browser/scripts/probe-gate-test.mjs <Debug app>` | A scratch data dir without `.solara-probe-scratch`, holding a crafted inbox request: the app claims nothing, writes no reply and leaves the request; a marked scratch dir on the same build answers `probe.hello`. Probes compile only into Debug dev-identity builds (`SOLARA_PROBES` from `Dev.xcconfig`); `scripts/agent/probe-scan <app>` fails on any build that has them or the Debug-only pane inspection bridge/symbols, and `release.sh` runs it on the archive and the exported app. The transport library compiles to an empty module outside Debug dev builds; its SwiftPM tests run only with the define: `swift test -Xswiftc -DSOLARA_PROBES --filter SolaraProbesTests` in `native/SolaraKit` |
| Toolbar backdrop | `node apps/browser/scripts/toolbar-backdrop-test.mjs <Debug app> <evidence directory>` | The Debug fixture mounts the native passive backdrop for a loopback page. Checks the 41 pt frame, hit testing, website color, developer stripes and the blank-tab divider in light and dark appearances. |
| Window toolbar | `node apps/browser/scripts/window-toolbar-test.mjs <Debug app>` | Toolbar ownership, address and auto-hide state across switches, new tabs and splits; the native snapshot cross-checks selected tab, tab ids and order, safe addresses and native toolbar host ids (including blank tabs), bare state and displayed host labels; the native-layout leg reads native toolbar identity, colors, modes and pane ownership. |
| Window placement | `scripts/agent/locked uitest -- node packages/shell/scripts/window-placement-test.mjs <Debug app> <fresh scratch>` | A browser window and Settings through public frame requests for Move & Resize's halves, quarters, Fill and Return to Previous Size, zoom and restore, and drags to and from a second display (when one is connected) settling where they were dropped. The green button's own menus, Fill & Arrange's multi-window layouts and Space transitions stay owner checks |
| URL focus | `node apps/browser/scripts/url-focus-test.mjs <Debug app> [--keep DIR]` | Opens the anchored command panel with ⌘L in a hidden window. The native snapshot checks the field editor’s complete URL and selection for light and dark cases, http, https and a long URL. Right and Left move the caret in the native editor, and Escape dismisses the panel. Native state snapshots go to the evidence directory. |
| Omnibox bars | `node apps/browser/scripts/omnibox-test.mjs <Debug app> [--keep-data]` | The toolbar ⌘L panel, the sidebar ⌘L bar and the ⌘T command panel on a loopback fixture: history inline completion, free text, an open tab, a bookmark, forced `?`, keyword scope, the calculator and `!g`; a selected switch row switches without reloading its target; Enter's disposition; Escape and an outside click restore. Return, Escape and the arrows go through the field's first responder; rows come from the native model through `driverState` |
| New Tab hero | `node apps/browser/scripts/newtab-test.mjs <Debug app> [--keep-data]` | ⌘T opens a fresh, focused hero; local typing reaches it; its text and an exact selection survive a real remount; two windows and two profiles keep their own edits and results; Enter navigates in place |
| Downloads popover | `node apps/browser/scripts/downloads-popover-test.mjs <Debug app>` | The native panel with and without the window shell, in both layouts. Two finished downloads, a one-point gap at the button edge, arrow centered on the button, footer placement, matching list heights, stable hover geometry, button press, View all downloads, outside-click dismissal and Clear. The native probe independently checks card and list frames, controls, counts and page landing. |
| Download magnet | `node apps/browser/scripts/download-magnet-test.mjs <Debug app>` | A real download from a local server into a scratch folder (`SOLARA_DOWNLOADS_DIR`), read in process every 25 ms through `SolaraHosted.downloadMagnet`: the native icon flies once for about 0.7 s, rises above the straight line from start to target, fades in to full and out, then rests at the target with nothing animating. The animation ends in Swift. Native snapshots cross-check download counts and finished counts against the workspace |
| Drops under the native shell | `node apps/browser/scripts/shell-drop-test.mjs <Debug app>` | Native drop-target probes check AppKit routing for file, URL and text drops on a bare page, beside and over the zoom popover, with the sidebar hover card visible and on both panes of a split. The driver checks the hover card’s position, opacity and appearance before and after drops. |
| Native sidebar hover cards | `node apps/browser/scripts/hover-card-test.mjs <Debug app>` | Checks hover delay, text truncation, grouped tabs and dismissal. |
| Native icon picker | `node apps/browser/scripts/icon-picker-test.mjs <Debug app>` | The native picker in the shell overlay opens beside the row at its 256 × 263 frame (297 with a footer) with the search field focused, on its first section, with every Unicode group listed; searching every section for rocket puts 🚀 first and Return takes it; it reopens on the section holding the icon, and a recent choice opens first on another tab; Escape closes without a change, and a miss shows No matches at the same height; arrow keys move the highlight and Return takes it; a hovered cell lights; a click sets that icon; the Icons tab lists symbols by section and a symbol icon reopens on its section; Reset Icon clears a custom icon, a group offers No Icon; a click outside closes it. Native snapshots cross-check frames, sections, labels, hover, dismissal and the store’s custom icon |
| Tab pickers | `node apps/browser/scripts/tab-pickers-test.mjs <Debug app>` | Native Search Tabs (⇧⌘A) and Ctrl-Tab panels: search opens focused with every open tab, typing and Return select its first match, Down selects the next row, a row click selects it, a closed row restores it, Escape restores focus and a click outside dismisses without switching. The switcher stays hidden for its 140 ms delay, shows the store’s rows, and ten row clicks commit (one delayed and nine immediate mouse-ups). Native snapshots cross-check search state, rows, fixed panel widths, dismissal and final selection |
| Pull for New Profile | `node apps/browser/scripts/pull-new-profile-test.mjs <Debug app>` | Phased scrolls on the single-profile sidebar and last profile in the top strip check ring progress, suppressed tick counts, retreat, cancellation, momentum, the real form, dismissal, submission and refusal. |
| Profile pager | `node apps/browser/scripts/profile-pager-test.mjs <Debug app>` | The native pager runs under the sidebar and top strip. Held swipes, rubber banding, flick traces and tint opacity, reversal during settle, store switches and a peek-strip flick are checked against native state. Snapshots cross-check both windows' profile IDs and tab ownership. |
| Profiles load when opened | `TMPDIR=<a folder outside /var> node apps/browser/scripts/lazy-profiles-test.mjs <Debug app> [--runs 2] [--settle-ms 8000] [--usage-bin <acperf>] [--only measure,sync,checks,webkit,warmup,deletion]` | Eight profiles, each with a pinned and a regular tab, a bookmark and the same unpacked MV3 extension, made once with every profile loaded. Interleaved lazy and eager (`loadAllProfilesAtLaunch`) launches from copies of that fixture record the engine profiles loaded (`SolaraCEF.loadedProfiles`, which loads nothing), the process tree by kind, summed RSS and summed phys_footprint. With sync turned on once over every profile (a scratch folder and the data-dir key store), the same pairs again: a sync cycle loads nothing, and a cold profile switched to on the last lazy launch syncs once it loads. One lazy launch then checks: passive bookmark, History, Bookmarks and favicon reads start nothing; the first switch commits the sidebar at once and times the engine load, Chrome's window and the page; a return switch, a pinned tab and a link opened into an unloaded profile load only that profile; history, bookmarks and favicon arrive once a profile opens; a bookmark added to an unloaded profile is accepted; a private window of an unloaded profile; deleting a never-loaded profile leaves it unloaded; the setting loads the rest; a graceful quit and a relaunch that loads only Default and the window's profile, with no crash report. Default always loads at launch, whichever profile the window shows: the content blocker's settings live in it and every profile's blocker follows it. A last, WebKit-only launch loads only Default in Chromium; a WebKit tab of another profile has no page until its window shows it, and then the WebKit blocker, whose state is read from Default, blocks an ad script while the page's own script loads. These parts run with the profile warm-up off (`SOLARA_PROFILE_WARMUP=0`), so they measure lazy loading alone. The `warmup` part runs with it on, from the fixture with its switch history removed: an idle launch loads nothing more; a sidebar swipe that begins toward the next profile and is cancelled loads nothing; the pointer passing over two footer dots and coming back to rest between them loads only that one, after the 150 ms debounce (`footer`); after a switch to a profile and back, a relaunch loads exactly that profile once 10 s have passed idle (`idle`), and nothing else. The `deletion` checks require complete removal and an empty queue without a selector. Scratch Chromium refuses Touch ID cleanup with a persisted selector. The driver checks the exact refusal, preserved selector, tombstone and pending queue across relaunch and skips successful selector cleanup on the mock keychain. Then `--runs` pairs of launches with that history, warm-up off and on, sample the process tree for the memory the warm profile costs. `TMPDIR` outside `/var/folders`: the engine's deletion fence refuses a data folder reached through the `/var` symlink |
| Config files | `node apps/browser/scripts/config-files-test.mjs <Debug app> [--keep-data]` | `~/.config/solara/config.json` and `themes/<name>.json` ([config-files.md](config-files.md)), read from a scratch folder through `SOLARA_CONFIG_DIR` (a test instance never reads the real `~/.config`). The file's settings and theme apply before the first window; a keybinding saved by rename reaches the store and the menu bar live; Settings reports each file value as set by the file (`devSettings("configFiles")`); a write to a file key changes nothing shown; a broken save keeps the last good config and reports file, line and key once in Settings and as one notification; the next good save recovers; deleting the file brings back the instance's own values; a relaunch without the file shows nothing from it was saved. Unit tests: `ConfigFilesTests` (SolaraModelTests: parsing, keys, precedence, the folder watcher by write, rename and late folder) and `ConfigApplyTests` (SolaraStoreTests: state against the saved session, live reload by write and rename, keeping the last good config) |
| Native sidebar rename | `node apps/browser/scripts/sidebar-rename-test.mjs <Debug app> [--no-sheets]` | A double-click on a row starts its rename. A click on the empty sidebar under the rows keeps a tab's typed name, closes the field and opens no tab, also when a second click follows at once; a click on another row keeps the typed name and selects that row; Esc cancels; Return commits the name trimmed. A double-click on a group's header starts its rename, quick begin and end several times leaves no field, and, when the native store owns the workspace, renames in two windows at once keep each other's. With sheets (the default), on a build where Swift starts renames: a tab inside collapsed nested groups expands them, a group's inline rename trims its name, a pinned tile renames in a Rename Tab sheet (Escape keeps it, Return applies, one sheet at a time), a group with top tabs renames in a Rename Group sheet, and the Rename menu command takes the same path. The native snapshot agrees after each commit. Use `--no-sheets` to skip sheet cases. |
| WebKit pill | `node apps/browser/scripts/webkit-pill-test.mjs <Debug app>` | On a page open in WebKit the toolbar's pinned extensions, cast included, give way to a "WebKit" pill where they were; a click opens its popover ("This page is open in WebKit", what doesn't run there, Open Page in Chromium), and Open Page in Chromium moves the page back and brings the extensions back. The native Cast action rejects WebKit tabs. With the address bar in the sidebar the pill is the field's accessory |
| WebKit content blocker | `node apps/browser/scripts/webkit-content-blocker-test.mjs <Debug app> <fresh scratch dir>` | uBlock Origin Lite's lists in WebKit tabs, against a local fixture page (no ad network): on a fresh profile the first navigation loads within 2 s without the rules, and once they compile the ad script never reaches the server and the cosmetic `#AC_ad` is hidden; a second launch takes every rule list from the cache (no compile) and blocks its first, restored page; trust is checked through popups, iframes, redirects, back/forward, downloads and a URL directive; trusting 127.0.0.1, turning blocking off and turning EasyList off in Settings each let the ad through, and undoing each blocks it again; a last launch with a Chromium tab checks uBO there blocks, trusts and switches off as before, and that a restored background WebKit tab starts the WebKit compile at launch. Writes results.json (compile and cached timings, rule-list bytes, app and WebKit process RSS with and without the lists) to the scratch dir |
| Share | `node apps/browser/scripts/share-test.mjs <Debug app>` | A right-click offers one Share item by what is under the pointer, placed after its Copy item, and the share sheet (logged, not shown) gets: selected text as it is; a link without its trackers; an image the page loaded with its cookie, as the page's own bytes; a video's source without trackers; the page's address without trackers and its title. File › Share… (⌥⌘S) shares the page in front. With DevTools docked on the left, the sheet's anchor (logged in window coordinates) moves right by exactly the DevTools width, so it opens at the click point. A second launch with `SOLARA_TEST_SHARE_IMAGE_STALL=1` checks that an image request the page never answers shares the image's link after the 10 s deadline. The link, image, video, page and deadline cases need an engine with the context hook |
| Swipe capsule | `node apps/browser/scripts/swipe-capsule-test.mjs <Debug app> [--keep-data]`; `node apps/browser/scripts/little-swipe-test.mjs <Debug app> [--keep-data]` | Checks native swipe input, progress and cancellation. |
| Pane overlay slots | `node apps/browser/scripts/pane-overlays-test.mjs <Debug app>` | Checks the frames and visibility of native overlay slots. |
| Native page overlays | `node apps/browser/scripts/native-page-overlays-test.mjs <Debug app> <output directory>` | Opens and dismisses Find, Zoom, Site Controls and the selection search bar through native probes with the default launch configuration. |
| Pane roots placement | `node apps/browser/scripts/pane-roots-placement-test.mjs <Debug app>` | Repeated native launches compare find bars, pane frames, Chromium viewports and captures before and after split resizing. The driver also checks renderer paint, status bubble placement and Site Controls during dock peek. |
| Shell modal accessibility | `node apps/browser/scripts/shell-modal-a11y-test.mjs <Debug app>` | In a shell window with the main root on top, the pool and pane roots: what the window's accessibility tree reaches, counted by shell layer (`SolaraWindowShell.accessibilityReach`). At rest and in a split the card (and the native sidebar) is reachable; with the command panel up only the main root and the native command bar in the shell's overlay are, with the Bookmark All Tabs dialog only the main root, and closing the panel brings the card back; without the shell the sampler answers null. Each state's layers are also read from the native probe snapshot (`instance.snapshot()`) and must match. About 30 s |
| Main root on top | `node apps/browser/scripts/main-top-test.mjs <Debug app>` | Checks native shell stacking, sidebar, focus on a pooled page and drops. |
| Page pool | `node apps/browser/scripts/pool-e2e-test.mjs <Debug app>` | Checks pooled page ownership and page operations. See `docs/native/page-contract.md`. |
| Native-only find | `node apps/browser/scripts/find-bar-test.mjs <Debug app> <new output directory>` | Real AppKit ⌘F, typing, ⌘G/⇧⌘G, Return/⇧Return, Esc, repeated Find, fresh empty-query focus, light/dark counts and No results, replacement notes, Replace/All and page undo, main/split/Little Solara/Peek with native pooled pages. Replacement actions explicitly click the page input first. Fixed 340×40/79 pt crops start at the measured 340×41/80 outer surface; Little uses its 900×640 minimum frame. `FindBarTests` covers labels, AX actions/enabled state, IME, focus attachment, stale/hidden/refused requests and weak queued lifetime. The Debug native Find snapshot reports the rendered count and replacement note. Real VoiceOver speech remains manual. |
| Focus after a tab switch | `node apps/browser/scripts/focus-hold-test.mjs <Debug app>` | With the leaving page focused, a tab switch (through the store, as ⌃Tab's switcher commits it) then ⌘L or ⌘F 0, 30 and 80 ms later: the address field or the find field keeps the focus, while the page pool holds the leaving page up until the incoming one draws and hands focus to the incoming page a turn later only if nothing else took it. About 30 s |
| Closing a selection | `node apps/browser/scripts/close-selection-test.mjs <Debug app>` | ⌘W with three tabs selected, as a key press on the window, on the native sidebar: the File menu item reads "Close 3 Tabs", all three close and the selection clears, and one ⇧⌘T brings all three back in place; with a New Tab in the selection, ⌘W asks once (a real sheet dismissed with Escape) and cancelling closes nothing; the native snapshot cross-checks tab IDs and titles through close and restore, and tab IDs after cancellation |
| Closing goes back | `node apps/browser/scripts/close-recent-test.mjs <Debug app>` | Real ⌘W, ⌘[ and ⇧⌘T presses on a hidden window over loopback pages: after using b, d, then c, ⌘W on c shows d and then b (the tab used before, not the one below), cross-checked with the native sidebar's selected row; a tab opened behind and never shown is passed over; ⌘[ on a link tab with no history closes it, shows its opener and leaves it in Recently Closed, ⇧⌘T reopens it; ⌘[ on a link tab with history goes back a page and keeps the tab; ⌘[ with other tabs selected closes only the link tab; ⌘W on an opener goes to a link it opened in front and was read |
| Video upscaling | `node apps/browser/scripts/video-upscaling-test.mjs <Debug app> [--keep] [check…]` (`--list`) | What the GPU process upscales in every state the gate decides (playing, paused, native size, background tab, app inactive, occluded, Low Power, thermal, PiP, HDR, full screen, Little Solara, setting off), from its `SolaraVSR.*` trace events and `videoUpscalingState()`; the native snapshot cross-checks the engine gate’s per-tab allowance, app and power state, and window visibility and focus against native probes |
| Engine patches | `python3 engine/patches/series.py check`, `python3 engine/patches/series_test.py` | The patch series reproduces the Chromium tree (`docs/engine-build.md`); `series.py apply` counts a patch as applied when a later patch rewrote its lines (the throttle and full-rate pair) |
| Engine (SolaraCore) | `node packages/solaracore/scripts/acceptance.mjs <Debug app> <scratch dir> [--keep] [check…]` | The app on SolaraCore, hidden (`docs/solaracore-parity.md`). On an unlocked Mac with ffmpeg, run `webkit-picture-in-picture webkit-auto-picture-in-picture` for manual entry, ad handoff, and an audible local MP4 across tabs and profiles. The automatic check counts entries during a quick switch, mute, disabling the setting and dismissal while away. It simulates the X with pause and inline exit. Check the system buttons, real Spaces and cross-engine takeover by hand. `--keep` leaves the instance up and `--attach <scratch dir> [check…]` re-runs checks on it in seconds; `--list` gives each check's section and what it needs (brought along automatically) |
| Tab sleep | `node packages/solaracore/scripts/acceptance.mjs <Debug app> <scratch dir> native-tab-sleep discard-outcomes sleep-eligibility keep-awake-sites sleep-pinned-capture` | Native runner decisions, protections, discard and wake (`native-tab-sleep`), discard outcomes, Chrome's reasons a tab can't sleep, keep-awake sites and the Sleeping tabs setting stopping and restarting the runner, a waived pin with capture still protected. Run with the default pool and with `SOLARA_TAB_POOL=0` to exercise inline hosts. Both use the native runner |
| Focus (SolaraCore) | `node packages/solaracore/scripts/activation-acceptance.mjs <Debug app> <scratch dir> [check…]` | The panes shown, Chrome's active tab and native focus agree |
| Native perf | `node apps/browser/scripts/perf/native-bench.mjs --app <Release app> --out <dir>` | Launch, idle, memory, tab and window latency; the release perf gate (`docs/perf/README.md`) |
| Option at launch (by hand, before each stable) | Hold Option while opening the candidate stable build on a test account with its own data | The "Open Solara in safe mode?" alert shows before any window; while it is up nothing hangs or crashes (the switch lock is not held during the question, `theOptionQuestionIsAskedWithoutHoldingTheSwitchLock`); Open in Safe Mode keeps native surfaces on, starts without the saved session or extensions, and leaves the saved session intact for the next normal launch. Settings › Advanced › Experimental shows the safe-mode note. Open Normally changes nothing. Test instances never show the alert, so no script covers it |
| Native mute and drag regressions | `node apps/browser/scripts/rn-off-regressions-test.mjs <Debug app> <case>` | Choose `chromium`, `webkit`, `escape`, `drop`, `ticks`, `disabled` or `cross`. The separate `pristine` mute check requires LLDB attach permission. |
| Native launch | `node apps/browser/scripts/rn-off-test.mjs <Debug app> [control\|defaults\|off\|unavailable\|safe\|layout\|newtab\|audit\|onboarding\|little-solara\|settings\|sync\|calibrate] [--json <file>]`, with `SOLARA_NATIVE_WINDOW_LAYOUT=0` and `=1` | Checks that native launch makes no bundle request. The control sends a synthetic request. Use `--list` for launch, recovery, layout, Settings and sync checks. |
| Store unavailable | `node apps/browser/scripts/store-unavailable-test.mjs <Debug app> [leg…]` (`--list`) | Checks the recovery window and safe engine startup when the store fails to open. |

## Picture in Picture on an unlocked Mac

With ffmpeg installed and the matching engine built, run from the repository root.

```sh
scripts/agent/swift-test-bounded --timeout 480 --package native/SolaraKit -- --filter WebKitPiPChoiceTests
app="$PWD/apps/browser/build-pip/Build/Products/Debug/Solara.app"
node packages/solaracore/scripts/acceptance.mjs "$app" "$(mktemp -d)" pip-opted-out auto-picture-in-picture webkit-auto-picture-in-picture webkit-picture-in-picture
node packages/solaracore/scripts/acceptance.mjs "$app" "$(mktemp -d)" pip-user-return fullscreen-pip fullscreen-split-sibling pip-api pip-window pip-takeover-profiles pip-document-back-to-tab native-tab-sleep
node apps/browser/scripts/media-stack-test.mjs "$app" --pool
```

`pip-user-return` checks a gesture-backed page request in normal and private windows, two trips away and back, sleep eligibility, synthetic endings and Chromium replay, and source closure. WebKit uses page-world evaluation and Chromium uses CDP user activation. The WebKit manual check covers handover, explicit toggle, Back to Tab and a replacement video. Check real system buttons and Spaces on screen. Repeat with the menu, command bar, Site Controls and sidebar. Look for the usual in-page PiP placeholder, one floating window, and Minimize on the card after leaving again. Try a second video, the end of a clip and the automatic window’s toggle while away.

The break fixture checks manual entry, replacement and return with an unchanged opt-out attribute in both engines. Chromium must refuse the page’s own request. WebKit keeps its native page behavior. The automatic checks use audible local files, a muted preview and a tiny player. Check real Netflix playback separately.

## Driving the app

Use `scripts/agent/ac launch <app> --data <dir>` with a fresh scratch directory.
Launch waits for DevTools. Use the following commands with a Debug build.

```sh
scripts/agent/ac probe <dir> probe.hello
scripts/agent/ac probe <dir> driver.b '{"action":"workspaceSnapshot"}'
scripts/agent/ac page <dir> <url-fragment> 'document.title'
scripts/agent/ac quit <dir>
```

The first probe reports capabilities. The second reads the Swift workspace.
`ac page` evaluates an expression in a page. `ac eval` accepts a JSON probe request.
For the implementation, see `scripts/lib/instance.mjs` and `apps/browser/macos/Solara-macOS/ProbeHost*.swift`.
Use `--archived` only with an old build that includes its own JS bundle.
For the current Release app, use CDP for page content and `ratchet.mjs run --own` for the performance check.

## Test instances

Layout launch scheduling uses `LaunchWorkSchedulerTests` in SolaraKit and `LaunchAdmissionTests` in packages/shell.
The fake-clock scheduler cases cover prerequisite order, one chunk per idle opportunity, deadline starvation,
input/live-resize pauses, cancellation and window-generation replacement. Native pairing admission and refresh
coalescing tests in packages/sync cover bootstrap without a window, demanded pairing, required recovery, stale timer
callbacks and close/quit rearming. Run pairing-host and pairing-service with `scripts/agent/host-harnesses` too.

`node apps/browser/scripts/launch-scheduling-test.mjs <Debug app> <scratch>` drives the actual native scheduler,
including input while bounded work is pending, job promotion, and cancellation when a window closes. A restored window
gets a fresh generation.

Launch with `scripts/agent/ac launch <app> --data <dir> [--env NAME=value]…` (`--help`; then `ac probe`, `ac page`,
`ac quit`), or `launch()` in `scripts/lib/instance.mjs`. `SOLARA_BACKGROUND=1` and a scratch `SOLARA_DATA_DIR`
make an instance a test instance; the rest are hooks for one test. Test facilities require `ACDevBuild=YES`, or a
non-empty `SOLARA_DATA_DIR` on a build without a team signature. Before startup, other builds clear test/debug
environment overrides (including the engine's reauth grant and `SSLKEYLOGFILE`) and refuse extra Chromium and argv
switches. Background safety, data-directory selection, external-link routing, CLI install destinations and the
updater's prewarm handoff remain available.

| Variable | Read in | What it does |
| --- | --- | --- |
| `SOLARA_BACKGROUND=1` | everywhere (below) | A hidden test instance (below) |
| `SOLARA_DATA_DIR` | `SolaraCoreHost.mm`, `packages/shell` `ACIsolation.m` | Scratch data dir (below). A Debug build refuses to start without one |
| `SOLARA_REMOTE_DEBUGGING_PORT` | `SolaraCoreHost.mm` | CDP on that port (`--remote-allow-origins=*`), only through the test-facility gate above. Other builds ignore it and forward neither argv nor `SOLARA_CHROMIUM_SWITCHES`. Separately, a team-signed build on its real data dir removes every switch that would open the profile to outside control, however it's spelled, at startup and again once chrome://flags have become switches, and unsets `SSLKEYLOGFILE` (`ac_main_delegate.cc` `kSwitchesThatOpenTheProfile`; `--solara-show-profile-gate` logs the parsed and gated command lines both times) |
| `SOLARA_CHROMIUM_SWITCHES` | `SolaraCoreHost.mm` | Extra Chrome switches, space-separated (background mode drops the auto-accept capture ones); only through the test-facility gate above, like argv |
| `SOLARA_ALLOW_OCCLUSION=1` | `SolaraCoreHost.mm` | Background mode keeps Chrome's occlusion. macOS posts no occlusion change for a window a band below normal, so minimizing and deminiaturizing post one for it (the page goes hidden as in a user's minimized window) |
| `SOLARA_ALLOW_AUDIO=1` | `SolaraCoreHost.mm`, `IntroMusic.swift` | Background mode keeps sound |
| `SOLARA_DRAW_WINDOWS=1` | `SolaraCoreActivation.mm` | Background mode draws its windows at the alpha asked for instead of 0, so the window server composites them: `screencapture -l`, CGWindowList alpha and the perf benches (`xbench`, `energy`, `js-bench`, `native-bench`, `scroll-frames`, `windowing-test` and release smoke set it). They show wherever the owner's desktop is uncovered. `SOLARA_ALLOW_OCCLUSION=1` implies it: a window at alpha 0 is never seen, so its real occlusion would always read hidden |
| `SOLARA_DOWNLOADS_DIR` | engine `ac_downloads.cc` | Chrome's download folder for this launch: the pref's default, never written to the profile (a folder the user picked still wins) |
| `SOLARA_TEST_REAUTH=granted` | engine `ac_reauth.cc` | Background mode grants macOS re-auth requests (otherwise refused, each reported as `reauth.requested`). The host retains this grant only through the test-facility gate above; the engine additionally requires a build that is not signed for distribution and Chrome's mock keychain. Shipped ad hoc builds without a scratch data directory and Developer ID builds refuse every request in background mode |
| `SOLARA_TEST_SHARE_IMAGE_STALL=1` | engine `ac_context_menu.mm` | Background mode never sends a Share Image request to the renderer, so the 10 s deadline decides (`share-test.mjs`) |
| `SOLARA_TEST_STORE_OPEN_FAIL=openFailed\|noFolder\|safeOpenFailed` | `NativeStore.swift` (Debug only, with `SOLARA_DATA_DIR`) | The native store fails to open at launch as if `Launcher.open` failed (`openFailed`, normal launches only), as if there were no data folder (`noFolder`), or as if `Launcher.openSafe` failed (`safeOpenFailed`, safe-mode launches only), so the store-unavailable window shows (`store-unavailable-test.mjs`). The safe-mode relaunch never passes it on |
| `SOLARA_TEST_EARLY_WINDOW_IGNORES_HIDDEN=1` | `SolaraCoreHost.mm` `TryEarlyWindow` (Debug only) | The early-window decision ignores a hidden app unless the user hid it (`HiddenByTheUser`), so a hidden test instance reaches the same decision a visible launch would and the `earlyWindow.decision` probe can read it. Without it a hidden instance skips the early window as Release does. The safe-mode relaunch never passes it on |
| `SOLARA_CONTEXT_MENU_LOG` | engine `ac_context_menu.mm` | Context menus go to the host instead of the screen, in any build; the pick runs on the model that owns it, logged as `[solaracore-menu]` in the system log |
| `SOLARA_FAKE_FULLSCREEN_MS` | `SolaraCoreChromeWindow.mm` | Length of the acted-out full-screen transition (the window takes the screen's frame as it starts and its old frame back on the way out, as AppKit does). Dev actions (`devWindow`): `fakeFullScreen:<1\|0>[:<ms>]`, `fakeFullScreenMs:<ms>`, `fakeOcclusion:<visible\|occluded\|off>` (macOS's occlusion state; a test window otherwise counts as seen), `fakeFullScreenOcclusionMs:<ms>` (acted transitions occlude the window, visible again `<ms>` after they end, as a real Space animation), `pageCover:<1\|0>` (the page's picture over it through transitions, `ACPageCover`; 0 is 0.2.30's behavior), `fullScreenProbe:<ms>` then `fullScreenProbe` (per display frame, what an in-process render of the window, all AppKit's transition shows, has in the page's place: an 8 × 6 color grid, uniformity, covers; acceptance `fullscreen-transition-picture`) |
| `SOLARA_TRAFFIC_LIGHTS_LOG=<file>` | `SolaraCoreChromeWindow.mm` | Logs every traffic-light change (test instances only) |
| `SOLARA_PIP_SELFTEST` | `SolaraCorePictureInPicture.mm` | On the first PiP window: `close` / `backToTab` click Chrome's buttons (`pip-button-selftest.json`: closed, the prevents-activation tag, app activations), `hover` holds the controls up (`pip-hover.json`, `SOLARA_PIP_HOVER=close\|back`), anything else runs the style self-test (`pip-selftest.json`), all in the data dir |
| `SOLARA_TRACE_PIP=1` | engine `ac_picture_in_picture.mm` | PiP windows opening and closing, to `/tmp/ac-pip-trace.log` |
| `SOLARA_TRACE_VISIBILITY=1` | `SolaraCoreHost.mm`, `SolaraCoreWebView.mm` | Logs occlusion and each WebView attach/detach (`[solaracore-vis]` in the system log) |
| `SOLARA_SHADERS_FORCE_KEY=1` | `MetalSurface.swift` | Metal views act as in the key window (the New Tab intro) |
| `SOLARA_RELEASE_NOTES=1` | `NativeAppStartup.swift` | Opens the release notes as after an update |
| `SOLARA_UPDATE_FEED_URL` | `Updater.swift` | Sparkle's feed; an instance with a scratch data dir checks for updates only with one |
| `SOLARA_CLI_HOME`, `SOLARA_CLI_BIN_DIR`, `SOLARA_CLI_URL`, `SOLARA_CLI_INSTALL_SCRIPT` | `CliInstaller.swift`, `apps/cli/install.sh` | Where the `solara` command installs, where its link goes, the tarball to fetch (`file://` works) and another installer script (test instances only). A test instance installs or upgrades only with the first two set, so it never touches the real home. Its `--remote-debugging-port` makes the "Let the solara command control Solara" setting stand aside; test that setting in an instance launched without one |
| `SOLARA_SYNC_DEFAULT_FOLDER` | `SyncModule.swift` | The sync folder (`packages/sync/scripts/e2e.mjs`) |
| `SOLARA_IMPORT_SOURCE_DIR`, `_SAFARI_HOME`, `_TEST_SECRET`, `_DIA_BUNDLE_ID` | `ImportModule.swift` | Debug only, with nonempty isolated `SOLARA_DATA_DIR`. Import from fixtures: the Application Support root, Safari's home, a fixed Safe Storage secret instead of the keychain, the app Dia's tabs come from (`packages/import/README.md`) |
| `SOLARA_ONBOARDING=1`, `SOLARA_WHATS_NEW=1` | Swift, Debug builds only | Run onboarding and show What's New |
| `SOLARA_LIVE_MOCK=<url>`, `SOLARA_CALENDAR_FIXTURE=1` | `NativeLiveEngine.swift` | Serve live folders from a mock and use the calendar fixture |

`SOLARA_BACKGROUND=1` changes:
- **Activation:** the process is BackgroundOnly and every activation path is refused and logged to
  `$SOLARA_DATA_DIR/activation.log` (`SolaraCoreActivation.mm`). File panels never show: they answer with the paths in
  `$SOLARA_DATA_DIR/file-chooser.txt` (one a line, consumed), or cancel. Context menus are reported, not shown.
  It reads as active all the same (`-[NSApplication isActive]`, the one fake), and AppKit's key window follows as in an
  active app: the window made key is key and its notifications go out, so focus runs production's path. A check
  plays the user leaving for another app with `devWindow(n, "fakeAppActive:0")`. Metal views act as in the key
  window too (the New Tab intro plays in it).
- **Clicks:** `devWindow(n, "mouse:<down|up|dragged|moved>:<x>,<y>[,<clicks>]")` posts one event to the queue as the
  window server would (x, y from the window's top left), so a text field's mouse tracking sees its own mouse-up; a
  script times the up itself. AppKit still keeps an inactive app's first click on unselected text or a page to
  itself: `devWindow(n, "fakeActiveClicks")` lets them through, as in the active app. `devWindow(n,
  "responderChanges")` lists the first-responder changes since the last call with their stacks (who took a field's
  focus).
- **Windows:** they stay behind every other app's windows: each window's level is set a band below normal (normal at
  CoreGraphics layer -1000000, floating at -999997…; `-level` answers the one asked for), so no ordering, activation
  attempt or AppKit reshuffle lifts one over the owner's, the app's own keep production's order, and Mission Control
  leaves them out (`SolaraCoreActivation.mm`). `[NSApp activateIgnoringOtherApps:]` and `activate` are refused and
  logged. With `SOLARA_ALLOW_OCCLUSION=1` a window the owner's cover is really occluded.
  Full screen is acted out (no new Space); windows answer NO to `-[NSWindow isOccluded]`, so a covered
  window shows a tab at once instead of after Chrome's 1 s delay, with `--disable-backgrounding-occluded-windows`;
  Every window stays at alpha 0 (`-alphaValue` answers the one asked for), so none ever shows over the owner's
  uncovered desktop, acted full screen included; pages stay visible, the acted occlusion and in-process snapshots work as before,
  and the window server composites nothing (`screencapture -l` needs `SOLARA_DRAW_WINDOWS=1`). PiP windows are also click-through; the
  drag preview stays above its own window only.
- **Media:** `--mute-audio` (Chrome then reports no tab as audible, so the speaker never lights; the SolaraCore
  acceptance run sets `SOLARA_ALLOW_AUDIO=1` with `--disable-audio-output`, so Chrome still hears its -60 dBFS fixtures and the speakers get nothing), no intro music, `--use-fake-device-for-media-stream` with the microphone kept on a fake
  input (`ac_fake_media.mm`), and `--disable-modal-animations` (a locked screen never ends a dialog's close animation).
- **Other:** macOS re-auth prompts never show; requests are refused unless `SOLARA_TEST_REAUTH=granted` in a build that
  honors it (above). Nothing system-wide changes: Set as Default (onboarding, whose checkbox starts unticked, and
  Settings), Chrome's own default browser, scheme and file type setters, Add to Dock and Launch at Login are no-ops
  that log a line (`SolaraSystem`, `chromium-background-instance-no-default-handlers.patch`).

A scratch `SOLARA_DATA_DIR` holds Chrome's user data and the app's documents, its defaults, keychain items and
Sparkle state (`ACIsolation.h`); Chrome gets `--use-mock-keychain`; update checks are off without
`SOLARA_UPDATE_FEED_URL`; and the release-notes page stays closed
unless `SOLARA_RELEASE_NOTES=1`.

For a locked screen, use the `driver.b` action `windowSnapshot` with a window ID and an unused
absolute PNG path directly in the data directory. See [the agent brief](agent-brief.md).
Check for probe leaks with `scripts/agent/probe-scan <Release app>`.

## Hover never moves anything

Run `node apps/browser/scripts/hover-shift-test.mjs <Debug app>` after changing hover behavior.
It sends `input.hover` and compares native frames in the sidebar, tab strip and downloads popover.
A title can give up trailing space to a close button. Keep its leading edge, baseline and height fixed.

## What's kept, and why

The suite was cut from 412 unit cases to 82 on 2026-10-01. A case stays when breaking what it guards would
lose or leak data, or when the bug is invisible by eye and has shipped before.

| File | Kept | Why |
| --- | --- | --- |
| `PrivateSessionEffectsTests`, `PrivateSessionRetentionTests` | Private data exclusion and private session lifetime | Privacy |
| `RelaunchPersistenceTests` | Disk restoration | Session and history persistence |
| `ReplayTests` | Recorded tab, window, group, split, pin and settings transitions | Workspace regressions |
| `OmniboxCommandSourceParityTests` | Swift rows, extensions and shortcut hints are compared with the frozen JavaScript fixture in `SolaraOmniboxTests/Fixtures/command-sources.json`. The workspace feed test covers live bookmark and hint updates and ownership loss. | Preserves the legacy row, title and ordering contract through the native cutover. |
| `AdapterReplayTests`, `NativeCycleTests`, `NativeSyncJournalTests` | Recorded adapter calls, journal recovery and publication | Sync data loss |
| `SyncPinsApplyReplayTests` | Recorded pin changes | Cross-device pin ordering |
| `DifferentialTests.swift`, `CleanURLTests` | Typed and pasted URLs, IDN display and tracking parameters | URL parsing and security |
| `SuggestDifferentialTests.swift` | Suggestions, ranking and inline completion | Omnibox behavior |
| `ScenarioTests`, `ExtensionScenarioTests`, `packages/sync` | Recorded merges, extension traces and native encryption tests | Sync correctness |
| `packages/import/tests/ImportTests.swift` | Importing never writes to the source profile, never leaves its data folder, decrypts logins only with the right key and only after consent | Another browser's data and secrets |
| `extras/raycast-solara` | Fake control peer verifies the separate Raycast grant, original profile, focus, paging and empty private request. Search fixtures exercise late replies and tab priority. Legacy AppleScript fixtures run only in tests. | Grant fallback, stale results, duplicate tabs and wrong-profile opens |

## What went, and why

The Bootstrap Reload driver exercised React Native fast reload across renderer contexts, inspecting mounted
React fibers and React Native pane roots. Those checks depend on the React Native runtime's reload lifecycle.

| Removed | Why |
| --- | --- |
| Spring, rubber-band, capsule and layout constants (`swipeMotion`, `stripGroups`), group naming and labels, numbered tabs, release-note postcard timing, favicon index bounds | Pin exact constants or formatting; a visual check catches these |
| Calculator, quick-create commands, Tab-to-search, text fragments, custom engine validation, most `appUrls` cases | Small pure helpers whose failure is visible the moment you use them |
| Live folders (GitHub, Meetings), Little Solara, splits beyond integrity, organize beyond clean-up, OTLP encoding | Feature detail rather than data or security; covered by use |
| The rest of `pinnedClose`, `openers`, `idn`, `suggest`, `sanitize`, sync and import | Variations of a kept case |
| `profile-pager-race-test.mjs` | Loaded the pager's source with its dependencies mocked; `profile-swipe-test.mjs` runs the same races against the real app |
| `profile-motion-stall-test.mjs`, `profile-swipe-replay.mjs` (and the owner's trackpad recording) | One-off investigation harnesses for the native pager, done in 0.2.18 |
| Swift import tests | Dia tabs, file imports, Firefox and Chromium parsing |

## Historical port checks

The sections below record checks at each cutover. Old runtime switches, bridge APIs and
test files refer to those revisions. Use the commands above for the current app.

## Native bookmark cutover gates (0.3.0)

Use a scratch `SOLARA_DATA_DIR` and hidden instance. The first integration leg opts in with
`SOLARA_NATIVE_BOOKMARKS=1` and keeps `SOLARA_SYNC_REDESIGN=0`. Repeat ownership, remap, migration,
partial-push, crash/relaunch and safe-mode checks on a distribution-policy candidate with no writer override.
A signing-derived distribution decision must ignore environment/stored ownership-off settings; a Debug
configuration alone is not a distribution-policy test.

Run LaunchSwitchesTests and the bookmark-launch settings host harness, including partial-scope refusal,
read-only native UI and migration-notice survival. Run bookmarkCutover.test.mjs with the actual production
modules. Existing coordinator/pump/facts/migration/projection/lifecycle and B3b adapter suites remain gates.
Keep the historical legacy resurrection oracle unchanged in its test-only harness.

App acceptance must observe native writer authority, facts and actual Chrome state, not only pixels.
Use the isolated Debug fault bridge to hold the actual native apply, remove B immediately before the A/B/C
batch, verify C remains deleted in desired state while Chrome retains it, crash, then relaunch twice and
confirm C disappears without reimport or a JS writer. Fault commands are absent from release builds and
refused without isolated development data. Complete the release smoke/update and performance gates after
these checks; no drafted test constitutes a recorded pass.

## Layout port contract and native work (Patch 1)

`WindowLayoutContractTests`, `WindowShellTests`, `SidebarLayoutTests` and `FrameUpdatesTests` freeze the current
left-sidebar/top-strip/fullscreen frames, visibility, mounted guest/page identity and coalescing contract. Run the
unfiltered SolaraKit suite with `-Xswiftc -DSOLARA_PROBES`; the counter tests are compiled out without that define.
The fixed-viewport tests compare 200 and 2,000 tabs. The legacy path retains its eager control; the development
native layout path requires the same viewport-sized row count at both sizes.

After a Debug build, run `sidebar-scroll-test`, `sidebar-bulk-test` and `top-strip-test`, then
`node apps/browser/scripts/perf/native-work-report.mjs <Debug app> --out=<scratch>/native-work`.
The report keeps small and 200-tab sessions plus a 2,000-tab fixture at the same viewport, cumulative launch counts,
reset scroll counts and native geometry/host/page-identity observations. Missing or malformed counters fail validation.
Keep the raw JSON with the baseline commit. Screen-dependent checks still follow the locked-screen rules above.

### Sidebar realization and identity (layout Patch 5)

The [row lifetime contract](native/sidebar-row-lifetimes.md) keeps logical geometry and accessibility complete while
native row bindings follow effective target/presentation clips. `SidebarViewportTests`, `SidebarRowReuseTests`,
`SidebarRecycleEditorTests`, `SidebarVirtualDragTests` and `SidebarAuxiliaryViewportTests` cover actual AppKit rows,
reuse, edit/drag lifetime, profile/rail transitions and auxiliary lists. Iterate with focused filters and
`scripts/agent/swift-test-bounded`; run the unfiltered SolaraKit suite once at the end with `-Xswiftc -DSOLARA_PROBES`.

After a Debug build, set `SOLARA_NATIVE_WINDOW_LAYOUT=1` and run `sidebar-reuse-test.mjs <Debug app>` with
`SOLARA_TEST_SIDEBAR_POSITION=left`, then `right`. Its independent geometry validator requires every intersecting
logical row and rejects every offscreen binding, missing probe, stale identity and unbounded reuse bin. It records
Patch 1 native counters at 200/2,000 tabs and requires concrete allocations to cross logical identities, advance
binding tokens and stop allocating on repeated down/up passes. The driver exercises source drag through recycling,
cancel/drop, rename through scrolling, selected-tab reveal, keyboard traversal and a virtual accessibility press.
Use a fresh `--out=<scratch>` for retained evidence and keep `TMPDIR` under the job's scratch folder.

Run sidebar-chrome, sidebar-scroll, sidebar-bulk, tab-drag, hover-card, hover-shift, sidebar-click, profile-swipe,
sidebar-rename and folder-panel on both sides, with bounded UI-gate waits. `native-work-report.mjs` records settled
small/200/2,000 sessions and checks equal native sidebar creation/live counts at equal viewports. Keep an own-build
control for interleaved native launch measurements; Debug timing under contention is diagnostic. Actual VoiceOver
traversal, real mouse/trackpad feel and visual effects absent from in-process captures remain owner checks.

`ToolbarResizeTests.aLiveStripPeekReceivesWindowClicksAboveTheWindowToolbar` sends real `NSEvent` presses through
`NSWindow` for static and auto-hide toolbars, with both shell root orders. Downloads in the live peek receives the
click, shell overlay controls stay above it, and hiding the peek restores address-field clicks above an earlier
React drag background. The ordinary toolbar clip stays inside its original host, with geometry converted from the
shell's card frame, so earlier profile backgrounds paint below it and the later peek paints above it. Rail toolbars
stay in the shell overlay. The paint regression includes an earlier background, a later cover and stale owner geometry.

To run the AppKit hover check by itself:
`scripts/agent/swift-test-bounded --timeout 120 --package native/SolaraKit -- -Xswiftc -DSOLARA_PROBES --filter StripPeekTests.postedAppKitMouseMovesShowHoldAndDismissThePeekWithoutAPointerOverride`.
It posts mouse-move events through the AppKit queue and waits for delivery before checking peek entry, a continuous
600 ms hold and exit. The nonactivating window sits outside all displays and ignores physical mouse input.
The test runs the scheduled hide and steps the animation explicitly. Disabling the production local monitor makes
entry fail.

Keep both legs of `top-strip-test` strict through the peek URL drop. Its styling captures use the Debug test pointer
and clear it afterward. Tooltip and accessibility reads post a mouse move to establish AppKit event context; their
exact label and span comparisons remain strict.

## Native layout projection and anchors (Patch 2)

`WindowLayoutInput` resolves native settings/window overrides, profile, active split and registered page facts.
`WindowLayoutSnapshot` keeps logical target frames separate from native presentation samples. `WindowAnchors` rejects
older revisions, layout generations and ended/replaced hosts; equivalent revisions restamp without publishing.
The existing shell store subscription supplies every host. Native child geometry callbacks contribute intrinsic
control measurements and coalesce projection refreshes. Auto-hide and share-band page offsets use their existing
native presentation samples, including intermediate frames.

`SolaraWindowShell.describe(windowId)` includes `layout`: generation/revision stamps, current admission, projected and
actual card/pane/page/sidebar/strip endpoints, missing comparisons and maximum endpoint error. Missing endpoints,
stale generations or an endpoint error above 0.5 pt fail comparison. Contract tests cover defaults/overrides,
address/rail/top modes, split stacks, small bounds and 1×/2× rounding. Run the unfiltered Swift suite with
`-Xswiftc -DSOLARA_PROBES`, then the known parallel-sensitive suites serially, plus `bun run typecheck` and `bun run test`.

Card, URL-band and strip-width readers use changed native batches. The residual RN content anchor deliberately
preserves its 84 pt rail reservation while the visual native rail stays 42 pt; the URL dropdown band and actual
native URL field remain separate named anchors. Legacy origin/name measurements stay available without the native
capability, including Little Solara. Frame ownership remains on the existing path for Patch 3.

After the Debug build run `window-toolbar-test`, `pane-roots-placement-test`, `folder-panel-test`, `tool-tour-test`
and `little-solara-test`, and compare `native-work-report.mjs` fixtures at the same viewport. A Release build must
pass `scripts/agent/probe-scan`. Screen-dependent/manual checks still follow the rules above.

## Native sidebar and strip ownership (layout Patch 3)

Since Patch 11, the default launch selects one native layout controller at window creation.
`SOLARA_NATIVE_WINDOW_LAYOUT=0` selects the complete legacy development fallback. It requires the native workspace, shell, pooled pane roots/main-root ordering and native top strip; otherwise
the complete legacy path remains selected. The capability ships on; distribution ignores environment overrides for shipped switches.

`WindowLayoutControllerTests`, `NativeLayoutAdoptionTests` and launch-switch tests cover queued commits, stale
generations, early hosts, replacement/close, retained pages, mode identity and explicit motion/view shutdown.
`native-layout-test.mjs <Debug app>` exercises actual JS-runtime reload, retained-last-window close/reopen, stable
chrome/page/session/registration identities, refused legacy factories and no RN sidebar/strip layout wrappers.
The native work contract asserts one controller subscription and no adopted sidebar/strip store subscriptions.
Its initial sidebar fixture also checks that hidden docked/floating strips have not realized row trees; this is not
a general zero-work guarantee for previously realized hidden views, and row virtualization remains Patch 5.

The native floating strip owns a pager target while its peek is live and detaches it when its host stops. Downloads
anchors to the live peek's button and retains its configured shortcut hint. The strip driver recognizes the native
drag and drop destinations while preserving exact drag edges, tooltip spans, insertion order and panel placement.
The controller-driven toolbar test covers both toolbar states, earlier React backgrounds and the overlay peek.

Run sidebar-chrome, sidebar-rail, top-strip, profile-pager, profile-swipe, shell-hover, main-top, little-solara and
focus-hold with the capability both off and on. Also run top-strip with `--only=native` when an RN-reference failure
would otherwise stop the native leg, and native-work-report fixtures on both paths. The sidebar/strip data adapters
are headless on the new path, stamped with the host generation, and cannot create layout hosts. ContentCard and
unported pane feature content remain guests until the later pane/split patches.

The counter report's settlement version 2 keeps its 3 s quiet window, 5 s query timeout and 45 s settlement deadline.
It waits for quiet in the driver so the deliberate wait does not consume the query budget, and records the one
expected `dev-eval-result.json` reset reply separately from application writes. Raw write counts remain in every
sample; additional replies or any application write still prevent settlement. Native counter definitions remain v1.

## Native pane and split placement (layout Patch 6)

On the default native layout, the window owner installs pane pages, toolbar/bookmark/share-band insets and
overlay slots from the same native snapshot. Page and overlay registry changes are batched until their final frames
are installed. The app-wide page pool retains page, session and registration ownership through layout changes.
Pane roots remain content guests; the main root supplies headless feature feeds rather than pane rectangles or
page tops. Explicit development overrides or unavailable workspace/pool prerequisites select the complete legacy path.

`NativePanePlacementTests` covers slot publication, replacement-owner teardown, pooled page/registration/session
identity, geometry-only focus neutrality and page/overlay bounds across horizontal, vertical, stacked, two/three-pane
and tiny-window layouts. `native-layout-test.mjs` also checks split resizing/orientation with unchanged page and
registration identities and no RN page, pane, card or window-toolbar layout host.

Refused pane roots keep their feature guests in registered native overlay targets. Fallback admission and release
use exact acquisition leases, so delayed cleanup from a replaced React owner cannot retire a current portal.
Receipt tests cover intermediate snapshots, stale commit effects, window error recovery and late old-owner cleanup;
the pane-roots driver keeps its strict FindBar fallback and moved-tab status animation assertions.
`NativePaneFallback.test.mjs` mounts through the real React Native renderer with a recording UIManager: the portal
must address its native container, fill the slot independently of the empty root app container, and preserve its
mounted child when only an acquisition lease changes. The FindBarPanel probe remains valid with the Swift find bar.

Run pane-overlays, pane-roots, pane-roots-placement, pool-e2e, shell-drop, tab-drag, hidden-pane, activation-acceptance,
little-solara and focus-hold with the capability both off and on. A driver that intentionally disables pane roots or
the pool exercises its legacy capability leg. Check that `nativeLayout` and `SolaraTabPool.available()` are true in
the native leg rather than treating an unavailable pool as native coverage. Keep UI-gate waits bounded and every
instance in isolated development data.

The profile-pager spring oracle uses release and notification-delivery timestamps rather than the spring's actual
start and sample times. A fresh `60f0488a` control reproduced its unchanged position-tolerance failure (7/8), then
passed (8/8); peek-flick passed in both controls. Preserve the strict assertions and raw traces when recording this
existing timing flake, and compare it separately from a missing swipe target or a changed spring response.


## Layout port Patch 4: sidebar side

The development native-layout path accepts `sidebarPosition: "left" | "right"` in Settings and an optional window
field. Settings, View and the sidebar menu use the canonical `setSidebarPosition` command; a null window applies
Settings to regular windows, while a window choice preserves other windows and changes the new-window default.
Config-file ownership wins, and the preference remains local and unsynced. Native API 59 includes this capability.
The legacy layout keeps left geometry even when the saved preference is right. Top tabs remember the side.

Run the existing sidebar-chrome, sidebar-rail, shell-hover, tab-drag, shell-drop, top-strip, window-toolbar,
little-solara, focus-hold, left-edge-active, hover-card and folder-panel drivers with
`SOLARA_NATIVE_WINDOW_LAYOUT=1 SOLARA_TEST_SIDEBAR_POSITION=left`, then `right`.
Use `top-strip-test --only=native` for this matrix. The optional side fixture checks actual native sidebar and
traffic-light frames, inward resize sign, rectangular peek coverage and right extension-panel allocation.
For legacy sidebar-chrome and window-toolbar use `SOLARA_NATIVE_WINDOW_LAYOUT=0`; add
`SOLARA_TEST_SIDEBAR_POSITION=left SOLARA_TEST_SAVED_SIDEBAR_POSITION=right` to check that a remembered right
preference cannot leak into legacy native anchors. Keep the UI-gate wait bounded.

Focused Swift coverage is in `SidebarPositionTests`, `SidebarSideGeometryTests`, config and window-sidebar tests,
and the shell's `WindowEdgeGeometryTests`. Run the full suite with
`scripts/agent/test-solara-kit`. Matched visual captures, real Spaces, display/Dock edges,
trackpad feel and VoiceOver traversal remain owner checks. Right placement is an Arc/Zen request; Dia remains the
styling reference, not a measured reference for right-side placement.

## Native toolbar and fullscreen presentation (layout Patch 7)

Current page registrations supply scroll and renderer fullscreen facts directly to the auto-hide controller in both layouts. Native state resolves toolbar modes, bookmark room and command/find
holds; animation samples install page and overlay tops together. A separate physical viewport resizes once per
hide/show while its visible clip and overlays move. Renderer fullscreen covers a pane while retaining
its siblings. Window Spaces fullscreen and its transition are separate native inputs.

`ToolbarAutoHideControllerTests` replays the JavaScript mode/report/reveal/peek behavior, registration replacement,
close and stop, command/find races, either split pane and Peek fullscreen, and resize during a transition.
`AutoHideStripTests` checks height changes, first motion samples and retired hover timers. Existing
`TabViewPoolHoldTests` verifies that a delayed incoming draw cannot take a newer field's focus.

Run `native-presentation-test.mjs <Debug app> <output directory>` with `SOLARA_NATIVE_WINDOW_LAYOUT=0` and `1` for renderer scroll/fullscreen input, native
snapshots, command focus races, split/Peek close recovery, registration identity and acted Spaces resize. Run
window-toolbar, pane-overlays, pane-roots-placement, focus-hold, main-top and shortcuts matrix/presses/precedence
with `SOLARA_NATIVE_WINDOW_LAYOUT=1`, plus SolaraCore acceptance's `fullscreen-transition-picture`.
Use bounded UI-gate waits and isolated data. Real Spaces/green-button/multiple-monitor transitions and mouse/trackpad
feel remain owner visual checks.

## Native layout default cutover (Patch 11, API 64)

`node apps/browser/scripts/native-layout-default-test.mjs <Debug app> <fresh scratch directory>` uses
the default launch configuration. It checks one native ShellHost and layout controller, their store subscriptions,
a pooled page and no React Native startup or empty pointer blockers in sidebar and top layouts. `nativeLayoutCutover.test.mjs` audits entry-point imports and JSX; it does not replace runtime
acceptance. `swipe-capsule-test` selects native input by default; `SOLARA_NATIVE_WINDOW_LAYOUT=0` retains its
explicit legacy JS/native input matrix.

`rn-off-test.mjs` covers the default launch without React Native and checks browser chrome and pane placement with
React Native explicitly off in each layout.

The complete legacy path remains for explicit development overrides, workspace-off and Little Solara;
`docs/native/rn-inventory.md` records its callers and matrix. No deleted registration is inferred from pixels.
Run all layout-port focused drivers on a fresh API 64 default candidate, then full focus/window/page-lifetime
acceptance and stable smoke/update/perf gates. Patch 9 Peek/holds and Patch 10 readiness are integrated; their default runtime acceptance remains a gate.
Do not mark roadmap rows complete or lower native/perf ceilings without their own acceptance measurements.

## Native tab and window commands (0.4.2)

`WorkspaceMenuCommandTests` covers native command resolution and canonical store actions for tabs and windows,
including panel/Peek dismissal and close-together restoration. Run the SolaraKit suite with `-Xswiftc -DSOLARA_PROBES`.
`node apps/browser/scripts/native-tab-commands-test.mjs <Debug app> <fresh scratch directory>` disables JavaScript
command handlers and exercises actual menu/shortcut routing, tab state and native windows. Untouched New Tab close
checks the first responder captured before key dispatch returns, then verifies the first and second paste counts. The command port is
pending VM build, Swift tests and driver acceptance; no Solara build, install or instance ran on the owner's Mac.
The native command driver also checks Command Bar mode over a page and an existing blank New Tab: focused initial
rows, no tab creation, into/list targets, repeated Cmd-T dismissal, immediate typing and page paste after dismissal.
Keep the existing `omnibox-test.mjs` Cmd-T expectations; the native command must preserve that panel behavior.
A panel deadline retains its last native snapshot, field models, card anchor and key/focus traces in `evidence.json`.
The blank-tab fixture waits for the setting change's automatic panel, verifies Cmd-T closes it, then checks
Cmd-T reopens it. The fixture windows use distinct positions and widths so the native snapshot cannot match
one window to the other by frame. Hero focus deadlines retain the complete hero and native snapshot in
`evidence.json`. The New Tab driver keeps main's unmodified input path and assertions.

## Recently Closed menu

Run `recently-closed-menu-test.mjs <Debug app> <fresh scratch directory>` in both window layouts.
It reads the real History menu after hydration through the Debug probe, restores an archived tab, then closes it
with ⌘W and checks the updated menu and the Show History shortcut. `RecentlyClosedMenuTests` covers titles, private
tabs, ordering and caps.

## Native View and browser menu validation

Run `native-view-commands-test.mjs <Debug app> <fresh output directory>` in layouts 0 and 1. The driver reads the
real AppKit View menu and checks its full-URL and appearance checkmarks against Swift settings with JavaScript command
handlers disabled. `ViewMenuCommandTests` and `PageMenuCommandTests` cover split and layout state, windowless commands,
Little Solara, Peek, blank and internal pages, loading, pins and Developer Mode.

## Native omnibox actions

`node apps/browser/scripts/native-omnibox-actions-test.mjs <Debug app> <fresh scratch directory>` disables JavaScript omnibox actions and records received/executed fallback counters. It checks hero, panel, sidebar and toolbar fields, real Return, modified Return, verbatim search, tab switching, paste-and-go/search, Copy URL, Escape, Developer Mode URL editing and opening Command Bar commands. The driver records native ownership and app snapshots in `evidence.json`, owns one hidden instance and quits it with a bounded teardown. Use an existing engine and dependencies in the verification VM. Swift cases are `OmniboxActionTests` and `OmniboxActionControllerTests`; run the full SolaraKit suite with `-Xswiftc -DSOLARA_PROBES` after the focused cases. Native menus, file picker, extension action/options/side-panel fixtures, profile creation and the Clear Browsing Data dialog also need VM interaction checks.

The native-actions driver requests all windows from `state.snapshot`: a `windowId` filter also filters the returned tabs. Its ⇧Return checks require a newly created window selecting the destination tab, unchanged source selection and a closed source panel. Keep the ordinary deadline; a snapshot restricted to the source window cannot observe the destination.

`store-unavailable-test.mjs <Debug app> snapshotNull snapshotInvalid` exercises hydration failure with an active native store. The Debug-only `SOLARA_TEST_STORE_SNAPSHOT_FAIL=null|invalid` seam requires nonempty `SOLARA_DATA_DIR`; it changes snapshot output only. The driver checks native freeze, JS refusal and ownership, protected document attempts, settled file hashes, emitted willQuit/quitCancelled events and resume, and SQLite logical state through quit (allowing WAL checkpoint/teardown).


## Swift import acceptance (E7a draft)

`node packages/settings/scripts/sidebar-parity.mjs <Debug app> <fresh scratch>` retains only the Swift leg and its
frozen outcomes, state, repeat and relaunch oracle. It no longer sets a defaults route or requests script work.
Run `ImportRunTests`, `ImportSidebarRunTests`, `ImportDiaRunTests` and `ImportArcThemeTests`, then the full
SolaraKit suite. Run the existing browser sync theme pairing suite; import theme acknowledgement still uses
E6d's `import.adoptProfileTheme` / `adoptProfileThemeForImport` path.
The import transport and environment hosts remain relevant; the removed script-routing/browser-adoption hosts do not.
The bookmarks scale benchmark invokes the native `benchmarkImportBookmarks` hook, which denies distribution builds
and requires a background isolated instance with `AC_BENCH_BOOKMARKS=1` for local Debug or Release builds.
These checks and the app acceptance drivers were not run while drafting E7a.

## Jump to Selection command ownership

`native-find-commands-test.mjs <Debug app> <fresh output directory>` also checks Jump to Selection through
⌘J, the real menu and the direct command bridge, preserved selection, no-selection scroll neutrality,
Peek isolation, Little Solara and a second window. It honors `SOLARA_NATIVE_WINDOW_LAYOUT=0` and `1`.

Swift coverage is in `PageMenuCommandTests` (the `jump` cases), including field selection, textarea scrolling,
shadow/frame focus, editable carets, empty targets and page routing. Swift/driver execution is pending.

## Open bookmark command ownership

`native-page-commands-test.mjs <Debug app> <fresh output directory>` checks bookmark menu/direct-bridge navigation,
folder/deleted-ID no-ops, blank targets, Peek isolation, Little Solara and private original-profile lookup.
Run before and after in layouts 0 and 1. The driver records nativeLayout.
Also run bookmarks-bar, native-tab-commands and shortcuts matrix/presses/precedence in both layouts; give native-tab's harness the process-env layout override.
`BookmarkMenuCommandTests` covers read-only/unavailable catalogs, ID scoping, routing, modes and stale confirmation receipts.
VM gate: tests-only expected compile red for the absent planner; then bounded filtered/full SwiftPM and matching Debug app builds.
All Swift and driver execution remains pending; source application is not runtime verification.

Copy links and share: Swift source delivered in slice 3; CopyLinkCommandTests and handler-disabled copy/quote/share drivers in layouts 0 and 1 remain VM gates. No build or runtime verification claimed.

Open File and autofill: Swift source delivered in slice 4; BrowserServiceCommandTests, native-page-commands (picker/autofill legs), little-solara and shortcuts matrix/presses/precedence in layouts 0 and 1 remain VM gates. Real file panel, Chrome dropdown, ownership loss and page replacement require VM checks; no build or runtime verification claimed.

Commands slice 5 is source-only pending VM acceptance: TabFocusCommandTests expects tests-only compilation red
on the preceding stack (missing TabFocusCommand). Run its bounded SwiftPM filter, then the full candidate suite
and matching Debug app builds per the commands plan. In layouts 0 and 1 run native-tab-commands and tab-pickers
before and after the change, then shortcuts matrix/presses/precedence, focus-hold and little-solara.
Native-tab records actual nativeLayout, verifies native startup, checks search menu/bridge/key
focus/Escape, switcher direction/stepping, release once, actual key/modifier release and unrelated activation.
Tab-pickers checks typing/Return, restore, clicks and cancellation through native state. Late/replaced hosts,
ownership loss and NSMenu tracking remain runtime gates. No Swift compilation or runtime pass is claimed.

## Command Bar focus source slice (acceptance pending)

`CommandBarFocusCommandTests` covers routing, private developer policy, blank placement, Peek, panel dismissal and stale targets/gates. Transplant tests alone to the preceding stack: expected compile red for missing resolver/plan, then run `scripts/agent/swift-test-bounded --timeout 540 --package native/SolaraKit -- -Xswiftc -DSOLARA_PROBES --filter CommandBarFocusCommandTests`; repeat without the filter and build the matching Debug app. No test or build ran for this source delivery.

Before/after, both `SOLARA_NATIVE_WINDOW_LAYOUT=0` and `1`: native-tab-commands and native-omnibox-actions, native-find-commands, developer-toolbar, focus-hold, omnibox, find-bar and shortcuts matrix/presses/precedence. Keep every existing omnibox leg, especially restored 84 pt sidebar, page panel/sidebar URL select-all, Cmd-F/Cmd-L immediate typing, long-to-short URL selection clamp and cold six-letter typing. Focus-hold must pass all six switch/shortcut legs: Cmd-L and Cmd-F at 0/30/80 ms. Native-omnibox retirement deliberately launches a separate layout-1 instance even on the layout-0 run; evidence labels that capability.

Also run the focus/window/page-lifetime group: native-layout, native-layout-default, native-presentation, window-toolbar, windowing, url-focus, newtab, pane-overlays, pane-roots-placement, main-top, shell-modal-a11y, pool-e2e, little-solara and SolaraCore activation-acceptance. Keep the shortcut hold/claim/replay, supersession, timeout, cancellation/first-and-next-paste, Return/autofocus, key-up ordering and JS-busy legs unchanged. Use matching source/JS, fresh task-local output/data/TMPDIR and existing Metro; record actual layout and unchanged disabled-handler counters. Pending host gates: mount timeout, second shortcut, replacement/ownership loss, changed key window, private/Peek/small isolation and Release probe exclusion.

Required omnibox legs, for each of panel Cmd-L, sidebar Cmd-L and New Tab Cmd-T panel: focus/URL selection or empty initial rows; history completion, free text, open-tab row, bookmark row, forced `?`, keyword scope/escape, calculator and `!g`; Down/Up/PageUp fill and restore; selected switch row without reload/creation; Enter disposition; Escape/outside blur discard and restore. Also retain catalog readiness, restored-84-point-sidebar Cmd-L and search click, page-focused panel/sidebar select-all, Cmd-F→Cmd-L→immediate typing, long→short URL clamping, and cold Cmd-L/Cmd-T six-letter hold/adopt/replay.

## Command Bar action rows and execution

Commands slice 7 publishes the rows from the native workspace, bookmark owner and resolved AppKit shortcuts in both layouts. The native-omnibox-actions driver also checks a renamed profile row, profile switching, and flipping and exiting a split with the JavaScript action counters enabled. Run it with native-tab-commands, omnibox, report-bug and developer-toolbar in layouts 0 and 1. The frozen command-source fixture, CommandBarFocusCommandTests and OmniboxActionTests cover native row parity, one-time empty-card presentation and late Return after dismissal.

## Media engine preferences source slice (0.4.9 row 3)

`MediaPreferencesTests` tests defaults, independent setting changes, duplicate suppression
and reattachment. `NativeMediaPreferences` follows native store ownership and subscribes
once to the current store; initial and changed preferences call SolaraCore directly.
The existing display-media picker is enabled on attachment. The JS visible-page PiP
hook and other media services remain until their own lifecycle slices.

Lead gates in both layouts (`SOLARA_NATIVE_WINDOW_LAYOUT` unset and `=1`):
`video-upscaling-test.mjs <Debug app> setting-off on-480`,
`pip-window-test.mjs <Debug app> <output>`, and `media-ui-test.mjs <Debug app> --prompts`,
all under `apps/browser/scripts/`. Also check ownership loss/reacquisition and Settings
changes with the JS settings subscription absent. No app build or driver run claimed.

## Extension search refresh source slice (0.4.9 row 3)

`ExtensionSearchRefreshTests` covers the existing debounce/reread schedule, profile
merging, Chrome parsing, empty/error results, duplicate suppression and stale requests.
Successful `SolaraCoreServices.listExtensions` results publish `SolaraExtensionListRead`.
NativeExtensionSearchEngines listens independently of the JS extension replica, applies
the existing 400 ms debounce and first 3 s reread, and writes through the native store.
The JS extension catalog still initiates list requests until its later lifecycle slice.

Lead: run `apps/browser/scripts/extension-search-refresh-test.mjs <Debug app> <scratch>`
in both layouts, plus acceptance `extensions`. The new driver installs a local search
provider, reads native snapshots, rejects JS search-settings writes, disables/enables
and removes it, and checks that another profile's rows survive. Native ownership loss,
store replacement and delayed engine callbacks still require host-level verification.
No runtime verification claimed.

### Lifecycles slice 3: selection search and zoom popover

`SelectionLifecycleTests`, `ZoomLifecycleTests` and `SelectionBarTests` cover the 150 ms delay, stale pages,
disable and re-enable, whitespace, modifier precedence, focus retention, bar placement, stale dismissal and Escape
handled before the page sees it. Run `PageIssuerTests` with them, then the full SolaraKit suite and
`typecheck-pod SolaraSettingsAdapter`. Drivers, in both layouts: selection-popover, zoom-popover,
native-find-commands and acceptance `zoom-levels`.

### Lifecycles slice 4a: extension catalog and action states

`ExtensionCatalogLifecycleTests` cover profile loads, shared reads with one trailing reread, removal, private split
eligibility, error and ownership fences, and coalesced engine events. Then the full SolaraKit suite and
`typecheck-pod SolaraSettingsAdapter`. Drivers, in both layouts: extension-menu (also with
`SOLARA_EXTENSION_ACTION_POLL=on`), webkit-pill, extension-search-refresh, side-panel and acceptance `extensions`.

### Slice 7: shared pinned pages

Pinned reload/home and activation capture a native family, ownership generation, interaction serial and exact page registration. Capture, paint and arrival are bounded; the pool must retain the physical page before a deferred reload. Frozen presentation is native in both layouts. The shared JS history adapter still imports livePage until slice 9.

Verified: `PinnedPageCommandTests` (compile-red on the preceding slice) and `PageMenuCommandTests`; pin-handoff, pinned-links, native-page-commands, native-tab-commands, pool-e2e and shortcuts matrix/presses/precedence in layouts 0 and 1.

### Lifecycles slice 5: extension action popups

ExtensionPopupLifecycleTests covers request identity, late replies, tab/window loss,
page and ownership replacement, unload, reload and first-click admission. The native
popup coordinator owns toolbar/menu/omnibox activation, Chrome action.openPopup and
shortcut routing, anchors, navigation and dismissal in every PageIssuer host lane.
The remaining native visibility hook only holds the legacy toolbar open; it cannot
request, close or resurrect a popup. Install requester receipts still consume native
popup notifications until slice 7. Side-panel lifecycle and its 360 pt reset remain
for slice 6.

Run the extension menu driver with default action watching and forced polling,
the Little Solara popup driver, and acceptance cases for popup frames, windows,
side panels, rail fields, and extension prompts in both window layouts. Also
exercise safe mode, private windows, Little Solara, Peek, page-pool off/on,
store ownership changes, page replacement, and JS reload.

## E8 Settings Search navigation source slice

Search's Manage Extensions action resolves the engine profile against the owned,
unfrozen native Store and navigates the native Settings window directly, including
safe mode. It no longer calls `search.manageExtensions` in JavaScript. The default
Extensions-profile topic and its consumers remain with their existing owners.

`packages/settings/scripts/manage-extensions-test.mjs <Debug app>` drives the action through the
Debug-only `devSettingsWrites("manageExtensions", argument)`: a profile's own engine, two profiles
sharing one engine before and after a reorder (the first in the native order wins), an unknown
engine (the focused window's profile), and `viaJS: true`, which now returns a retirement error at once.

Verified: `SettingsWritesTests` (including shared-engine profile order and current native window
state), `SettingsNavigationTests`, `SettingsSearchTests`; manage-extensions and settings-reopen in
layouts 0 and 1, and settings-shift's pane legs. Its six search legs pass again from 73521082 (⌘F in
Settings).

### Slice 8: page engine switching and Back across engines

Open Page in WebKit / Chromium, a site's remembered engine and Back to a page that was open in the other engine run in
Swift (`EngineCommand`, `NativeEngineCommands`). A request is fenced on the same tab, URL, navigation, profile, window
and page identity through the unsaved-work check, the consent sheet and the optional sign-in carry; a changed request
does nothing. The engine-back receipt is consumed once. JS keeps only the adapters to Swift.

`EngineCommandTests` (compile-red without the slice) and `PageIssuerTests.unsavedWorkProbeDeliversPostedJSON` cover the
planner and the posted unsaved-work answer. `native-page-commands-test <Debug app> <data dir>` gains an unsaved-input
consent leg on its own Chromium tab (cancel keeps page, engine and typed text; confirm switches; menu and bridge switch
back) with JS handlers off. Run it, pool-e2e, pages, little-solara, focus-hold and shortcuts (matrix, presses,
precedence) in both layouts.

## E8 Settings utility actions

`SettingsWritesTests` covers the Store commands for URL batches, extension tabs,
Live links and internal pages, including private and Little Solara window selection,
no-window behavior, page reuse and native refusal. Run it
using the SolaraKit Swift test suite with `-DSOLARA_PROBES`.

Run `node packages/settings/scripts/settings-utilities-test.mjs <Debug app> <scratch directory>`
with a matching native and JS build. It calls the Debug-only `devSettingsWrites`
actions for URL batches, extension tabs, Live links, internal pages, Import, CLI
install and CLI status. Check each retired `viaJS` reply, the tab URLs and their
native window and profile, History tab reuse, the native Import window and the
CLI status transition from an isolated installer fixture.

## E8 Settings Tabs layout choice

Run `SettingsWritesTests`, `SettingsModelTests` and `SettingsRevealTests` in SolaraKit
with `-Xswiftc -DSOLARA_PROBES`. The layout tests verify that inherited windows follow
both global choices while explicit layouts stay fixed, including coverage of private
and Little Solara windows. They also cover a file-owned layout, frozen and unowned
stores, and an owned store in safe mode.

Run `node packages/settings/scripts/settings-utilities-test.mjs <Debug app> <scratch directory>`
with matching native and JS builds in window layouts 0 and 1. The layout check calls
`devSettingsWrites("layout")` for both choices and checks the global value and every
window's override in the native Store snapshot. In native window layout 1 it also
checks the running window shells for the expected tab strip. The `viaJS` route must
return the retirement error.

## E8 Settings profile writes

Run `SettingsWritesTests`, `SafeProfileCreationTests`, `SafeProfileEditsTests`,
`ProfilesPaneTests` and `ProfileIconTests` in SolaraKit with `-Xswiftc -DSOLARA_PROBES`.
These checks cover shared and independent creation, explicit profile edits, icon
omission and clearing, concurrent edits and reorder, stale Settings projections,
and Safe Mode refusal. Frozen or unowned stores refuse the write. The pane keeps
the submitted rename draft, and the Settings adapter retains its pending profile
summaries until the underlying model changes.

Run `node packages/settings/scripts/settings-utilities-test.mjs <Debug app> <scratch directory>`
with matching API 84 native and JS builds in window layouts 0 and 1. The
`devSettingsWrites` profile legs check native create, rename and recolor, reorder,
unchanged window selections, and the three `viaJS` retirement replies. In Safe Mode,
submit Create Profile through the pane and verify that the sheet dismisses and the
native Safe Mode alert appears. Check the Profiles pane in settings-shift and run
pages-test's Create a Profile legs, profile-dots-launch, config-files and lazy-profiles.

## E8 Settings Arc profile-theme choices

Run `ImportArcThemeTests` and `ProfilesPaneTests` with `-Xswiftc -DSOLARA_PROBES`. In layouts 0 and 1,
run settings-shift with its own hidden instance and sidebar-parity. Settings-shift opens the default
profile's Theme section with Arc discovery unavailable, then supplies an Arc fixture with two profiles,
optional emoji and invalid or missing themes. It checks choice order, applies a two-look theme and checks
the stored light and dark colors and the unchanged fixture.

## Lifecycles slice 9, Cast

`CastLifecycleTests` covers pending toggles, replacement receipts, profile watches, stale sinks and stale actions. Run media-ui with `--prompts` and without it, webkit-pill, pip-window, and SolaraCore acceptance `cast-dialog cast-routes` in both layouts. The acceptance checks use Chrome's fake Cast provider to confirm route updates and verify that picker dismissal leaves the route running. Repeat `cast-dialog` with `--cast-safe` to exercise Safe Mode.

## E8 Settings Live Folders and Drive sign-in

Run `LiveWorkspaceTests`, `CommandTests`, `SourcesTests`, `LiveFoldersPaneTests`
and `LiveSettingsMappingTests` with `-Xswiftc -DSOLARA_PROBES`.
In window layouts 0 and 1, run `settings-shift-test.mjs <Debug app> --panes liveFolders,calendar`,
the calendar and meeting cases in `pages-test.mjs`, and the Settings utility driver.

Run `node packages/settings/scripts/settings-live-test.mjs <Debug app> <scratch directory> [folders|drive]`
in both layouts. The folder case presses Delete in Settings and checks the Live
document model, the open tab and the surviving group member. The Drive case uses
loopback consent and token endpoints, submits fixture credentials through the
native sheet, checks the PKCE exchange and confirms that the authorization tab closes.

Run `hover-shift`, `hover-card`, Pages, `sidebar-parity`, `sidebar-reuse`, `sidebar-scroll`,
`tab-drag` and `folder-panel` in both layouts under the UI test lock. Live Folder drivers use
`live.fixture` for setup and item opening and `live.snapshot` for native state. The hover-shift
fixture checks that reopening a Live item returns the existing tab.

## E8 Arc bookmark-holder restoration

Run `BookmarkHolderRestorationTests`, `BookmarkMenuCommandTests`, `ImportSidebarRunTests`
and `BookmarkJournalWriterTests` with `-Xswiftc -DSOLARA_PROBES`. Run Import E2E,
sidebar-parity, Pages and Bookmarks Bar in layouts 0 and 1. Import E2E presses the
Restore Arc Folders as Groups button with local AppKit events, closes Import before
placement in one run, and checks the native workspace and bookmark catalog after
relaunch for both the cancelled and completed restores.

## Sidebar row preferences

Run `SidebarRowPreferencesTests` with `-Xswiftc -DSOLARA_PROBES` for feed decoding,
window-specific selection and privacy, and changes to Clear, pinned icons and New
Tab placement. Run sidebar-chrome, sidebar-rail, window-toolbar, windowing,
sidebar-click, close-selection and sidebar-close with matching native API and JS
in window layouts 0 and 1.

## Lifecycles slice 12, Translation

Run `TranslationLifetimeTests` with `-Xswiftc -DSOLARA_PROBES`. Run pane-prompts, pool-e2e, little-solara and
`node apps/browser/scripts/translation-lifecycle-test.mjs <Debug app> <scratch> [default|pool-off|safe]` with the
native window layout unset and set to 1. The translation driver uses a local page and a deterministic native
provider to check language detection, DOM batches and dynamic text, exact revert, a failed batch, same-URL reload,
Peek promotion, tab and window close, profile replacement, private site rules and Little Solara.


## Lifecycles slice 13, engine offers and site controls

`EngineOfferLifetimeTests`, `SiteActionLifetimeTests` and `WebKitVisitRecorderTests` cover page replacement, site rules, throttling and history settlement. Run webkit-pill, pane-prompts (pooled, inline and Safe Mode), selection-popover, native-page-commands, pool-e2e, little-solara, media-ui and pane-roots-placement in both layouts. Pane-prompts sends a DRM event through the native page issuer and checks that a replacement document has a fresh receipt. Pane-roots-placement reads the native site cards while the dock opens.

## Sidebar row data and chrome

With native API 102, run sidebar-chrome, sidebar-rail, window-toolbar, windowing,
sidebar-click, sidebar-scroll, sidebar-bulk, sidebar-reuse, downloads-popover,
folder-panel and settings-live (folders) in window layouts 0 and 1. The Swift
suites cover private download visibility, per-window rail settings, cleanup
admission, pinned-group protection, profile order, page palettes and live facts.


## Profile paging and the top strip

With native API 105, run profile-pager, profile-swipe, profile-dots-launch and top-strip
with `SOLARA_NATIVE_WINDOW_LAYOUT=0` and `1`. For top-strip, use `--only=native`
against API 103 and later. The Swift cases cover profile order and privacy, strip
controls and live facts, in-flight paging, reorder cancellation and page identity
through layout and fullscreen changes.


### Pull for New Profile

Build the commit before and the commit after with `scripts/agent/build-app`, then run `profile-pager-test.mjs` and
`profile-swipe-test.mjs` with `--keep-data` on each in turn, twice, on the same Mac and one at a time.

Compare the flick's frame count, duration and worst spring error, both six-sample main-thread
stall traces in `profile-pager-test.log`, and rapid reversal `maxLateMs` in
`profile-swipe-results.json` under the two scratch directories. Repeat in reverse order with
the same two builds if noisy. The first 62 pt of a normal flick stretch the end by 4.57 pt.
For travel d, stretch is 255 × (1 − 1 / (1 + 0.15 × 0.5 × d / 255)). Full reveal takes
212.5 pt and full progress takes 329.03 pt. For the first 100 ms of tracking the ring stops
at 80%. Only a later finger sample can fill it. Retreat below full restarts the 100 ms hold.
Retreat to 18 pt or less to get another tick. Momentum bypasses pager tracking.

On a trackpad check both natural scrolling settings and both layout directions. Pull toward
the next profile from the last one in light, dark and custom themes. Verify the glow, tick
and small pop, then the fade without slide or pop under Reduce Motion. Check the first edge,
a page-originated swipe crossing into chrome, vertical scroll, tab drag, private windows,
Safe Mode and another open profile form. None should reveal a +. Try a single profile with
Swipe between pages disabled. Verify Cancel preserves the selected tab and profile.

## Sidebar menus and transient UI

With native API 107, run sidebar-rename, hover-card, hover-shift, folder-panel,
close-selection and close-recent in both window layouts, alongside sidebar-chrome,
sidebar-rail, window-toolbar and windowing. Swift coverage checks window-scoped
rename and folder dismissal, hover card actions and group membership, compound
close and reopen, and Live folder placement when a pinned anchor leaves.


## Split, layout and drops

With native API 109, run native-layout, sidebar-chrome, sidebar-rail, window-toolbar,
windowing, tab-drag, drag-carry, shell-drop and pane-roots-placement in layouts 0
and 1. The drivers that import sidebar-position can exercise a saved right side
with `SOLARA_TEST_SAVED_SIDEBAR_POSITION=right`. Set
`SOLARA_TEST_SIDEBAR_POSITION=left` in layout 0 and `right` in layout 1 to check
the effective side. Swift covers native and legacy rail geometry, restoring
visible panes without changing selection, stale and compound split drops, and
external drops whose window switches profile before the tabs open.

# Roadmap

What ships in the next few versions. The owner decides what moves onto it; everything unscheduled stays in
[backlog.md](backlog.md). Statuses: planned → in progress → landed (hash). An item that moves to another version
leaves this one; a dropped item goes back to the backlog. Keep a status to what's left; the detail of how it was
verified belongs in the commit message.

When a version ships, check this file against its release notes, move anything unfinished to the next version or back
to the backlog, and move the version's section, unchanged, to the end of [shipped.md](shipped.md).

## The road to all Swift (0.4.0 to 1.0.0)

React Native leaves one layer at a time: first it stops drawing, then it stops deciding, then it stops holding data,
then it's switched off, and only then is it deleted. Settings, onboarding, Import, New Tab, the omnibox, the internal
pages, the link bubble and the store are already native (RN removal 01–08). The port runs through 0.4.x, one layer per release (owner 2026-11-14: 0.5.0 and 0.6.0 folded into
0.4.x); 0.4.7 (moved from 0.4.6 by its early cut, owner 2026-11-21) is the first release that starts without React Native, 0.5.0 confirms it was never needed, and
1.0.0 deletes it. A feature release takes the
next 0.4.x number when it fits between them. New UI is built in Swift from now on, never in React Native.

Progress (from [native/rn-inventory.md](native/rn-inventory.md)): recounted on 2026-11-14 after the
Downloads, toolbar backdrop and no-shell group cutover, 401 files and 52,044 lines of TypeScript remain in apps/browser/src:
5,376 draw, 28,441 decide, 13,406 hold data and 4,821 are glue. Shared layout controls draw nothing;
their existing native surfaces host the consumers, while larger retained RN surfaces are listed in the inventory.
Source counts include retained fallback and unconsumed exports; they are not measured live pixel counts.
React Native still registers main and pane module names, with one main root per browser/Little Solara window
and a pane root per shown overlay; the API-skew screen reuses main.

## 0.4.6: Picture in Picture reworked, one mini player across profiles, drag and drop in Swift (shipped 2026-11-22)

An early cut (owner 2026-11-21). The sidebar actions, + New Tab, commands and Settings/Import rows moved to 0.4.7 unfinished.

| Item | Status |
|---|---|
| Tab and window drag and drop, folder and group actions in Swift | moved from 0.4.5 (early cut, owner 2026-11-19): landed: S1 (drag preview, pictures, haptic, glow; 99c6c03f), S2 (file and link drops; c759c2e0), S3a (group collapse, close, tuck; 6d459475), S3b (group menu; 01571faf), S4 (folder panel and folder menus; 180ffd7e), S5 (cleanup and folder-panel-test's ownership-flip check), S6a (safe mode decided in Swift too; 58bc7ecb), S6b (safe-mode-workspace-test) and S6c (docs). S7a removed the SOLARA_NATIVE_SCOPE switch, so a native store that opens always owns the workspace; the TypeScript paths stay only as the fallback for a store that never opened or stood down, until S7b (0.4.7) adds the native store-unavailable window and S7c deletes them. Follow-up with no production path: a stale JsFolderPanel hide could remove a newer native panel only if JS opened one before the store resolved, which happens before any window exists |
| One mini player stack across profiles (backlog 2026-11-14): every window's sidebar shows the same stack of the last three videos played, paused or put into PiP, from any profile, newest in front; each window hides the card for the tab it shows; private windows show only private videos. A true stack: older cards peek 7 and 14 pt above the front one and fan out on a 150 ms hover or a click (280 ms, 30 ms stagger), closing 400 ms after the pointer leaves or on Esc. Each card shows its profile's dot and name; ✕ pauses the video and removes the card in every window (owner 2026-11-21). A video's card has Open in Picture in Picture, which becomes Minimize Picture in Picture while its tab holds the PiP; neither changes play state. On hover the PiP and ✕ discs sit on the card's corner and mute sits after the progress line (owner's layout C). Built in Swift from the native page events, with no JavaScript in the path | landed: the feed and the stack (0c621003), the PiP buttons (5db6b56f), the profile dot (1324fe0d), layout C (32e0f10d) with the maximize arrows (4cc28d7e) |
| Picture in Picture: a click on the video's left or right side skips 10 s back or forward; thrown into a corner, its curve nests inside the window's corner (seen in Ardia, 2026-11) | moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: click to skip: landed (01f47082; three quick clicks skip 30 s, no badge); corner: landed without code (macOS 27.2.1's window corner radius is 16 pt and a thrown PiP sits 10 pt in, so its 6 pt radius is already concentric; the lead asked the owner for a screenshot in case what they saw differs) |
| Picture in Picture controls and rules (owner 2026-11-21, mock artifact CGa5tGSwWB3L1qQ4Kp3CXH): ✕ pauses, a new Minimize keeps play state, the controls follow the window's size (title, times and mute from 400 pt; play/pause and a thin line below 280 pt), only the top and bottom edges darken on hover; a video leaving its tab takes the PiP over from another profile and the old one pauses; the PiP always floats over full-screen apps and Keep Window on Top is gone; an API the mini player uses to open and minimize PiP without changing play state | landed: 1022ddd8, 4e1dbb64, 7cd36b93, f573abfb, 84e907d6, 70909ef7; the size tiers, hover and Minimize glyph wait for the owner's look on a real build |
| Auto Picture in Picture for calls: Google Meet pops out when you leave its tab and comes back when you return (seen in Ardia, 2026-11) | moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: landed without engine or app changes (it already worked: Chrome's camera-or-mic auto-PiP rule plus our tab-switch hook); this commit adds the pip-call regression check. Private windows don't pop out yet (their auto-PiP setting stays Chrome's ask, which incognito treats as block): the owner's call |

## 0.4.7: tab menus, imports and new tabs in Swift, history kept (shipped 2026-11-23, v0.4.7, build 111)

An early cut (owner 2026-11-23). React Native off by default, the JS mirror, the sync engine and every unstarted row moved to 0.4.8.

| Item | Status |
|---|---|
| The sidebar's and the top strip's actions in Swift: selection, close, rename, pin and move | moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): in progress: selection click (8c952cb7), close, middle click and their confirms (23088dc3), rename and Move to / Move out of Pinned (1f2eb085) landed; ✓ the tab context menu in Swift (88249edd): pin, Top Apps, Pinned, groups, move to profile and window, duplicate, mute, close others/above/below, each one store commit; copy, share, rename, icon, bookmark, Close and New Profile still answered by JS. ✓ the multi-selection tab menu in Swift (8ffca7ca): pin, pinned rows, duplicate, new group, group, ungroup and move to window commit once each; copy, bookmarks and close answered by JS with all ids. Every action on the row now runs in Swift |
| + New Tab is the new tab: ⌘T, + New Tab, the strip's + and New tab opens: Command Bar select the + New Tab row itself and show the New Tab page, with no extra row; going somewhere (or typing in its address field) moves it into the list where new tabs go, with the open animation; ⌘T again while it's still empty settles the empty one into the list as a New Tab row and starts a fresh placeholder, so several ⌘T presses still give several New Tab pages; an untouched placeholder you switch away from is discarded (never saved, synced or offered by Reopen Closed Tab), while settled rows stay. With Below the current tab the placeholder shows under the current tab. Internally it's a real tab from the first ⌘T, so extensions see it as in Chrome (owner 2026-11-14) | moved from 0.4.6 (early cut, owner 2026-11-21): in progress: on 6c6fdf0d (newtab47), review fixes in, rerun pending. The ⌘V loss after ⌘T ⌘W is fixed, and the Chrome page waits for the New Tab view, at most 0.5 s (at once on settling and in Command Bar mode). In Command Bar mode the sidebar and strip + toggle the bar as on main. ⌘T in Command Bar mode keeps main’s open-into behaviour on an untouched placeholder. The ⌘T timing comparison (J2) is parked |
| Browsing history is kept until you clear it (Chromium's 90-day expiry off; imports keep every age); sync still carries 90 days | landed: f17f7627, 72c0b393, 1ad30599 |
| Imports run in Swift: Chrome family and Firefox (D1b-2b), bookmarks HTML files (E1), Arc and Zen without tabs or spaces (E2), Safari export files and Safari's own data (E3+E4) | landed: 0af51470, c11bc2ae, 6a21c811, b84c7e71 |
| A store that never opens gets a native window and counts towards safe mode (S7b); JS without an open store saves nothing and holds sync (S7c-1) | landed: f7ab7697, 17945b25, 156c853c |
| Fix (issue #2): ⌘L could crash Solara on macOS 26 (the Command Bar's field editor switched to TextKit 1 mid-edit); text fields keep their selection inside replaced text | landed: 57ad3072, a20ba4a6, 92268b89 |
| Fix: typing straight after the first ⌘F, ⌘T or ⌘L in a page lands in Solara's field; pages that keep ⌘F still get every letter, within a measured 150 ms hold | landed: 2f2e249d; the second-shortcut drop moves to 0.4.8 with the gate checks |
| Fix: sync could delete history on other Macs when syncing or importing pushed URLs out of the newest 5,000 | landed: c4b557dc |
| Mini player: the same front card on every profile, still while swiping, hidden where its video is on screen; no "In PiP" text (owner 2026-11-22) | landed: 9da847fa, 300b59e3 |
| Fix: after ⌘T the first page had a Back to a blank page | landed: 249de718 |

## 0.4.8: Dia tab import (shipped 2026-11-25)

Dia's open and pinned tabs import in Swift; the Chromium 158 engine wasn't ready (see 0.4.9). Everything unstarted moved
to 0.4.9 (the port) or after it (owner 2026-11-24: sprint to remove React Native).

| Item | Status |
|---|---|
| Import Dia's open and pinned tabs in Swift (E5) | ✓ landed 212625ee: one workspace per Dia profile, pinned tabs pinned, open tabs in an Imported group |
| Typing straight after the first ⌘F is lost (found 2026-11-21 by native-find-commands-test, on main as well as with find in Swift): the find bar opens and its field takes focus, but letters typed 0 ms after a cold first ⌘F never reach it. Main kept them in 2 of 9 runs, find in Swift in 1 of 9 (sent and posted key events together); after a second ⌘F both keep every letter. shortcuts-test presses passes the same handoff (116/116) because it types ⌘V, ⌘C, ⌘X and ⌘A, which FocusHandoff defers as edit actions, after earlier ⌘F presses in the same instance; the find driver types plain letters, which the gate holds and replays, on the first ⌘F after launch. Find which of the two loses them and fix it. Also: find focus requests are timestamps, so a JavaScript-made request (Date.now) could match one of the 16 expired native ones and be refused; and FocusHandoff's gate checks move into SolaraShellCore so they get unit tests | landed in 0.4.7 (2f2e249d: held keys adopted or released within 150 ms); the rest landed bc60e20c (gate decisions in SolaraShellCore with tests, a second shortcut keeps the keys typed after it, native find ids can't match a page's) |

## 0.4.9: React Native stops deciding, and Chromium 158

Owner 2026-11-24: after 0.4.8, all effort goes to removing React Native. Each port row is accepted only when its area has
no JS store-mirror reader left (useBrowser, getState, subscribe); each release reports the TypeScript line count
(52,598 lines in apps/browser/src on 2026-11-24). Then 0.4.10: React Native stops holding data (the sync engine and
legacy migrations in Swift, the mirror gone); 0.4.11: React Native off by default.

| Item | Status |
|---|---|
| From 0.4.8's gate (2026-11-25, vs 0.4.7, same engine): the ratchet's typing.stallMs 225 vs its 219 ceiling (+2.7%, over in two separate runs) and JS storeUpdate stalls 32 to 39 ms (+20%, ranges overlap); scroll's first-run +51% was noise on recheck (-2%). Attribute both or raise the ceiling with the cause | planned |
| Automatic Picture in Picture for calls in private windows | ✅ Private windows follow their profile’s automatic Picture in Picture setting on Chromium 158. |
| Commands, menus and shortcuts in Swift, with window, focus and navigation handling | Swift owns command routing, menu and shortcut state, tab pickers, shared pinned-page actions, engine switching and the Command Bar through slice 9, including the New Tab preference. The legacy sidebar Address Bar and toolbar command paths move to 0.4.10, including Developer Mode URL edits and Back, Forward and history selection. |
| Settings and Import actions in Swift | All import sources and Settings slices through E8 slice 11 landed, including Drive sign-in, Arc bookmark-holder restoration, profile deletion and onboarding. E8 slice 12, sync and profile-theme acknowledgement, moves to 0.4.10 with the sync engine. |
| Media, extension, prompt and translation lifecycles in Swift; the TypeScript fallback reducers retire | ✅ Swift owns media, extension, permission, site action and translation lifecycles. Password and autofill save offers keep their existing routes. |
| Typing straight after a released ⌘L can lose its first letter | ✅ The address field receives the first keystroke after a delayed ⌘L (e8d07d65). |
| Toolbar and auto-hide state, actions and visibility in Swift | ✅ Both layouts use Swift for toolbar page state, mounted action routing, visibility and auto-hide. |
| Library, downloads and internal page behavior in Swift (bookmarks, history, downloads, favicons, internal URLs) | Swift owns Library tab and URL routing, Bookmarks and Downloads actions and views, native pane hosting and favicon lookup. History and Clear Browsing Data (slice 4) move to 0.4.10 with bounded engine history search and download replay after relaunch. |
| Page hosting, tab lifecycle and Peek behavior in Swift | Swift owns compatibility drops and navigation following, pooled Peek, tab sleep safeguards and manual discard, drag previews, split toolbars, compatibility page mounts and page handoffs. Closeout slices 8–11 move to 0.4.10 with compatibility page events, compatibility Peek, tab sleep and reveal page handles, window close and the final readers. |
| Sidebar, top strip and window layout behavior in Swift | Swift owns sidebar rows and preferences, profile paging and the top strip, sidebar menus and transient UI, split commands and drops, and window lifecycle and guest mount projections. The remaining layout 0 compatibility readers move to 0.4.10 with the page hosting closeout. |
| New Tab, themes and notices behavior in Swift | ✅ Swift owns theme edits and scopes, Personalize, the New Tab hero and both notices. |
| Live Folders and meeting flows in Swift | ✅ Swift owns Live Folder startup, refresh, cleanup and sidebar actions, plus calendar-pin offers, meeting tab grouping and idle close, and meeting alert placement and actions. |
| Little Solara window and overlay routing in Swift | ✅ Swift owns bar actions, overlays, creation, link routing and window lifetime in both layouts. |
| Chromium engine update to 158 | ✅ Chromium 158.0.8127.88 and Helium 0.22.4 landed (27257df27). The stable release gate is pending. |
| Closing the last tab of a private window in full screen leaves a black Space | ✅ macOS exits full screen before the window closes (5ffdfb87). |

## 0.4.10: React Native stops holding data

| Item | Status |
|---|---|
| Page hosting closeout: compatibility page events, compatibility Peek, tab sleep and reveal page handles, window close and the final readers (closeout slices 8 to 11) | moved from 0.4.9 (early cut, owner 2026-11-28); plan: closeout plan on the Hill Studio (lead7/pages-closeout-plan.md) |
| Library History and Clear Browsing Data in Swift, on a bounded engine history search, with download replay after relaunch | moved from 0.4.9 (early cut, owner 2026-11-28); needs an engine pass |
| Settings slice 12: sync and profile-theme acknowledgement in Swift | moved from 0.4.9 (early cut, owner 2026-11-28); goes with the sync engine row |
| The sync engine in Swift | moved from After the port (rows plan 2026-11-25); acceptance: leaves no JS store-mirror reader (useBrowser, getState, subscribe) in its area (mirror plan 2026-11-23); moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): planned |
| Legacy migrations in Swift | moved from After the port (rows plan 2026-11-25); moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): planned |
| Bootstrap, shared store adapters and app services in Swift; the JS replica and root glue retire after their last consumers | acceptance: leaves no JS store-mirror reader (useBrowser, getState, subscribe) in its area; planned (rows plan 2026-11-25: 77 reader call sites, L, 6 slices; after the 0.4.9 rows) |
| The JavaScript mirror of the store is gone | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): planned |

## 0.4.11: React Native off by default

| Item | Status |
|---|---|
| The app starts without React Native; React Native stays bundled as a fallback, switched off | moved from After the port (rows plan 2026-11-25); acceptance: leaves no JS store-mirror reader (useBrowser, getState, subscribe) in its area (mirror plan 2026-11-23); moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): planned |

## After the port (unscheduled until React Native is off)

| Item | Status |
|---|---|
| Sync carries all history (owner 2026-11-22): a durable deletion ledger captured at the history backend's expirer, tombstone-only removal, a safe backfill and a 5,000-URL synced cap (owner 2026-11-23) | planned: plan v4 in review |
| ⌘T settles faster: 0.4.7's tab-actions gate has ⌘T at 145 ms vs 0.4.6's 102 (p90 185 vs 119; 134 renders vs 110), the cost of drawing the New Tab page in the + New Tab row; the selection itself shows sooner (25 vs 31 ms). Owner accepted it for 0.4.7 (2026-11-23) | planned |
| The native window layout is the default again: tab switch, new tab and new window within 15% of 0.3.5 (0.4.0's candidate: 48 vs 40 ms, 143 vs 95 ms, 162 vs 102 ms), then the right sidebar ships with it | acceptance: leaves no JS store-mirror reader (useBrowser, getState, subscribe) in its area (mirror plan 2026-11-23); moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): moved from 0.4.4: moved from 0.4.2 (owner 2026-11-16): after a62efaf5, layout on is switch 61 vs 40.5 ms, new tab 128 vs 95, new window 138 vs 105 against 0.3.5; also chase the default layout's new window, 148 vs 95 ms |
| 0.4.0's perf follow-ups: new window on screen 135 vs 97 ms, page-load and profile-swipe JS stalls (+57%, +18%), and the sheet-host harness's busy-dismiss failure (docs/perf/0.3.5-to-0.4.0.md) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): moved from 0.4.4: in progress: native layout fixes landed (a62efaf5); default-path new window +55% vs 0.3.5 open; new window (default layout): page-created engine report reveals the window without waiting on pane roots, 161 -> 111 ms vs main, 124 vs 0.3.5 104 (landed) |
| From 0.4.4's gate: JS synchronous typing 0.085 -> 0.122 ms and native session main-thread stall 2178 -> 3050 ms (n=2, contention during the run); rerun quiet with n>=5 and attribute (docs/perf/0.4.3-to-0.4.4.md) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): planned |
| Try a gliding selection (owner 2026-11-18): the selected tab's glass slides from row to row instead of jumping; recordings for the owner to judge before it lands; Reduce Motion keeps the jump | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (early cut, owner 2026-11-19): planned |
| A store that never opens shows a native window instead of an empty browser window (S7b), then the TypeScript fallback for it goes (S7c): Quit, Open in Safe Mode, Show Data Folder and Report a Bug, without React Native | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (S7a landed there): S7b landed f7ab7697: a store that can't open its data shows a native window (Quit, Open in Safe Mode, Show Data Folder, Report a Bug with paths scrubbed) instead of starting React Native; no early window and no extensions on such a launch; it counts as a failed launch, so two in a row open in safe mode; Open in Safe Mode relaunches the same bundle once with a one-time token. Left for a person: the window by eye, light and dark. Next: S7c deletes the TypeScript fallback and refuseToSave's app path; S7c-2 landed bb7feba4: sidebar and strip actions Swift can't take are refused and logged, not sent to JS (a pinned calendar tab's menu stays in JS for its Calendar submenu); next: refuseToSave's app path; S7c-3: relaunch behaviours checked through the native writer (a7dd017f); a missing or unopened native store saves nothing and the TypeScript persistence arm is deleted (cf98128d); S7c-3 done: leftovers pruned and docs updated (fc414e31) |
| Split View: double-click a divider to even the panes; an accent ring marks the focused pane; the resize cursor covers the whole divider (seen in Ardia, 2026-11) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| Everyday tab actions from the command line: `solara open URL [--window] [--profile] [--background]`, `solara tab activate/close/reload/duplicate/mute/sleep`, close duplicates, sleep tabs idle for a while; never brings Solara forward unless asked (owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: partly landed in 0.4.3 (open URL); tab actions by ID wait for an app-side ID map and sleep state |
| Profiles agents can't reach: a per-profile setting that keeps the `solara` command and MCP out of a profile, enforced by the app on the control connection, not by the command; new profiles allow agents by default; the command's history and pins reads move into the app so the setting covers them; listings hide blocked profiles' names and say only how many are closed to agents (owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: design settled; build next |
| One Agents pane in Settings (Swift) for both the MCP server and the `solara` command: the master switch, per-profile access, and per app read-only or "can act"; "Add" for each agent app found (Claude Desktop through its own extension install, Claude Code, Codex and ChatGPT desktop through their shared config, Cursor and VS Code through their install links, the rest by copy or a reviewed file edit); every edit shows its lines first, keeps a backup, leaves other servers alone and has Remove; says when an app needs a restart. The MCP entry runs the command inside Solara.app, so nothing else is installed. ChatGPT on the web isn't offered: it needs a public endpoint (owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| The terminal command stays a separate, explicit choice: per coding agent "also let it use `solara` in the terminal (full control)", off by default, installing the command and its skill; plus the existing install for people. The app enforces scope: the MCP gets a read-only key unless actions are allowed, the command a full key, and the control connection refuses anything outside a key's scope or profiles (owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| Revamp the `solara` command (apps/cli, docs/cli.md): scope set with the owner 2026-11-18 (docs/cli.md › The revamp: one command table shared with MCP, actions on for the owner, settings and shortcuts as files, owner-placed event hooks, exec behind a toggle, window/profile/bookmark/download/config/pipe commands); its connection to the app is built in Swift (settings and keybindings from files, a local control socket, event hooks), not on the JavaScript side (moved from 0.3.0, owner 2026-11-04: after the port; moved up with the agents work, owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| Revamp the Raycast extension (extras/raycast-solara) against the revamped CLI (moved from 0.3.0, owner 2026-11-04: after the port; moved up with the agents work, owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| Publish the extension on the Raycast Store: meet its review guidelines and submit to raycast/extensions (a public PR in another project, so it needs the owner's OK at submission) (moved from 0.3.0, owner 2026-11-04: after the port; moved up with the agents work, owner 2026-11-14) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): moved from 0.4.4: planned |
| Air Traffic Control: links from other apps go to a chosen profile or tab group by URL pattern (Arc's; seen in Ardia, 2026-11) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): planned |
| Interface size: one setting scales Solara's own interface, not web pages (seen in Ardia, 2026-11) | moved from 0.4.7 (early cut, owner 2026-11-23): moved from 0.4.6 (early cut, owner 2026-11-21): moved from 0.4.5 (owner 2026-11-18): planned |

## 0.5.0: all native, and windows that sync

Done when a full release cycle (0.4.6 to 0.5.0) passes with the React Native fallback never needed, and window sync
works between two Macs (owner 2026-11-14: window sync joins 0.5.0; the full-cycle bar stays).

| Item | Status |
|---|---|
| The React Native fallback was never needed through 0.4.6's cycle: no fallback launch in testing or on the owner's Macs | planned |
| Sync with several windows when tabs aren't shared between windows (`shareTabsAcrossWindows` off): today it isn't clear which window a profile publishes, and it feels like data is lost. Design agreed with the owner 2026-11-14: (1) a primary window per profile: one shared tab list both Macs edit (two writers), marked in the sidebar, with Window › Make This the Primary Window; closing it never deletes its tabs. (2) Every other window becomes a synced window object, offered on other Macs and never opened by itself, listed only for the profile the window shows, never other profiles' names ("From MacBook Air › Research, 12 tabs" while in Work); the user opens a single window, or all of the profile's windows at once, as tab groups in the primary window (default) or as windows; once open on both Macs both edit it. Opened as a group inside the primary window, it stays its own object placed there on this Mac only: the primary's shared list doesn't carry it, so other Macs' primary windows don't change; dragging a tab out of the group into the primary's own tabs moves it into the shared list. A deliberate "Move into Primary" folds the whole window into the shared primary as a group on every Mac and closes its separate window wherever it was open (owner chose this split 2026-11-14). Window names (no AI): the user's name wins; else a group holding most of the window's tabs; else a site with at least 40% of them (Tidy's site naming); else the two most common sites; an empty or New Tab-only window has no name and isn't offered; duplicates get a number; the automatic name follows the tabs until the user renames it or it's opened on another Mac, then it freezes; shown in the list, the window title and the linked group. The list (Swift): a favicon strip (first five or six, then +N), tab count and last used time per window; a hover card listing its tabs grouped as in the window, the active one marked, the first 15 or so then "and N more"; a disclosure arrow to expand the tabs inline and open a single tab; search over window names and tab titles and URLs; no page thumbnails. (3) Closing asks "this Mac only" (default) or "everywhere"; unopened objects stay listed 30 days. Merge: per-tab records, close beats a concurrent navigation (only Reopen brings a tab back), moves between lists are a container change, fractional order as pins; older versions must ignore the new records. New windows are offered by default, "Don't sync this window" for scratch windows; opened objects carry a link icon (owner 2026-11-14; Build order: primary window first (fixes most of the confusion), then window objects, then close-here/everywhere and the 30-day list. Ardia (upstream, checked 2026-11-14) has today's model and hasn't touched it; Arc syncs Today tabs across windows and machines (Arc 1.5 reverted a per-window attempt); Dia added unpinned-tab sync across devices in 2026. Today pins sync per profile from the frontmost window; open tabs only as "Your Devices" (`tabs:<device>`)) | design settled |

## 1.0.0: all Swift

React Native and Expo are gone: the app is Swift on SolaraCore, with no JS runtime, no Hermes, no Metro and no
Expo modules.

| Item | Status |
|---|---|
| Remove Expo, react-native-macos, Hermes and Metro; the Xcode project builds without Pods for JS | planned |
| Move the repo from pnpm to Bun where JS tooling remains | planned |
| Perf: the speed comparison against the previous stable, deferred since 0.1.0 | planned |

## 1.1.0: a VPN per profile, and Safari extensions in WebKit mode

| Item | Status |
|---|---|
| Attach a WireGuard configuration to a profile (import a .conf or paste one; the private key lives in the Keychain, never in sync) | planned |
| A WireGuard tunnel inside Solara, in userspace with no system VPN or admin prompt (wireguard-go or boringtun), one per configuration, exposing a local proxy only Solara can reach | planned |
| Route all of the profile's traffic through it: Chromium's per-profile proxy (pages, extensions, downloads, service workers) and WebKit's per-data-store proxy; Solara's own requests for that profile go through it too | planned |
| No leaks: DNS resolves through the tunnel, WebRTC is forced through the proxy, HTTP/3 falls back to TCP, and a tunnel that drops stops the profile's traffic rather than letting it out; leak tests for DNS, WebRTC and the visible IP | planned |
| A connected / connecting / failed indicator in the profile's sidebar | planned |
| Safari web extensions in WebKit mode, for password managers first (owner, 2026-11-11: 1Password is the motivation). Prototype first, 1 to 2 weeks: load a Safari web extension from an installed app's `.appex` with WebKit's `WKWebExtensionController` (macOS 15.4 and later) into WebKit-mode tabs, and find out whether native messaging reaches the extension's own handler so 1Password and Bitwarden can talk to their apps; that answer decides the rest | planned |
| If the prototype works: Solara's tabs and windows exposed through `WKWebExtensionTab` / `WKWebExtensionWindow`, native toolbar buttons, popups and permission prompts (SolaraKit, like the 0.3.0 popup frame), an extensions list per profile, and discovery of installed apps that carry Safari extensions. Limits: WebKit tabs only (Chromium tabs keep Chrome extensions), Safari's API subset, and apps that only expect Safari | planned |
| New Tab image backgrounds in Personalize (owner 2026-11-17, low priority): pick any of the macOS wallpapers or a custom image of your own; a dim/blur control so the Liquid Glass bar and text stay legible, optionally a different image for light and dark; custom images sync as files with the theme, nothing fetched from the web | planned |

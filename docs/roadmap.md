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
| Library, downloads and internal page behavior in Swift (bookmarks, history, downloads, favicons, internal URLs) | Swift owns Library tab and URL routing, Bookmarks and Downloads actions and views, native pane hosting and favicon lookup. History and Clear Browsing Data move to Swift in 0.4.10 with bounded engine history search. Download replay remains in 0.4.10. |
| Page hosting, tab lifecycle and Peek behavior in Swift | Swift owns compatibility drops and navigation following, pooled Peek, tab sleep safeguards and manual discard, drag previews, split toolbars, compatibility page mounts and page handoffs. Closeout slices 8–11 move to 0.4.10 with compatibility page events, compatibility Peek, tab sleep and reveal page handles, window close and the final readers. |
| Sidebar, top strip and window layout behavior in Swift | Swift owns sidebar rows and preferences, profile paging and the top strip, sidebar menus and transient UI, split commands and drops, and window lifecycle and guest mount projections. The remaining layout 0 compatibility readers move to 0.4.10 with the page hosting closeout. |
| New Tab, themes and notices behavior in Swift | ✅ Swift owns theme edits and scopes, Personalize, the New Tab hero and both notices. |
| Live Folders and meeting flows in Swift | ✅ Swift owns Live Folder startup, refresh, cleanup and sidebar actions, plus calendar-pin offers, meeting tab grouping and idle close, and meeting alert placement and actions. |
| Little Solara window and overlay routing in Swift | ✅ Swift owns bar actions, overlays, creation, link routing and window lifetime in both layouts. |
| Chromium engine update to 158 | ✅ Chromium 158.0.8127.88 and Helium 0.22.4 landed (27257df27). The stable release gate is pending. |
| Closing the last tab of a private window in full screen leaves a black Space | ✅ macOS exits full screen before the window closes (5ffdfb87). |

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

## 0.5.3: reliability, and speed on a real Mac

The old 0.5.3 and 0.5.4, merged on 2026-12-27 (owner). Reproduce each reliability item on the current build before
fixing it.

| Item | Status |
| --- | --- |
| Sync: pins at the same address keep their own keys, and an older view never restores a pin moved to another profile | 0.5.3-nightly.1, reviewed before and after. A Mac on 0.5.2 or older can still remove a twin until it is updated |
| Sync: pairing and local edits stay bound to the verified sync folder when that folder is replaced | 0.5.3-nightly.2, reviewed before and after: sync pauses when its folder is swapped. A copy with the same marker and data still passes |
| An extension closing a window still asks before leaving unsaved work in another profile's tab | 2026-12-27: no longer happens, 20 of 20 closes asked. Found on the way and fixed in 0.5.3-nightly.1: Cancel dropped an empty New Tab |
| Deleting a profile removes its Touch ID passkeys from the Mac's keychain | ✅ already in 0.4.9, unloaded profiles and resetting Default included. Left: see a real passkey go on a Mac with Touch ID |
| The app refuses an update feed that isn't signed as a whole | 0.5.3-nightly.2: recovery with the same key rehearsed, and the key has a checked backup |
| Settings says when a synced login can't be updated because its saved copies disagree | 0.5.3-nightly.2, with a new engine. Seen in two paired test copies with made-up logins |
| GitHub issue #3: clicks land where the pointer is, and the window has a place to drag it by when the address bar is in the sidebar | 0.5.3-nightly.1: clicks while the toolbar, sidebar or sharing bar moves landed 10 to 41 px off, now on target. 0.5.3-nightly.2: the thin margin above and beside the page drags the window (owner chose it 2026-12-27) |
| WebKit Picture in Picture survives an ad break, and its button never sticks (owner 2026-12-27, HBO Max) | 0.5.3-nightly.2: proven with made-up ad breaks. Left: a real streaming site |
| A video pops out even when its site asks browsers not to offer Picture in Picture, as Netflix does (owner 2026-12-29) | 0.5.3-nightly.6: proven with local videos in both engines, ad breaks included. Left: Netflix itself |
| A Picture in Picture window you opened yourself stays open when you go back to its tab, until you close it or click Back to Tab; one that opened by itself still closes (owner 2026-12-29) | 0.5.3-nightly.6 |
| Profile swipe stays smooth, during the swipe and after the fingers lift, even while the next profile's page loads (owner's #1 sidebar complaint, 2026-12-28) | 0.5.3-nightly.3: with the sidebar, the slowest 5% of swipes went from 167 to 34 ms between letting go and moving, and from 138 to 39 ms with tabs along the top. 2026-12-29: recorded on screen, a switch by keyboard or menu with tabs along the top starts no later than before beyond the spread of the runs, so the drafted fix was dropped. Left: feel on a trackpad and a 120 Hz screen |
| A call's mini player shows call buttons, not a video's (owner 2026-12-29, Google Meet) | 0.5.3-nightly.4: microphone, camera, leave and speaker, proven with a made-up call. Left: a real Meet |
| A call pops out when another tab or profile covers it, not only for a New Tab (owner 2026-12-29, Google Meet) | 0.5.3-nightly.4: the call's page now counts as hidden, proven with a made-up call. Left: a real Meet, and its hint to turn on automatic Picture in Picture |
| Picture in Picture opens when you switch to another desktop or a full-screen app, from a window or from full screen, and closes when you come back (owner 2026-12-30) | 0.5.3-nightly.5: reproduced on nightly 4 and fixed with real desktops on the test VM (macOS 26), for videos and calls. Left: the owner's Mac on 27.2. A video covered by another window on the same desktop comes later, once the owner has lived with this |
| Picture in Picture sits over an app that was already in full screen (owner 2026-12-30) | 0.5.3-nightly.5: reproduced on nightly 4 and fixed on the test VM. Left: the owner's Mac on 27.2 |
| A video in a WebKit tab pops out on its own when you switch tabs or profiles, like one in a Chromium tab (owner 2026-12-30, HBO Max) | 0.5.3-nightly.5: proven with a made-up video. Left: HBO Max |
| The profile swipe ticks on the trackpad again, a quarter of the way across, quick flicks included (owner 2026-12-29) | 0.5.3-nightly.5. Left: feel on a trackpad |
| The profile name never sits under the window buttons (owner 2026-12-29, after a restart) | 0.5.3-nightly.4 fixes one cause, a switch to full screen that never finishes. Not yet known to be what the owner saw |
| First launch after an update: run the helper programs of the waiting update too, not only the main one, so macOS has checked them all before the real launch (seen in Cra, owner 2026-12-28) | written, to be tested with a real signed update. A fresh copy took 3.7 s on the owner's Mac |
| First page without waiting for the ad blocker's extension (seen in Cra, owner 2026-12-28) | ❌ studied 2026-12-28, no safe way found: the first request can itself be a tracker, or need an address cleaned or redirected, so sending it early leaks. Cra's instant part doesn't check the page's own request at all. Next: measure on a real Mac how much of the wait is left once the filters and listeners are ready |
| Check Cra's fixed bugs against Solara, reproduce the ones we share and fix them (owner 2026-12-28) | in progress: 23 candidates from reading, seven tested first. 0.5.3-nightly.3 fixes five: extension pop-ups, Peek sign-in, the keyboard after a password field, a sleeping tab's alert, a mouse event without a position. 0.5.3-nightly.5 fixes four in the engine: a page shown in a split unloaded by an extension, another app's shortcut reaching Solara's, a crash on quitting while a page saves, and Picture in Picture stuck after a page's video session ends. Restored tabs that show an old copy are confirmed, fix drafted. Accents in a password field need a check by hand |
| A spare page made ahead for each profile, taken by the next tab that needs a new page: a restored tab's first visit, a link opened in a tab, a new site (seen in Cra, owner 2026-12-29) | planned, first of the three. Hidden from extensions, history and `solara tabs` until a tab takes it; kept only if it is measurably faster, with its memory cost per profile reported |
| Hidden tabs give their graphics memory back soon after a switch, and more of it while Solara is hidden (seen in Cra, owner 2026-12-29) | planned. Measure the graphics process at 20 tabs first; no blank frame when a tab comes back |
| Power while a video plays: find out whether macOS redraws a blur or shadow behind Solara's window with every frame (seen in Cra, owner 2026-12-29) | planned. Measure first, change only what shows a cost |
| Setup has a privacy screen: Standard or Strict ad blocking, and a switch for cookie banners, with the same Standard or Strict choice in Settings › Privacy (seen in Cra, owner 2026-12-31) | planned for 0.5.3-nightly.7. Standard is today's blocking. Measure what Strict costs in memory and page speed first, and what of it works in WebKit tabs |
| Pull past the last profile in the sidebar to make a new one: a ring fills around a +, and letting go opens the New Profile prompt (Arc and Cra have it, owner 2026-12-31) | planned for 0.5.3-nightly.7. The profile swipe must stay as smooth as in 0.5.3-nightly.3 |
| Hiding and showing the sidebar is a longer, softer slide with no overshoot, and a late frame never makes it jump (seen in Cra, owner 2026-12-31) | 0.5.3-nightly.5: 0.26 s, both sides, sidebar and top tabs. Left: feel on a real screen |
| Chromium's security fixes reach Solara within days: the update check names each missing fix and its severity for the Mac, a release stops when a high or critical one is missing, and an urgent one doesn't wait for Helium (owner 2026-12-29) | 0.5.3-nightly.6: checked every four hours and before each signed build |
| A release stops if a macOS hardened-runtime protection or library-loading rule is loosened by mistake (owner 2026-12-29) | 0.5.3-nightly.6: every program in the signed app is checked before it ships |
| Measure on a real Mac: launch, power (`solara power`) and blank frames when switching tabs | moved from 0.5.2 (owner 2026-12-26): 2026-12-27, 0.5.3-nightly.1 on the owner's Mac with the screen locked, so page times are estimates: first page about 0.8 s with one tab and 1.4 with 200 (2026-12-28: that 1.4 includes the one-time import of old history and bookmarks files, which only the first launch after an update from a version before the Swift stores does; on the test VM 200 tabs cost about 185 ms more than one once imported, and moving the import after the first paint saved 0.3 s on that one launch only, so it was not taken; the sidebar builds only its visible rows, about 75 ms of the difference, and drawing its badges later saved 18 to 22 ms, inside the noise, so it was dropped too), tab switch 34 ms until the page is active, 830 MB with 20 tabs, about 1% CPU idle, no worse than 0.5.2. A fresh copy's first launch took 3.7 s, not yet checked with a notarized one. Left: painted frames, blank frames and power, which need an unlocked screen |
| Speed and memory across the board (owner 2026-12-21): faster and smaller than every earlier release on every metric, or a proven reason why not. Pass 1 finds the causes (one-tab memory +110 MiB, first page +0.86 s against 0.0.1, one-tab idle CPU, a leak check over 100 cycles, Chrome for Testing as the floor); pass 2 fixes them | moved from 0.5.2 (owner 2026-12-26): moved from 0.5.0 (owner 2026-12-22): passes 1 and 2 shipped less launch memory in nightly.19; the rest follows the overnight comparison. Targets (owner 2026-12-23): first page after launch under 600 ms at the most, tab switch under 35 ms. 0.5.1-nightly.6: the calendar check off the main thread brings the first page from 1,013 to 976 ms, and the ad blocker’s start-up drops from 195 to 148 ms; a click in the top strip takes 31 ms with 100 tabs (was 47) and 24 with 20 (was 29). Those click times hold only for clicks in quick succession: one click after a pause takes 56 ms with 20 tabs and 64 with 100 on the test VM, ⌘1–9 48 and 58, Control-Tab 52 and 60, closing a tab 57 and 73, so the 35 ms target isn’t met. Tried and dropped: letting the first page go before the window (page 40 ms sooner, window 45 later), preloading four ad blocker files (no gain), and skipping the ad blocker’s wait when blocking is off (742 against 1,061 ms, but review found an order that let pages through with blocking on). 0.5.1-nightly.8: a launch without a preview window (login item, hidden, changed light/dark, a split) opens the saved page straight in its own window, 62 to 72 ms sooner on the test VM (page 17 to 26). Also tried and dropped: one display pass, skipping the hidden strip, toolbar passes and tooltip glass at launch, trimming a switch’s layout (0.9 to 3 ms), and two ways to prepare Settings without a 200 ms stall (both made Settings open later). Ordinary launches, with the preview window, measured on the test VM: the saved window at 534 to 550 ms, the page at 1,244 to 1,286, 590 to 638 of it waiting for the ad blocker; without the wait still 824 to 844, so the page’s request itself has to start sooner. The preview was skipped when Solara’s theme differed from the Mac’s: fixed in 0.5.1-nightly.8. A tab switch as seen, from mouse-up to the new page’s pixels: about 60 to 89 ms, because the old page stays up a fixed 33 ms after the new one has drawn; without that wait the new page shows by 64. Tried on the test VM and dropped (20 and 100 tabs, 340 switches each for flashes): a one-frame wait (12 to 24 ms sooner at best, not reliably), no wait (24 to 39 ms sooner, but it showed the page’s previous visit), committing the removal at once, and attaching the page during the click. No reliable fix is left on the app side after the click; an engine signal for “on screen” is drafted, unbuilt, and could save at most part of the 33 ms. Next: start the first page’s request sooner; tabs keep switching on release (owner 2026-12-24). 2026-12-25, a second pass at the first page on the test VM with full ad blocking: 1,124 ms with one tab and 1,169 with ten, the window at about 515. Six changes tried and dropped, none better than the noise (spare renderer, earlier attach, combined blocker modules, earlier list worker, built-in script templates, overlapping list checks); removing the preview brings the page 63 ms sooner and the window 214 later. Even a launch with the live window stripped out took 757, so 600 ms isn't reachable there with today's blocker; the lighter uBlock Origin core and a measurement on a real Mac come next |
| Tab switching: let the old page go when the new page’s contents really change on screen, not after a fixed 33 ms (owner 2026-12-24) | moved from 0.5.2 (owner 2026-12-26): 2026-12-26: not shipped. Going by the engine's frame feedback cut a switch by 10 to 13 ms (20 tabs 69 to 56–60, 100 tabs 81–84 to 70–74, click to correct pixels in captured frames on the test VM) but the feedback can come before the pixels, and blank frames stayed: 11 of 1,597 captured frames, against 9 with today's fixed wait. Next: check on a real display whether today's wait shows blanks too, and cover the 250 ms limit, after which a stalled page can show its previous visit |
| Little Solara: a link clicked in a full-screen app opens over that app, not on another desktop (owner 2026-12-24) | moved from 0.5.2 (owner 2026-12-26): to check on the owner's Mac (the test VM hides windows and has no second desktop), then fix if it switches |
| Publish the extension on the Raycast Store: meet its review guidelines and submit to raycast/extensions (a public PR in another project, so it needs the owner's OK at submission) (moved from 0.3.0, owner 2026-11-04: after the port; moved up with the agents work, owner 2026-11-14) | moved from 0.5.2 (owner 2026-12-26): moved from 0.5.0 (owner 2026-12-22) |
| The WebKit case of the mute and drag test | left over from 0.5.2: WebKit graphics keep failing in the test VM, so it needs a real Mac |

## 0.5.4: everyday features, and a WireGuard or Tailscale connection per profile

The old 0.5.5, with file upload for agents, merged on 2026-12-27 (owner). WireGuard comes first in the nightlies, then
Tailscale; if they aren't solid when the rest is ready, they move to 0.5.5.

| Item | Status |
| --- | --- |
| Links from other apps open in a chosen profile or tab group by address (Air Traffic Control) | planned |
| Interface size: one setting scales Solara's own interface, not web pages | planned |
| Split View: double-click a divider to even the panes; the active pane is marked | planned |
| Settings: short plain explanations, and site search shortcuts that are easy to find | planned |
| Settings: Export… and Import… buttons for a settings file, with settings, shortcuts and profile themes in the format `~/.config/solara` already reads; importing shows what will change first (Cra has the buttons, owner 2026-12-31) | planned |
| Sync through CloudKit, beside iCloud Drive and a folder of your own, with the same end-to-end encryption; works with iCloud Drive off, and the iPhone app can use it (owner 2026-12-31) | design under way, reviewed before and after. Off by default at first; becoming the default for new setups is decided once it has proven itself on the owner's Macs |
| Importing from Chrome installs its Web Store extensions instead of only listing them | planned |
| File upload for agents, with its own access decision (owner 2026-12-24) | moved from 0.5.2 (owner 2026-12-26): planned |
| Agent access is tied to the app the owner approved, checked by its signature (owner 2026-12-29) | planned, with an independent review before and after |
| A stop button, with a shortcut, while an agent is using a tab: it ends that agent's session at once (owner 2026-12-29) | planned |
| Known phishing pages are blocked with uBlock Origin's own list, nothing about browsing sent anywhere (owner 2026-12-29) | planned. Measure memory, page speed and false alarms before turning it on for everyone |
| Attach a WireGuard configuration to a profile (import a .conf or paste one; the private key lives in the Keychain, never in sync) | moved from 1.1.0 (owner 2026-12-26): planned |
| A WireGuard tunnel inside Solara, in userspace with no system VPN or admin prompt (wireguard-go or boringtun), one per configuration, exposing a local proxy only Solara can reach | moved from 1.1.0 (owner 2026-12-26): planned |
| Route all of the profile's traffic through it: Chromium's per-profile proxy (pages, extensions, downloads, service workers) and WebKit's per-data-store proxy; Solara's own requests for that profile go through it too | moved from 1.1.0 (owner 2026-12-26): planned |
| No leaks: DNS resolves through the tunnel, WebRTC is forced through the proxy, HTTP/3 falls back to TCP, and a tunnel that drops stops the profile's traffic rather than letting it out; leak tests for DNS, WebRTC and the visible IP | moved from 1.1.0 (owner 2026-12-26): planned |
| A connected / connecting / failed indicator in the profile's sidebar | moved from 1.1.0 (owner 2026-12-26): planned |
| Tailscale per profile: sign in from a profile to reach its tailnet, with an optional exit node for all its traffic, on the same per-profile routing and leak tests as WireGuard | added by the owner 2026-12-26: planned; prototype first to measure app size, memory and power |

## Solara for iPhone

Its own project beside the Mac releases, after 0.5.4 (owner 2026-12-31). It starts from a one-time copy of Cra's iPhone
app (MIT, credit kept in NOTICE), which Solara then owns. No AI features, no account, no telemetry.

| Item | Status |
| --- | --- |
| Study: what of Cra's iPhone app and its shared library comes over, how the phone joins Solara's encrypted sync, what may be shipped, and what a first version holds | under way |
| First version | after the study |

## 1.0.0: all Swift

React Native and Expo are gone: the app is Swift on SolaraCore, with no JS runtime, no Hermes, no Metro and no
Expo modules.

| Item | Status |
|---|---|
| Perf: the speed comparison against the previous stable, deferred since 0.1.0 | planned |

## 1.1.0: Safari extensions in WebKit mode

| Item | Status |
|---|---|
| Safari web extensions in WebKit mode, for password managers first (owner, 2026-11-11: 1Password is the motivation). Prototype first, 1 to 2 weeks: load a Safari web extension from an installed app's `.appex` with WebKit's `WKWebExtensionController` (macOS 15.4 and later) into WebKit-mode tabs, and find out whether native messaging reaches the extension's own handler so 1Password and Bitwarden can talk to their apps; that answer decides the rest | planned |
| If the prototype works: Solara's tabs and windows exposed through `WKWebExtensionTab` / `WKWebExtensionWindow`, native toolbar buttons, popups and permission prompts (SolaraKit, like the 0.3.0 popup frame), an extensions list per profile, and discovery of installed apps that carry Safari extensions. Limits: WebKit tabs only (Chromium tabs keep Chrome extensions), Safari's API subset, and apps that only expect Safari | planned |
| New Tab image backgrounds in Personalize (owner 2026-11-17, low priority): pick any of the macOS wallpapers or a custom image of your own; a dim/blur control so the Liquid Glass bar and text stay legible, optionally a different image for light and dark; custom images sync as files with the theme, nothing fetched from the web | planned |

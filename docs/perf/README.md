# Performance benchmarks

How to measure Solara and gate a release on it. Every script prints its flags with `--help`, and its header
documents the same flags, so you don't need to read the rest of a script to run it. Results from past
comparisons: [0.2.19 → 0.2.20](0.2.19-to-0.2.20.md), [0.2.22 → 0.2.23](0.2.22-to-0.2.23.md), [0.2.23 → 0.2.24](0.2.23-to-0.2.24.md), [0.2.24 → 0.2.25](0.2.24-to-0.2.25.md), [0.2.25 → 0.2.26](0.2.25-to-0.2.26.md), [0.2.26 → 0.2.27](0.2.26-to-0.2.27.md). The React Native-off comparison starts with [0.5.0 native tooling](0.5.0-native-tooling.md).

## Files

All of them are in `apps/browser/scripts/perf/`.

| File | Bench | What it is |
|---|---|---|
| `native-bench.mjs` | native | Launch, idle CPU and wakeups, memory, tab and window latency, throttling, on a Release app in hidden instances. Its header maps every section and output row to the function that measures it. |
| `../bookmarks-scale-bench.mjs` | bookmarks | Fixture HTML import (2,500), an Always bar (300), overflow menu, a 3,000-item folder and add/rename/move at 5,000 links. Native model/layout observations, main/JS run-loop stalls, footprint and optional process samples. |
| `acperf.swift` | native | Process probes (rusage, phys_footprint, window on screen, quit) and `postkeys` (real key events posted to one pid with `CGEventPostToPid`), built on demand with swiftc. |
| `acmark.m` | native | Injected into the bench's copy of the app: marks when a window's React content commits, and (`AC_BENCH_KEYLOG=1`) every key down the app's event loop sees. |
| `acframes.m`, `frames-phase.mjs`, `frames-phase.test.mjs` | native | The frame rig (`native-bench.mjs --react-native --only frames`, `framecounts`): `acframes.m` is injected like `acmark.m` and records display-link ticks, main- and JS-thread run-loop busy time and layout counters; `frames-phase.mjs` drives the interactions and reads them; the test checks the window arithmetic. Rows: [What the frame rows measure](#what-the-frame-rows-measure). |
| `scroll-frames.mjs` | native | Scroll smoothness on local pages that follow the scroll in script, rAF, canvas, scroll-driven animations, a smooth-scroll library and an inner scroller: real trackpad (phases and momentum, at 120, 90 or 60 events/s), wheel and key scrolls into a hidden instance (`acperf postscroll`, CDP keys), read from Chrome's trace. Rows: compositor draws, main frames, stale draws (a draw with no new main frame since the one before: script-placed content shows the old scroll position), rAF rate and gaps, per app. Its header has the details. |
| `tab-actions.mjs`, `actabs.m` | native | Tab actions from the AppKit event to the last paint, on a session that looks like a real one (60 tabs, 2 profiles, pinned tiles and rows, groups, audible and loading tabs, 2 windows): sidebar click, ⌃Tab, ⌘1–9, ⌘T, ⌘-click, ⌘W, the row's ✕, pin and unpin, ⌃⇧PgDn. Sides (a bundle each, `--side-env` for extra environment) alternate launch by launch. Each action is split into event → store, React's commit, layout, the UI blocks on the main thread and AppKit's display + Core Animation commit, plus the shown page's frame, with React renders and commits per action. `actabs.m` is injected like `acmark.m`: it posts the key, mouse and menu events in-process and times every UI-manager flush to its Core Animation commit. |
| `launch-trace.mjs` | native | Where the engine's start goes, two sides compared: Chrome's startup traces (`native-bench.mjs --only launch --trace-startup <categories>`), milestones from the process's creation (ChromeMain, BrowserMain, each process's first event) and the browser main thread's slices by name. |
| `acsample.c`, `launch-samples.mjs` | native | The stretch the trace doesn't cover (ChromeMain → BrowserMain, ~100 ms): `acsample.c`, injected with `--env DYLD_INSERT_LIBRARIES`, samples the main thread every ~1 ms from before `main`; `launch-samples.mjs` symbolizes the samples against the unstripped framework (`dist/<v>/symbols`) and compares the functions in a window of two sides. How to run: its header. It found 0.2.31's +20 ms: the platform policy loader waiting on `/usr/bin/profiles`. |
| `NativeChannel.swift`, `native-channel.mjs` | native, ratchet | A tool-only dylib and JSON client for the app's native workspace commands. The dylib calls the app's Cocoa scripting implementation from inside its own process. |
| `bench-entry.js`, `bench-channel.js` | React Native fallback | The JS entry of the opt-in bench bundle and the command channel for historical React instrumentation. |
| `js-bench.mjs` | React Native fallback | React commits, renders, store updates and JS tasks per interaction on a production bundle. |
| `bench-app.js` | JS, render | The scenarios js-bench and render-bench run inside the app. **Not** part of native-bench. |
| `seed.mjs` | JS, render | The big profile those runs start from: 200 tabs, 5000 history entries, 1000 bookmarks. |
| `render-bench.mjs` | render | Wasted renders per interaction, using React's profiling build (`js-bench.mjs bundle <dir> --profiling 1`). |
| `census.mjs` | render | Per action of each journey (Cmd-T, keystroke, Cmd-L, tab switch, Enter, page load, hover): components rendered, wasted renders, hooks run, store subscriptions notified, selectors evaluated, native view updates, timers scheduled. Its results and fix list: [render-census.md](render-census.md). |
| `micro-bench.mjs` | Node | Store-side work that grows with a profile (sidebar entries, group names, omnibox) in Node. No app needed. Its `counts` and `instr` cases feed the ratchet. |
| `suggest-instr.mjs`, `suggest-hermes.mjs`, `bar-actions.json` | Node, Hermes | One command-bar keystroke on the seed profile (typing `github.com/net` and `react native perf`: site check, the bar's 46 actions, suggestions). `micro-bench.mjs suggest-keys` prints ops and time per key (`SUGGEST_BEFORE=1` runs the code as it was before the J2 hill-climb: the frozen spec `packages/core/src/suggest.reference.ts`); `suggest-instr.mjs` the instructions retired per round; `suggest-hermes.mjs` the same keys in the app's Hermes (the app's babel transform, the `hermes` CLI from Pods), per key, run under the perflab lock. `packages/core/src/suggest.property.test.ts` and `fuzzy.property.test.ts` hold the live code to the frozen spec on random profiles and typing sequences. |
| `ratchet.mjs`, `ratchet.json` | ratchet | Ceilings on counts that can only go down, and the commands that check, lower and rebuild them. |
| `ratchet-app.js`, `ops.mjs`, `ratchet-proof.mjs` | ratchet | The `launch` scenario the ratchet adds to js-bench, the builtin-call counter micro-bench uses, and the before/after proof that counts track wall-clock. |

The app side of the JS benches is `apps/browser/src/lib/perfProbe.ts`. It only turns on in an isolated instance
whose data folder holds a `perf-probe` file.

The native bench defaults to React Native off in Debug and Release. It ad hoc signs an app copy under an isolated
bundle identifier and injects the benchmark library only into that copy. The library starts with
`SOLARA_NATIVE_BENCH=1`, background mode and a private scratch command directory. It watches that directory for
atomic requests, so idle windows have no command polling. Its Apple events target the app itself on AppKit's main
queue. The channel acknowledges dispatch and the driver verifies the resulting page or workspace state.
The installed app contains no native benchmark transport. The native timing clock starts in process, just before
dispatching the workspace command. Native rows use the Chrome/window milestones and the app's native chrome
commit notification. The JS launch row belongs to the React Native fallback.

The benches use these files in the instance's `SOLARA_DATA_DIR`:

| Files | Used by | Written by |
|---|---|---|
| `native-bench/request.json` → `native-bench/reply.json` | native-bench, ratchet | Native channel with a unique ID and expiry for each request. |
| `bench-cmd.js` → `bench-result.json` | native-bench `--react-native` | bench-channel.js (first line `// <id>`; the result carries the same id) |
| `bench-boot.json` | native-bench | bench-channel.js as it loads (the "JS running" mark) |
| `bench-marks.jsonl` | native-bench | acmark.m (`content`/`committed` epoch ms per window; `keydown`/`made`/`window`/`char` per key with `AC_BENCH_KEYLOG`) |
| `dev-eval.js` → `dev-eval-result.json` | js-bench, render-bench | the dev harness (`src/lib/devHarness.ts`) |
| `bench-perf` | native-bench `newtabkey`, `navigate` | the phase; enables in-memory marks for that local run |
| `perf-probe` | js-bench, render-bench | the seed. Its contents turn on the probe's options: `selectors`, `renders`, `listeners` |

## Gating a release

The previous stable release is the control and the new release candidate is the candidate. The gate passes when every
row is the same or better. Only stable releases are gated, and only against stable: a nightly is never a control, so
the control stays `dist/<previous stable>/export/Solara.app` however many nightlies shipped in between. Dists from
before the rename hold `Solara.app` instead, so the commands below find the control with a glob.

1. **Build the candidate with `scripts/release.sh <v> --rc`.** That gives you `dist/<v>-rc/export/Solara.app`.
   A local Release build is a different app: it's unstripped (about 18 MB against 8.9 MB) and has no secure
   timestamp or notarization ticket, so its launch numbers don't stand for what ships.
2. **Use the apps' default native layout with React Native off.** A native comparison keeps each copy's resources
   and works across the native API versions used by React Native-off builds. For a fallback comparison, use `--react-native`
   and pass version-matched `--bundle` and `--control-bundle` if the two native APIs differ.
3. **Interleave the two apps.** Run both in one native-bench process with `--control`. It alternates which app
   runs first in each round so both see the same machine.
4. **Use a quiet machine.** Before starting, check `ps` for other agents' builds, benches and test instances. When
   the timing is what you're measuring, run one bench at a time.
   - Pick your own `--port`.
   - The native path ad hoc signs both copies. Report that in the comparison. For the React Native fallback,
     `BENCH_SIGN_IDENTITY=-` selects the same signing mode.
   - From js-bench's bench revision 7 on, both benches run their instances offline: they resolve only 127.0.0.1 and
     localhost (`BENCH_ALLOW_NETWORK=1` lifts it), so uBlock Origin keeps its bundled lists. native-bench's
     templates wait for uBO's selfie and turn its list updates off, and both sides start from one template's uBO
     storage; each session records uBO's `allReadyAfter` and `urlhausEntries`. Online, uBO drew its urlhaus list
     from a random mirror (122,620 or 548,835 entries), and the extension process came out 75 or 118 MB with it.
     Numbers from before revision 7 aren't comparable for memory, idle or js-bench startup (which also stopped
     counting the UI gate's wait).
   - Keep the display awake (`caffeinate -d`).
   - If the screen locks or the display sleeps, macOS stops giving windows display-link frames. Pages then paint
     about once a second. native-bench leaves those switches and new tabs out and counts them in the "samples
     left out" row. A nonzero count there means rerun with the screen awake.
   - That count can stay at zero on a locked screen, so native-bench also reads `acperf display` before and after
     each launch, session and windows run. Every row that waits on a page's paint or frame (launch → first page
     painted and → its first frame, tab switch → shown, new tab → first paint and → its page's first frame, new
     window → first paint and → its page's first frame) uses only runs whose display was awake and unlocked both
     times, and says how many runs it left out. With none, they read "pending: the screen was locked …" and gate nothing; rerun them on an
     unlocked screen. Forcing frames with a Chromium switch such as `--disable-gpu-vsync` isn't a substitute: it drops
     the wait for the display, so its numbers aren't the ones users see.
   - The journey rows follow the same rule per journey run: J2 keystroke → its suggestions on screen (a display-link
     frame) and J4's three first contentful paint rows pool only awake, unlocked runs. J2's committed, on screen and
     typeable rows are Core Animation commits, which don't wait on a frame, so they pool every run.
   - Two rows don't wait on a frame and stand on a locked screen: tab switch → visible (the page's visibilitychange)
     and new tab → DOM ready (its DOMContentLoaded). They are informational: they gate no release until an unlocked
     run gives them a baseline.
   - WindowServer captures fail while the screen is locked, but the bench doesn't need any.
   - The instances' windows are on screen, usually in front of everything: when the owner is using the Mac, their
     pointer moving over one wakes that app (hover, cursor updates), whichever version it is. The "idle windows:
     someone used the Mac" rows count the seconds of input during each run's idle windows. Don't call an idle
     regression from runs where they're nonzero. The 0.2.26 gate's idle spikes came in a round the owner was using the
     Mac and didn't come back in 16 more interleaved runs, 8 of them with the owner at work.
5. **Collect enough runs.** Use at least 6 launches and 2 session runs per app. Each session run takes about 5
   minutes with `--idle 60`. The table gives the median with min–max and n.
   - Call a row a regression only when the ranges separate, or when it reproduces in a second interleaved round.
   - Overlapping ranges are noise.
   - Compare runs made with the same `--only`: a sub-phase run settles less than a full session.
6. **Clean up.** Afterwards, run `scripts/agent/unregister-builds` and delete your out dir.

```sh
V=0.2.23 PREV=0.2.22 OUT=<your scratch dir>/gate
scripts/release.sh $V --rc
CAND=dist/$V-rc/export/Solara.app CONTROL=$(ls -d dist/$PREV/export/*.app)
node apps/browser/scripts/perf/native-bench.mjs --out $OUT/nb --port 9478 \
  --app $CAND --label rc --control $CONTROL --control-label $PREV \
  --only launch,session,windows --launch-runs 6 --runs 2
scripts/agent/unregister-builds
```

For a question that the phases don't answer, don't fork native-bench into a probe. Prepare the copies once with
`--only prepare`, then iterate on them:

- `--prepared` reuses the signed copies without rebuilding or re-signing.
- `--only switch`, `newtab`, `memory`, `idle` or `newwindow` runs one part of a session.
- `--only navigate` loads a local URL in the selected tab and reads its DOM, first frame and paint milestones over DevTools.
  Add `--journey-n` for the iteration count. `--react-native --only newtabkey,navigate` runs the historical J2 and
  J4 key-input instrumentation.
- `--env K=V` passes extra environment, such as a trace switch or an extra `DYLD_INSERT_LIBRARIES`.
- `--hold <secs>` keeps each measured instance alive so you can attach `lldb -p`, `heap` or `vmmap`.

If you need a new measurement, add it as a phase and commit it.

### Against 0.2.17 (0.2.28's and 0.2.29's release notes)

`scripts/release-compare-0.2.17.sh <rc app> <out dir>` ran the comparison those notes' "Faster" tables came from, with
`scripts/release-compare-table.mjs` making the table; both are in git history (`git show 2713787d:<path>`).
0.2.17 is CEF-era: it has no native API version check, no field timing and no perf probe or dev harness in a release
bundle, so `--control-bundle` was a bundle built from 0.2.17's own tree with the legacy command channel
(`apps/browser/scripts/perf/legacy-bundle.mjs` and `scripts/perf/legacy/`, in git history: `git show f4c816d5^:<path>`). Comparable rows: launch (to
window with its content, to first page painted), first launch after an install (`--fresh-copy`), tab switch, new tab,
new window, idle CPU and wakeups at 1 and 20 tabs, memory. Not on 0.2.17 (kept in the table as "–"): the J2 and J4 journeys
(`newtabkey`, `navigate`), the frame rig, the js-bench and ratchet counts.

## The ratchet

Wall-clock can't gate a release by itself: the same build moves ±20% between runs on a busy Mac, and a gate that cries
wolf gets ignored. Counts don't move: React commits, renders, store updates, native→JS tasks, timers and document writes
per interaction mostly come out to the digit in every run, and so do the builtin calls of the Node hot paths.
`ratchet.json` holds a ceiling for each count that proved steady; a ceiling is lowered when a change cuts the count and
raised only by hand, with the reason in the commit. Nothing runs in CI, so the check is a command:

```sh
node apps/browser/scripts/perf/ratchet.mjs run            # 90 s: bundle the tree, run the journeys once, count the Node hot paths, check
node apps/browser/scripts/perf/ratchet.mjs run --instr    # the same, plus the instruction counter
node apps/browser/scripts/perf/ratchet.mjs run --own --app dist/<v>-rc/export/Solara.app   # a release candidate at its native default
node apps/browser/scripts/perf/ratchet.mjs check <report.json>          # a js-bench report you already have (several runs: the median run)
node apps/browser/scripts/perf/ratchet.mjs lower <report.json>          # lock in the counts a change cut; prints the diff
node apps/browser/scripts/perf/ratchet.mjs baseline       # rebuild ratchet.json (8 runs of each session, about 13 minutes, a quiet machine)
node apps/browser/scripts/perf/ratchet.mjs baseline --measure-only   # the runs only; then `init <the two reports> --adopt` merges them without raising a ceiling
```

`run` takes about 85 s (6 s of it bundling the tree, 15 s the Node counts, the rest one launch and the nine scenarios of
one hidden instance), and about 170 s when a count is over and the scenarios run a second time. It exits 1 and prints a
table of the counts over their ceiling. A count over in the first run gets one more run, and only a count over in both fails: a real regression is in both, a pointer moving over the hidden window or the window
deactivating mid-scenario is in one. A report of several runs is judged by its median run.

Run the ratchet over ssh, not from a desktop session. On 2026-11-20 a run of media45's Release build (06eadb78 plus
rows-shown) from a Rex tab in the Hill Studio's desktop session, with its display at 2x, came out 24 counts over its
ceilings, among them scroll `module:onSettingsCall` 120 → 202 and `setImmediate:anonymous` 602 → 848, and close
commits 218 → 251, yet nothing in that code adds a call. Three runs over ssh on 2026-11-21 put the same app at the
control's counts:

| run (js-bench, the ratchet's nine scenarios) | load | scroll onSettingsCall | scroll setImmediate | close commits |
|---|---|---|---|---|
| 0.4.5 control, bundle counting Settings calls by name | 72 → 68 | 120 | 602 | 211 |
| media45's app, the same bundle, right after | 68 → 115 | 120 | 602 | 213 |
| media45's app, its own bundle | 3.5 → 1.8 | 120 | 602 | 214 |

A desktop session at 2x delivers more scroll events and frames per scenario than an ssh-launched hidden instance, so
those counts follow the session rather than the code; a run under load alone does not move them.

### What is steady

The scenarios run in a fixed order (`ratchet.mjs` header says why): `startup`, `launch` (all the launch's work, read
once it has stopped), `idle`, `typing`, `switchTabs`, `scroll`, `hover`, `pageLoad`, `openClose`, with
`--options '{"seconds":5}'`, followed by a second launch from a one-tab session (`js-bench.mjs --seed small`, counts
prefixed `small.`). `launch.firstCommitMounts` (and `small.launch.firstCommitMounts`) is what the launch's first React
commit mounted (`acPerf.firstCommitMounts`): the first frame waits for all of it. The census behind `ratchet.json` is 8 launches of 0.2.27's Release app with the tree's
bundle.

The table below records the historical React-sidebar baseline, not expected native-sidebar counts.

Group totals per scenario over the 16 baseline runs (two batches of 8): a bare number repeated in every run is gated
exact, `a–b~` moved and is gated as noisy (ceiling: the largest plus 10%), `a–b x` moved too much to gate. Each
scenario also has named exact counts (one component's renders, one store key, one task): 471 exact counts in all, 54
noisy totals, 15 Node counts and the instruction count.

| Journey / scenario | commits | renders | hostUpdates | storeUpdates | mounts | listenerCalls | tasks | timers | writes |
|---|---|---|---|---|---|---|---|---|---|
| J1 launch (all of it) | 37–60~ | 654–970~ | 340–516~ | 23–77~ | 5594–5684~ | 470–1942~ | 235–500~ | 394–593~ | 9–15~ |
| idle, 5 s | 0 | 0 | 0 | 0 | 0 | 0 | 25–28~ | 12–18~ | 0 |
| J2 typing, 30 keys | 122–150~ | 1825–2756 x | 1203–1789 x | 19–20~ | 106–187 x | 56 | 113–171 x | 177–198~ | 0 |
| J3 switchTabs, 12 | 24–36 x | 676–850~ | 336–430~ | 25–26~ | 1001–1041~ | 950 | 325–355~ | 575–591~ | 2–3 x |
| scroll | 0–142 x | 0–2116 x | 0–1208 x | 0–12 x | 0–469 x | 0–342 x | 364–651 x | 250–306~ | 0 |
| hover, 24 rows | 25 | 672 | 384 | 1 | 168 | 0 | 36–39~ | 55–64~ | 0 |
| J4 pageLoad, 3 loads | 46–58~ | 2172–2281~ | 1201–1253~ | 84–116~ | 33 | 2430–3380~ | 853–980~ | 1760–2058~ | 5–8~ |
| J2 openClose, 20 tabs open | 67–107~ | 1454–2366~ | 771–1282~ | 98–273 x | 2254–2306~ | 2122–7289 x | 894–1119~ | 1211–1460~ | 4 |
| J2 openClose, 20 tabs close | 43–80 x | 1114–1789~ | 580–958~ | 56–138 x | 1526–1636~ | 1335–3694 x | 687–819~ | 1154–1286~ | 4–5~ |

What repeats: everything `hover` does, the idle app's zeros (no commit, render, store update or write in 5 s), `typing`'s
56 store-listener calls, `switchTabs`' 950, `pageLoad`'s 33 mounts, `openClose`'s 4 writes, and 471 named counts (which
component renders how often, which store key changes, which task runs). What doesn't: anything that follows a page's
load progress (the launch's restore, `pageLoad`, `openClose`: a page reports progress at its own pace), and the
outliers that a stray window event makes in single runs (`scroll` had 3 runs of 16 with work in them, `typing` 4 with
extra commits). `switchTabs` commits, renders, hostUpdates and storeUpdates were identical in all 8 runs of two earlier
censuses on a calmer machine, and `typing` commits were 122 in 7 of 8; one run in 16 of the baselines above broke each,
which is why they are noisy here. The baselines were taken with the machine loaded (agents building: load average about
300), so they are the worst case; `ratchet.mjs baseline` on a quiet machine would move some of these `~` and `x` counts
to exact.

Re-based on `dcd3ce1f` (8 launches of each session, the machine quiet at the start: load average 4): the render cuts of
the sprint's first day came in as lower ceilings (`init --adopt` never raises one). The big ones: `pageLoad` renders
2172–2281 → 1182–1198, hostUpdates 1201–1253 → 644–648, listenerCalls 3380 → 2532; `typing` renders 1825–2756 → 1225–1321 and
hostUpdates 1203–1789 → 783–839, with commits steady at 122; `switchTabs` renders 676–850 → 676–697. The first commit of a
launch mounts 1150 components on the 200-tab session (2757 before `7184f7e8`) and 133 on the one-tab session, in every
run. Three exact counts came out higher than the 0.2.27 baseline and keep their ceiling, so `check` fails on them until
someone fixes the code or raises them by hand with a reason: `switchTabs.listenerCalls` 950 → 975 and
`typing.listenerCalls` 56 → 57 (one more store listener, and 25 more calls over 12 switches), and the launch renders
`ScrollView` 18 → 22 (two more `SidebarPage` renders). With the machine quiet, `typing` commits and listenerCalls,
`switchTabs` commits, hostUpdates, storeUpdates, listenerCalls and mounts, and `launch.firstCommitMounts` were identical in all 8
runs.

**Store fan-out counts** (`<scenario>.subNotified`, `<scenario>.selectorCalls`: subscriptions a store update woke, and
selectors evaluated, from the probe's `selectors` option; totals only, since the per-site names are call stacks). The big
session's runs carry the probe now (a tenth slower, no other count moves: 2 runs without it came out with the same counts as
3 with it). Over 6 runs on the 200-tab session: `switchTabs` 4052 and 6886, `hover` 10 and 202, `idle` and `scroll` 0, all
identical in every run, so exact; `pageLoad` 9115-9275 and 10118-10276, `typing` 205-219 and 1235-1245 and `launch` 4677-7313
and 9132-11877 wobble with load timing, so noisy (largest plus 10%). A sidebar row that subscribes to the global store
again shows up here at once: `switchTabs.subNotified` grows by the row count per switch. Ceilings for runs without the probe
(an app from before it) read as 0 and pass.

### Policy

- **exact**: a count that took the same value in every baseline run. Its ceiling is that value. Group totals are held to it
  exactly; named counts (one component's renders, one task's calls, one timer) are gated too, so a regression says where
  it is, but get 2 or 5% of room: a timer firing once more says nothing, and the total says whether the work grew.
- **noisy**: a group total that moves between runs because pages and timers finish at their own pace, with its median
  within 30% of its largest value. Its ceiling is the largest value plus 10%: it catches a regression, not a few
  percent. `lower` leaves these alone.
- **micro**: builtin-call counts of `micro-bench.mjs counts` (omnibox keystrokes on the seed profile, sidebar, strip and
  group entries at 500 and 1000 tabs, group names). Exact: Node runs them with nothing else going on.
- **instr**: instructions retired per round of `micro-bench.mjs instr`: the largest of 3 baseline measurements plus 4%.
- Not gated: counts that wobble beyond that, which are the ones driven by how fast a page loads: `openClose` (20 tabs
  loading), `startup` (a race against the rest of the launch; `launch` replaces it), and the byte count of the session
  writes. They stay in the js-bench report.
- A new component, task or timer that has no ceiling shows up in the group total's ceiling, not on its own: `check`
  lists the biggest counts without one.
- The ceilings are for probe revision 3 and bench revision 6 (`perfProbe.ts` `PERF_PROBE_REVISION`, js-bench
  `BENCH_REVISION`). `check` warns when a report has another; rebuild with `baseline` after a change that redefines a
  counter. Revision 4 redefined `scroll` and `hover` for the native sidebar, and only their `timers` totals were
  re-baselined: 868 and 110, the largest of five Release runs (789 and 100) plus 10%. Revision 5 changed only when
  `idle`, `switchTabs`, `scroll` and `idleFor` start (see the settle wait under js-bench); no ceiling moved. Revision 6
  takes the bench's own sleep timer and promise steps out of each `hover` step and records which scenarios ran while
  the screen was locked: `check` reports `hover` pending for those runs instead of judging it, since the window
  shell's display link doesn't resolve the pointer then (a locked run's hover never registers, an unlocked one shows
  the card, about twice the timers). `hover.timers` still holds revision 4's 110 until it is re-baselined from
  unlocked runs. Probe
  revision 3 stopped `storeKeys` counting function-valued keys: the native store installs its workspace commands with one
  `setState` at launch, which revision 2 counted as 90 store keys; no ceiling moved for it.

### In the release gate

Step 4b of the release skill: `ratchet.mjs run --own --app dist/<v>-rc/export/Solara.app` must print `ratchet: ok` before
publishing. Both seed sizes must restore and load a page, create a tab, navigate it, switch back, open a separate window,
close the tab and window, and quit cleanly. The gate also checks the Node micro-counts. Run the benchmark-bundle
mode to get a JS report for `ratchet.mjs lower`.

The shipped gate retires the old JavaScript counters. Startup, idle, tab switch, page load and open/close have
native counterparts in native-bench or the seeded ratchet. Typing, pointer hover, scroll, profile swipe,
store-update and persistence measurements in js-bench use the React Native harness, and their React commits,
selectors, timers and store counters cannot measure Swift UI work. Their historical reports and fallback runner
remain available. The new native scenarios check behavior and leave performance ceilings to the measured
native rows and the existing Node counters.

### Node instruction counts

Valgrind doesn't run on macOS arm64, and `perf` doesn't exist. What works without root is the CPU's own counter through
`/usr/bin/time -l` (`instructions retired`, from `proc_pid_rusage`). Under `node --predictable` (one thread, no concurrent
compiler) a whole `micro-bench.mjs instr` process repeats within 0.3%, and the difference between a run of 10 rounds and
a run of none, divided by 10, within 0.5% on a quiet machine (289–292 million instructions a round in 6 runs) and 1.7%
with the machine loaded (295–300 million in 4 runs). That is too loose to detect a 2% change, so it gets a 4% tolerance, and the exact builtin-call counts (`ops.mjs`) are the sharper tool. `kpc`
and `xctrace` counters need root or Instruments and weren't tried.

### Do the counts track wall-clock?

`ratchet-proof.mjs` runs one workload on two revisions of the source, exported with `git archive` (nothing is checked
out), and prints the exact builtin calls and the median wall-clock side by side. The pair is `f3417151^` and `f3417151`,
the commit "Strip and sidebar entries look tabs' groups and splits up by index", which stopped `sidebarEntries` from
searching every split for every tab on a title change:

| tabs | builtin calls (exact) | median wall-clock |
|---|---|---|
| 200 | 2,691 → 861 (−68%) | 0.28–0.32 → 0.05–0.12 ms (−62 to −83%) |
| 1000 | 49,271 → 4,121 (−92%) | 19–66 → 0.47–0.60 ms (−97 to −99%); 3.1 → 0.16 ms (−95%) on a calmer machine |

(Five runs under the perflab lock with the load average at about 300, so the milliseconds are inflated and spread out;
the 3.1 → 0.16 ms line is one run on a calmer machine. The calls are the same in every run.)

Both fall, by more on the bigger window, as a quadratic-to-linear fix predicts, and the time falls further than the
calls because a call isn't weighted by what it costs (the old code's calls were array scans). **Proven:** builtin calls
for Node store work: a fix that cut the work cut the count by 68% to 92% and the time by 62% to 99% in every run, and
`ratchet-proof.mjs` repeats it. **Not proven:** the app-side counts (commits, renders, host updates) against
milliseconds. They are the same kind of count and `render-bench.mjs` times each component's renders, but no fix since the
probe existed has been timed by the native bench with the machine quiet enough to see it; the first one should be added
here with its before and after. Until then a drop in a React count is a drop in work, and a rise is a regression only in
the sense that something now renders, commits or stores more than it did.

**In-app proof (2026-10-06, the sprint audit):** `96fb0ab0` (sidebar rows wake only for their own tab), reverted on the
tree's bundle as the "before", against the tree as the "after", both on 0.2.27's Release app, js-bench `idle,switchTabs`
on the 200-tab seed (12 switches between loaded tabs; `steps` is the JS-thread time of each switch: the store update,
its listeners, every subscription it woke, React's render and commit). Counts (`--probe selectors`, one run each,
deterministic): subscriptions notified 19,551 → 4,052 (−79%), selectors run 22,437 → 6,886 (−69%), renders 676 → 676,
commits 24 → 24. Timing (no selectors probe, under the perflab lock, 5 runs each interleaved, 60 switches a side): median
14.22 → 14.28 ms a switch, mean 14.54 → 14.94 ms; run medians 12.1–17.6 before, 11.4–16.6 after. **No difference.** A 79%
cut in subscriptions notified (~1,300 fewer selector calls a switch) saved less than the run-to-run noise (~1 ms); the
same pair run with the selectors probe on did show 332 → 272 ms over 12 switches, but that probe times every selector,
so it made each one expensive. The store fan-out counts are **not** a proxy for time at this size.

Which counter families gate on proof:

| Family (ratchet / framecounts) | Status | Evidence |
|---|---|---|
| Node builtin calls (`micro`), instructions (`instr`) | **proven** | `f3417151` above (`ratchet-proof.mjs`) |
| Store fan-out: `subNotified`, `selectorCalls` | **unproven; failed its test** | `96fb0ab0` above: −79% notified, −69% selectors, no change in JS time per switch at 200 tabs |
| `renders`, `hostUpdates`, `mounts` | unproven | No fix that cut only these has been timed in-app yet (`099fc058`: page-load renders 414 → 134 is the candidate) |
| `commits` | unproven | No sprint fix moved commits alone |
| `storeUpdates`, `listenerCalls`, `tasks`, `timers`, `writes` | unproven | `e401203e`'s own A/B cut listener calls 6,524 → 5,086 with listener time 34.0 → 35.9 ms: a count that fell without the time |
| Frame rig layout passes, mount batches, UI blocks, view updates | unproven | Deterministic; not yet tied to a timed fix |

An unproven count still gates (a rise is more work), but a drop in one is not reported as a speed-up until it has a timed
before/after like the ones above.

### Complexity check (sprint audit, 2026-10-06)

Each sprint change's production lines (tests and frozen specs not counted) against what it saves per action. The bar:
a special case, cache or deferral that saves under 0.5 ms an action isn't worth its lines unless it is also simpler.

| Change | Prod lines +/− | Gain per action | Verdict |
|---|---|---|---|
| `96fb0ab0` sidebar rows on per-tab watchers | +294 −78 | none measurable: 14.22 → 14.28 ms median per switch at 200 tabs (above) | **out of proportion**; owner's call (revert, or keep for its scaling at 500+ tabs, untimed) |
| `3963c7f0` hidden panes stop following stores | +149 −39 | notified 3,270 → 878 per switch at 100 tabs: the family above, which showed no time | time it before keeping |
| `8def9b0b`, `cf07e5f6`, `5020c202` keystroke work | +286 −102 | 1.3 → 0.4 ms (URL), 2.4 → 0.85 ms (phrase) per key in Hermes | keep |
| `dca4bb3a` letter/digit masks in matchActions | +29 −5 | ~0.03–0.05 ms per key (+374 / +465 builtin calls a key without) | **removed** (`b968c4fd`) |
| `477ad6d7` history view copies once | +29 −17 | 13.4–16.5 → 6.7–8.8 ms JS per page load | keep |
| `db144ef6` history changes coalesced per event | +37 −7 | 1.5 store updates per background load (~0.3–0.5 ms) | borderline: kept, covered by `lib/historyView.test.mjs` |
| `e401203e` store transactions for a flush | +101 −5 | none measured: a single load unchanged; 20 tabs at once 34.0 → 35.9 ms listener time | **should go**; not reverted because `store/pinMirror.ts` (in progress) relies on its listener semantics |
| `861b3b73` pane list memos | +55 −16 | ~0.4–1 ms per switch at 100 tabs (probe-inflated) | keep; time it |
| `a3c9eff4` mounted set | +4 −1 | ~n²/2 string compares per switch | keep (simpler than before) |
| `33e88e6f` page progress out of the store | +84 −13 (incl. preload hunks swept in) | 2 fewer store updates per load | keep |
| `099fc058`, `cbfeb1ab`, `9b7eab76` narrower reads, memo leaves | +71 −51 | renders 414 → 134 per page load; 45 → 25 per key | keep (unproven family) |
| `7184f7e8`, `e261559a` deferred sidebar rows | +146 −90 | first commit mounts 2757 → 1150 | keep; `scripts/layout-shift-test.mjs` holds the no-shift rule |
| `d7e6372a`, `bdee6047` legacy-file launch work | +69 −10 | 400 ms of bundle evaluation, but only on a launch with an old history.json / bookmarks.json | see below |
| `be2ca8f7` update prewarm | +94 | 130–190 ms on an update's first launch | keep |
| `9947002f` field timing listener | +9 −2 | µs per store update | historical; local perf marks now own the listener |

**The big seed measures a migration users don't run.** `seed.mjs` writes the session plus a legacy `history.json` and
`bookmarks.json`, and native-bench's `--seed big` template is written without launching, so every big-seed launch (js-bench,
the ratchet's `launch`, native-bench `--seed big`, the frame rig) moves 5,000 history entries and 1,000 bookmarks into
Chrome. Real users did that once, at 0.2.20. `d7e6372a` and `bdee6047` sped that path up (bundle evaluation 531–701 →
139–274 ms in the seed), which users almost never see. Until the seed is a migrated profile (a template launched once,
legacy files gone, then copied per run), read big-seed launch numbers as "launch plus a one-time migration".

## What the rows measure

### native-bench

Launch rows count from just before `open -g -n`. Command rows count from `Date.now()` in the app's JS as the
command starts.

| Row | Measures |
|---|---|
| launch → window shown | The first on-screen window of at least 300×200 with alpha > 0 (CGWindowList) |
| launch → window shown with its content | The later of that and the commit of the Core Animation transaction carrying the first React content (acmark) |
| launch → JS running | The bench channel loading, after the app's `index.js` and its imports |
| launch → first page painted | The restored tab's first-contentful-paint |
| launch → first page's first frame | The restored tab's first `requestAnimationFrame` |
| idle CPU, idle wakeups/s | rusage over the whole process tree (or one process kind) across `--idle` seconds, with the channel paused, at 1 tab and at 20 tabs |
| memory (phys_footprint) | The tree's footprint at 1, 10 and 20 tabs, and 30 s after closing back to 1. The "browser process" rows count that process alone. The GPU process lands on one of a few levels by chance, in any build: the page keeps 5 or 7 raster tiles (3.7 MB each) and its IOAccelerator memory is purged (about 9 MB) at a random moment 60 to 120 s after launch, so it moves in 8 MB steps at 1 tab and 8 to 16 MB after closing. It gets its own rows, and "all but the GPU process" is the row to gate the rest of the tree on. Memory rows need `--runs 4` or more per app: at 2 they separate by chance (0.3.3's gate). |
| idle windows: someone used the Mac (…with the pointer moving over the window) | Seconds of mouse, trackpad or keyboard input during the run's idle windows (HIDIdleTime polled every 250 ms), and of those, with the pointer moving over the instance's window |
| after an idle minute: command answered | The first command's latency after the 1-tab idle (catches App Nap) |
| samples left out | Switches and new tabs dropped because the page got fewer than 5 frames in 250 ms |
| tab switch → shown | `switchToTab` → the page turns visible and has drawn 2 frames (median of 16 among 20 tabs) |
| new tab → first paint / first frame | Store `newTab` → the page's FCP / first frame (median of 5) |
| new window → on screen / with its content / first paint / first frame | `openWindow` → the window on screen (2 ms polls) / the later of that and its content commit / its page's FCP / first frame |
| J2 ⌘T key → JS has the new tab / command bar committed / on screen / typeable | A real ⌘T posted to the instance's pid (acperf `postkeys`), from the key down's own timestamp (what the field journeys start from) to the app's field-timing marks: the store has the new tab, its command bar's layout effect, that commit's Core Animation transaction committed, its field focused and on screen. The last is the J2 total. Sharing is on in the instance's data folder and nothing is uploaded (`bench-offline.js`). |
| J2 keystroke → its suggestions on screen | One real key into the typeable bar → the commit with its suggestions on screen (the mark `suggest`) |
| J2 ⌘T key made → the app's event loop saw it | The key's timestamp → acmark.m's key monitor. Part of every J2 and J4 row. `acperf hands ⌘T over → the event's timestamp` is the poster's own lead (not in any row) |
| J4 Enter → engine asked to load / Chrome started / committed / first contentful paint | A URL of the bench's local page typed with real keys (25 ms apart) into a new tab's bar (⌘T) or a page's panel (⌘L), then a real Enter: the app's marks `request` (our side), `start`, `commit`, `fcp`. The page's own first contentful paint over CDP is the same number. `request → fcp` is the engine's and the network's share (a local server here) |
| journeys: iterations lost, load average | Iterations where a key never arrived (CGEventPostToPid sometimes drops a key; the app's key log catches it and the key is made again), a bar or panel never opened, or a page never painted; the 1-minute load average at each run's start and end |

### What the frame rows measure

With `--react-native`, `--only frames` (timings under the perflab lock) and `--only framecounts` (counts) run the app's UI
interactions on the big seed (200 tabs in two profiles) and ask, per interaction, how many frames the main thread
delivered. `--frames-n` repetitions (default 8; `framecounts` at most 3) per run, `--runs` runs per app, interleaved
with `--control`. They need the display on: `acperf display` is checked before and after, a run on an asleep or
locked display is left out ("runs skipped"), because macOS stops giving windows display-link frames then.

The probe (`acframes.m`, loaded with `AC_BENCH_FRAMES=1`) links a `CADisplayLink` of the window's screen, asked for the
screen's maximum rate (`NSScreen.maximumFramesPerSecond`: 120 on a ProMotion built-in display, 60 on an external
one; the "screen ..., maximum refresh rate" row says which). A tick is the main thread getting to a vsync. Each
interaction's window starts at the interaction (a real key event for the command bar, the store call otherwise; the
scroll and hover are driven in-process from the display link's own ticks, so they are stepped by frames) and ends a
fixed time later.

| Row | Measures |
|---|---|
| frames delivered | Display-link ticks in the window; the screen asked for window / refresh interval of them |
| ticks over 8.33 ms / over 16.7 ms | Ticks that came more than 8.33 (16.7) + 2 ms after the one before: a 120 Hz (60 Hz) frame the main thread did not deliver. On a 60 Hz screen every tick is over 8.33: read that column only when the rate row says 120. |
| refresh intervals skipped (results.json) | Σ round(gap / refresh) − 1 over the window's gaps |
| worst frame | The longest gap between two ticks |
| main thread busy / longest stall | Main-thread run-loop iterations (AfterWaiting → BeforeWaiting, past Core Animation's commit observer): their sum, clipped to the window, and the longest one that started in it. One iteration over 8.33 ms always costs a frame. Includes the Core Animation commit but not the render server or GPU. |
| JS thread busy / longest task | The same on React Native's JS thread (`com.facebook.react.JavaScript`'s run loop) |
| layout passes, mount batches, UI blocks run, view updates sent by JS | **Deterministic**: `RCTUIManager`'s `_layoutAndMount` calls, `flushUIBlocksWithCompletion:` calls with work, the blocks in them, and `updateView:` calls. Taken in every frames run and in `framecounts`. |
| React commits, host updates, renders, store updates | **Deterministic**, `framecounts` only (the JS probe is on): the counts the ratchet takes from js-bench, per interaction |

What it does not see: the render server and the GPU. A frame the main thread delivered on time but the GPU drew late (an
offscreen pass for a shadow or blur) is not counted; the layout and mount counters and the code are where those are
looked for. Over-budget counts are noisy; the layout, mount and React counts repeat to the digit, which is why
`frames-ratchet.json` holds ceilings for those only (`node apps/browser/scripts/perf/frames-phase.mjs check <results.json>`).
Results and the fix list: [frames.md](frames.md).

**cpu-cap.** `scripts/agent/cpu-cap` puts our processes on background QoS (efficiency cores) and pauses the busiest while
the Mac is over its cap. Timings from a run it touched are not a user's: the table has a row that counts the runs under
cap and one for runs it paused the instance in (those timings are invalid; rerun). Compare apps run interleaved in the same
conditions and lean on the counts.

### js-bench

js-bench reports `<scenario>.<metric>` lines (medians across runs). The header of `js-bench.mjs` lists the report's
shape.

Bench revision 4 drives the shipped native sidebar; scenario names and result shapes stay the same:

| Scenario | Interaction and measured JS work |
|---|---|
| `scroll` | `SolaraSidebarDrag.scrollTo(windowId, y)` steps from 0 to 2400 px and back in 60 steps each way, with a 16 ms wait after each native completion. It first waits for the launch to settle, as `idle` does, so launch work (the recent-tab wake, the history import, the launch's `bookmarks-cache.json` write) stays out of the sample when it runs first. The probe covers the whole scroll and its 300 ms tail. |
| `hover` | Native row rectangles from `SolaraHosted.sidebarRowFrame` locate 24 rows, starting at row 8. `ac.shell.devSetPointer` moves across them with a 60 ms wait per row, then off the sidebar. Moving away to reveal clipped rows and measuring their rectangles happen outside each probe sample. Samples are combined into the usual `{ steps, stats }`. |
| `cenHover` | The census variant uses the same native row/pointer path, with 14 rows from row 0 and a 150 ms wait per action; it keeps `{ per, stats }`. |
| `profileSwipe` | `nextProfile` and `previousProfile` still go through `ac.runCommand` to the native pager's `stepPager`; each command settles for 1500 ms. This measures command-driven profile changes, rather than synthetic trackpad gestures. |
| `storeUpdate` | A loaded background page alternates `isLoading` 60 times, 5 ms apart. Under native live ownership, `ac.nativePages.report` sends generation-bound navigation facts through the native store and its JS replica; the JS-owned fallback still uses `updateLive`. Page preparation is outside the sample. |

The bench serves its pages from 127.0.0.1, which Developer Mode treats as a developer host, so every tab's toolbar
draws its developer stripes: `DeveloperStripes` and its `Image` are counted once per tab in `switchTabs`, `openClose`
and `launch`, where a census on public sites would count none.

bench-app.js runs through the dev harness's eval in Hermes, which rejects async arrow functions (`async () => {}`) with "async functions are unsupported"; write an `async function` declaration or method instead.

`P.reset()` / `P.read()` still count React, store, callback, timer and write work caused by these interactions.
A native interaction may cause no React renders. Hover step times measure JS enqueue work; the awaited native
promise and callback work remain in the probe window. Native layout and drawing time are not JS step time.
Revision 3 reports used React fiber handlers, so compare native runs on revision 4 and collect new ceilings from a
real run. `ratchet.json` is now marked bench revision 4: `scroll.timers` and `hover.timers` were re-baselined from the first native runs, and every other ceiling is still 0.2.40's census.
The ratchet's journey list and flattened stat keys are unchanged (`storeUpdate` is supported by its flattener but
is not in the fixed `JOURNEYS` list).

Bench revision 5's settle wait (`settled` in bench-app.js) starts `idle`, `switchTabs`, `scroll` and `idleFor`: it waits until
every non-incognito profile's history is ready, then for a quiet window with no probe write, no store update and no
commit. A file write used to be enough, but the session and history saves moved to Swift and no longer count as probe
writes, so `idle` began inside the launch tail: the recent-tab wake (`reloadRecentTabs`, up to 4 tabs 2 s apart, by
RAM) and the seed's `history.json` import into Chrome, which ends about 22 s after process start. `idle` returns
`settled: false` when the app never goes quiet within 30 s, which is a real background loop.

The dev harness and perf probe work in Debug and Release test instances. Release requires test facilities:
`ACDevBuild=YES`, or an app without a team signature and a nonempty scratch `SOLARA_DATA_DIR`. A team-signed
production app remains gated off even with a scratch directory. The native pointer notification path must include
this port; older Release builds return `false` from `devSetPointer`. A JS bundle swap alone cannot add that path.
Use a matching Release app and production bundle for comparable costs. Debug apps use Metro and are useful for
checking that scenarios complete. Keep the native sidebar, pager and native store launch switches enabled.

Timed runs need a quiet machine and the run token:

```sh
APP="$PWD/apps/browser/build-<you>/Build/Products/Release/Solara.app"
OUT="$(mktemp -d /tmp/solara-native-sidebar-bench.XXXXXX)"
node apps/browser/scripts/perf/js-bench.mjs run --app "$APP" \
  --bundle "$APP/Contents/Resources/main.jsbundle" --label native-sidebar --runs 1 \
  --out "$OUT/js" --port 47847 --scenarios scroll,hover,profileSwipe,storeUpdate
node apps/browser/scripts/perf/ratchet.mjs run --own --app "$APP" --out "$OUT/ratchet" --port 47848
```

For Debug, set `APP` to the matching `Build/Products/Debug/Solara.app` and pass a matching production bundle with
`--bundle`; the Debug app itself loads the existing Metro server. js-bench seeds and launches its own hidden scratch
instance, and the ratchet also runs its one-tab launch. `ratchet.mjs run --app "$APP"` instead bundles the tree first;
`--own` leaves the app's embedded bundle idle. It checks native startup and the Node ceilings.

- `*.commits`, `renders`, `hostUpdates`: React's work.
- `storeUpdates`, `listenerMs`: the store and its subscribers.
- `taskMs`: JS time in native→JS tasks.
- `otherJsMs`: JS time outside the measured steps.
- `writes`, `writeKB`: document writes.
- `startup.*`: marks from the bundle's start to the first window.

## Rows that don't compare with CEF-era numbers (0.2.21 and older)

| Row | Why | Compare instead |
|---|---|---|
| launch → window shown, new window → on screen | CEF builds put a window on screen empty and fill it after. SolaraCore keeps it transparent until its content commits. The same row times an empty window on one engine and a full one on the other. | the "with its content" rows |
| launch → first page painted, new tab → first paint, new window → first paint | CEF stamps first-contentful-paint with the start of the frame. Chrome (SolaraCore) stamps it with the frame on screen, about a frame later. | the "first frame" rows |
| main-thread samples `engineWork` | The engine's main-thread work goes through different functions: CEF's `CefDoMessageLoopWork` against SolaraCore's `RunWorkSource`. | treat as indicative only |
| js-bench `taskMs`, `tasks`, `otherJsMs`, `startup.*` task counts | Probe revision 1 (0.2.21) didn't time Expo module events as tasks. Revision 2 (6232fa43) does. | numbers from bundles of one probe revision |

The JS reports stamp `probeRevision` (from `PERF_PROBE_REVISION` in `perfProbe.ts`, inferred for older bundles)
and `benchRevision` (the seed and scenarios). `js-bench.mjs compare` prints a warning line when either differs
between the two reports. The native bench bundles also differ across a native API bump, so on those rows some of
the difference is the JS.


## Main-thread watchdog (0.3.3)

`packages/shell/ios/MainThreadStallWatchdog.m` is compiled only with `DEBUG` or the standalone
`SOLARA_STALL_BENCH` define. The latter is supplied only when `stall-watchdog.mjs` builds its optimized,
universal ad hoc signed bench dylib. Both benches inject it into their signed scratch copies; distribution
exports carry no watchdog. Debug apps install it automatically. Run `scripts/agent/probe-scan` on the actual
Release export to prove the binary boundary. After adding the pod source, refresh Pods before the next app build.

Records live beside the instance documents (`SOLARA_DATA_DIR`, otherwise Application Support / bundle ID):

| File | Contents |
| --- | --- |
| `main-thread-stalls.jsonl` and `.1`–`.3` | Local diagnostics, rotated at 16 MiB each; session metadata, completed `stall` records and immediate long-span `sample` records |
| `main-thread-stalls-state.json` | Atomic diagnostic snapshot, at most one second old while idle |
| `main-thread-stalls-request.json` | Driver checkpoint request `{ "id": "unique-id", "pid": 123 }` |
| `main-thread-stalls-response.json` | Atomic response with the same ID and the counter snapshot at a natural main run-loop boundary |

Each completed active run-loop span strictly longer than 8 ms increments `count` and adds its **full** duration to
`totalMs`. Main run-loop waits are excluded. Nested loops preserve continuous work and partition around actual
waits. The display link does not reset this detector, and `acframes.m` retains its independent frame/stall probe.
`kind: sample` records diagnose an ongoing hang and do not increment completed counters a second time.

Records include epoch start, monotonic duration, sample time/kind, up to 32 frames, image UUID, image-relative
address, and available symbol names. At 8 ms the watcher tries one full bounded stack capture per active span. A watcher that misses a completed span uses a stack taken at its completion observer, explicitly labeled
`completion`. That fallback identifies the boundary, not necessarily the offending function. Scheduling, debugger
stops, symbolication contention and custom modes outside the common run-loop modes can limit attribution.
No logs or stacks are uploaded by this feature.

Drivers should call `stallCheckpoint(dataDir, pid, { alive })` from `stall-watchdog.mjs`. It writes a unique request,
waits at most three seconds by default for the correlated response, and rejects mismatched processes, incomplete files
and unready collectors. The JS bench gives startup and launch checkpoints twenty seconds, matching its startup
readiness budget: a genuine multi-second startup stall must end before its complete duration can be acknowledged.
Other scenario checkpoints retain the three-second deadline. The main observer publishes a marker only after its active
span ends naturally; the writer drains earlier records before responding. Drivers must serialize checkpoint requests per
instance. A hung main thread cannot acknowledge a boundary; inspect the local long-span sample log in that case.

JS raw results contain `stalls[scenario] = { status, count, totalMs, fromMs, toMs }`; a failed or ineligible window
has `status: pending` and `reason`. Startup and launch are overlapping cumulative windows from `startedMs`
(observer installation), which occurs after the main queue first runs; they do not cover process bootstrap before
installation. Every other scenario uses checkpoint deltas. Boundaries include checkpoint latency and the natural
run-loop tail; a crossing span is assigned by completion. `openClose` has one combined stall window. Summary rows
are `<scenario>.stalls.count` and `<scenario>.stalls.totalMs`. Pending windows are not summarized as zeros.

Native raw runs retain `stalls` maps with startup, launch (launch phase), and named session/journey windows.
Repeated interactions add their delta metrics. `results.stalls[]` also retains cumulative `instance` totals for every
measured instance, including frames, memory slope, throttle, churn and sample phases, before optional `--hold` and
quit. Those instance totals include startup/settling; they are not per-action frame metrics. Existing `acframes`
per-interaction buckets remain available. Instance totals are not added to the JS scenario ratchet.

Both benches disable App Nap by default. `BENCH_ALLOW_APP_NAP=1` is an investigative override; do not commission
ceilings from those runs. Screen state is checked at both boundaries and startup remembers launch state; locked or
sleeping-display windows remain pending. A lock/unlock cycle wholly between checks, machine sleep, debugger
suspension, or CPU contention still needs manual rejection from a baseline. Monotonic stall duration excludes system
sleep, but epoch correlation is anchored at installation and can drift after sleep or a wall-clock change.

`ratchet.json` adds the separate `stalls` tier (`<scenario>.stallCount`, `<scenario>.stallMs`) without named-count
slack. Initial provisional ceilings use two Debug counter windows per scenario: maximum × 1.1, rounded up.
Those diagnostic runs were screen-locked, so `stallBaseline.status` stayed `pending` and the stall gate failed.
Two small-session checkpoint windows timed out; their missing counts were excluded rather than treated as zero,
using a replacement small launch where available. The raw reports retain every attempt. These values are not an
eligible application baseline. Existing React/Node ceilings retain their values, and older reports without native
telemetry remain pending.

The baseline was commissioned on `209d9238` from eight unlocked big-session runs and eight complete small-session
runs. Seven original small runs were retained and the one incomplete run was replaced after fixing the startup
checkpoint budget. Raw reports and adoption output are in `~/.cache/solara-lead/work/stall35/codex/fix/`; the original
reports remain in `~/.cache/solara-lead/work/stall35/base/`.

A new measurement job must collect at least six valid unlocked big-session runs and six small startup/launch
runs on a quiet awake Mac, using the same app/bundle, scenario order and options as the existing ratchet. Use
`ratchet.mjs baseline --measure-only`, then `ratchet.mjs init <big-report> <small-report> --micro <micro-counts>
--no-instr --adopt` (or supply the matching instruction count). Commissioning requires every placeholder scenario.
Initial stall ceilings are the maximum observed value plus 10%, rounded up. Subsequent adoption/lowering never
raises a measured ceiling; stall lowering requires six complete valid runs. Keep raw reports and the baseline commit
with the rationale. A later ceiling increase needs an explicit explanation, just like other ratchet tiers.

Pure Node checks: `node --test apps/browser/scripts/perf/{stall-watchdog,js-bench-stalls,ratchet-stalls}.test.mjs`.
The native synthetic busy-loop harness is `packages/shell/tests-native/MainThreadStallWatchdogTests.m`:
compile it with `clang -std=c11 -O2 -fobjc-arc -framework AppKit <test-source> -o <scratch>/stall-tests`,
then run it with `TMPDIR=<scratch>`. It opens no window and does not initialize NSApp. The Debug-only
`SolaraShell.devMainThreadStall(milliseconds)` seam sleeps the main thread for a bounded 0–5000 ms.
`SOLARA_STALL_WATCHDOG=0` skips embedded Debug installation for interleaved overhead measurements;
Release contains neither control. Debug benchmark launches use `METRO_PORT` to select their own Metro server.

## Native layout work baseline (layout port Patch 1)

Native work is an additive, separately versioned Debug probe report (`nativeWorkRevision: 1`), enabled in js-bench
and ratchet runs with `--native-work 1`. Existing scenarios and JS counter revisions retain their meaning.
`nativeWorkWindow: "outerScenario"` and summary keys `*.nativeOuter.*` distinguish the native window, which includes
scenario preparation and checkpoint tails, from the narrower internal JS reset window. The dedicated fixture report
resets after settling before it scrolls; its scroll counters exclude startup work. Production
Release builds have no native-work API or collector: instrumentation and the adapter compile only with `SOLARA_PROBES`.
Do not interpret an unavailable report as zero, or compare mixed native-work versions. The report validator checks
required nonnegative integer fields and that per-window/profile/kind row counts sum to the totals.

`SolaraWindowShell.nativeWork(false)` reads the report; `nativeWork(true)` returns the current report and resets event
counts. Reset preserves live gauges and allocation identity. `rows.created` counts first observed concrete row views,
`bound` counts binding/update passes, and `reused` counts bindings of an already observed view, including stable-key
retention. That counter alone does not prove reuse between different tab identities. The Patch 5 realization probe
and driver compare allocation IDs, logical keys and binding tokens to establish cross-identity reuse. Live rows
include detached reuse-bin objects until deallocation; the legacy control also retains hidden profile rows. Counts
are grouped by window, profile and concrete row kind.
Layout applications and slot publications are events; animation links and subscriptions are live gauges. The subscription
scope is shell/sidebar/strip host notifications and store listeners plus the tab-memory store listener; internal row/view
observers and other application services are outside this census. Paused and invalidated display links are excluded. Deferred work
means executed and pending `FrameUpdates` callbacks. The separate `launchWork` report (version 1) counts optional launch
jobs queued, chunks executed, jobs cancelled and pending work, alongside per-window generation readiness and the first
native chrome Core Animation commit timestamp. It does not count service work performed later by an admitted timer.
Launch-work counts and the first-commit stamp are process-cumulative; layout-counter resets leave them intact.
An absent launch report is unavailable, not zero. `selectedPageDrawAt` remains null until Patch 7 provides a native
selected-page draw source; native-bench retains the independent selected fixture page FCP and frame rows.
These are layout instrumentation counters, not a census of every service subscription or animation in the app.

The native-bench launch phase records `nativeWork` after the selected page FCP and `nativeWorkSettled` three seconds
later. Its native chrome commit row uses the readiness transaction, independently of the existing first React-content
transaction row. Keep the app and matching JS bundle for each side when comparing a native API change. Debug runs are
diagnostics, not release launch claims; locked-screen page paint/frame rows remain pending under the usual display gate.
JS startup reports separately identify `markRevision: 2` and `firstWindowBoundary: "nativeChromeCACommit"`.
The `firstWindow` mark uses that native epoch, fetched after idle admission; it no longer measures a React root effect.
Historical revision-1 first-window timings have a different boundary. Count probe revision 3 and existing count ceilings
retain their definitions; this timing-boundary change does not authorize changing them.

Collect `native-work-report.mjs <Debug app> --out=<scratch>/native-work` beside native-bench launch/frame output.
It retains small/big launch observations and scroll event counts, and expands the fixed 200-tab viewport to 2,000 tabs.
`launchBoundary: "openToSettled"` measures from the post-gate pre-open timestamp through the settled allocation snapshot,
excluding UI gate waits. It is a full-settlement diagnostic, separate from native-bench first chrome/page timing.
`settlement: "shownProfilesAndNativeQuiet"` requires shown-profile history readiness and three seconds without JS
commits, store updates, document writes or native row/layout/deferred work, with no active links or pending frame jobs. Cold profiles
remain unloaded; the legacy all-profile history wait is not used by this fixture. Per-sample settlement diagnostics are saved,
and existing per-count data directories are refused so SQLite state cannot silently replace the fixture.
The eager allocation remains an explicit legacy control; the development native-layout report requires equal
sidebar creation/live counts at 200 and 2,000 tabs with the same viewport. The realization validator independently
requires exact visible bindings and bounded reuse bins. No eager-allocation ceiling is adopted in `ratchet.json`.
Timing from Debug runs is diagnostic, and native counts must be considered with launch/scroll cost.
New ceilings require repeated matched measurements and time correlation as described above.

## Native window layout stage traces

Build an isolated optimized app with `SOLARA_PERF_TRACE` added to
`SWIFT_ACTIVE_COMPILATION_CONDITIONS` through a scratch `XCODE_XCCONFIG_FILE`.
Debug builds also include these hooks. Normal Release builds compile them out.
Run native-bench with `--layout-trace`, the same app as candidate and control,
`--candidate-env SOLARA_NATIVE_WINDOW_LAYOUT=1` and
`--control-env SOLARA_NATIVE_WINDOW_LAYOUT=0`. Keep the usual perflab lock,
interleaving, display checks and at least four complete runs per side.

Set `SOLARA_LAYOUT_STACKS=1` only for separate diagnostic runs to retain layout requester stacks and projection inputs. Stack symbolization changes latency; exclude those runs from timing tables. Page painting and resize marks retain wrapper and physical child visibility, alpha and frame sizes.

Each action retains its command timestamp, target tab/window, renderer endpoint,
native `os_signpost` spans and bench-injected RN layout/mount/painting records in
`session[].layoutTrace`. The trace collector flushes the marker writer outside
the action's measured interval. Analyze both results with
`node apps/browser/scripts/perf/layout-trace.mjs <off/results.json> <on/results.json>`.
The analyzer uses medians of per-run medians, reports missing stages as unavailable,
and excludes locked, asleep and throttled paint samples.

For switches and tabs, the off path's active layout boundary is the global RN
shadow layout pass; its target shell projection is reported separately. RN
shadow and mount spans cover the whole UIManager. A new window may first
update an older root, so those global spans cannot establish the new window's
layout boundary; its off-path active-layout deltas remain unavailable. Inclusive scoped costs overlap and must not
be added. Native visibility application is separate from renderer FCP or the
switch fixture's shown frame. Pool `firstDraw` is a delayed callback wall wait,
not first paint. Buffer resets can split pending callbacks; unmatched spans are
reported instead of paired across actions. Keep raw traces beside the table.

Workspace, settings and downloads are persisted by the native `PersistenceWriter`; no TypeScript session save
loop remains. `perfProbe` document write counts and bytes still measure other JS document users and feed the
release ratchet, including its existing `session.json` ceiling keys. Keep those inputs. The `persistence` scenario
in `bench-app.js` measures synthetic JSON serialization rather than a production save; `js-bench` reports its
`persist.*` rows, and the ratchet/native-work collectors still include that scenario in stall coverage.

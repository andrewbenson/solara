# Agent brief

The architecture and the tooling for working on Solara with several agents **in parallel in the same working tree**.
The rules are in `AGENTS.md`; this is the detail behind them. Solara aims at full feature and visual parity with Dia
(`docs/dia-feature-parity.md`, `docs/dia-spec.md`), and every hover state, animation and detail matters.

## Stack

- `apps/browser/macos/Solara-macOS/main.swift` prepares the environment and opens the store.
  `SolaraCoreHost.run` starts Chromium and creates the Swift `AppDelegate` inside its run loop.
  Let Chromium create the application. Never touch `NSApp` first.
- `native/SolaraKit/Sources` holds the Swift targets. Start with `SolaraUI` for views,
  `SolaraModel` for state, `SolaraStore` for commands and `SolaraPersistence` for disk writes.
  `SolaraOmnibox` handles input and suggestions. `SolaraSync` and `SolaraSyncCore` handle sync.
- The Mac adapters live under `packages/*/ios`. Look in `shell` for windows, menus and shortcuts,
  `settings` for Settings and startup services, `store` for ownership and `solaracore` for engine calls.
  See `packages/import/README.md` for import. Leave `packages/shaders` alone unless assigned.
- The build uses Xcode, SwiftPM, Python 3 and Node. It needs no JavaScript install.
  Edit `apps/browser/macos/Native/project.json` for project settings. Run
  `python3 scripts/lib/native-project.py --write` from the root after a graph change.
  Review the generated files. `node scripts/lib/native-sources.mjs` checks them before build and release.
- Use the Node version in `.nvmrc` and Bun from `package.json` for tooling. Run
  `bun install --frozen-lockfile`, `bun run typecheck` and `bun run test`. Node runs the tests.
  The TypeScript under `apps/browser/test-fixtures` is reference code. The Raycast extension lives in
  `extras/raycast-solara`. Neither ships inside the browser.
- Review dependency changes in `bun.lock`. `bunfig.toml` sets a one-day release age.
  Bun omits peer-only installs. The root trusts no dependency install scripts. There are no dependency patches.

## The engine
- SolaraCore is built outside the repo in `~/chromium-build` (the tree and its patches: `engine/patches`,
  `docs/engine-build.md` › "Rebuilding"; `engine/chromium/apply.sh` and `engine/solaracore/apply.sh` copy our code in).
  The app's build stages a copy of the engine: `SOLARACORE_FRAMEWORK`, else the published engine for `engine/`, else, when
  `engine/` has unpublished changes, `out/Release_GN_arm64/Chromium Framework.framework` at the version `env.sh` pins
  (`packages/solaracore/scripts/stage-framework.sh`, whose `--source` prints which: copied and signed once per engine build into
  `apps/browser/build-solaracore/staged`, then cloned into each build's own derived data, `SOLARACORE_STAGE_DIR`), links it
  and embeds it (`embed.sh`), so every agent's next build picks up a new framework.
- One agent at a time edits or builds `~/chromium-build`: hold the chromium lock for the whole edit → build cycle
  (`scripts/agent/locked chromium --take <you>`, then each command as `scripts/agent/locked chromium --as <you> --
  …`, and `--release <you>` at the end; an unreleased take expires after 60 min, so renew it by running commands
  with `--as`). Builds are incremental only: `scripts/agent/engine-build [--as <you>] [target…]` (default
  `chrome_framework`; `--help`) runs both `apply.sh` and their checks, then autoninja, under the chromium lock; run it
  with `run_in_background`. By hand, after both `apply.sh`:
  `cd ~/chromium-build/chromium_git/chromium/src && PATH=$HOME/chromium-build/depot_tools:$PATH DEPOT_TOOLS_UPDATE=0 <repo>/scripts/agent/locked chromium [--as <you>] -- autoninja -C out/Release_GN_arm64 chrome_framework`.
  `apply.sh` copies the whole working tree, so other agents' uncommitted engine files get compiled too.
  A new framework changes every agent's next build, so say so in your report. To try one privately, build the app with
  `SOLARACORE_FRAMEWORK=<framework> scripts/agent/build-app --as <you>` (it stages into your own derived data).
- New engine code goes in `//chrome/browser/solara` (`engine/chromium/src`) or `//solara/core`
  (`engine/solaracore/src`), never straight into the tree (`docs/engine-build.md` › "Our own code in the tree").
  `engine/patches/series` is the apply order of our patches to Chromium; `engine/patches/series.py check` proves the
  series reproduces the tree. Hooks in Chrome's code are `g_solara_*` pointers SolaraCore sets (`ac_seams.mm`). CEF
  left the tree on 2026-10-09: the few of its patches we keep are `chromium-cef-carryover.patch`, and the seams of its
  that SolaraCore used are our hooks H1–H6 in `engine/solaracore/apply.sh` (`docs/engine-build.md` › "Our hooks in Chrome's
  code"). Whether a Browser is SolaraCore's is `WindowHost::ForBrowser`.

### SolaraCore code map
Follow a tab from `packages/store/ios/NativeChromeTabs.swift` and `SolaraStore/StripTransport.swift`
to `packages/solaracore/ios/SolaraCoreTabStrip.mm`. A window hosts a Chrome Browser per profile.
`SolaraCoreChromeWindow.mm` connects it to AppKit. `SolaraCoreWebView.mm` hosts the tab's WebContents.
`PageCalls.swift` dispatches page operations to Chrome or WebKit.

| Concern | App files under `packages/solaracore/ios` | Engine files under `engine/solaracore/src/solara/core` |
| --- | --- | --- |
| Windows and tabs | `SolaraCoreChromeWindow.mm`, `SolaraCoreTabStrip.mm` | `ac_browser.mm`, `ac_browser_window.mm` |
| Focus guard | `SolaraCoreActivation.mm` | `ac_browser.mm` |
| Picture in Picture | `SolaraCorePictureInPicture.mm` | `ac_picture_in_picture.mm` |
| Permissions and sharing | `SolaraCoreHost.mm` | `ac_permissions.mm`, `ac_desktop_capture.mm` |
| Page messages | `page_script.js`, `SolaraCoreWebView.mm` | `ac_page_channel.mm` |

Add exported methods in `public/SolaraCore.h` and `solaracore_api.mm`. Add new sources to `BUILD.gn`.
The app reads the repo header and may stage an older framework. Guard new selectors with
`respondsToSelector:`. New exported classes need the `SolaraCore` prefix.

Chrome services use `ac_*` C calls in `engine/chromium/src/chrome/browser/solara`.
Follow `public/ac_engine.h` and use `AC_ENGINE_CALL`. Rebuild the engine. Check `exports:` before calling
through `SolaraCoreEngineBridge`. Use `callWithSecret:` for secrets. The app bundles `page_script.js`
as a resource. Rebuild the app after changing it.

Swift owns tab sleep for both pooled and inline pages in a native workspace, including Safe Mode.
`TabSleepRunner` requires current facts from the page's host and the permission feed before it can discard.
Settings › Tabs › Sleeping tabs gates automatic sweeps. Manual sleep still checks page protections and Chrome's
eligibility. `NativeTabSleep` releases unused profiles and negotiates Battery Saver with Chrome.

## Rules
- **Stay inside the files you own** (listed in your task). If you need a change elsewhere,
  make the smallest possible change, or describe it in your report instead. Other agents
  are editing other files right now; never revert or reformat code you don't own, and commit only your own hunks
  (`AGENTS.md` › Hard rules).
- **Never steal focus from the user.** They are working in other apps.
  - A background instance never keeps a link from outside (another app, a click in Mail, Handoff): LaunchServices
    may route it there because the bundle id matches, so the app hands it to a running copy that isn't a test instance
    (`SOLARA_BACKGROUND=1` or `SOLARA_DATA_DIR`), else to the link's default handler wherever it lives, else to a copy in
    /Applications, and opens it itself only when there is none (`OutsideURLRoute`, `bun run --cwd packages/shell test`). A test that sends it links on purpose (the smoke test's GURL event) launches it with
    `SOLARA_ACCEPT_EXTERNAL_URLS=1`.
  - Launch the app only with `open -g` (never plain `open`, never `activate`) **and** with
    `SOLARA_BACKGROUND=1`: `open -g` alone does not stop LaunchServices from making the app
    frontmost once its windows appear (this stole the user's keystrokes). With it the process is
    BackgroundOnly and every activation path is guarded (`packages/solaracore/ios/SolaraCoreActivation.mm`); each
    attempt is logged to `$SOLARA_DATA_DIR/activation.log`. `lsappinfo front` must never show
    your pid. Its windows never come up over the owner's: every window (Chrome's bubbles and popups, panels, PiP,
    Little Solara, sheets) has its level set a band below normal (normal at layer -1000000, floating at -999997), so
    it sits behind every other app's window, above the desktop, in production's order among its own and out of Mission
    Control (same file, "Behind the owner's windows"; `-level` still answers the level asked for).
  - Any standalone test program or prototype window you create must be unable to take focus
    (NSApplicationActivationPolicyProhibited/accessory, non-activating panels).
  - Never give an extension shortcut Global scope in a test instance. Chrome registers it as a system-wide hotkey,
    so it swallows that key in the owner's other apps for as long as the instance runs.
  - Don't use computer-use / screen-control tools on the user's apps. Never click or type in
    Dia (it's a read-only reference). Don't read Dia's user data
    (`~/Library/Application Support/Dia`), nor any other browser's real profile data;
    use fixtures you create. Dia's app bundle (binary, assets) may be read.
- **Isolated builds/instances** (several agents build and run at once). Use your agent name `<you>`:
  - Build (with `run_in_background`): `scripts/agent/build-app --as <you>` (`--config Release`, `--force`; `--help`).
    It builds into `apps/browser/build-<you>`, in parallel with other agents' builds, and prints only the errors,
    the warnings count, the result and the .app path (full log in `build-<you>/build-app.log`). Keep your name: a
    new derived data compiles everything (a few minutes), and a copy of someone else's does too (its paths differ).
    Debug skips a build when native inputs are unchanged (`--force` builds). A new engine framework is staged
    under the chromium lock: `--release` your chromium take first, or it uses your take (`--as`).
    It builds the dev identity (`macos/Dev.xcconfig`): bundle id `network.benson.solara.dev`, so its data dir,
    preferences, links and macOS permissions are never the owner's, and the app treats it as unsigned (Chrome's mock
    keychain, test switches). By default it uses a working Apple Development identity for the team when available.
    Otherwise it signs ad hoc and macOS can ask again after a rebuild. The default dev configuration clears
    entitlements and disables the hardened runtime. Sync's default iCloud Drive folder isn't per bundle
    id, so never turn sync on in a dev build without a scratch dir. `--owner` builds the owner's `network.benson.solara`
    instead (a preview for the owner), signed with the team when this Mac has a macOS development profile for it, else
    ad hoc (`macos/AdHoc.xcconfig`). It says which in one line; switching rebuilds.
    `/tmp/ac-<name>.holder` says who holds a lock. Every `scripts/agent` script takes `--help`.
    When the main session runs the build train (`scripts/agent/train serve`: one shared build of the tree), don't
    build yourself: `train request --as <you>`, then `train wait --as <you>` prints the app to run.
  - Run: `scripts/agent/ac launch apps/browser/build-<you>/Build/Products/Debug/Solara.app --data <scratch>/data`
    (hidden: `open -g -n`, `SOLARA_BACKGROUND=1`, its own data dir and DevTools port; prints the pid and port).
    A URL handed to a hidden instance (`open -a <app> <url>`) is forwarded to the owner's running app unless it runs
    with `SOLARA_ACCEPT_EXTERNAL_URLS=1`; `launch({ urls })` sets it and refuses without it.
    `ac probe|page|quit|status` take that data dir (`--help`); scripts use `scripts/lib/instance.mjs` (`launch`,
    `attach`, `session`, `reporter`), whose pid is the DevTools port's listener, never a process-list diff
    (`SOLARA_DATA_DIR` isolates Chrome's and the app's data; a Debug build refuses to start without one).
    Quit only your own instance (`ac quit`), never `pkill Solara`.
  - Open a URL through CDP `Target.createTarget`. A plain `open -a` can route it to the owner's app.
- **Shared files** include `packages/shell/ios/Menus.swift`, `apps/browser/macos/Native/project.json`,
  `Solara-macOS/AppDelegate.swift`, `packages/solaracore/ios/SolaraCoreInternal.h`,
  `SolaraCoreWebView.mm`, `packages/solaracore/scripts/acceptance.mjs`, SolaraCore's `public/SolaraCore.h`,
  `solaracore_api.mm` and `ac_browser*.mm`. Re-read before each edit. Keep changes small and additive.
  Never undo someone else's lines. Native edits compile into everyone's next build.
- **Scratch files** go in a subdirectory of the session scratchpad named for your task; clean up only that
  subdirectory, never with globs in the shared root (other agents' files live there).
  A scratch copy of `native/SolaraKit` needs `packages/sync/ios/Core` beside it: `SolaraSyncCore`'s sources are
  symlinks into it, so `git archive HEAD native/SolaraKit` alone leaves them dangling and SwiftPM calls the target empty.
- `NativeStore.launchAtStartup()` opens the workspace. `PersistenceWriter` saves workspace, settings and downloads.
- The store API is documented in `docs/store-api.md` (read it before touching app state).
- Tests, test-instance variables and what background mode changes: `docs/testing.md`. Benchmarks and the perf gate:
  `docs/perf/README.md`.
- The Bash tool runs zsh: quote globs (`--include='*.mm'`, `'/tmp/ac-*.holder'`) or use `git grep -n PAT -- '*.mm'`.
- **Verify before reporting done.** Run `bun run typecheck` and the relevant tests. Build and exercise app changes.
  - Use `scripts/agent/ac probe <data dir> probe.hello` to check a Debug instance. Read its workspace with
    `scripts/agent/ac probe <data dir> driver.b '{"action":"workspaceSnapshot"}'`. See the three
    `ProbeHost*.swift` files next to `AppDelegate.swift` for commands. Use `--archived` only for old apps with a bundle.
  - The SolaraCore acceptance run (`docs/solaracore-parity.md` › "How to build and check it"): `node
    packages/solaracore/scripts/acceptance.mjs <Debug app> <scratch dir> --keep [check…]` once, then `--attach <scratch
    dir> [check…]` for each try (no boot: seconds). `--list` names every check and what it needs; each check prints
    one line, the details go to `<scratch dir>/data/acceptance.log`.
  - Camera and microphone: a hidden instance captures only from Chrome's fake devices (`docs/testing.md`). Run
    capture tests on a copy without the device entitlements (ad hoc, hardened runtime), so macOS refuses a real
    device without asking (acceptance.mjs's media checks make one): on 2026-10-01 a Debug build's microphone stream
    raised macOS's consent dialog on the owner's screen.
  - Keyboard shortcuts: run `node apps/browser/scripts/shortcuts-test.mjs <Debug app> matrix`.
    Repeat with `presses` for real presses and focus handoffs.
  - Page content: `scripts/agent/ac page <data dir> <url part> '<expression>'`, or CDP on the instance's port
    (`http://localhost:<port>/json`, `Runtime.evaluate`, `Page.captureScreenshot`). A `SOLARA_BACKGROUND` instance's windows answer NO to
    `-[NSWindow isOccluded]` (`SolaraCoreHost.mm`), so a covered window shows a tab at once instead of after Chrome's 1 s
    occlusion delay; set `SOLARA_ALLOW_OCCLUSION=1` to test occlusion itself.
  - Test switches and CDP require a dev build or a scratch data folder on a build without a team signature.
    See `docs/testing.md` for the profile protections.
  - For an in-process capture, use an absolute, unused PNG path directly inside the data dir.
    Run `timeout 20 scripts/agent/ac probe <data dir> driver.b '{"action":"windowSnapshot","windowId":"w1","path":"<absolute path>.png"}'`.
    Use the actual window ID. Check the returned value. Metal content may be blank.
    For a window server capture set `SOLARA_DRAW_WINDOWS=1` at launch and wrap the capture in `timeout 20`.
    Windows may show on uncovered parts of the desktop. When locked, use probes, in-process captures and
    the accessibility tree. List what still needs a visual check.
- Code style: read the surrounding code first and match its naming and idioms. Keep files cohesive; new features go
  in new files where sensible.

## Report format (your final message)
1. What you built (bullets, user-visible terms first).
2. Files created/changed.
3. How you verified it (commands + results).
4. Anything unfinished, known bugs, or changes you need from other areas (files owned by others, integration points, a new engine framework).

# Kill switches

Use an isolated test instance for a bench or a bisect. The native readers check `SOLARA_SWITCHES`,
then `switches-cache.json` in the data directory. For example, set
`SOLARA_SWITCHES="launchTab=off,focusedWindowFirst=off"` before launch.
There is no TypeScript registry, React Native fallback or alternative sync engine in 0.5.0.

| Switch | Native reader |
|---|---|
| `launchTab` | `EarlyLaunchTabProvider` and SolaraCore |
| `focusedWindowFirst` | `NativeLaunchWork.swift` |
| `updatePrewarm` | `Updater.swift` |
| `sidebarSlideLean` | `ChromeWindows.swift` |
| `chromeBatterySaver` | `NativeCacheFeeds.swift` |

## Environment-only switches

`LaunchSwitches.swift` keeps the native window layout on. Setting `SOLARA_NATIVE_WINDOW_LAYOUT=0`
no longer restores the old layout. A non-distribution build with a separate data directory can use
`SOLARA_SYNC_REDESIGN=1` for sync development. See [Sync](sync.md) for checkpoint recovery.

| Variable | Effect |
|---|---|
| `SOLARA_EARLY_WINDOW_FIRST=off` | the launch tab starts before the early window is made, as before (`SolaraCoreHost.mm`) |
| `SOLARA_LAUNCH_SPARE_RENDERER=off` | no spare renderer is started for the launch tab; its navigation launches one |
| `SOLARA_SCRIPT_LOADER_AT_ONCE=off` | a content-script loader made after extensions are ready waits one task to start (engine) |
| `SOLARA_SCRIPTS_WAIT_AT_RESPONSE=off` | a navigation waits for content scripts before its request, not before its commit (engine) |
| `SOLARA_SCROLL_FULL_RATE=off` | as in 0.2.38: main frames drop to 60 Hz during a scroll and right after input on a 120 Hz display (the engine's `solara_full_rate_after_input` is 0 s), and on battery Battery Saver's 30 Hz cap holds through scrolling and typing (no input monitor); `SOLARA_MAIN_FRAME_THROTTLE=off` turns the whole 60 Hz throttle off |
| `SOLARA_WALLET_PASSES=on` | Chrome's `AutofillAiWalletPrivatePasses` stays on, and every new tab asks LocalAuthentication about Touch ID |
| `SOLARA_WEBKIT_SIGN_IN=on` | Enables cookie transfer for sign-in when switching engines (`NativeEngineSignIn.swift`). |

## Staged rollout

A release can also reach people in steps: `scripts/release.sh <version> --phased <seconds>` and the release skill's step 5b.

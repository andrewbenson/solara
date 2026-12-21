# Swift workspace store

Start in `native/SolaraKit/Sources`. The app adapter is `packages/store/ios/NativeStore.swift`.
The TypeScript store in `apps/browser/test-fixtures` is a test reference.

## Getting the store

`apps/browser/macos/Solara-macOS/main.swift` calls `NativeStore.launchAtStartup()` before
`SolaraCoreHost.run`. The adapter acquires the data folder lock. It opens the database through
`Launcher.open` or `Launcher.openSafe`, sets up the store host and connects the page issuer.
A launch can hand off to another process. A failed open can leave the store unavailable.

On the main actor, read `NativeStoreHandle.store` for the current store. For edits, use
`WorkspaceWrites.store`. It returns nil if ownership is gone or the store is frozen.
Handle nil without writing. Use `subscribeLifecycle` to follow ownership and store changes.
It delivers the initial callback by default. Remove it with `unsubscribeLifecycle`.
Ownership loss increments `ownershipGeneration`. Recheck ownership, generation and the target
after an asynchronous operation.

## State and observation

`SolaraModel/BrowserState.swift` holds profiles, windows, tabs, groups, splits and peeks.
Use the order arrays for profile and window order. A tab's page facts live in `live`.
`SolaraModel/Entities.swift`, `Settings.swift` and `PageLive.swift` define the records.

| Need | API in `SolaraStore/Store.swift` |
| --- | --- |
| Consistent revision and state | Read `store.snapshot` once. |
| Current state | Read `store.state`. The published view is `store.displayState`. |
| Changes | Save the token from `store.subscribe { commit in … }`. Call `store.unsubscribe(token)` when done. |
| Changes since a revision | `store.catchUp(sinceRev:)` returns a patch sequence or a full snapshot. `patches(since:)` returns nil if the suffix is unavailable. |

The app sets `retainsReplicaHistory` to false. Never assume a particular revision is still available.
A commit carries its revision, origin, commands, change set, patch, effects, result, durability flag and state.
Use the commit's state when interpreting that revision.

## Commands

`SolaraStore/Command.swift` defines `Command`, the accepted names, argument decoding and effects.
`Command(json:)` rejects unknown names. Use a command when one exists. For example, on the main actor
with a current tab ID and a throwing caller, activate that tab with

```swift
guard let store = WorkspaceWrites.store else { return }
try store.dispatch(Command("activate", [.string(tabId)]))
```

| Command | Arguments in order |
| --- | --- |
| `newTab` | Window ID and optional options object. Read the new ID from `commit.result`. |
| `activate` | Tab ID |
| `navigate` | Tab ID, URL and optional object with `userInitiated` (defaults to true) |
| `closeTab` | Tab ID and optional successor ID |
| `pageReport` | Tab ID and a report object |

`dispatch` accepts one command or an array and returns a `Commit`. The default origin is `.native`.
Dispatch `syncPinsApply` and `settlePinChoices` individually. A batch containing `pageReport` can
produce multiple commits. Use `transact` for a sequence of changes to a `Session`.
`transactWhenFree` lets sync queue work while a user transaction is open. Read current state inside the closure.
Handle `StoreBusy` and `StorePersistenceRefused` at the caller.

| Change | Start in `SolaraStore` |
| --- | --- |
| Tab placement, windows and profiles | `Tabs.swift`, `Windows.swift`, `ProfileActions.swift` |
| Groups, splits and pins | `Groups.swift`, `Splits.swift`, `PinnedRows.swift`, `PinShare.swift` |
| User settings and config | `SettingsWrites.swift`, `ConfigApply.swift` |
| Menu targets and commands | `CommandRoute.swift`, `WorkspaceMenuCommand.swift`, `TabMenuPlan.swift` |
| Chrome tab strip | `ChromeTabs.swift`, `StripTransport.swift` and the app's `NativeChromeTabs.swift` |
| Pinned sync records | `SyncPinsCommand.swift`, `SyncPinnedApply.swift` and [the sync guide](sync.md) |

## Page reports, ownership and native events

`PageReports.swift` checks the tab, engine, navigation context and producer generation.
A `created` report needs a nonempty generation and the matching engine. A `gone` report can retire that
producer. Never reuse its generation for a replacement view. Late events can arrive after a move or close.
Keep the original generation and event sequence when forwarding a report.

See `PageReportTypes.swift` for the context and ready facts. `interpretPageReport` handles navigation,
media, downloads, discard, readiness, load errors and moves. `preparePageIssue` and `consumePageIssue`
separate a proposed action from the check that it still belongs to the page. Check current facts before
sleeping a tab. `packages/store/ios/NativeTabSleep.swift` connects sleep to the app.

## Persistence and quit

`SolaraPersistence/Launch.swift` defines the data folder and opens `solara.sqlite`.
It also names the legacy session and download files. `PersistenceWriter` in `Writer.swift` saves
workspace, settings and downloads. A safe launch can have no database. Check the flush result.
A successful dispatch alone gives no guarantee that the next launch will read the change.

`NativeStore.flushForQuit` calls `StoreHost.prepareTermination` with separate barrier and writer budgets.
The termination observer stops background services and calls `host.termination` with the checkpoint.
For a persistence change, test a complete quit and relaunch with the same scratch data.

## Internal URLs

`SolaraOmnibox/AppUrls.swift` maps app and engine URLs. `appUrlRoute` routes history, bookmarks
and downloads to app pages. It handles Settings and New Tab separately and passes other app hosts
to the engine through `toEngineUrl`. Keep raw bookmark URLs separate from navigation and display
conversion. See [the engine guide](engine-build.md) for canonicalization.

## Verification

Run `swift test -Xswiftc -DSOLARA_PROBES` in `native/SolaraKit`. For a hidden Debug build,
`scripts/agent/ac probe <data dir> driver.b '{"action":"workspaceSnapshot"}'` reads the revision and data.
Use [the test guide](testing.md) for app drivers and the release compile gate.

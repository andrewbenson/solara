# The `solara` command

The command is named after the identity: `solara` in Solara. This page uses the name the source still spells,
`solara`, for the command, its tarball and its paths. It drives a running Solara
from the terminal with Python and [pydoll](https://pydoll.tech) 3.0. It's a separate download, not part of
the app bundle. The app ships `install.sh`, and runs it when the user opts in from Settings > Agents > Terminal. Installation grants no access.

While a legacy DevTools client is connected, a pill floats over the bottom center of the page ("solara is controlling Solara · Stop"; Stop turns
the setting off; both names follow the identity). It overlays the page and never resizes it. It shows at the first connection and stays 3 s after the
last one closes, so a burst of commands shows one steady pill; turning the setting off hides it at once. One per
window: the focused pane of a split, the full screen page, or the Peek while one is open
(`apps/browser/src/components/CliControlPill.tsx`, `useCliIndicator` in `lib/cliControl.ts`).

Code: `apps/cli` (`solara_cli`, `install.sh`, `scripts/build.sh`). Dependencies are pinned with hashes in
`apps/cli/requirements.lock` (regenerate with `uv pip compile requirements.in --python-version 3.13
--python-platform aarch64-apple-darwin --generate-hashes --no-annotate --no-header -o requirements.lock`, then copy
the pins into `pyproject.toml`).

## The revamp (0.5.0)

The planned command and MCP server share one surface. Each tool is one command: the same name, arguments and JSON
result, served from one command table. A person types it, an agent reaches it over MCP, and agents will mostly use
MCP in the long term. Both talk to the app through a local control socket built in Swift.

- **Output.** Plain readable text by default, and `--json` on every command. MCP returns the same JSON.
- **Access.** The master switch starts off. New normal profiles and clients start at Read. The lower of the
  profile level and client cap wins. See [control levels and owner restrictions](control.md#dispatch-and-results).
- **Settings and shortcuts.** Solara reads live overrides from [config.json](config-files.md) and leaves the file
  untouched. The owner can use `solara config set` at the terminal with Settings validation. File overrides retain
  precedence. Access grants stay local to each Mac and can only be changed in Settings.
- **Event hooks.** Extend [hooks.json](hooks.md) with tab-open, download-finish and profile-switch events.
  Only owner-approved scripts under `~/.config/solara/hooks/` may run. Log every run.
- **Execution.** Only the owner's terminal key can use `solara exec`, subject to a Settings toggle. Coding agents
  with terminal access and Raycast still obey profile blocks and cannot use exec. A same-user shell can read local
  files, including browser data. These controls govern access through Solara.
- **MCP.** Agents use a Swift stdio helper bundled in Solara.app. Terminal installation is a separate opt-in.
- **Bug reports.** The app's Swift builder supplies the link, layout and crash summary when applicable.
- **New commands:**
  - windows: new, close, and moving a tab between windows;
  - switching profiles;
  - bookmarks and pins;
  - downloads (owner: yes to all; this one may land after the rest);
  - `solara config get|set|list`;
  - the current tab's URL or text to stdout, for piping.

### Starting, quitting and restarting

`solara start` opens Solara without agent access or a Terminal grant. It leaves an open
copy alone. Use `--background` to launch without taking focus. It waits up to 30 seconds.
A missing installation or a launch timeout returns 2.

`solara quit` (alias `solara stop`) and `solara restart` use the normal menu quit path,
including page and download prompts and session restore. For a running app, enable
**Allow agent access** and **Allow access from Terminal** in Settings > Agents and set
Terminal to Act or higher. Only the owner's Terminal can do this. If Solara is closed,
quit succeeds and restart behaves like start.

Both commands list interruptions like `solara update --restart`. Answering no leaves
Solara open and returns 0. Use `--yes` to skip the question, required without a terminal.
If Solara is still open after 60 seconds, check for a prompt. The command exits 2.
Restart waits for the old process to exit and for any staged update to install, then
opens the same bundle in the background unless Solara was frontmost.
All three accept `--json` for one result object on stdout. Prompts go to stderr.

### Updating the running app

Enable **Allow agent access** and **Allow access from Terminal** in Settings > Agents.
Only the terminal grant can check the app’s current channel with `solara update --check` (Read).
The check shows the available version, download size and highlights from the feed when available.
At Act or higher, `solara update` stages Sparkle’s verified update for the next quit.
A terminal shows download and unpacking progress, with speed and estimated time left
when enough samples are available. A spinner shows elapsed time when Solara has no
numbers to report. Redirected progress uses one line per stage on stderr.
Ctrl-C stops watching and exits 130. A download already in progress continues in Solara.
Run `solara update` again to rejoin it or retry after a failure.
`solara update --restart` also reports potential interruptions and asks for confirmation.
Use `--yes` for unattended restarts. A normal quit can still be cancelled in the app.
Keep the command running while it waits for Sparkle to replace the app. It reopens the
updated bundle in the background unless Solara was frontmost. The command shows
quit, installation and reopening progress, then the version and release link when available.
All three forms accept `--json` for a single result object on stdout. A current build exits 0. Open Solara first if the command exits 2.
Development and unsigned builds cannot update through the command.

### Legacy access

The legacy DevTools switch in Agents > Terminal retains the existing `cliControl` preference. It starts off and preserves explicit choices.
It grants broad browser access independently of agent permissions. The engine cannot limit
a Python session by profile or distinguish it from other DevTools clients. The separate
per-agent execution switch is unavailable. The legacy connection is used by `exec`
(including its helpers) and the Python MCP backend.
Explicit test endpoints are separate. Socket commands never retry through DevTools.

### Socket commands and rollout

Page script, tab, window, profile, sidebar, history, bookmark, download and config commands use the [local control service](control.md).
They need agent access on and a grant for the terminal.
Use `solara current url` or `solara current text` for piping. Truncated text warns on stderr.
Each [catalog row](../apps/cli/solara_cli/commands.json) has a `socket` flag. Enable it when the app
handler is ready. Until then existing commands keep the routes described below, and new commands stay
out of help. The owner-only `exec` session stays local pending separate authorization work. Its grant
is never a printable command result.

Socket commands accept `--data-dir DIR` and, except for script install and uninstall, `--json`.
Script test and list build their own JSON reports. Other JSON results omit the wire envelope. Listings include a nonnegative `blockedProfiles` count and
only visible rows. Plain text shows one count line when nonzero. Control errors leave stdout empty,
write a diagnostic to stderr and exit 2. There is no DevTools retry.

The following spellings are staged for the corresponding handlers. Use `solara --help` to see what
your installed version supports.

| Area | Socket spellings after cutover |
|---|---|
| Inventory | `tabs`, `profiles`, `windows`, `sidebar`, `history [QUERY]`, `find QUERY` retain the filters below. `pins`, `bookmarks` and `downloads` accept `--profile ID_OR_NAME`. |
| Page | `tab read ID` prints page text. `tab screenshot ID` prints base64 PNG data. `tab navigate ID URL` and `tab close ID` use the same Solara ID as every other tab command. Reading a sleeping tab reports that it is asleep. |
| Tabs | `open [URL | --search TEXT] [--window ID] [--profile ID_OR_NAME] [--background]`, `tab activate ID`, `tab reload ID [--bypass-cache]`, `tab duplicate ID`, `tab mute ID [--unmute]`, `tab sleep ID`, `tab pin ID`, `tab unpin ID`. These ID operands use sidebar IDs. |
| Bulk | `tab close-duplicates` and `tab sleep-idle [--minutes N]` accept `--window ID` and `--profile ID_OR_NAME`. The idle threshold defaults to 30 minutes. |
| Sidebar | `sidebar edit OPERATION` accepts named fields, for example `sidebar edit tab.move --id A --to-window W`. The friendly group, folder and tab edits below remain available. Use the separate destructive commands `group delete ID [--window ID]` and `folder delete ID [--window ID]`. Dissolving a folder keeps its pins. |
| Windows and profiles | `window new [--profile ID_OR_NAME]`, `window close ID`, `window move TAB_ID WINDOW_ID`, `profile switch PROFILE [--window ID]`. |
| Bookmarks and downloads | `bookmark add URL [--title TITLE] [--profile ID_OR_NAME]`, `bookmark rename ID TITLE`, `bookmark move ID PARENT_FOLDER_ID`, `bookmark remove ID`. Use folder IDs from `bookmarks` in the same bookmark catalog. Downloads show file names only. Use `download pause ID`, `download resume ID` or `download cancel ID`. |
| Settings | Owner terminal only. Use `config list`, `config get KEY` or `config set KEY JSON_VALUE`. Quote strings as JSON, for example `solara config set appearance '"dark"'`. Only approved preferences are exposed. A file override reports `config.json` and leaves both the file and the underlying preference unchanged. |
| Reports | Owner-only `bug` prints the app-built link without opening it. `--no-open` remains accepted. |

Bulk actions preview for everyone. Tab moves, sidebar edits and group or folder deletion apply immediately for the owner terminal and preview for other clients. Use `--apply` to commit
or `--dry-run` to request a preview explicitly. Only `open`, `tab activate`, `window new` and
`profile switch` accept `--focus` (alias `--activate`). Open defaults to the background.
Web URLs must use HTTP or HTTPS without credentials.

The hidden `--raycast` prefix selects a separate grant for the [Raycast](../extras/raycast-solara/README.md)
extension, which moves to it once these handlers are on. It requires JSON and never uses the owner or legacy routes.

Page titles, URLs and text go to a terminal without control characters (`terminal.py`). Pipes and files get
the exact text.

### Working inside a tab

Use the Solara ID from `solara tabs` in a loaded Chromium HTTP(S) tab. The blue cursor marks ongoing work. A reload, move or permission change can end a call. Check the outcome before retrying.

| Minimum | Command |
|---|---|
| Read | `solara tab console ID` or `solara tab network ID`. Both accept `--duration-ms 1000` (100–10000). Console previews may run getters. |
| Act | `solara tab click ID SELECTOR`, `solara tab type ID SELECTOR TEXT`, or `solara tab fill-form ID '{"selector":"input","value":"cats"}'`. Each CSS selector must match one element. Pass one JSON argument per field. Earlier changes can persist after an error. |
| Developer | `solara tab evaluate ID 'document.title'`, `solara tab emulate ID WIDTH HEIGHT [--mobile] [--duration-ms N]`, or `solara tab network ID --include-bodies`. |

Developer requires separate approval for the app and profile. Page JavaScript can read passwords and change content. Network headers and bodies can contain secrets even after redaction.

## Commands

- `solara exec [CODE | -] [-f FILE] [--data-dir DIR] [--port N] [--ws URL] [--timeout S] [--json]` runs Python with
  top-level `await`. In scope: `browser` (pydoll `Chrome`), `tab` (the page shown in Solara's last focused window,
  from `GET /solara/active?token=…` on the token path, so it holds while the window is covered; `--port`/`--ws` test
  servers fall back to visible and focused, else visible; with no page, as on New Tab, it's a placeholder that raises
  `NoPageTab` on first use), `tabs` (http, https, about, data and blob pages, plus what `new_tab` opens, minus
  the New Tab's prewarmed `about:blank`: on the token path every `about:blank` that isn't the active page, on test
  servers the hidden ones),
  `new_tab(url, background=True)`, `js(expression, tab=None)` (default: `tab`, else the last `new_tab`), `await pinned()`,
  `await history(days=1, limit=200, profile=None, domains=False)` (see Browsing data), `By`, `Key`,
  `asyncio`, pydoll's exports and its common exceptions. It prints the last expression's value. Exit 0 done, 1 the
  code raised or timed out (default 300 s), 2 Solara can't be reached or closed the browser socket (it watches the
  socket, so turning the setting off ends an idle run at once), 130 interrupted.
- `solara profiles [--json]` lists normal profile IDs and names; `solara windows [--profile ID|NAME] [--json]`
  lists their windows. Both accept `--data-dir DIR` and exclude private profiles and windows.
- `solara tabs [--profile ID|NAME] [--window ID] [--group ID] [--asleep|--awake] [--full] [--json]`
  lists Solara tab IDs, including sleeping tabs, without waking them. Filters combine. With agent access
  or CLI control enabled, use Copy Tab ID in the tab menu or command bar. The shortcut starts unassigned.
  Private tabs have no copy action. A selection copies one ID per line.
- `solara tabs --memory [--full] [--json]` adds available memory readings. The table shows sleeping tabs as
  `—` and unavailable readings as `?`. JSON keeps the Solara ID and exact byte counts.
- `solara find QUERY [--tabs] [--pins] [--history] [--profile ID|NAME] [--days N] [--limit N] [--json]`
  searches tab titles/URLs, pinned tabs and browsing history. No source flags selects all three; explicit flags
  select their union. Matching is literal and case-insensitive. JSON rows carry `source` (`tab`, `pin` or
  `history`). History defaults to seven days in `find` and one day in `history`; both default to 200 rows.
  `--days` must be finite, greater than zero and at most 365; `--limit` accepts integers from 1 through 500.
- `solara history [QUERY] [--days N] [--limit N] [--profile ID|NAME] [--domains] [--json]`
  reads recent history from permitted profiles. Use `--domains` to group by domain.
- `solara open [URL | --search TEXT] [--background | --focus | --activate] [--profile ID|NAME] [--window ID] [--json]`
  opens a blank New Tab with no input. Pass an HTTP(S) address or search with the destination profile’s engine. It opens a background tab by default and returns its Solara ID. A window and profile supplied together must match.
- `solara tab activate|close|reload|duplicate|mute|sleep ID` takes the ID from `solara tabs`.
  Activation selects the tab in its window. Add `--focus` to bring Solara forward.
- `solara tab close-duplicates` compares URLs within each window and profile and preserves pinned and active tabs.
  `solara tab sleep-idle --minutes N` uses the last activation time and checks sleep eligibility before discard.
  Both preview by default. Pass `--apply` to change the tabs.
- `solara sidebar`, `solara group create|rename|delete`, `solara folder create|rename|delete`, and
  `solara tab move|pin|unpin|rename|reorder` arrange the sidebar (see below).
- `solara skills install --target general|codex|claude-code|cursor|opencode [--target …] [--project]` installs the
  agent skill (`solara_cli/skill` with its legacy and pydoll references) into `~/.agents/skills` (general, codex),
  `~/.claude/skills`, `~/.cursor/skills` or `~/.config/opencode/skills`; with `--project`, into `./.agents/skills`,
  `./.claude/skills`, `./.cursor/skills` or `./.opencode/skills`. It replaces only its own `solara` folder.
  With Terminal enabled above Off, Settings > Agents > Terminal offers the same user-level skill for detected
  Claude Code, Codex and Cursor installations. Review the destination and files before installing or updating.
  Update replaces the whole folder, including edits. Remove deletes the skill folder. Both check the
  `SKILL.md` name header. An unrelated folder or symlink is left alone. No MCP registration is needed.
- `solara mcp [--data-dir DIR] [--profiles A,B] [--allow-actions]` serves MCP tools over stdio for agents such as
  Claude Code, Codex and Cursor. It uses only the existing token control path and Settings opt-in, with no new
  listener. The default tools list tab memory and the sidebar, read tab text/title/URL and screenshots, and read
  history. `--allow-actions` adds background open, navigate, close, sidebar arrangement and a separate destructive
  `delete_group` tool. Sidebar arrangement and group deletion support `dry_run`, which defaults to true.
  `--profiles` limits profile visibility and action operands; scoped open is refused because the existing endpoint
  cannot select a profile atomically. Results mark browser content untrusted and cap its size. Arbitrary `exec`
  is never exposed. See [cli-mcp.md](cli-mcp.md) for schemas, limits and the threat model.
- `solara mcp install --target claude-code|codex|cursor [--project] [--dry-run]` registers a read-only `solara mcp` entry and
  prints its destination and entry. `--dry-run` previews without writing; changing an existing file first saves a
  private sibling backup and prints its path. Claude Code uses `~/.claude.json` or project `.mcp.json`; Codex uses
  `~/.codex/config.toml` or project `.codex/config.toml`; Cursor uses `~/.cursor/mcp.json` or project
  `.cursor/mcp.json`. It preserves unrelated entries and refuses a different entry named `solara`. Install does
  not enable control or actions. The `solara` executable must be on the client's PATH; clients keep their own
  project trust and MCP approval rules. Existing customized entries are left for the user to edit. An existing
  Codex inline `mcp_servers` table is refused when adding a subtable would require rewriting unrelated settings.
- `solara scripts new|test|install|uninstall|list` writes, tests and installs userscripts (see Userscripts).
- `solara bug [--no-open] [--json]` prints the running app’s issue link with the version, build, macOS,
  Mac model and layout. It never opens a page or submits the form.
- `solara --version`, `solara --help`, `solara exec --help`, `solara scripts <command> --help`.

`exec` never quits Solara: it refuses `browser.stop()`, and every WebSocket it opens checks each outgoing message (and
refuses fragmented sends), so
`Browser.close`, `Browser.crash` and `Browser.crashGpuProcess` never leave the process, whether sent one at a time, in
an `execute_commands` batch (checked whole before anything is sent) or straight on the socket. On exit (normal, an
exception or Ctrl-C) it closes only its own page and browser WebSockets. Its WebSockets always connect directly,
ignoring `http_proxy`, `ws_proxy` and the like, so no proxy sees the token.

Read-only MCP by default and excluding arbitrary `exec` from MCP are our recommendations. They are enforced by the
Solara server; client trust and tool approval settings remain the user’s choice. Standalone `solara exec` stays
available for terminal automation the user authorizes.

## Arranging the sidebar

These commands follow the existing noun/verb style used by `scripts`. Use `solara sidebar [--json] [--data-dir DIR]`
to list the native IDs of normal profiles, windows, tabs, groups and folders. These are the same canonical sidebar IDs used by
`tabs --json` and `tab` actions; a DevTools `targetId` is a separate identifier. Sleeping tabs are included without waking them. Private profiles and windows
are excluded from the inventory and refused as sources or destinations of every edit.

Every edit below accepts `--dry-run`, `--json` and `--data-dir DIR`. Dry-run validates the same IDs and boundaries
and prints the proposed change, without dispatching an action, allocating IDs or changing the store revision.
It still requires a running app with control enabled. JSON returns `operation`, `dryRun`, `changes` (a list of
change descriptions), and `id` for a newly created group or folder. Text prints the descriptions and any new ID.

Sidebar params are limited to 65,536 bytes of serialized JSON before the native handler runs. Names, titles and
profile-name destinations accept at most 256 Unicode scalars; IDs accept 1–256 ASCII letters, digits or `._:@-`.
An explicit tab list accepts at most 500 entries before deduplication and at most 500 tabs after split-row expansion.
These limits apply equally to dry-run and real edits; invalid input is rejected before dispatch. Text is never
silently shortened or trimmed. Folder names with leading or trailing whitespace are refused because the existing
folder action would trim them. An empty tab title clears its custom title.

Inventory never refuses a listing because a stored value exceeds a write limit. Returned titles and names are
capped at 1,024 Unicode scalars, URLs at 8,192, IDs at 256 and colors at 32. A row with a capped value has
`"truncated": true` in JSON and an ellipsis (`…`) in text. The stored value stays intact, including long page titles
and data URLs; these read caps do not change the edit limits above.

The inventory has a fixed 262,144-byte budget, including Chromium JSON escaping and the protocol envelope.
`sidebar --json` prints compact JSON to keep its output within the same budget. It returns fewer rows as needed, with a top-level
`more` object giving the number omitted from each of `profiles`, `windows`, `tabs`, `groups` and `folders`.
Text prints these as, for example, `(17 more tabs)`. Each row lists at most 500 `tabIds`, with omitted membership
counts in that row's `more` object (`{"tabIds": 42}`), `truncated: true`, and `(42 more tabIds)` in text.
IDs referenced by returned rows can belong to omitted rows. Listing never changes state or wakes sleeping tabs.
Other request strings remain bounded: operation names to 64 scalars and colors to 32, with only the listed
operations and colors accepted.

```sh
solara group create Research --color blue --tabs t_1 t_2
solara folder create Tools --tabs t_3 t_4
solara tab move t_5 --to-group g_1
solara tab move t_5 --to-folder tf_1
solara tab pin t_5
solara tab unpin t_5
solara tab rename t_5 "Daily reading"
solara tab reorder t_5 --before t_6
solara tab reorder t_5 --after t_6
solara tab move t_5 --to-window w_2
solara tab move t_5 --to-profile Work
solara group rename g_1 Reading
solara group delete g_1
solara folder rename tf_1 "Daily tools"
solara folder delete tf_1
solara tab move t_5 --to-window w_2 --dry-run --json
```

A group is an unpinned sidebar group; a folder is a Top Apps tile folder, whose tabs become pinned tiles.
Creation takes an optional `--tabs ID [ID ...]`. When omitted it uses the active tab of the focused regular window,
or the window named with `--window ID`; it errors if there is no active tab. The store has no empty group or empty
folder model. Tabs supplied together must belong to one window and profile. Colors are `grey`, `blue`, `red`,
`yellow`, `green`, `pink`, `purple`, `cyan`, `orange`, `none` (transparent) or `neutral`.

Deleting a group uses the sidebar's Delete Group action, closing its tabs. Deleting a folder dissolves the folder
and keeps its pinned tabs. Reordering follows sidebar row semantics, so split panes move together. The app refuses
placements that cannot be represented by the existing action rather than silently ignoring them. Profile names
must identify one normal profile. A profile move calls the existing `moveTabToProfile` action: the tab starts a fresh
navigation in that profile, using its cookies and session; it does not transfer page state or profile data.

Sidebar commands use only `SolaraControl.json`, resolved as described below. `--port`, `--ws` and `$SOLARA_CDP_URL`
are refused. They send `Solara.sidebar` on the token browser WebSocket; page connections and attached sessions cannot
call it. The app requires native workspace ownership, control on and safe mode off, and runs the same native store
commands as sidebar edits, with their normal UI, sync and undo behavior. An older engine without the method reports
an error. No request is retried automatically: after a timeout or disconnect, inspect `sidebar` before repeating an
edit whose outcome is unknown. Exit 0 means success, 1 a refused/invalid edit or output error, 2 a connection,
control-file or invalid-response error, and 130 interrupted. The request deadline is 10 s, followed by bounded socket
cleanup.

## Browsing data

For daily reports, `exec` has two helpers that read files in Solara's data dir. They're coroutines that run in a daemon
thread with one 20 s deadline from the call (the session read, the snapshot, every SQLite connection through a
progress handler that aborts past it, row fetching capped at 200,000), so the event loop and the browser socket stay
live (`await history()`; a bare last expression is awaited anyway), `exec --timeout` returns promptly even if a call
is stuck, and the worker deletes its temp snapshot in its own `finally`. At exit a hook sets a closing flag first
(workers check it before making a temp folder and at every backup or copy step), waits up to 1 s for live workers,
then deletes any temp folder still registered. The data dir is the token path's
(`--data-dir`, `$SOLARA_DATA_DIR`, else the installed app's); with `--port`, `--ws` or `$SOLARA_CDP_URL` it's only
`--data-dir` or `$SOLARA_DATA_DIR`, and without one they raise `BrowsingDataError`. Both run the same
`SolaraControl.json` checks as the token path first (regular file, owned, 0600, live pid), so they work only while
Solara runs with control on. Neither reads cookies, passwords, Login Data or Web Data.

- `await pinned()` reads `<data dir>/session.json` (the app's persisted state, `apps/browser/src/lib/persist.ts`) and returns
  one dict per pin: `title` (custom title first), `url` (else the pinned URL), `pinned_url`, `kind` (`favorite` for a
  tile, `pinned` for a tab in a pinned folder), `folder`, `profile` (its name) and `parked` (pins of a profile no
  window shows, from `parkedPins`). Pins mirrored across windows count once. Incognito profiles are skipped.
- `await history(days=1, limit=200, profile=None, domains=False)` reads Chromium's `History` for each `Default` and
  `Profile <id>` folder under `<data dir>/Chromium/` (never incognito, guest or system profiles; `profile` must be a
  profile name or one of those folder names, never a path). Rows per URL, newest first: `url`, `title`, `visits` in
  the window, `total_visits`, `last_visit` (ISO 8601, local time), `profile`. Only http(s) pages; subframe
  navigations and hidden URLs are left out. `domains=True` rolls rows up per domain (`domain`, `visits`, `pages`,
  `last_visit`, `top_title`, `profile`), most visited first. It never touches the live file for writing: it opens it
  read-only (`mode=ro`) and copies it with SQLite's backup API into a private temp dir; the progress callback ends
  the backup once 0.5 s have passed. Chromium keeps `History` exclusively locked while Solara runs, so that usually
  fails, and it falls back to copying `History` plus its `-wal`/`-journal` (no symlinks, regular files only), checking
  the copy opens, up to 3 tries. A copy taken mid-write can miss the last few visits. The copy checks the deadline
  between 1 MB chunks.

## Userscripts

`solara scripts` runs Violentmonkey-style userscripts written in TypeScript or JavaScript. A `.user.js` from
Violentmonkey or Tampermonkey works as is. Keys read from the `// ==UserScript==` block: `@name` (the id is its slug),
`@namespace`, `@version`, `@description`, `@match`/`@exclude-match` (Chrome match patterns for content scripts:
`*`, `http`, `https`, `file`, `ftp` schemes, checked when parsed the way `URLPattern::Parse` does, a bit stricter:
hosts canonicalized as the browser does: lowercase, IDN to punycode (refused when it has ß, ς or a joiner, which
IDNA versions treat differently), WHATWG IPv4 forms like `127.1` or `2130706433` to dotted, compressed IPv6, no `%`
anywhere (so no IPv6 scope ids); ports 0 to 65535 without leading zeros and none with scheme `*`),
`@include`/`@exclude` (globs over the whole URL with `base::MatchPattern`: `*` any run, `?` zero or one character,
`\` escapes, matched left to right without backtracking; regexes are refused),
`@run-at` (`document-start`, `document-end` default, `document-idle`), `@inject-into` (`page` default and `auto` run
in the page's world, `content` in an isolated world), `@noframes`. `@grant` other than `none`, `@require` and
`@resource` are ignored with a warning. `@match` and `@include` add up, as in Violentmonkey.

Builds go through esbuild: `--bundle --format=iife --platform=browser --target=chrome130 --tsconfig-raw={}`, not
minified, so relative imports bundle in and no `tsconfig.json` is read (no `paths` aliases). Types are stripped, not
checked. Every input esbuild reports in its metafile must be a `.ts .tsx .mts .cts .js .jsx .mjs .cjs .css` source
(JSON, text and other loader types are refused), a regular file with no other hard links, and inside the script's
own folder tree; nothing may come from Solara's data dir (the `--data-dir`/`$SOLARA_DATA_DIR` one and the installed
app's), even inside the tree. Both are decided by file identity (`st_dev`, `st_ino` of each ancestor after
resolving symlinks), not by path spelling, since APFS is case-insensitive. A script directly in the home folder or
`/` may import nothing. Otherwise the build fails
before anything is injected or published, so a script can't bundle `SolaraControl.json` or other files and send
them to a page. `data:` imports are allowed. The tarball ships esbuild in `solara_cli/bin/esbuild` and an installed
CLI uses only that one; from the repo (`python -m solara_cli`) it falls back to
`node_modules/@esbuild/darwin-arm64/bin/esbuild` in a parent folder of the package, then `esbuild` on PATH. It never
looks in the cwd.

- `solara scripts new NAME [--match PATTERN]…` writes `NAME.user.ts` in the cwd (default match
  `https://example.com/*`), never over an existing file.
- `solara scripts test FILE [--url URL] [--expect JS] [--wait S] [--screenshot PATH] [--keep] [--json] [--data-dir DIR]`
  needs Developer for Terminal and the current normal profile. Solara opens its own background HTTP(S) tab.
  Use a concrete URL or let the command choose one from the metadata. The test waits for load, then runs in the
  page world in matching frames it can reach, respecting `@noframes`. It never registers a permanent extension.
  Matching is a port of Chromium's
  `URLPattern::MatchesURL` (`extensions/common/url_pattern.cc`) and `base::MatchPattern` (`base/strings/pattern.cc`)
  in both the wrapper and Python: canonical hosts without trailing dots (`*.` takes subdomains, never of IP
  addresses), the effective port (`:443` matches `https://example.com/`; no port matches any), the path plus query
  unescaped by `UnescapeURLComponent`'s `NORMAL` rule, including its full list of characters left escaped (BiDi
  controls, spaces, default-ignorable and format characters, lock emoji) (`/café/*` matches `/caf%C3%A9`), with a
  raw fallback, and `/foo/*`
  matching `/foo`. `apps/cli/tests` runs both against cases taken from `url_pattern_unittest.cc` and
  `pattern_unittest.cc`, and they agreed with a real Solara on the glob and percent-encoding cases. Console output and uncaught exceptions count
  as the script's when a stack frame is the script's `sourceURL`; positions map back to the sources through esbuild's
  source map. The test observes console calls and page errors during the run. For `--wait` seconds (default two)
  it retries the awaited page expression every 100 ms until truthy and keeps listening for errors. It saves a
  viewport PNG on request and closes its tab unless `--keep`. Exit 0 means the script ran without uncaught
  exceptions and the optional expectation passed, 1 means build or test failure, 2 means control or access failure.
- `solara scripts install FILE [--data-dir DIR]` needs Developer for Terminal and every normal profile,
  including unloaded profiles and profiles sharing an engine. Installing the same name updates it.
- `solara scripts list [--json] [--data-dir DIR]` needs Read for Terminal. The script inventory is shared.
  Profile status is withheld when any normal profile is unreadable.
- `solara scripts uninstall NAME [--data-dir DIR]` removes by name or id. Only the master and Terminal switches
  are required, even after lowering levels to Off. Explicit removal is the way to stop an installed script.

All four use the local control socket. They ignore `SOLARA_CDP_URL`, reject `--port` and `--ws` and never retry
through DevTools. **Approved scripts are yours and keep running in normal profiles even if you turn agent access off entirely.**
Safe mode pauses loading. On the first normal launch after upgrading, Solara keeps a previously loaded
generation if Legacy access was on and the last matching status shows a loaded or disabled copy.
Otherwise the files stay on disk and `scripts list` asks you to install them again. Enabling Legacy later
does not approve them. Reinstall each script you want to run from its trusted source.

### Test limits and the legacy runner

The page tool evaluates up to 16 KiB including the wrapper. A test after load cannot reproduce exact
`@run-at` timing, early errors or cross-origin injection. Only existing accessible web frames participate,
and child frame policy can prevent evaluation. The page can interfere with console and error capture.
Installed scripts retain Chromium’s timing, frame and world rules.

For a separately authorized comparison of those features with Legacy access enabled, save this as
`compare.py` and use `solara exec -f compare.py --json` with the same data directory selected through
`SOLARA_DATA_DIR`. This uses the original pre-navigation runner. Never use it to override a denial.

```python
from solara_cli.endpoint import data_root, require_control
from solara_cli.scripts_test import run_test
from solara_cli.userscript import build
root = data_root()
script = build("example.user.ts", sourcemap=True, data_dirs=[root])
report = await run_test(script, "https://example.com/", require_control(root), None, 2, None, False)
report.to_dict()
```

### Install contract with the app

The data dir is `--data-dir`, else `$SOLARA_DATA_DIR`, else `~/Library/Application Support/network.benson.solara`.

1. The CLI takes an exclusive `flock` on `<data dir>/Scripts/.lock` (polled, 30 s deadline). The app takes a shared
   one while it reads and validates. `Scripts/`, `Scripts/scripts/`, record folders and `published/` must be real
   folders the user owns: each is opened with `O_NOFOLLOW`, and everything below works relative to those folder
   descriptors (`renameatx_np`, `openat`, `rmtree(dir_fd=)`), so a planted symlink is refused, not followed.
2. It keeps its record in `Scripts/scripts/<id>/`: `meta.json` (the parsed metadata, `id`, `world`, `source_file`,
   `installed_at`, `updated_at`), `script.js` (the build) and `source.<ext>` (a copy of the entry file). A new record
   is staged in a temp sibling and only swapped in after the extension built from it validated and was published; if
   that swap fails, the previous extension is swapped back.
3. It regenerates `Scripts/published/` in a temp sibling: `manifest.json` with only `manifest_version` 3, `name`
   `<product> Scripts` ("Solara Scripts"), `version` (`1.<generation / 65536>.<generation % 65536>`), `description` and `content_scripts`;
   `js/<id>.js`; and `generation`. Each content script entry has exactly `matches`, `exclude_matches`,
   `include_globs`, `exclude_globs`, `js`, `run_at`, `all_frames` (false with `@noframes`) and `world` (`MAIN` or
   `ISOLATED`). The whole manifest is checked (keys, every pattern and glob, files, values) before it's published, so
   one bad script can't make the shared extension unloadable, along with the engine's limits: at most 256 content
   script entries, 256 files per entry, 512 distinct files, and a 256 KB manifest. A script with `@match` gets one entry; one with `@include` gets an entry with `matches` `*://*/*` and
   the globs, excluding its `@match` patterns so no page runs it twice. Entries follow install order. When
   `published/` exists the new folder replaces it with `renamex_np(RENAME_SWAP)` and the old one is deleted, so the
   path never goes missing; a plain rename only when there's none. With no scripts left, `published/` is removed.
4. Under the lock, the command sends the staged folder name, generation and SHA-256 digest to the app.
   Solara reads the stage independently, checks live access and records its approval in `ScriptApproval.json`
   alongside `AgentGrants.json`. Uninstall can only drop a script and retain identical code and rules, or
   remove the extension entirely. The CLI checks the receipt and files before replacing `published/`.
5. The CLI writes `Scripts/generation` by atomic rename. The number increases beyond both on-disk
   generations and the last status. With full installation access, `list` can finish an interrupted
   generation marker for an approved publication. It never approves a rebuild. Any repair message goes
   in the `repaired` field of `list --json`. A mismatch appears in `status.error` even when profile
   details are hidden. Individual dormant records carry `needsInstall`.
6. Before Chromium starts and during reconciliation, Solara checks the published snapshot against the
   approval and writes the checked bytes into a separate private copy at `Scripts/extension/`, the path
   reserved by the engine. A changed generation, link, extra file or digest mismatch prevents loading.
   The app limits the combined JavaScript snapshot to 256 MiB.
7. The CLI drops the lock, then polls `Scripts/status.json` for up to 10 s: `{"generation": N, "profiles": {"<profile>":
   {"ok": true} | {"error": "…"} | {"disabled": true} | {"removed": true}}}`; `removed` means no scripts are left and the extension is gone from that profile. Exit 0 when every profile loaded or is turned off, 1 on any
   error, 3 when Solara didn't report in 10 s (the outcome is unknown; it may still be loading), and 0 with "loads on
   its next launch" when Solara quit or turned control off while it waited. A newer generation in `status.json` means
   another change replaced this one, and its result is printed.

## How legacy DevTools finds Solara

1. `--ws URL`, a browser WebSocket URL.
2. `--port N`, a plain DevTools server on 127.0.0.1 (`/json/version`). For test servers only.
3. `$SOLARA_CDP_URL`, like `--ws`.
4. `<data dir>/Chromium/SolaraControl.json`, with `--data-dir` or `$SOLARA_DATA_DIR`, else the installed app's
   `~/Library/Application Support/network.benson.solara/Chromium/SolaraControl.json`.

The active-page route is `GET http://127.0.0.1:P/solara/active?token=<token>`: `{"targetId": "<id>"}`, or `null` when
New Tab or a Solara view is showing; anything else is a 404. The CLI calls it directly (no proxy, no Origin header)
with the token redacted like everywhere else, and falls back to the visibility check if it fails.

The tabs route is `GET http://127.0.0.1:P/solara/tabs?token=<token>`. It returns a JSON list; each entry has
`targetId` (DevTools target ID), `title`, `url`, `profile` (display name), `discarded` (boolean), and `bytes`
(private footprint in bytes, or null for a sleeping tab or an unavailable reading). It uses the same resource
attribution and exclusive-process fallback as the sidebar hover card's `ac_tabs_memory`, rather than JS heap
size or a renderer-process total assigned to every tab. Shared resources and missing readings mean the footer is
the sum of tab readings, not the whole browser's memory. Measurements can change between requests.

This route has the same token, GET-only, no-Origin and loopback restrictions as `/solara/active` and is unavailable
on a plain DevTools server. It exposes metadata for every actual normal-profile tab, including file and Chrome
pages, without granting script access to those pages. It does not enumerate extension workers, subframes or
internal helper windows. The CLI sends no Origin, bypasses proxies, refuses redirects, validates responses, and
redacts the token; an error never falls back to another inventory. `tabs --memory --json` and `tab_memory()` preserve complete
titles and URLs, which can contain sensitive page information, while the text table removes terminal control
characters and shortens fields for display.

The app writes `SolaraControl.json` when the setting is on:
`{"port":P,"browser":"/devtools/browser/<guid>","token":"…","pid":…,"generation":N}`. The CLI opens it without
following links and trusts it only when it's a regular file the user owns, mode 0600, and `pid` is alive. It connects
to `ws://127.0.0.1:P<browser>?token=<token>`; pydoll keeps the query on every `/devtools/page/<id>` URL, so page
sockets carry the token too. A missing, stale or unsafe file, or a refused connection, prints one line and exits 2:
`Solara isn't running, or "Legacy access for solara exec" is off in Settings.` There's no port scanning and no
`/json` fallback on this path. The token never reaches the output: stdout and stderr are redacted as a stream (a token
split across writes is held back until it's complete), and so are log records and everything a logging handler
formats, tracebacks included. pydoll's loggers stay at ERROR. The stream holds back only a tail that could start a
registered token and releases everything on `flush()`, at exit and on SIGTERM or SIGHUP (exit 143). A token printed in
two parts with an explicit flush between them gets through; that gap is accepted.

## Install and upgrade

`install.sh [--version V] [--sha256 DIGEST] [--product NAME] [--repo OWNER/REPO] [--uninstall]` (run with `/bin/sh`;
`--help`). `--product` (default `Solara`) names the app the command drives, and the command is that name in lowercase;
`--repo` (default `andrewbenson/solara`) is where it downloads from. The app passes its own `CFBundleName` and
`ACReleaseRepo`, so the build installs its own command. The paths here retain the source spelling.

- Downloads `https://github.com/<repo>/releases/download/v<V>/solara-cli-<V>-macos-arm64.tar.gz` (https only)
  into a private temp dir; it runs on Apple silicon only and stops with an error anywhere else. Without `--version` it
  takes the latest release that has the asset. `--sha256` is the only
  digest it trusts (the app passes `Solara.app/Contents/Resources/solara-cli.sha256`, which the signed bundle pins), and
  a download needs it: a `.sha256` from the same release would only prove the tarball came from wherever the tarball
  came from. Only a `file://` `SOLARA_CLI_URL` (tests) may go without it, reading `<url>.sha256`. A Debug build has no
  pinned digest, so it installs only that way.
- Verifies the digest, refuses entries outside `solara-cli-<V>/`, `..` paths, hard links and links pointing outside the
  tree, plus names with control characters, backslashes or ` -> `, extracts to `$SOLARA_CLI_HOME/<V>.partial`, checks
  the extracted tree again (`find`, no line parsing), checks that its `bin/solara --version` says `<command> <V>` (a
  tarball baked for another app is refused), renames it to `<V>`, and swaps `current` atomically.
- It keeps the current and the previous version, and any version a running `solara` uses: `solara_cli` writes
  `<V>/.leases/<pid>` when it starts (from the launcher or `python -m solara_cli`) and removes it at exit. A lease
  counts only while a process with that pid runs and started no later than the lease was written (`ps -o lstart`
  against the lease's mtime), so a reused pid doesn't pin a version.
- Links `$SOLARA_CLI_BIN_DIR/<command>` (default `~/.local/bin/solara`) to `current/bin/solara`. It replaces only a link that
  already points into `$SOLARA_CLI_HOME` and refuses anything else. With the default bin dir off the login shell's
  PATH, it adds `export PATH="$HOME/.local/bin:$PATH"` to `~/.zprofile` once.
- A version that is already current is a no-op. Two runs never overlap: each takes a flock on
  `$SOLARA_CLI_HOME/.lock` through fd 9 (`/usr/bin/lockf -s -t 120 9`). The kernel drops it when the run exits, even on
  SIGKILL; a run that waits 120 s prints `error another install is still running`. Uninstall leaves the empty `.lock`
  file, since deleting a lock file other runs may have open would split the lock.
- Output for the app, one line each: `step resolve|download|verify|install|link`, `version <v>`, `path <rc file>`,
  then `installed <bin path>` or `uninstalled`, or `error <message>` with exit 1.

`$SOLARA_CLI_HOME` defaults to `~/Library/Application Support/<product>/CLI`. The installed version is
`basename "$(readlink "$SOLARA_CLI_HOME/current")"`; the app reads that link to decide whether to upgrade, and after an
app update it runs `install.sh --version <app version> --sha256 <pinned digest>` in the background. The CLI never
updates itself.

## Build and release

`apps/cli/scripts/build.sh <version> <out dir>` writes `solara-cli-<version>-macos-arm64.tar.gz` and its `.sha256`:
python-build-standalone CPython 3.13 (release and sha256 pinned in the script), the locked dependencies and
`solara_cli` in its site-packages, pruned of tests, idlelib, Tk, ensurepip, the unused libpython dylib and
`__pycache__`, plus `bin/solara`, an sh launcher that resolves its links and runs `python3 -I -m solara_cli`, and
esbuild (the npm `@esbuild/darwin-arm64` tarball, version, sha256 and sha512 pinned in the script) in
`solara_cli/bin/esbuild`. About 18 MB; 52 MB installed. `solara --version` takes about 10 ms; the first `exec` about 1 s while Python writes its
bytecode cache, later ones about 0.15 s.

It bakes the app's identity into `solara_cli/identity.py` (product, command, bundle id, release repo): from
`AC_PRODUCT_NAME`, `AC_BUNDLE_ID` and `AC_RELEASE_REPO` in the environment, else from `scripts/identity.sh`. The
committed `identity.py` still holds the source spelling until the mechanical rename.

## Product identity

The CLI uses the product, command, bundle id and release repo from `identity.py`. Help text interpolates the
product and command directly. Skill installation copies its Markdown source verbatim; it has no runtime brand
rewrite. The source text still spells Solara/solara until the mechanical rename. The asset name, its
`solara-cli-<V>/` folder, `bin/solara` inside it and the `solara_cli` package keep their current names.

`scripts/release.sh` builds it into the release's dist dir after the export, passing the release's identity, and writes its digest to
`Solara.app/Contents/Resources/solara-cli.sha256` before the app is signed. The release skill's `publish.sh` uploads the
tarball and its `.sha256`.

## Test

Never against the real home. A hidden instance's plain DevTools port works with `--port`:

```sh
scripts/agent/ac launch <Solara.dev.app> --data <absolute-workbench-dir>/data --onboarded
solara exec --port <port> 't = await new_tab("https://example.com"); await t.title()'
scripts/agent/ac quit <absolute-workbench-dir>/data
```

The `SolaraControl.json` path needs the app's token server: Chrome's plain server accepts `?token=` on the browser
socket but answers 500 on page sockets with a query. For the installer, set `$SCRATCH` to an absolute
workbench task directory first:

```sh
apps/cli/scripts/build.sh 0.0.1 "$SCRATCH/cli-out"
HOME="$SCRATCH/cli-home" SOLARA_CLI_URL="file://$SCRATCH/cli-out/solara-cli-0.0.1-macos-arm64.tar.gz" \
  /bin/sh apps/cli/install.sh
HOME="$SCRATCH/cli-home" solara skills install --target claude-code
```

Solara's tarball installs with `--product Solara --repo andrewbenson/solara`, which makes `~/.local/bin/solara`
under that `HOME`. `apps/cli/tests/test_identity.py` covers the current product, verbatim skill installation and
the Solara installer: `PYTHONPATH=apps/cli python3 -m unittest discover -s apps/cli/tests`.

Exercise scripts in a hidden scratch instance with Terminal enabled and Legacy access off. For the separate
legacy runner comparison use the token server with Legacy access enabled and no remote debugging port.
Unit tests (matching parity with node, import confinement, store rollback and recovery, symlink refusal):
`python -m unittest discover -s apps/cli/tests` with the locked dependencies installed.

The sidebar driver is `node apps/browser/scripts/cli-sidebar-test.mjs <Debug Solara.app> [--python=/path/to/python]`
(with the CLI's locked Python dependencies installed). It launches a hidden scratch instance on the token-control
path, exercises each edit with dry-run first, compares native workspace snapshots, checks unknown/private refusals
and bulk atomicity, and checks that turning control off prevents edits. `--keep-data` retains its fixture.

The convenience-command driver requires an absolute scratch directory and verifies that the supplied app has
bundle ID `network.benson.solara.dev` before launching it hidden:

```sh
node apps/browser/scripts/cli-commands-test.mjs <Release-Solara.dev.app> \
  --scratch=<absolute-workbench-dir> --python=<python-with-locked-CLI-dependencies>
```

It covers canonical inventory IDs, filters, selected find sources, per-profile history, background open,
unsupported-action refusals with state invariance, duplicate preview and Settings revocation. It accepts
`--bundle=/absolute/main.jsbundle` to serve a frozen JS bundle without starting Metro; a bundled Release app
needs neither Metro nor that flag. `--keep-data` retains the fixture. Successful activate, close, reload,
duplicate, mute, sleep and idle cleanup still need app capabilities described above and are not claimed by this test.

# Local control v1

The Swift listener handles the enabled socket rows in commands.json. The Agents master switch and terminal grant start off. Install the command in Settings > Agents > Terminal.

Only the owner terminal can use `update_check` and `update_status` (Read), `update` and `update_restart` (Act). These are app-wide operations. Poll status to join work without replaying a mutation. Restart requires the exact staged build, and the app follows its normal quit path. The command waits for Sparkle to install that build before reopening the bundle.

The CLI checks running applications by bundle ID through AppKit. `solara start` uses
Launch Services without a socket or grant. The owner-only `quit` and `restart` rows
require Terminal at Act or higher on both calls and are unavailable to MCP and Raycast.
An empty argument object requests the update interruption counts, process ID (`pid`)
and listener UUID (`instance`). Even with `--yes`, the CLI sends that UUID back to the
same command. A different listener returns `not_found` without quitting. The app replies
with `quitting`, its bundle path, frontmost state and staged or current build, then
requests a normal quit. The CLI waits up to 60 seconds for the reported PID to exit.
Restart checks the bundle version before reopening, as for `update_restart`.

The listener admits eight connections at a time. It reads the focused Chromium HTTP(S) page without waking a sleeping tab. Text is capped at 524288 UTF-8 bytes on a Unicode scalar boundary. The terminal grant uses the reserved client name `terminal`. Credentials last for the listener lifetime. Rotate Key in Settings > Agents replaces one credential and ends its pending calls. The terminal credential is published in `cli.key`. Settings registers each MCP app with a fresh UUID. The UUID selects a mode-0600 file named UUID.key in Control. Only the data root and UUID go in the client configuration. Keys rotate at listener startup. Removal closes pending calls and deletes the credential. Adding the same app again uses a different UUID.

Raycast uses the reserved client name `raycast` without an MCP registration. Its separate `Control/raycast.key` follows the same private-file and rotation rules as `cli.key`. Installing Raycast grants nothing. Add it in Settings > Agents > Apps to start at Read. Removal deletes the key and ends pending calls. Owner commands and execution are unavailable.

The `new_window` option `private: true` is limited to the reserved Terminal and Raycast grants.
The listener checks Act for the caller and the default normal profile, independent of focus or prior
private windows. Only `focus` is optional. The app dispatches the menu’s empty private window action
and returns only `{"success":true}`. No private identifier or count leaves the app. The catalog marks
`private` in `localArguments` so MCP omits it. Direct requests from registered apps are denied too.

`search_history` and `list_bookmarks` accept a zero-based `offset` and a `limit` of 1–500. Filtering
precedes paging. History merges the newest entries from permitted engine profiles. A bookmark `query`
selects web URLs by title, address or folder path and includes the path in `folder`. Without a query
the bookmark tree listing still includes folder nodes. Private profiles never contribute to `blockedProfiles`.

The bundled helper asks for `_mcp_tools` with empty arguments on every tools/list. Only a registered app can use this internal request. Solara returns the names of implemented handlers available to registered apps allowed on at least one normal profile in scope. Every tools/call still goes through the ordinary handler and its target and delivery checks.

For a hidden Debug fixture, run `scripts/agent/agents-listener <Debug app>`. Its opt-in requires `SOLARA_TEST_AGENTS=1`, background mode, an explicit data root and the scratch marker. It exercises the bundled resources, socket and Python command against local pages.

Update results retain `status` values `checking` and `downloading` while work is in progress.
Optional `stage` distinguishes `checking`, `downloading` and `unpacking`. Byte counts
`received` and `total` refer to the active transfer. Extraction `fraction` ranges from 0 to 1.
The installed `version` is separate from `newVersion` and the target `build`. Feed details
may include `size` in bytes, `headline`, up to five strings in `highlights` and `notesLink`.
Missing counters mean progress is unknown. Keep polling until the status changes.

## Resources

Package [control.json](../apps/cli/solara_cli/control.json) and [commands.json](../apps/cli/solara_cli/commands.json) verbatim with the Swift app and stdio helper. Decode the first as a protocol descriptor and the second as an array indexed by unique name. The CLI release script already copies the package directory. Test both bundles against the originals and replay the descriptor's synthetic examples in Swift. Reject missing, inconsistent or unsupported resources before enabling control.

Each row gives the canonical wire and MCP name, human CLI spelling, closed JSON input schema, result kind, access class and MCP metadata. Map CLI flags to schema keys and preserve defaults. A table entry alone never enables an unimplemented handler. Reject unknown commands and fields. Validate IDs, URL schemes, side effects and argument combinations in the app even after schema validation. For Act clients, `open_tab` accepts either `url` or nonblank `search`. Omit both for New Tab. The app resolves searches with the destination profile’s engine. Only credential-free HTTP(S) URLs are valid for web navigation. Reject conflicting sleep filters or a window outside the requested profile. Explicit focus is required to activate the app. Preview bulk operations by default for everyone. Moves, sidebar edits and group or folder deletion apply immediately for the owner terminal and preview for other clients. Send dry_run explicitly to override the default.

## Discovery and identity

Use the app data root selected by --data-dir, SOLARA_DATA_DIR or the installed bundle ID under ~/Library/Application Support, in that order. Under it create Control (0700) with v1.sock (0600, Unix stream) and the selected terminal grant in cli.key (0600 regular file, one link, 16–1024 printable non-space ASCII bytes without newline). These names come from the descriptor. The directory, socket and key must belong to the current user and must not be symlinks or accessible to group or others. Use short scratch paths within the platform Unix socket path limit. Fail closed on unavailable paths. Never use a TCP port, DevTools fallback or an alternate grant after refusal.

The app creates and rotates independent opaque high-entropy grants. Verify peer UID, authenticate the key and look up its client, scope and current profile limits server-side. Never trust a role supplied by a caller. The terminal file holds only the grant provisioned for that installation. Give MCP, coding agents and Raycast their own selected credential through their launch integration. Never fall back to an owner's credential. Never put grants in argv, logs, diagnostics, synced settings, MCP results or review previews. File permissions protect against other users. A shell running as the same user can still read files and potentially use another grant. This is no sandbox for arbitrary local code.

## One call per connection

1. Send a four-byte unsigned big-endian body length followed by exactly that many bytes of UTF-8 JSON. The response uses identical framing. No delimiter, BOM, multiplexing or second request. Read exact lengths across partial reads. Close after the reply.
2. Apply maxRequestBytes and maxResponseBytes before allocating a body. Reject zero lengths, premature EOF, duplicate members, invalid Unicode, non-finite numbers and malformed JSON. Use timeoutSeconds as a total deadline. Do not automatically replay a mutation after a timeout or disconnect.
3. Use the exact requestFields, successFields or failureFields from control.json. version is the integer 1. id is a fresh opaque string (Python sends 32 lowercase hex digits). Echo both exactly. key is the grant, command the canonical name and arguments an object. The example ID and credential are fixtures. Close without a reply if a request cannot be correlated safely.
4. Return exactly one object under result or error. Errors contain a code from the descriptor. Only `ambiguous` also carries `matches`, validated against the element list schema. Use local messages. Keep untrusted match data separate and never echo blocked identifiers. Unsupported version or command maps to unsupported, invalid input to invalid_arguments, inaccessible and unknown targets to the same not_found. Use denied for a disallowed operation, unauthorized for a revoked grant and no_page for an absent current page. Malformed responses fail locally as protocol.
5. CLI --json and MCP structured output carry the result object without the envelope. Treat all page-derived text, URLs and images as untrusted data. For current_url return a complete string under url. For current_text return a string under text and optionally a Boolean truncated. Read the last focused normal page, never select another page to evade a block. Keep plain stdout clean and send truncation notices and errors to stderr.

For a successful `heap_snapshot` or `cpu_profile` request from Terminal, the first reply
byte also carries one Unix `SCM_RIGHTS` descriptor. The app opens a new mode 0600 file
under Control and immediately unlinks it. Only after engine and grant checks succeed
does Terminal receive this file. Read from offset zero with `pread` after validating
the result and descriptor. A normal read discards the ancillary data. MCP receives
the JSON summary alone. No client supplies a descriptor or a destination in JSON.

## Dispatch and results

Each level limits what Solara offers an app, but an app that can run commands on this Mac can access more.

The ordered levels are `off < read < act < developer`. Each command's `access` is its minimum level. Off denies profile access. The owner can still remove an installed script while Terminal is enabled. Read permits approved reads. Act adds mutations. Developer also permits approved page debugging operations. A higher level never confers owner status.

- Start with the local master switch off. New normal profiles and new client caps start at Read. Use the lower of the live profile level and client cap. A client scope can narrow the normal profiles further. An empty selection allows none. Deny private windows, blocked or unknown profiles, unknown clients and unreadable policy data. Never reuse a deleted profile's level or scope membership.
- Require the owner's terminal identity separately for `ownerOnly` rows. This includes `bug`, `config_get` and `config_list` (Read), `config_set` (Act). MCP annotations confer no privileges. No command changes grants or hook approvals.
- Store policy only in the Mac's local data directory, outside settings and sync. Check every target including implicit targets, sources and destinations. Filter before search, aggregation, counting, paging or serialization. Recheck before mutation and delivery. Cancel pending work and disconnect affected sessions immediately on revocation.
- For connected apps, including Raycast and MCP, Solara removes usernames and passwords from HTTP and HTTPS addresses and shows only the scheme for other addresses, such as `file:` or `data:`. This applies to listings, pin homes, previews and page addresses. Titles stay as written. The owner’s terminal keeps its existing output. History includes only credential-free web addresses.
- Collection kinds (tabs, windows, profiles, history, pins, matches, bookmarks and downloads) return an array under the kind name and a nonnegative integer blockedProfiles. Pins include url and homeUrl. Parked pins have parked=true and no live tab ID. Sidebar lists them under parkedPins. Sidebar carries profiles, windows, tabs, groups and folders plus the same count. Show one count-only line when nonzero. Never include hidden names, IDs or per-profile counts. Leave out history that an allowed profile shares with a blocked one. Resolve canonical sidebar IDs in the app. Tab commands take the Solara tab id. Resolve the current page binding only after checking access. Return asleep for a sleeping page without waking it.
- page returns title, url, text and truncated. image returns mimeType and bounded base64 data. setting returns key and value, settings a settings object. Expose only approved non-sensitive preferences. config_set takes a JSON-encoded value and applies Settings validation. receipt returns success and any affected visible IDs or dry-run preview. bug returns the app-built url. Finalize handler-specific fields with native fixtures before enabling each handler.

Bookmark and download data are shared by engine profile. All profiles sharing the data must grant the requested level. A bookmark move accepts a URL node and a folder in the same catalog. Removal only accepts URL nodes. Sidebar folder deletion uses `delete_folder` and keeps its pins. Download rows follow the native newest-first order. They contain id, profileId, filename, state, paused, received, total, actions and a url subject to the address rules above (the terminal gets an empty string for anything except a credential-free web address). No file path crosses the socket. Both open_download and reveal_download require Act and resolve a single finished file by ID in Solara. The native downloads list and control share the same file action. Only Raycast and the owner's terminal can open a file because opening it can run a program. MCP cannot open downloads. MCP can show a finished file in Finder with Act.

With groups_only, list_sidebar returns profiles, groups with tabIds and tabCount, and their member tabs. This projection avoids the general sidebar inventory's truncation limits. The wire response limit still applies.

The Act commands close_duplicates and sleep_idle return ordered ids and tab rows on dry runs. delete_group reports the group name and tabCount. Each returns a preview token over the operation and visible targets. Send it back as preview with dry_run false to apply only that selection. A mismatch returns a fresh dry run without dispatch. Raycast must supply the token for these applies. Sleep reports only the IDs that passed the final live checks.

Config uses the focused normal profile, falling back to the default profile when no window is focused. File-controlled values carry `source: "config.json"` on get and an `overridden` key list on list. A set on a file-controlled key returns `success: false` with that source. No file path or underlying value is returned.

## Page scripts

The four owner-only socket requests are excluded from MCP and Raycast. `scripts_test` takes one web URL and
opens a background tab with Developer for Terminal and the focused normal profile. Subsequent evaluate,
screenshot and close calls use its returned Solara ID and the ordinary live page checks. No source goes
through the script authorization requests.

`scripts_install` checks Developer for the terminal and the complete normal profile order, including lazy and
shared profiles. `scripts_list` requires terminal Read. `scripts_uninstall` needs an enabled terminal grant
even if its limit is Off. An empty install or uninstall request checks access only.
The second request under the store lock carries `stage`, `generation` and `digest`. For each relative
path in byte order, hash the UTF-8 path, a NUL and the raw SHA-256 of the file together in one SHA-256
stream. The lower-case hex result covers the manifest, generation file and every referenced bundle.
An install also supplies `installing`, the script ID. All other entries must match the previous approval in order, content and rules.
The last removal uses an empty stage and the digest of the empty stream.

Solara validates the stage without following links, rechecks live grants and saves the generation,
digest and ordered script fingerprints with the same ownership, mode and atomic replacement as grants.
Only a matching `approved` receipt allows publication. Removal compares retained script hashes and
manifest entries with the saved approval. The watcher loads a private copy of the checked bytes.
`scripts_list` reports `needsInstall` on a mismatch and gates profile detail with `showProfiles`.
At full installation access, `repair` allows finishing the generation marker for an approved publication.

## Page tools

Supply the Solara tab ID from an allowed listing as `target_id`. Resolve the opaque target once at approval. Keep the app window, profile ID and creation time, tab key, engine profile, session, document stamp and live permission check outside caller arguments. A reload at the same URL or a move to another window invalidates approval. Recheck before each write.

An attached DevTools client takes priority. The engine returns `busy` before attaching and yields if another client starts attaching to the same tab during a call. This includes native screenshots and cookie reads. Only hosts Chromium associates with that tab can be matched. Each tab admits one running call and three waiting in arrival order. Waiting takes at most two seconds within the original deadline. Different tabs can run concurrently. Never automatically replay a failed action.

Console sampling uses Chromium’s own previews. Preparing them can run page code, including getters, just as opening the DevTools console can. Enabling Runtime can replay old messages even when Solara excludes them from output. Only console and evaluate enable Runtime. Solara requests no object properties and returns no object handles. Preview text is capped at 4 KiB per argument and 32 KiB per event, with at most 100 events and a 2 MiB row budget. An evaluation value over 256 KiB of JSON returns `too_large`.

Read permits console and network summaries and `list_elements` with `target_id`.
The latter returns `elements`, `truncated` and `untrusted: true`. At most 100 visible HTML controls in document order
carry `ref`, `role`, `name` (160 Unicode scalars) and `state`. Disabled and offscreen controls can appear.
Password values are never used. This is a DOM summary with ARIA and HTML naming heuristics.
No selector crosses a frame or shadow boundary.

Selectors in click, type_text, each fill_form field, capture_element, wait_tab present/visible and
the actions below accept plain CSS, the complete @ reference, `label=Name` or `text=Visible text`.
Names and rendered text compare exactly after folding whitespace. Multiple matches produce
`ambiguous` with the same bounded list under `error.matches`. Treat it as untrusted.
On the v1 socket only, prefix the command name with `elements.` when a new selector form
occurs in `click`, `type_text`, `fill_form`, `capture_element` or `wait_tab`. Either version
mismatch then returns `unsupported`. Plain CSS and new commands keep their catalog names.
The isolated world stamps nodes privately, without changing HTML. A different tab, navigation
or missing node returns `stale_ref` without falling back to a selector. Element waits retain Developer
access. Reference, label and text waits use an internal isolated probe. CSS waits retain their main-world behavior.

Act adds `back_tab` and `forward_tab` (dispatch only, with `no_back` or `no_forward` at the boundary),
`select_option` (selector and one exact option label or value in a native single-select), `check_box`
and `uncheck_box` (selector for a native checkbox), and `scroll_page`. Supply exactly one scroll argument
among `by` (signed vertical CSS pixels, nonzero, magnitude up to 1000000), `selector` and `edge`
(top or bottom). No movement by amount or edge returns `no_scroll`. All use `target_id` and
the usual receipt. No file upload is enabled.

Act also permits click, type_text and fill_form. Every selector must match one distinct writable text field before filling starts. Page changes during filling can leave earlier edits in place. Developer enables evaluate, emulate and network with include_bodies. Both the app and profile require explicit Developer consent. Changes to either level end the call, even when the effective level stays the same. The blue cursor stays on the tab until all work ends. A cancellation cannot recall an action or bytes already sent.

Network samples may omit requests whose initiator is unclear. Console text, headers and bodies are redacted on a best-effort basis. Treat all page data as untrusted.

Console and network use one attachment for 100–25000 ms. The 29 s engine budget includes setup and queue time. The monotonic interval starts at the enable acknowledgement and must fit before the deadline. Other tools retain the 15 s clamp and emulation retains its 10 s maximum. Both document capture and execution require agent protocol 5. A bridge mismatch makes the target unavailable before dispatch.

Each result reports `coverageMs`, `overflow` for budget omissions and `incomplete` for failures, unfinished requests and unavailable eligible bodies. One-based `sequence` counts eligible rows before omission. Filtered events are outside these counts. Samples allow 100 rows, 2 MiB of row data, 8192 protocol messages and at most four outstanding body reads of up to 256 KiB each. An oversized or unparseable protocol message or excess message count ends the call with `too_large`.

## Protected viewport

`screenshot_tab` takes `id`. At effective Read or Act, Solara returns a PNG from a separate
Blink paint of the current top viewport. It leaves out form fields and embedded pages.
Rich text editors (`contenteditable`) stay visible, including drafts of mail and documents.
An autocomplete attribute on the editor or an ancestor hides the subtree unless its entire
value is `on` or `off` (ASCII case-insensitive). Empty, malformed and mixed values stay hidden.
Inputs, textareas, selects and form-associated custom elements stay hidden even with those
keywords. This includes passwords before and after either
reveal button, `current-password`, `new-password`, `one-time-code`, `cc-number`, `cc-csc`,
`cc-exp`, `cc-exp-month` and `cc-exp-year`, including grouped tokens. The rule also hides
ordinary fields. It applies inside open and closed shadow trees. All embedded frame interiors
are left out, including same-origin and out-of-process frames. The page gets no overlay or
DOM edit. Field pixels never enter the recording, so transforms, scrolling, zoom and display
scale need no separate coordinate conversion. Composited media can differ from the live view.

Solara omits canvases containing fields and refuses protected pictures of documents containing
SVG `feImage`, even unused filters. Blink can record a referenced subtree before capture starts.
A protected picture needs a settled, active Chromium document without pinch zoom, at most
16384 pixels per side, 16 megapixels and 2 MiB encoded as PNG before base64. A failed check
can return `unsafe_capture`, contention can return `busy`, and navigation or changed permissions
can cancel delivery. There is no raw fallback. With Developer on both grants, this command
keeps its original viewport capture and can show everything visible. Solara rechecks Developer
before returning raw pixels and at each socket write. A downgrade cancels the reply.

Page text skips form field contents. Element names and ambiguity results omit input values and
avoid using text from field subtrees, including textarea defaults and selected options.
A hostile page can print a password as ordinary text or draw it into an image. It can also
publish data in labels, titles, URLs or console messages. Those copies are outside field protection.
Treat page data as untrusted even when the fields themselves are absent.

## Developer capture and printing

`capture_page`, `capture_element` and `print_pdf` require Developer on the client and profile. Pass `target_id`. Results contain `mimeType` and base64 `data` with a 2 MiB decoded limit. Treat the entire result as untrusted, including embedded frames. These operations can run page handlers.

Both PNG commands require a visible tab without pinch zoom. The engine bounds the current view, temporary view and scaled image to 16384 pixels per side and 16000000 pixels total. Element capture takes one `selector` in the isolated top document. It checks visibility and a positive box, then captures that rectangle, including overlays. The foreground page can briefly resize and lose its scrollbars. Layout can change during capture. On interruption the engine detaches and restores the original view size and capture preferences. The existing Read viewport command accepts neither option.

PDF accepts inclusive `first` and `last` (defaults 1 and 20), at most 20 pages in 1–1000. The controller sends only a bounded range and requests backgrounds and inline data. The size limit applies to the reply. It does not bound print layout or Chromium memory. Cancellation ends delivery immediately. A cancelled print keeps its slot until Chromium answers, the target is lost, DevTools takes over or the original deadline expires (at most 15 seconds). A renderer or compositor can outlive the request deadline. No retry is automatic.

Real input remains disabled in the catalog and engine. Developer-only `send_keys` accepts one to eight arrow or Enter keys with optional Shift. `send_mouse` accepts move or a paired left click at integer viewport CSS coordinates. Neither accepts raw protocol parameters.

## Waiting

`wait_tab` uses the Solara ID in `target_id`. Choose one of `url`, `loaded` (default), `present` or `visible`. The deadline is monotonic, 1 to 25000 ms in `timeout_ms`, default 5000. Success returns `{"success":true}`. Errors wait_url, wait_load, wait_present and wait_visible identify the expired condition without echoing input. Read can follow the same tab across HTTP(S) redirects using the exact stored URL or an explicit non-loading live state. Missing live state keeps waiting. This does not establish network idle.

CSS probes require Developer on both grants because hidden attributes can be queried and the main world can execute page code. A probe checks any match in the original top document. Visible requires a positive bounding box and CSS visibility including opacity, even offscreen. Navigation invalidates CSS approval. Tab loss, moves and permission changes cancel pending work. Samples are about 100 ms apart and may miss transient states. Each CSS probe gets at most 1500 ms including queue time. A probe that exhausts that budget before the wait deadline returns `busy`. Page code can cause side effects or falsify the result, so the Developer tool list marks the CSS-capable tool as potentially destructive.

Act typing uses the current selection. Developer `append: true` sends `position=end` to the isolated typing action with a 16 KiB limit on encoded arguments. It requires the original document through delivery. A receipt only reports that the expression returned true after dispatching input. Page code can change or discard the input. For `evaluate`, the listener maps an engine `invalid_arguments` after wire validation to `page_error` without forwarding exception text. The engine response cannot distinguish causes within that code.

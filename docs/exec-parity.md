# `solara exec` parity

**Keep exec and the Legacy access switch.** No row has passed the required real-app comparison in this Linux job. “Available” below means the command and handler exist. Python tests establish command and protocol behavior only. “Partial” identifies a known difference. “Gap” means no equivalent was found.

## Comparison setup

On a Mac, use a hidden scratch Solara instance with isolated data, no external debugging port, two normal profiles, a private window and local HTTP fixtures. Run the baseline through explicitly enabled Legacy access, record the result, disconnect and turn Legacy off before exercising the replacement. Use equivalent fresh tabs and reset the fixture between runs. Keep zoom, viewport, scale and data fixed. Compare by URL, profile and fixture marker because DevTools and sidebar IDs differ. T denotes the Solara ID of the test tab. Prefix each replacement below with `solara`.

Run successful cases with both Terminal and the target profile at the stated level. Lower each separately and check the diagnostic, exit 2 and absence of unintended changes. Verify withheld profiles by count, plus private, internal and extension page exclusions. The legacy baseline bypasses profile limits. Never run it as a retry after a refusal.

| Use in the roadmap | Replacement and minimum access | Proven? | Side-by-side check in Solara |
|---|---|---|---|
| Tabs and memory | `tabs --json`, `tabs --memory --json` (Read) | No, available | Compare exec’s tabs and `await tab_memory()` with awake, sleeping and duplicate URLs in two windows. Check memory availability and that no sleeper woke. |
| History | `history --days 2 --limit 20 --json` and `--domains` (Read) | No, available | Seed repeat visits and redirects. Compare with `await history(days=2, limit=20)` by URL, visit counts, time order and domain totals. Block one shared profile and check omissions. |
| Pins | `pins --json`, `sidebar --json` (Read) | No, available | Compare `await pinned()` with a favorite, folder pin, parked pin and pin navigated away from home. Check titles, profile, order and pinned versus current URL. |
| Page text | `current text`, `tab read T --json` (Read) | No, available | Compare visible fixture text with `await js("document.body.innerText")` in focused and background tabs. Check Unicode, hidden text and the truncation flag for a long page. |
| Viewport screenshot | `tab screenshot T --json` (Read) | No, available | Decode the PNG and compare dimensions, scroll position and stable pixels with `tab.take_screenshot` at two scales. |
| Click | `tab click T '#go'` (Act) | No, partial | Compare an element click in exec with the button counter, event log, focus and navigation. Also check hidden and ambiguous selectors. |
| Type | `tab type T '#q' hello` (Act) | No, partial | Compare input content, selection and input events with exec insertion in an editable field. Check non-ASCII text and disabled fields. |
| Fill | `tab fill-form T '{"selector":"#q","value":"new"}'` (Act) | No, available | Compare clear and insert in exec with replacement of prefilled fields, change order, failure on a later field and no submission. |
| Navigate | `open URL --background --json`, `tab navigate T URL` (Act) | No, available | Compare with `new_tab` and `go_to` through a redirect. Verify destination, window, history, focus and timing of completion. |
| JavaScript results | `tab evaluate T 'Promise.resolve({n:4})' --json` (Developer) | No, partial | Compare `await js(...)` on nested JSON, null, a thrown exception, rejected promise and an oversized value. Record differences at 16 KiB input and 256 KiB result. |
| Console | `tab console T --duration-ms 5000 --json` (Read) | No, partial | Emit numbered logs, warnings, objects and errors during both subscriptions. Compare order, attribution, previews, redaction and dropped rows. |
| Network | `tab network T --duration-ms 5000 --json` (Read), add `--include-bodies` (Developer) | No, partial | Compare page-initiated fetches, redirects, failures and synthetic sensitive fields with exec events and fixture server logs. Inspect omissions, timing and redaction. |
| Watch console or network longer than ten seconds | Repeat bounded samples of the corresponding command (Read) | No, gap in continuous coverage | For 25 seconds emit numbered logs and requests across the 10 s and 20 s boundaries. Compare each stream with one continuous exec subscription. Adjacent samples can miss events. |
| Wait for page | Poll `tab read T --json` for destination (Read) or `tab evaluate T 'document.readyState' --json` (Developer) with a deadline | No, partial | Compare with waiting for URL and load under delayed redirects, a slow asset and timeout. Test network idle separately. Ready state alone cannot prove idle. |
| Wait for element | Poll `tab evaluate T '!!document.querySelector("#ready")' --json` (Developer) with a deadline | No, partial | Compare with `tab.query` on delayed insertion, hidden and absent elements. Check timeout and cancellation on navigation. |
| Multi-step automation | Chain `open URL --json`, `tab read T --json`, `tab evaluate T EXPR --json`, `tab close T --json` (Act, Read, Developer, Act) | No, available | Parse each result and carry the returned ID. Compare final JSON, side effects and cleanup with one exec Python program. Revoke midway and check there is no mutation replay. |
| Page scripts prerequisite | `scripts test FILE`, `scripts install FILE` (Developer), `scripts list --json` (Read), `scripts uninstall NAME` (Terminal enabled) | No, partial | Use the legacy comparison in docs/cli.md on a page with early code, two origins, a delayed exception and a source map. Compare report, screenshot and kept tab. Upgrade with Legacy on and off. Swap published code after approval and check refusal on restart and lazy profile load. Turn agent access off and verify approved scripts persist. Restore Terminal at Off and remove one script while checking the other’s bytes and match rules. |
| Old Python MCP prerequisite | Settings › Agents › Apps → Add, using the bundled solara-mcp helper and a separate grant | No, migration pending | Compare tool discovery and equivalent reads and actions through the old server and new helper. Confirm blocked targets stay hidden, rotation ends calls and no owner tools appear. |
| PDF | No equivalent | No, gap | Compare future output to `tab.print_to_pdf` on a multipage print stylesheet with backgrounds. Check dimensions, page count and text. |
| Whole-page screenshot | No equivalent | No, gap | Compare a future capture to `take_screenshot(..., beyond_viewport=True)` on a tall page with fixed content. Check final row, seams, dimensions and scroll restoration. |
| Single-element screenshot | No equivalent | No, gap | Compare with the element’s `take_screenshot` for scrolled, clipped and scaled elements. Check boundaries and pixels. |
| Real key events | No equivalent for key down/up, shortcuts or modifiers | No, gap | Compare a future tool with exec keyboard input for Enter, a modifier chord and text. Capture event order, key, modifiers, trust and default actions. |
| Real mouse events | No equivalent for physical pointer sequences | No, gap | Compare a future tool with exec hover, click and drag on a pointer recorder. Check coordinates, button state, trust and resulting selection. |

The owner must approve dropping PDF, either additional screenshot mode or real input events if no replacement ships. File uploads, cookie-store access and request mutation are excluded by the roadmap because the engine already refuses them to exec.

## Mac observations at 7aebf78cb plus the patch

The earlier table is the full acceptance checklist. These rows record the narrower comparisons actually run. “Proven” applies only to the operation described. Keep exec and the Legacy switch.

The hidden Debug app loaded loopback pages in Personal and Work. The first fixture used a Work identifier absent from the grants, yielding one withheld profile. The repeat used p-work-1 and showed both profiles. The comparison started with Legacy on and no external debugging port. After the Python calls disconnected, the fixture revoked Legacy and checked that the control file disappeared before trying Terminal. The second pass reset the page before comparing text, screenshot and actions. Terminal and the available profiles were set to Developer. This does not establish all minimum levels. The listener exercises lower levels separately. Logs are compare2.log and upgrade-end.log. The second run’s JSON and PNGs are under evidence (run p09795).

| Operation | Result | What the Mac showed |
|---|---|---|
| Tabs and memory | Gap | Both live URLs had a profile and memory count on each side. Terminal also returned a pin without a byte count. No sleeper or duplicate-URL proof. |
| History | Not proven | The direct history call returned an empty array. Later Terminal included the redirect destination twice. The calls saw different visit sets and time points. Domain totals remain open. |
| Pins | Proven for one favorite | Same Personal profile and home URL. Title and representation differed. Folder, parked and navigated pins remain open. |
| Page text | Proven for the foreground fixture | Both Terminal reads matched innerText exactly, including Héllo ☀, line breaks and 0. Hidden text was absent. Neither reported truncation. Long and background parity remain open. |
| Viewport | Not proven | Both PNGs measured 827 × 642 and showed the same page. A common sRGB decode differed at 2,101 of 530,934 pixels. Only one scale and scroll position tested. |
| Click | Proven for a unique button | The counter went from 0 to 1 in both. Event trust, focus and ambiguity remain open. |
| Type | Gap | After clicking the prefilled field, exec produced oldhé. Selector-based typing produced héold. The starting selection was not fixed independently. |
| Fill | Proven for one field | Both replaced the field with new. Event order, multiple fields and partial failure remain open. |
| Navigation | Proven for a background redirect | Both reached /next through /redirect. No comparison of navigation completion timing. |
| JavaScript | Gap | A resolved object and null matched. Throw and promise rejection produced Python errors and exit 1 versus invalid arguments and exit 2. Oversized values remain open. |
| Wait for page and element | Not proven | Both saw complete and the inserted #ready. Seeing the final state does not test timeout, cancellation or network idle. |
| Multi-step | Proven for the successful chain | The Python tab and the Terminal ID chain both reached /next and closed. The Terminal chain opened, read, evaluated and closed the returned ID. Midway revocation remains open. |
| Old Python MCP | Not proven | Bundled helper checks are separate. No complete old-to-new tool or rotation comparison. |
| PDF, whole page, element capture, real keys and real mouse | Gap | No equivalent was added. The original rows and exclusions stand. |
| Console | Proven for ordered numeric samples | Both delivered ordered tick values. The Legacy subscription also saw buffered events. Object preview, attribution and overflow parity remain open. |
| Network | Gap | Legacy saw 56 numbered requests from 21 through 76. Terminal returned 22, 22 and 11 HTTP 200 fetch records and redacted the query value, preventing exact ID comparison. Simultaneous network and console requests on the same tab returned busy for network, so the repeat sampled each separately. |
| Continuous watch | Gap | One 25-second Legacy subscription showed no internal gap. Consecutive Terminal samples of 10, 10 and 5 seconds saw ticks 5–26, 28–49 and 50–60. Tick 27 was lost at the boundary. The first harness deadline was too short for the Legacy subscription and was corrected for the repeat. |
| Page scripts | Gap | With the same document-start fixture, Legacy logged loading and Terminal complete. Both mapped the log to line 6 column 9. On the repeat both caught the delayed throw at 6:80. Legacy missed it in the first run. Cross-origin timing, exact early behavior, screenshots and kept-tab equivalence remain unproven. |

### Upgrade comparison

Proven on two real profiles for the tested paths. The unmodified app and CLI at 7aebf78cb installed a document-end script on the same loopback origin. The script ran in both windows before each upgrade. With Legacy on, fresh Personal and Work tabs ran it in the patched app and again after restart, with no agent socket. With Legacy off before quitting the old app, both windows and the restart stayed clean. Both upgrades preserved the publication and both private pages reported no marker. See genuine.log. These observations supersede the partial synthetic migration fixtures. They do not cover disabled extensions, shared engine aliases, a later lazy profile load or every instant before the first navigation.

The Terminal restart fixture additionally proved the approved marker with access off and no marker after changing the published bundle and restarting. The app reported refusal and no engine directory remained. The final targeted run waited for a new status report and the marker on the same checked page. It does not establish injection before the first startup navigation.

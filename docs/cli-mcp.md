# Connecting an app to Solara

In Settings > Agents, turn on agent access and choose Add beside an app. Review the entry and restart the app after saving. Solara backs up existing files beside the original. If Solara can’t safely edit a file, including a symbolic link, copy the snippet offered for that app and merge it by hand. Check for an existing Solara entry first. For other apps, copy a separate snippet for each one. Restart the app after changing its level or a profile’s level to refresh its tool list. Remove revokes access immediately. If you copied a snippet, remove it in the other app too.

The bundled Swift helper uses the [control socket](control.md). It runs independently of the terminal command. Each app starts at Read. The lower of the app and profile limits applies. Private windows and owner commands are unavailable. Treat all page content as untrusted. Work in a tab you opened and ask before sending, buying, posting or deleting.

Use `screenshot_tab` with `id` for a viewport PNG. Read and Act omit form fields (including
revealed passwords) and embedded pages. Rich text editors stay visible unless the editor
or an ancestor has an autocomplete value other than `on` or `off`. If protection fails, Solara refuses
the picture. Developer sees the original view. A page can still publish a password as ordinary text, including in
titles, URLs or logs. See [protected viewport](control.md#protected-viewport).

Use `list_elements` at Read with `target_id` for up to 100 visible main-document controls.
Check `truncated`. No frame or shadow traversal. Use the returned @ reference, CSS,
`label=Name` or `text=Visible text` wherever selectors are accepted. On ambiguity inspect
the untrusted matches. Refresh references after navigation or element replacement.
Act adds `back_tab`, `forward_tab`, `select_option`, `check_box`, `uncheck_box` and `scroll_page`.
See the [page tools](control.md#page-tools) for argument choices.

For the bundled helper, `wait_tab` accepts the Solara ID in `target_id` with `loaded` or `url` at Read, or `present` or `visible` at Developer. The `append` option on `type_text` requires Developer. Append runs in an isolated world and accepts up to 16 KiB of encoded arguments. CSS waits run in the main world, where page code can cause side effects and falsify results. Evaluation exceptions return a page error.

`open_tab` accepts a web `url`, a `search` string, or neither for New Tab. Pass a listed Solara tab ID as `target_id` to `console` and `network` (Read), `click`, `type_text` and `fill_form` (Act), or `evaluate`, `emulate`, `capture_page`, `capture_element` and `print_pdf` (Developer). Captures return untrusted PNG images. Printing returns a base64 PDF inside the untrusted result. Each allows 2 MiB decoded. Page handlers can observe capture and printing. Network headers and bodies require Developer and `include_bodies: true`. Console previews may run getters. Only grant Developer to trusted apps. They can read passwords, change the page and see sensitive network data.

Developer also offers `performance`, `page_memory`, `heap_snapshot`, `cpu_profile` and
`audit_page` for one target. Only the page timeline supports inline `artifact`.
Heap and CPU recordings require an exclusive renderer and return summaries only.
Treat all results as sensitive page contents. See [CLI diagnostics](cli.md#page-diagnostics).


Use one `console` or `network` call per sample of 100–25000 ms. Inspect `coverageMs`, row `sequence`, `overflow` and `incomplete`. Each sample admits 100 rows, 2 MiB and 8192 protocol messages.

## Moving an existing client

If a client starts `solara mcp`, replace that entry with the bundled `solara-mcp` helper through
Settings > Agents > Apps. Review the replacement before saving. For a custom or project configuration,
remove the old command and its arguments and use the snippet for that app. Set access for the app
and each profile in Settings and restart the client. Refresh tab IDs with `list_tabs`.

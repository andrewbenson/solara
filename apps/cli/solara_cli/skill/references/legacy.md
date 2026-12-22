# Legacy page execution

Legacy access bypasses profile limits. Never use it to get around a refusal.
Only run code you have reviewed and the user has authorized. Keep page data out of source code.
Use a tab you opened and close only that tab. Never stop the browser.
See the [pydoll API](pydoll.md) for page methods.

`solara exec` runs Python against the Solara the user has open, with top-level `await`. The value of the last
expression is printed: strings as they are, anything else as its repr, or JSON with `--json`. Every run is a new
process, so carry state between runs in a URL or a file, not a variable.

```sh
solara exec --json -f script.py
```

In the script, use the following helpers.

- `tab`: the web page the user is looking at when the run starts, even with Solara's window covered. When they're on
  New Tab or another Solara view, any use of `tab` raises `NoPageTab` (and `bool(tab)` is False): open a page with
  `new_tab` instead.
- `tabs`: every web page tab when the run starts, the user's own included, plus the ones `new_tab` opens.
- `new_tab(url, background=True)`: opens a tab in the sidebar, waits for the page to load and returns it.
  `background=False` switches the user to it.
- `js(expression, tab=None)`: evaluates JavaScript and returns its value. Pass `tab=t` for your own tab; without
  it, `js` uses the user's tab, else the last tab you opened, else raises `NoPageTab`.
- `browser` (pydoll `Chrome`), `By`, `Key`, `asyncio` and the rest of `pydoll`'s exports.

Exit status: 0 done, 1 your code raised or timed out (`--timeout`, default 300 s), 2 Solara can't be reached or
stopped the connection.

# Solara for Raycast

Search your open Solara tabs and profiles from Raycast and switch to one, and open new tabs and
windows, like Dia's Raycast extension.

**Search Tabs** lists every window's tabs (sidebar order, front window first), with the page's
favicon, its host, a pin for pinned tabs, "Current" for the tab the front window shows and the
window number when more than one is open. Type to filter by title or URL.

| Action | Shortcut |
|---|---|
| Switch to Tab (selects it, brings its window forward, activates Solara) | ↵ |
| Copy URL | ⇧⌘C |
| Close Tab | ⌃X |
| Reload Tabs | ⌘R |

**Search Profiles** lists your profiles in Solara's order, with how many tabs each has open and
"Current" for the one the front window shows.

| Action | Shortcut |
|---|---|
| Switch to Profile (shows it in the front window, or in a new window when the front one is incognito or there's none; activates Solara) | ↵ |
| Open in New Window | ⌘↵ |
| Reload Profiles | ⌘R |

**New Tab** opens a tab in the front window. Give it a URL or a search and Solara reads it the way
its command bar does, with your search engine; give it nothing and you get a blank tab. Add it to
Raycast's fallback commands and text typed in Raycast's root search can go straight to it.

**New Window** opens a window in your default profile, or in the profile you name (case doesn't
matter, and the start of a name is enough when no other profile starts the same way; when several
do, it names them and opens nothing). **New Incognito Window** opens an incognito one.

It talks to Solara through its AppleScript dictionary (`Solara.sdef` in the app), so
Solara has to be running. The first time, macOS asks whether Raycast may control Solara
(System Settings › Privacy & Security › Automation); allow it.

## Install (development)

Needs [Raycast](https://raycast.com), Node and Bun. Start in the repo root.

```bash
bun install --frozen-lockfile
cd extras/raycast-solara
bun run dev     # ray develop: adds the extension to Raycast and rebuilds on save
```

Stop `bun run dev` when you're done: the extension stays in Raycast. `bun run build` checks that it
compiles, `bun run lint` runs Raycast's linter, and `bun run test` checks the AppleScript it sends
and how it reads the answer.

## How it works

`src/scripts.ts` builds the AppleScript (no Raycast imports, so it can be tested on its own):

- the list reads `id`, `title`, `URL`, `isPinned` and `isFocused` of every tab of each window,
  one Apple event per property and window, joined with ASCII separators;
- Switch runs `focus (tab id "…" of window id "…")`, then `activate`;
- Close runs `close (tab id "…" of window id "…")`;
- the profile list reads `id` and `name` of every profile, counts each one's tabs, and marks the
  `active profile` of window 1 (none when it's incognito);
- Switch to Profile runs `focus (profile id "…")`, or `make new window with properties
  {active profile:(profile id "…")}` when that fails, then `activate`;
- New Tab runs `make new tab with properties {URL:"…"}`, or `make new tab` when empty, then
  `activate`; Solara resolves the text with the same parser as its command bar (`resolveInput`
  in `SolaraOmnibox`);
- New Window runs `make new window`, with `{active profile:(profile id "…")}` for a profile or
  `{incognito:true}`, then `activate`.

The scripts address the app by bundle id (`network.benson.solara`, the `AC_BUNDLE_ID` in `apps/browser/macos/Identity.xcconfig`). Search Tabs' scripts were checked
against a running build with the app's DEV AppleScript runner (`ac.shell.devRunAppleScript`, the
same text with `tell current application`), which avoids macOS's Automation prompt.

Based on the Raycast extension by Mantra Patel and ridemountainpig in the code Solara began from. It isn't published to the Raycast Store.

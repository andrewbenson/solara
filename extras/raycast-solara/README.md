# Solara for Raycast

Find pages, manage downloads and tab groups, or clean up open tabs in Solara from Raycast on macOS.

## Set up

1. Open Solara 0.5.1 or later and install the matching command in Settings > Agents > Terminal.
2. Turn on Allow agent access. Under Apps, choose Add beside Raycast. Terminal access can stay off.
3. Keep Solara running. If it’s closed, open it and run the command again. Raycast won’t launch it for you.

Raycast starts at Read. For changes, set both Raycast and the intended profile to Act. Remove revokes the key and ends pending calls. Reopen the list after changing permissions.

| Command | Actions |
|---|---|
| Search Tabs | Filter by title or URL. Return switches to the tab. ⇧⌘C copies its URL. ⌃X closes it. Reload Tab reloads the selected page. ⌘R refreshes the list. |
| Search History | Search titles and addresses, newest first. Press Return to open the page in its original profile or ⇧⌘C to copy its address. |
| Search Bookmarks | Search titles, addresses and folder paths. Return opens the page in its original profile. ⇧⌘C copies its address. |
| Search Solara | Search open tabs, bookmarks and history together. Return switches to an open tab or opens the page. Choose Search for to use Solara’s search engine, or Open for a web address. |
| Search Profiles | Filter by name. Return switches profiles. ⌘↵ opens a window for that profile. ⌘R refreshes the list. |
| Downloads | Search newest first. See progress, pause, resume or cancel a transfer. Open a finished file, show it in Finder or press ⇧⌘C to copy a web address. ⌘R refreshes the list. |
| Tab Groups | Find a group by name or profile. See its color and tab count. Return shows the tabs, then Return switches to one. Rename Group changes its name. Delete Group confirms how many tabs will close. |
| Clean up Tabs | Review duplicate tabs to close or tabs idle for 30 minutes to put to sleep. Confirm the full list to continue. If it changes, review it again. |
| New Tab | Leave empty for a blank tab, enter an HTTP(S) address or search with the profile’s engine. Brings Solara forward. |
| New Window | Open a normal window in the focused window’s profile (otherwise the default), or specify a profile name or unique prefix. |
| New Private Window | Bring Solara forward with one empty private window. Raycast and the default normal profile both need Act. |

## Downloads and tab cleanup

Read lists downloads and groups. Opening a file, showing it in Finder, controlling transfers, switching tabs, editing groups and previewing or applying cleanup need Act. All profiles sharing download data must allow the requested level. Only Raycast and the owner's terminal can open a file because opening it can run a program. MCP cannot open downloads. MCP can show a finished file in Finder with Act.

Downloads updates while transfers are running. Only available actions appear. Solara checks the file again when you open it. Raycast receives no local path and has no delete-file action.

Clean up Tabs compares addresses within each window and profile. Active and pinned tabs stay put. Solara checks again before putting each tab to sleep and may skip a busy page.

## Search and privacy

Search Solara shows each matching address once, preferring open tabs, then bookmarks. Bare domains open over HTTPS. Search terms go to the selected search engine only when you choose the web search action.

History searches Solara’s recent history index for up to 365 days. Select Load More Results for the next 40 matches per source. Press ⌘R to refresh. If a result’s profile has no normal window, Solara opens one for that page.

Private windows and tabs never appear in results or counts. New Private Window takes no input and returns no identifier. It always uses the default normal profile, even when another profile is in front.

Switching, New Tab and New Window bring Solara forward. Close and Reload leave it where it is. The lists show a count for blocked profiles. Switch, close and reload use the Solara tab ID from the listing. Active marks the selected tab in each window.

## Development

Use Raycast on macOS, Node, Bun and the matching command installed by Solara Settings.

From the repo root, run the following commands.

```sh
bun install --frozen-lockfile
cd extras/raycast-solara
bun run test
bun run typecheck
bun run dev
```

The tests use Python 3.10+ and a fake Unix peer. They exercise the current command catalog. The original AppleScript construction tests remain as regression fixtures. The extension runs without AppleScript or browser scripts.

## Transport

The extension spawns `~/.local/bin/solara --raycast … --json` with separate arguments. The CLI selects `Control/raycast.key` under the app data directory with the same private-file checks as the terminal grant. The key never travels in process arguments. A missing grant, denial or disabled handler stops the request without retrying through terminal credentials.

Based on the Raycast extension by Mantra Patel and ridemountainpig in the code Solara began from.

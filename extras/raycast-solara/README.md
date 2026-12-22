# Solara for Raycast

Install the Solara command in Settings > Agents > Terminal. In Settings > Agents, enable agent access and choose Add beside Raycast in Apps. Leave Terminal access and Legacy access off if you only use Raycast.

Raycast starts at Read. For changes, set both Raycast and the intended profile to Act. Remove revokes the key and ends pending calls. Reopen the list after changing permissions.

| Command | Actions |
|---|---|
| Search Tabs | Filter by title or URL. Return switches to the tab. ⇧⌘C copies its URL. ⌃X closes it. Reload Tab reloads the selected page. ⌘R refreshes the list. |
| Search Profiles | Filter by name. Return switches profiles. ⌘↵ opens a window for that profile. ⌘R refreshes the list. |
| New Tab | Leave empty for a blank tab, enter an HTTP(S) address or search with the profile’s engine. Brings Solara forward. |
| New Window | Open a normal window in the focused window’s profile (otherwise the default), or specify a profile name or unique prefix. |

Switching, New Tab and New Window bring Solara forward. Close and Reload leave it where it is. The lists show a count for blocked profiles. Private windows are excluded. Switch, close and reload use the Solara tab ID from the listing. Active marks the selected tab in each window.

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

The tests use Python 3.10+ and a fake Unix peer. They exercise the current command catalog. The original AppleScript construction tests remain as regression fixtures. Running the extension uses no AppleScript, browser scripts or Python execution command.

## Transport

The extension spawns `~/.local/bin/solara --raycast … --json` with separate arguments. The CLI selects `Control/raycast.key` under the app data directory with the same private-file checks as the terminal grant. The key never travels in process arguments. A missing grant, denial or disabled handler stops the request without retrying through terminal credentials or legacy routes.

Based on the Raycast extension by Mantra Patel and ridemountainpig in the code Solara began from.

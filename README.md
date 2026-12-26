<p align="center">
  <img src="apps/browser/assets/app-icon-solara.png" width="128" height="128" alt="Solara's striped sun app icon">
</p>

<h1 align="center">Solara</h1>

<p align="center">
  A browser for macOS, with Arc's sidebar and Dia's polish.<br>
  A native Swift app on Chromium, built from source.<br>
  No account, no AI features, no telemetry.
</p>

<h3 align="center">
  <a href="https://github.com/andrewbenson/solara/releases/latest">Download Solara for Mac</a>
</h3>

<p align="center">
  macOS 26 or later · Apple Silicon<br>
  Signed with a Developer ID and notarized by Apple.<br>
  <a href="https://github.com/andrewbenson/solara/releases">Releases and release notes</a>
</p>

![Solara with pinned sites, folders and tabs in the sidebar beside a Wikipedia article.](docs/readme/sidebar.png)

## Install

Download the DMG above, open it and drag Solara to Applications. Or use Homebrew.

```sh
brew install --cask andrewbenson/solara/solara
```

## Using Solara

- Choose Solara › Import from Another Browser… to bring over bookmarks, history and more. What you can import
  depends on the browser.
- Put tabs on the left, on the right or across the top of the window.
- Pin sites you use every day, put related tabs in folders and switch profiles at the bottom of the sidebar.
- Press ⌘L to find an open tab, search bookmarks and history, or search the web.
- Shift-click a link to preview it over the current page. Close the preview or keep it as a tab.
- Install extensions from the Chrome Web Store.
- Split the window to see up to three pages side by side.

![Two tabs open side by side in Solara, with Wikipedia and MDN.](docs/readme/split.png)

**Picture in Picture keeps captions on screen.** Turn on captions in a supported video before you pop it out.
In Chromium tabs, make the floating window wide enough to show the ten-second skip buttons.

**Pick up a window on another Mac.** Turn on “Open Tabs” in Settings › Sync and turn off “Share tabs across
windows” in Settings › Tabs. Your primary window’s tabs stay in sync. Choose Synced Windows… in the
sidebar menu to open a window from your other Mac as a group or in its own window.

## Privacy

You don't need a Solara account. Solara sends no telemetry or automatic crash reports. It comes with uBlock Origin.
[Sync](docs/sync.md) is optional and end-to-end encrypted. It uses iCloud Drive or a shared folder you choose.

## The `solara` command

In Settings › Agents › Terminal, click Install. Leave Solara open and start a new terminal session.
To read tabs, turn on “Allow agent access” and “Allow access from Terminal” in Settings › Agents.
Installation alone grants no access.

```sh
solara tabs
solara find wikipedia
```

`solara start` opens Solara, `solara quit` quits it and `solara restart` does both. Quitting and restarting
need Terminal at Act or higher, and ask first if they would interrupt something.

`solara tabs` lists tabs with their sidebar IDs. `solara find` searches tabs, pins and recent history.
For changes such as closing a tab, set both Terminal and the profile to Act or higher. Right-click a tab
and choose Copy Tab ID to use it in a command. See [the command reference](docs/cli.md) or `man solara`.

### Update from Terminal

Leave Solara open. Updates use the channel in Settings › About › Update channel.
Updates require Terminal access. Apps connected over MCP can't run them.
Programs that run commands in your shell share your Terminal permissions.

- With Read, `solara update --check` tells you whether a newer version is available.
- With Act, `solara update` downloads it for installation the next time you quit.
- With Act, `solara update --restart` lists possible interruptions and asks before restarting to install it.

## Agent access

Access starts off on each Mac. In Settings › Agents, turn on “Allow agent access”. Under Apps, click Add…
beside Claude Desktop, Claude Code, Codex, Cursor or VS Code, review the change and restart that app.
For other apps, choose Copy Snippet… under Other app. The [MCP connection](docs/cli-mcp.md) works without installing the
terminal command or enabling Terminal access.

New apps start at Read. The lower of the app and profile limits wins. For example, an app set to Act
can list tabs in a Read profile but can't close them. Off hides a profile. Private windows are excluded.
Reserve Developer for apps you trust with page JavaScript and sensitive network data. Restart the app
after changing limits to refresh its tools.

## Build from source

On a Mac that meets the requirements above, install Xcode, Python 3 and the Node version in
[.nvmrc](.nvmrc). Run this from the root of a Git clone.

```sh
scripts/agent/build-app --as dev
```

The script looks for a matching prebuilt Chromium framework and prints the path to the Debug app.
See the [engine guide](docs/engine-build.md) to supply your own framework.

Debug needs a separate data directory. These commands launch the app in the background, check that it
responds and quit it. Substitute the printed app path if yours differs.

```sh
data="$(mktemp -d)/data"
scripts/agent/ac launch apps/browser/build-dev/Build/Products/Debug/Solara.app --data "$data"
scripts/agent/ac probe "$data" probe.hello
scripts/agent/ac quit "$data"
```

## Documentation

- [User guide](https://andrewbenson.github.io/solara/docs/) for imports, shortcuts, sync and settings
- [Reporting a security problem](SECURITY.md)
- [Contributing](CONTRIBUTING.md) and [architecture](docs/agent-brief.md)
- [Testing](docs/testing.md), including the Bun setup for tests and type checks

## Credits and license

Solara began from [Ardia](https://github.com/mantrakp04/ardia) by Mantra Patel (Apache-2.0); see NOTICE.

Solara ships under the [GNU GPL v3](LICENSE) because its Chromium engine includes Helium's GPL-3.0 patches.
Ardia's and Solara's own source files are under the [Apache License 2.0](LICENSE.Apache-2.0).
[NOTICE](NOTICE) lists third-party licenses and explains where to find each release's corresponding source.

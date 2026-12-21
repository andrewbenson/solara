<p align="center">
  <img src="apps/browser/assets/app-icon-solara.png" width="128" height="128" alt="Solara's striped sun app icon">
</p>

<h1 align="center">Solara</h1>

<p align="center">
  A browser for macOS, with Arc's sidebar and Dia's polish.<br>
  Chromium built from source. No account, no AI features, no telemetry.
</p>

<h3 align="center">
  <a href="https://github.com/andrewbenson/solara/releases/latest">Download Solara for Mac</a>
</h3>

<p align="center">
  macOS 26 or later · Apple Silicon<br>
  Signed with a Developer ID and notarized by Apple.<br>
  <a href="https://github.com/andrewbenson/solara/releases">Releases and release notes</a>
</p>

## Tabs in the sidebar

Keep pinned sites as tiles. Put related tabs in folders. Use the dots at the bottom to switch profiles.

![Solara's sidebar with pinned tiles, folders, tabs, and profile dots beside a Wikipedia article.](docs/readme/sidebar.png)

## Pages side by side

Split a window to keep pages together. A split can hold up to three tabs.

![Wikipedia and MDN open side by side in Solara.](docs/readme/split.png)

## A sun on New Tab

Open a new tab to start a search beneath Solara's sun.

![Solara's New Tab page with its sun and search field.](docs/readme/new-tab.png)

## Light and dark

Choose a profile color and a light or dark appearance.

| Light | Dark |
| --- | --- |
| ![Solara in light appearance.](docs/readme/sidebar.png) | ![The same window in dark appearance.](docs/readme/dark.png) |

## Also in Solara

- **Command bar.** Command-L finds tabs, bookmarks and history, or searches the web.
- **Peek.** Open a link over the page, then close it or keep it as a tab.
- **No account.** Sync, if you turn it on, goes through a folder in your own iCloud Drive, end-to-end encrypted.
- **No telemetry.** No usage data and no crash reports. Google's background services are compiled out of the engine,
  and uBlock Origin is built in.
- **Chrome extensions** install from the Chrome Web Store.
- **Moves in for you:** bookmarks, history, passwords, cookies and tabs from Chrome, Safari, Firefox, Arc, Dia and
  more.

## Getting it

Download the DMG from [the latest release](https://github.com/andrewbenson/solara/releases/latest). Open it and drag
Solara to Applications.

If you used 0.0.1, install 0.1.0 from the DMG over it. 0.1.0 has a new app identity and starts with a fresh profile;
0.0.1's tabs and data aren't brought over. From 0.1.0 on, updates install themselves.

Solara uses [Sparkle](https://sparkle-project.org) to install updates from GitHub Releases. Choose Stable or Nightly
in Settings › General › Update channel. Stable receives stable releases. Nightly receives newer prereleases and
stable releases. Switching back to Stable waits for a newer stable build; it does not downgrade.

## Build from source

Solara is a native Swift app for Apple Silicon Macs running macOS 26 or later.
Install Xcode, Python 3 and Node (see `.nvmrc`). Xcode resolves Swift packages.
The app and release builds need no JavaScript dependency install.

```sh
scripts/agent/build-app --as dev
```

Launch the Debug app hidden with a fresh data directory. Use the app path printed by the build.
The usual path is shown here.

```sh
data="$(mktemp -d)/data"
scripts/agent/ac launch apps/browser/build-dev/Build/Products/Debug/Solara.app --data "$data"
scripts/agent/ac probe "$data" probe.hello
scripts/agent/ac quit "$data"
```

The build uses `SOLARACORE_FRAMEWORK` if set. Otherwise it looks for a matching prebuilt engine,
then a matching local build. See [the engine guide](docs/engine-build.md) if neither is available.

For tests and Raycast TypeScript checks, use the Bun version in `package.json`.
Run `bun install --frozen-lockfile`, `bun run typecheck` and `bun run test`.

See [CONTRIBUTING.md](CONTRIBUTING.md) for contributing, [docs/agent-brief.md](docs/agent-brief.md) for the architecture
and hidden development instances, and [docs/releasing.md](docs/releasing.md) for signed releases.

## License

Solara as distributed, the app together with its engine, is licensed under the
[GNU General Public License v3](LICENSE), because the engine is built with Helium's patches, which are GPL-3.0. Its
own source files are under the [Apache License 2.0](LICENSE.Apache-2.0). It also builds on
Chromium (BSD-3-Clause and others), ungoogled-chromium and a few Chromium Embedded Framework patches (BSD-3-Clause),
and bundles uBlock Origin (GPL-3.0) and Sparkle (MIT), each under its own license. [NOTICE](NOTICE) has the full list
and where each release's corresponding source is.

Solara began from [Ardia](https://github.com/mantrakp04/ardia) by Mantra Patel (Apache-2.0); see NOTICE.

# Onboarding redesign: "Arc brain or Dia brain?"

Approved by the owner on 2026-10-24, with one addition: every option is animated, so you see what it does
instead of reading about it.

## Idea

Solara is Dia's polish with Arc's sidebar, and many settings already say "as in Arc" or "as in Dia". Onboarding
asks once which browser feels like home, uses the answer to fill in a preset, and then shows this-or-that cards.
Each card has a small animated illustration that plays its demo. The panel on the right is a mock window that
reflects every choice so far and animates from one state to the next.

## Flow

| # | Screen | Choices |
|---|---|---|
| 1 | Intro | unchanged |
| 2 | Where are you coming from? | Arc · Dia · Chrome · Safari · Firefox · Brave/Edge · Starting fresh. Browsers found on this Mac come first ("Found on this Mac"). Picking one sets the preset (Arc → Arc, otherwise Dia) and, unless it's "Starting fresh", offers the import for that browser, which runs while the next screens are shown. |
| 3 | Where do you keep your passwords? | 1Password · Bitwarden · KeePassXC · Proton Pass, installed apps first, then Solara. Skip leaves saving and filling alone. |
| 4 | Layout | Tabs: Sidebar / Top · Address bar: Toolbar / Sidebar (hidden with top tabs) · ⌘L: Under the address / Centered. A tag shows "Arc-style", "Dia-style" or "Your mix". |
| 5 | Tabs | ⌘T: New Tab page / Command bar · New tabs: Bottom / Top · Old tabs: Keep / Tidy after 12 h, 1 day, 1 week · On quit: Restore / Start fresh · Windows: Separate / Shared tabs. More options: Top Apps grid, peek modifier, ⌘Z reopens closed tab, ⌘-click tab groups. |
| 6 | Look | Theme color · Auto / Light / Dark · Website color in the tab bar on / off. More options: app icon, hide toolbar while scrolling, bookmarks bar. |
| 7 | Search | Search engine tiles · Typing a word: Website first / Search first. |
| 8 | Privacy in Solara | Standard or Strict ad blocking · Hide cookie banners. |
| 9 | Pin your apps | today's step, preselected from the imported history once the import has finished |
| 10 | Make it home | Default browser (7-day trial), Dock, open at login, links from other apps in Little Solara / a tab |
| 11 | Outro | postcard listing what you picked · Get Started / Take the Tour |

Every screen has Skip, which keeps the preset, and the progress dots. Going back keeps your choices. The `solara`
CLI step leaves onboarding and stays in Settings › Advanced.

## Privacy in Solara

The search step keeps its version 1 name `searchPrivacy` and both question indices. The new `privacy` step follows it. Saved `pins` and later steps still resume by name. Back retains the draft for this session. Skip only advances the onboarding document. Continue applies just the choices that changed, together, and reads the lists back. After a failure the card rereads Default and warns that other profiles may be out of date. Continue retries propagation even when Default already matches. Restarting setup reads the blocker again.

Standard uses uBlock’s default lists. Strict adds `adguard-generic` (the feed without EasyList), `adguard-spyware-url`, `adguard-popup-overlays`, `easylist-chat` and `easylist-newsletters`. Broader Widgets and Other Annoyances filters can target the same elements and hide unrelated controls. Neither level selects social, LAN or regional extras. The independent switch uses the same EasyList cookie family as Settings. Levels leave cookies, regional lists, site exceptions and unrelated manual extras alone. Extra lists can keep the label Custom even after a pick. Off and Custom start without a radio selection.

WebKit uses the bundled Lite manifest to show unavailable lists, including before the first WebKit tab opens. Its chat and newsletter groups are mapped. AdGuard Ads and Popup Overlays are absent. URL Tracking has a group, but the converter skips redirect rules that remove parameters. List coverage does not imply identical rules.

## Password manager setup

The tiles look for the four app bundles in /Applications and ~/Applications. The right panel and Settings › Passwords › Password manager apps › Set Up… share a guide. It opens the Chrome Web Store in a new regular window for the same profile. The user approves Chrome’s prompt and returns to the original window. Back, Skip and Continue remain available.

While the guide is open, a matching registry change or Check Again rechecks the store extension. Only an enabled store copy can be pinned. After pinning, the guide checks again before applying **Keep saving and filling with Solara** (off by default). An existing installation needs an explicit Use click. Choosing Solara and continuing turns saving and filling on. No saved login is moved. The guide shows the remaining desktop steps because Chrome’s extension list cannot establish app trust.

The version 1 document stores the optional manager and switch draft locally. Old documents resume by step name. Leaving the guide cancels observation and discards pending install intent. On return, use an installed extension explicitly. No new sync records are added. Existing extension sync rules for installs and pins still apply.

## Presets

| | Dia | Arc |
|---|---|---|
| `addressBar` | toolbar | sidebar |
| `commandBarPlacement` | field | centered |
| `newTabOpens` | page | commandBar |
| `newTabPosition` | bottom | top |
| `balancedTopApps` | false | true |
| `shareTabsAcrossWindows` | false | true |
| `cleanUpInactiveTabsAfterHours` | null | 12 |
| `openLinksInLittleSolara` | true | true |

A preset fills an onboarding draft. A screen writes its keys with `updateSettings` when you press Continue, so
only the keys someone actually saw land in `chosen`. A skipped screen writes nothing, so later default changes
still reach people who never saw it.

## Animation rules

- A card's demo plays once when its screen appears (staggered), again on hover, and again when it's selected.
  Nothing loops forever, and nothing animates on a screen that isn't shown.
- Use short, eased motion in the style of Dia's onboarding: 160–400 ms per move, ease-out, a demo of at most
  about 1.6 s.
- The mock window animates between states (the sidebar slides away for top tabs, the address field moves to
  the sidebar, the command bar drops in centered) instead of jumping.

## Choices that stay in Settings

Haptics, meeting tab groups, calendar and live folders, sync, profiles, saved login management and address autofill, shortcuts,
downloads, site permissions, the CLI, update channel, battery saver, PiP, video upscaling, media controls, and
the warn-before toggles.

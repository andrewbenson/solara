# Security

## Report a problem privately

Use [Report a vulnerability](https://github.com/andrewbenson/solara/security/advisories/new) on GitHub. Only the
maintainer sees it. Please don't open a public issue for a security problem.

Tell us:

- what an attacker needs first: a page you visit, an extension, an app connected as an agent, or access to the Mac
- the steps, and what happens
- the Solara version (Solara › About Solara) and the macOS version

A small test page helps. Please don't test on other people's accounts or data.

## Which versions get fixes

The latest stable release and the latest nightly. Solara updates itself; Solara › Check for Updates… gets the newest
one now.

## Problems in Chromium

If Chrome has the same problem, report it to [Chromium](https://www.chromium.org/Home/chromium-security/reporting-security-bugs/).
Solara takes Chromium's security fixes with each engine update, and a check every four hours tells us when new ones are out.

## By design

- An app you give Developer access can read and change anything on a page, passwords included. Settings › Agents says so
  before you allow it.
- Programs already running under your Mac account can reach what your account can reach.

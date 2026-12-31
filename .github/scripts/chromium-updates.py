#!/usr/bin/env python3
import argparse
import configparser
import datetime
import html
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PATCHES = ROOT / "engine/patches"
ENV = "engine/patches/build/env.sh"
TITLE = "Chromium and Helium release status"
OLD_TITLE = "Chromium security updates are waiting"
HISTORY = "https://versionhistory.googleapis.com/v1/chrome/platforms/{}/channels/stable/versions/all/releases"
BLOG = "https://chromereleases.googleblog.com/feeds/posts/default/-/Stable%20updates?alt=json&max-results=30"
LOG = "https://chromium.googlesource.com/chromium/src/+log/{}..{}?format=JSON"
HELIUM = "https://api.github.com/repos/imputnet/helium-chromium/tags?per_page=30"
HELIUM_CHROMIUM = "https://raw.githubusercontent.com/imputnet/helium-chromium/{}/chromium_version.txt"
NUMBER = r"\d+\.\d+\.\d+\.\d+"
FIX = re.compile(
    r"(?:\[\s*(\d+)\s*\]\s*)?(Critical|High|Medium|Low)\s+(CVE-\d{4}-\d{4,})\s*:\s*"
    r"([^\[\]]+?)(?:\.\s|\.$)", re.I
)


DEADLINE = None


def fetch(url):
    if DEADLINE is not None and time.monotonic() >= DEADLINE:
        raise TimeoutError("release source deadline reached")
    headers = {"User-Agent": "chromium-updates"}
    token = os.environ.get("GH_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=15) as reply:
        return reply.read().decode()


def run(*args):
    return subprocess.run(args, cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def version(value):
    if not re.fullmatch(NUMBER, value):
        raise ValueError("invalid Chromium version")
    return tuple(map(int, value.split(".")))


def pin(source):
    match = re.search(r"^export CHROMIUM_VERSION=(" + NUMBER + r")$", source, re.M)
    if not match:
        raise ValueError("missing CHROMIUM_VERSION")
    return match[1]


def serving(platform):
    query = {"filter": "endtime=none,fraction>0"}
    versions = {}
    groups = set()
    for _ in range(10):
        page = json.loads(fetch(HISTORY.format(platform) + "?" + urllib.parse.urlencode(query)))
        for row in page["releases"]:
            version(row["version"])
            if type(row["fraction"]) not in (float, int) or not 0 <= row["fraction"] <= 1:
                raise ValueError("invalid rollout fraction")
            if type(row.get("pinnable", False)) is not bool:
                raise ValueError("invalid pinnable field")
            if row["fraction"] > 0:
                if row.get("pinnable", False) is True:
                    continue
                groups.add(row.get("fractionGroup"))
                tag = row["version"]
                versions[tag] = versions.get(tag, 0) + row["fraction"]
        if not page.get("nextPageToken"):
            if not versions:
                raise ValueError("no active stable releases")
            if len(groups) != 1 or sum(versions.values()) > 1.000001:
                raise ValueError("ambiguous stable rollout groups")
            return versions
        query["pageToken"] = page["nextPageToken"]
    raise ValueError("incomplete release history")


def only_bump(ours, target):
    raw = fetch(LOG.format(ours, target))
    page = json.loads(raw.removeprefix(")]}'\n"))
    commits = page["log"]
    if not isinstance(commits, list) or not commits or not all(c["message"].strip() for c in commits):
        raise ValueError("invalid tag log")
    base, last = version(ours), version(target)
    if page.get("next") or base[:3] != last[:3] or len(commits) != last[3] - base[3]:
        return False
    prefix = target.rsplit(".", 1)[0]
    return all(commit["message"].splitlines()[0] == f"Incrementing VERSION to {prefix}.{last[3] - index}"
               for index, commit in enumerate(commits))


def carried():
    ids = set()
    for line in (PATCHES / "series").read_text().splitlines():
        fields = line.split("#")[0].split()
        if not fields or fields[0] == "layer":
            continue
        kind, name = fields
        if kind != "chromium":
            raise ValueError("unexpected patch series entry")
        patch = (PATCHES / name).read_text()
        header = re.split(r"^(?:diff |--- |@@ |Index: )", patch, maxsplit=1, flags=re.M)[0]
        ids.update(re.findall(r"\b(?:CVE-\d{4}-\d{4,}|\d{6,})\b", header.upper()))
    return ids


def desktop_posts(ours, overlap):
    start = 1
    reached = False
    for _ in range(20):
        feed = json.loads(fetch(f"{BLOG}&start-index={start}"))["feed"]
        entries = feed["entry"]
        if not entries:
            break
        for entry in entries:
            title = entry["title"]["$t"].lower()
            if "desktop" not in title or "stable" not in title or "extended stable" in title:
                continue
            body = " ".join(html.unescape(re.sub("<[^>]+>", " ", entry["content"]["$t"])).split())
            tags = set()
            for full, suffix in re.findall(r"\b(" + NUMBER + r")(?:/\.?(\d+))?", body[:400]):
                tags.add(full)
                if suffix:
                    tags.add(full.rsplit(".", 1)[0] + "." + suffix)
            if not tags:
                raise ValueError("desktop post has no version")
            oldest = min(map(version, tags))
            if oldest[0] < version(ours)[0]:
                if reached:
                    return
                continue
            yield tags, entry["published"]["$t"][:10], body
            if oldest <= version(ours):
                reached = True
                if not overlap:
                    return
        start += len(entries)
        if reached and start > int(feed.get("openSearch$totalResults", {}).get("$t", len(entries))):
            return
    raise ValueError("desktop feed did not reach the pin")


def fixes(body):
    count = re.search(r"\bincludes (\d+(?: \d+)*) security fix(?:es)?\b", body, re.I)
    if not count:
        count = re.search(r"\b(\d+) security fix(?:es)?\b(?! and rewards)", body, re.I)
    rows = FIX.findall(body)
    identifiers = re.findall(r"\bCVE-\d", body, re.I)
    for bug, severity, cve, description in rows:
        component = description.rsplit(" in ", 1)[-1].strip()
        if not component or "CVE-" in description:
            raise ValueError("invalid component")
        yield bug, severity.title(), cve.upper(), component
    if (not count or len(rows) != int(count[1].replace(" ", "")) or len(rows) != len(identifiers)
            or len({row[2].upper() for row in rows}) != len(rows)):
        raise ValueError("incomplete desktop fix list")


def rollout(ours, platform, tags, notes, errors):
    milestone = version(ours)[0]
    own = sum(share for tag, share in tags.items() if version(tag)[0] == milestone)
    newer = {tag: share for tag, share in tags.items() if version(tag)[0] > milestone}
    if not own:
        errors.append(f"{platform} milestone {milestone} no longer served")
    elif not newer:
        return
    elif own > 0.5:
        for tag, share in newer.items():
            notes.append(f"{platform} early stable {tag} ({share:.3%}), checking announced fixes")
    elif sum(newer.values()) > 0.5:
        errors.append(f"{platform} majority moved beyond milestone {milestone}")
    else:
        errors.append(f"{platform} no majority for milestone {milestone}")


def assess(ours, active, today):
    pending = {tag for tag in active if version(tag) > version(ours)}
    announced = {ours}
    covered = carried()
    missing = {}
    errors = []
    try:
        overlap = any(version(tag)[0] > version(ours)[0] for tag in active)
        for tags, published, body in desktop_posts(ours, overlap):
            announced.update(tags)
            pending.difference_update(tags)
            newer = sorted((tag for tag in tags if version(tag) > version(ours)), key=version)
            try:
                if newer and version(newer[0])[:3] == version(ours)[:3] and all(
                        only_bump(ours, tag) for tag in newer):
                    newer = []
                if not newer:
                    if any(version(tag)[0] == version(ours)[0] for tag in tags):
                        covered.update(row[2].upper() for row in FIX.findall(body))
                    continue
                age = (today - datetime.date.fromisoformat(published)).days
                if age < 0:
                    raise ValueError("future publication date")
                for bug, severity, cve, component in fixes(body):
                    if cve not in covered and bug not in covered:
                        missing[cve] = (severity, component, age, bug)
            except Exception as error:
                errors.append(f"{published} desktop release: {error}")
    except Exception as error:
        errors.append(f"Chrome Releases: {error}")
    for tag in sorted(pending, key=version):
        if version(tag)[0] > version(ours)[0]:
            continue
        try:
            base = max((candidate for candidate in announced if version(candidate) < version(tag)), key=version)
            if not only_bump(base, tag):
                errors.append(f"no desktop fix list for {tag}")
        except Exception as error:
            errors.append(f"{tag} tag log: {error}")
    return {cve: row for cve, row in missing.items() if cve not in covered}, errors


def advisories(ours):
    pins = configparser.ConfigParser()
    pins.read(PATCHES / "build/helium-pins.ini")
    current = pins["helium-chromium"]["tag"]
    tags = [t["name"] for t in json.loads(fetch(HELIUM))]
    newest = max((n for n in tags if re.fullmatch(r"\d+(?:\.\d+)+", n)), key=lambda n: tuple(map(int, n.split("."))))
    if tuple(map(int, newest.split("."))) > tuple(map(int, current.split("."))):
        yield f"Helium {current} pinned. {newest} is available on Chromium {fetch(HELIUM_CHROMIUM.format(newest)).strip()}."
    tag = run("git", "describe", "--tags", "--abbrev=0", "--match", "v*", "--exclude", "*-nightly*")
    stable = pin(run("git", "show", f"{tag}:{ENV}"))
    if version(stable) < version(ours) and not only_bump(stable, ours):
        yield f"Solara {tag} ships Chromium {stable}, earlier than main."


def update_issue(body, attention):
    issues = json.loads(run("gh", "issue", "list", "--state", "all", "--search", '"Chromium" in:title',
                            "--limit", "200", "--json", "number,title,body,state,author"))
    issue = next((i for i in issues if i["title"] in (TITLE, OLD_TITLE)
                  and i["author"]["login"] in ("github-actions", "github-actions[bot]", "app/github-actions")), None)
    if not issue:
        if attention:
            run("gh", "issue", "create", "--title", TITLE, "--body", body)
        return
    number = str(issue["number"])
    if issue["body"].strip() != body or issue["title"] != TITLE:
        run("gh", "issue", "edit", number, "--title", TITLE, "--body", body)
    if attention != (issue["state"] == "OPEN"):
        run("gh", "issue", "reopen" if attention else "close", number)


def main(argv=None):
    global DEADLINE
    DEADLINE = time.monotonic() + 210
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--issue", action="store_true")
    mode.add_argument("--release", action="store_true")
    parser.add_argument("--override", metavar="REASON")
    args = parser.parse_args(argv)
    if args.override is not None and (not args.release or not args.override.strip()):
        parser.error("--override requires --release and a written reason")
    lines, errors, missing, active, notes = [], [], {}, set(), []
    try:
        ours = pin((ROOT / ENV).read_text())
        lines.append(f"Chromium pin {ours}")
        for platform in ("mac_arm64", "mac"):
            try:
                tags = serving(platform)
                active.update(tags)
                rollout(ours, platform, tags, notes, errors)
                lines.append(f"{platform} stable: {', '.join(sorted(tags, key=version))}")
            except Exception as error:
                errors.append(f"{platform}: {error}")
        missing, failures = assess(ours, active, datetime.datetime.now(datetime.timezone.utc).date())
        errors.extend(failures)
        if args.issue:
            notes.extend(advisories(ours))
    except Exception as error:
        errors.append(str(error))
    lines.extend(notes)
    lines.extend(f"could not tell: {error}" for error in errors)
    for cve, (severity, component, age, bug) in missing.items():
        identifier = f"{cve} (crbug {bug})" if bug else cve
        lines.append(f"{severity} {identifier} — {component}, public for {age} days")
    attention = bool(errors or missing or notes)
    if not attention:
        lines.append("Up to date.")
    print("\n".join(lines))
    if args.issue:
        body = "\n".join(f"- {line}" for line in lines)
        if len(body.encode()) > 65000:
            body = body.encode()[:64000].decode(errors="ignore").rsplit("\n", 1)[0]
            body += "\nFull report in the Chromium updates workflow log."
        update_issue(body, attention)
    if args.override:
        print(f"Chromium release override: {args.override.strip()}")
        return 0
    blocked = errors or any(row[0] in ("Critical", "High") for row in missing.values())
    return int(args.release and bool(blocked))


if __name__ == "__main__":
    sys.exit(main())

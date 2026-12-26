#!/usr/bin/env python3
import configparser
import json
import os
import re
import subprocess
import sys
import urllib.request

TITLE = "Chromium security updates are waiting"
PINS = "engine/patches/build/helium-pins.ini"
ENV = "engine/patches/build/env.sh"
CHROME = "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Linux&num=1"
HELIUM = "https://api.github.com/repos/imputnet/helium-chromium/tags?per_page=30"
HELIUM_CHROMIUM = "https://raw.githubusercontent.com/imputnet/helium-chromium/{}/chromium_version.txt"


def fetch(url):
    headers = {"User-Agent": "chromium-updates"}
    token = os.environ.get("GH_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as reply:
        return reply.read().decode()


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout.strip()


def version(text):
    if not re.fullmatch(r"\d+(\.\d+)+", text):
        raise ValueError(f"not a version: {text[:40]!r}")
    return tuple(int(part) for part in text.split("."))


def newest(names):
    return max((n for n in names if re.fullmatch(r"\d+(\.\d+)+", n)), key=version)


def report(main, stable_tag, stable, chrome, helium_pin, helium, helium_chromium):
    behind = []
    if version(chrome) > version(main):
        behind.append(f"main is on Chromium {main}; Chrome stable is {chrome}.")
    if version(helium) > version(helium_pin):
        behind.append(f"main is on Helium {helium_pin}; Helium {helium} is out, on Chromium {helium_chromium}.")
    if version(chrome) > version(stable):
        behind.append(f"Solara {stable_tag} is on Chromium {stable}; Chrome stable is {chrome}.")
    return behind


def main():
    pins = configparser.ConfigParser()
    pins.read(PINS)
    ours = pins["chromium"]["version"]
    helium_pin = pins["helium-chromium"]["tag"]
    tag = run("git", "describe", "--tags", "--abbrev=0", "--match", "v*", "--exclude", "*-nightly*")
    stable = re.search(r"^export CHROMIUM_VERSION=(\S+)$", run("git", "show", f"{tag}:{ENV}"), re.M)[1]
    chrome = json.loads(fetch(CHROME))[0]["version"]
    helium = newest(t["name"] for t in json.loads(fetch(HELIUM)))
    behind = report(ours, tag, stable, chrome, helium_pin, helium, fetch(HELIUM_CHROMIUM.format(helium)).strip())
    print("\n".join(behind) or "Up to date.")
    if "--issue" not in sys.argv:
        return
    found = json.loads(run("gh", "issue", "list", "--state", "open", "--limit", "200", "--json", "number,title,body,author"))
    issue = next((i for i in found if i["title"] == TITLE and i["author"]["login"].endswith("github-actions")), None)
    body = "\n".join(f"- {line}" for line in behind)
    if behind and not issue:
        run("gh", "issue", "create", "--title", TITLE, "--body", body)
    elif behind and issue["body"].strip() != body:
        run("gh", "issue", "edit", str(issue["number"]), "--body", body)
        run("gh", "issue", "comment", str(issue["number"]), "--body", body)
    elif issue and not behind:
        run("gh", "issue", "close", str(issue["number"]), "--comment", "Up to date.")


if __name__ == "__main__":
    main()

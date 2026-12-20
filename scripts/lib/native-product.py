import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path

mac = Path(__file__).resolve().parents[2] / "apps/browser/macos"
contract = json.loads((mac / "Native/contracts.json").read_text())
contents = Path(sys.argv[1]) / "Contents"
resources = contents / "Resources"
frameworks = contents / "Frameworks"
engine = frameworks / "Chromium Framework.framework/Versions/Current"
app = contents / "MacOS/Solara"


def check(ok, detail):
    if not ok:
        raise SystemExit(f"Native product mismatch: {detail}")


def output(*args):
    return subprocess.check_output(args, text=True, errors="replace")


def plist(path):
    return plistlib.loads(path.read_bytes())


info = plist(contents / "Info.plist")
check("RCTNewArchEnabled" not in info, "guest plist key")
check(info["NSPrincipalClass"] == "BrowserCrApplication", "principal class")
for key in plist(mac / "Solara-macOS/Info.plist"):
    if key not in ("CFBundleIconFile",):
        check(key in info, key)
for name in ["Assets.car", "PrivacyInfo.xcprivacy", "Solara.sdef", "solara-cli-install.sh", "app-icon-solara.png",
             "page_script.js", "caption_readers.js", "webkit_pip_captions.js", "extension_store.js", "solara",
             "solara-engine-pair.plist", "Extensions/ublock/manifest.json", "Extensions/ublock.fingerprint",
             "Extensions/ublock-lite-settings", "WebKitBlocker/manifest.json"]:
    check((resources / name).exists(), name)
for name in ["PageTranslator.js", "new-tab-mark.png"]:
    check(len(list(resources.glob("*.bundle/**/" + name))) == 1, name)
for folder in ["site-icons", "solara"]:
    original = mac.parent / "assets" / folder
    for path in original.rglob("*"):
        if path.is_file() and not path.name.startswith("."):
            check((resources / folder / path.relative_to(original)).is_file(), path)
check((contents / "PlugIns/DockTile.plugin/Contents/MacOS/DockTile").is_file(), "DockTile")
for kind in ("", " (Renderer)", " (GPU)", " (Alerts)"):
    check((engine / f"Helpers/Solara Helper{kind}.app").is_dir(), kind)
for item in contract["droppedPodProducts"]:
    check(not (frameworks / item).exists() and not (resources / item).exists(), item)
check(not list(resources.glob("*.jsbundle")), "JS bundle")
check(not list(frameworks.glob("Solara*.framework")), "embedded static library")
sparkle = frameworks / "Sparkle.framework"
check(plist(sparkle / "Resources/Info.plist")["CFBundleShortVersionString"] == "2.9.6", "Sparkle version")
check("path @executable_path/../Frameworks " in output("otool", "-l", app), "embedded framework runpath")
links = output("otool", "-L", app)
if "@rpath/Solara.debug.dylib " in links:
    app = app.with_name("Solara.debug.dylib")
    links += output("otool", "-L", app)
check(links.count("Sparkle.framework/") == 1 and "Chromium Framework.framework/" in links, links)
check(not re.search(r"React|hermes|ExpoModules|Pods[-_]", links), links)
symbols = set(output("nm", "-gjU", engine / "Chromium Framework").splitlines())
for symbol in contract["requiredEngineExports"]:
    check("_" + symbol in symbols, symbol)
for cls in contract["engineClasses"]:
    check("_OBJC_CLASS_$_" + cls in symbols, cls)
principal = info["NSPrincipalClass"]
check(re.search(r"(?m)^ +name +0x[0-9a-f]+ " + re.escape(principal) + "$", output("otool", "-ov", engine / "Chromium Framework")), principal)
metadata = output("otool", "-ov", app)
for cls in set(contract["lookups"] + contract["kitObjc"] + ["SolaraCoreServices", "SolaraCoreEngineBridge",
               "ACScriptCreateCommand", "ACScriptProfile", "ACScriptTab", "ACScriptWindow"]) - set(contract["engineClasses"]):
    check(cls in metadata, cls)
for selector in ["application:openURLs:", "application:continueUserActivity:restorationHandler:",
                 "application:willContinueUserActivityWithType:", "application:delegateHandlesKey:",
                 "appleScriptWindows", "appleScriptProfiles", "applicationDockMenu:"]:
    check(selector in metadata, selector)
check("SPUUpdater" in output("nm", "-uj", app), "updater compiled out")
if len(sys.argv) > 2:
    baseline = Path(sys.argv[2]) / "Contents"
    old = plist(baseline / "Info.plist")
    for key in plist(mac / "Solara-macOS/Info.plist"):
        check(old.get(key) == info.get(key), key)
    excluded = set(contract["droppedPodProducts"]) | {"main.jsbundle"}
    for tree in ("Resources", "PlugIns", "Frameworks"):
        def names(base):
            return {p.relative_to(base / tree) for p in (base / tree).rglob("*") if p.is_file()}
        missing = [p for p in names(baseline) - names(contents) if p.parts[0] not in excluded]
        check(not missing, (tree, missing[:20]))
print("Verified native bundle, engine exports and Objective-C metadata")

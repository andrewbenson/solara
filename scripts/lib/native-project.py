import argparse
import hashlib
import json
import os
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path

os.chdir(Path(__file__).resolve().parents[2])
mac = Path("apps/browser/macos")
out = mac
native = mac / "Solara.xcodeproj"
manifest = json.loads((mac / "Native/project.json").read_text())
kit = Path("native/SolaraKit")
app = "Solara-macOS"
outputs = {}
objects = {}
files = []
products = []
targets = {}
members = {}
inputs = set()


def require(ok, message):
    if not ok:
        raise SystemExit(str(message))


def parse(text):
    tokens = iter(re.findall(r'"(?:\\.|[^"\\])*"|/\*.*?\*/|//[^\n]*|[{}()=;,]|[^\s{}()=;,"]+', text, re.S))
    stream = (t for t in tokens if not t.startswith(("/*", "//")))

    def value(t):
        if t == "{":
            result = {}
            for key in stream:
                if key == "}":
                    return result
                require(next(stream) == "=", key)
                result[value(key)] = value(next(stream))
                require(next(stream) == ";", key)
        if t == "(":
            items = []
            for item in stream:
                if item == ")":
                    return items
                items.append(value(item))
                require(next(stream) == ",", item)
        return json.loads(t) if t.startswith('"') else t

    return value(next(stream))


def encode(x):
    if isinstance(x, dict):
        return "{ " + " ".join(encode(k) + " = " + encode(v) + ";" for k, v in x.items()) + " }"
    if isinstance(x, list):
        return "(" + "".join(encode(v) + ", " for v in x) + ")"
    return x if re.fullmatch(r"[A-Za-z0-9_]+", x) else json.dumps(x, ensure_ascii=False)


def add(isa, key, **fields):
    uid = hashlib.sha256((isa + "/" + key).encode()).hexdigest()[:24].upper()
    require(uid not in objects, key)
    objects[uid] = dict(isa=isa, **fields)
    return uid


def ref(path, kind=None):
    path = Path(path)
    require(path.exists() or path in outputs, f"missing {path}")
    if not kind:
        kind = {".swift": "sourcecode.swift", ".mm": "sourcecode.cpp.objcpp", ".m": "sourcecode.c.objc",
                ".h": "sourcecode.c.h", ".js": "sourcecode.javascript", ".xcconfig": "text.xcconfig",
                ".modulemap": "sourcecode.module-map", ".plist": "text.plist.xml"}[path.suffix]
    uid = add("PBXFileReference", str(path), path=os.path.relpath(path, out), sourceTree="SOURCE_ROOT", lastKnownFileType=kind)
    files.append(uid)
    return uid


def build(uid, role="", **kwargs):
    return add("PBXBuildFile", uid + role, fileRef=uid, **kwargs)


def phase(name, kind, items, **fields):
    return add("PBX" + kind + "BuildPhase", name, buildActionMask="2147483647", files=items,
               runOnlyForDeploymentPostprocessing="0", **fields)


def configs(name, settings, base=None):
    ids = []
    for mode, values in settings.items():
        ids.append(add("XCBuildConfiguration", name + mode, name=mode, buildSettings=values,
                       **({"baseConfigurationReference": base} if base else {})))
    return add("XCConfigurationList", name, buildConfigurations=ids, defaultConfigurationName="Release",
               defaultConfigurationIsVisible="0")


def target(name, settings, phases, dependencies, packages):
    is_app = name == app
    kind = "application" if is_app else "framework"
    product = "Solara" if is_app else name
    product_id = add("PBXFileReference", name, explicitFileType="wrapper." + kind, includeInIndex="0",
                     path=product + (".app" if is_app else ".framework"), sourceTree="BUILT_PRODUCTS_DIR")
    products.append(product_id)
    edges = [add("PBXTargetDependency", name + dep, target=targets[dep]) for dep in dependencies]
    edges.extend(add("PBXTargetDependency", product, productRef=product) for product in packages)
    targets[name] = add("PBXNativeTarget", name, name=name, productName=product, productReference=product_id,
                        productType="com.apple.product-type." + kind, buildConfigurationList=settings,
                        buildPhases=phases, buildRules=[], dependencies=edges, packageProductDependencies=packages)


shared = manifest["shared"]
application = manifest["application"]
for cfg in application.values():
    require((mac / cfg["CODE_SIGN_ENTITLEMENTS"]).is_file(), cfg["CODE_SIGN_ENTITLEMENTS"])
    require(cfg["INFOPLIST_FILE"] == "Solara-macOS/Info.plist", "app plist")

outputs[out / "Native.xcconfig"] = """#include "Identity.xcconfig"
SWIFT_INCLUDE_PATHS = $(inherited) "$(BUILT_PRODUCTS_DIR)" "$(SRCROOT)/../../../native/SolaraKit/Sources/SolaraDurability/include" "$(BUILD_DIR)/../../SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite" "$(BUILD_DIR)/../../../../../SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite"
"""
base = ref(out / "Native.xcconfig")
info = plistlib.loads((mac / app / "Info.plist").read_bytes())
require("RCTNewArchEnabled" not in info, "guest plist")
ref(mac / app / "Info.plist")
kit_names = manifest["kit_names"]
kit_id = add("XCLocalSwiftPackageReference", "Kit", relativePath="../../../native/SolaraKit")
sparkle_id = add("XCRemoteSwiftPackageReference", "Sparkle", repositoryURL="https://github.com/sparkle-project/Sparkle",
                 requirement=dict(kind="exactVersion", version="2.9.6"))


def package(name, product):
    return add("XCSwiftPackageProductDependency", name + product, productName=product,
               package=sparkle_id if product == "Sparkle" else kit_id)


resources = [build(ref(p, t)) for p, t in manifest["appFiles"]["Resources"]]
for folder, spec in manifest["modules"].items():
    directory = Path("packages") / folder / "ios"
    name = spec["name"]
    paths = {p for p in directory.rglob("*") if p.suffix in (".swift", ".mm", ".m", ".h") and p.is_file()}
    require(paths, f"empty target {name}")
    inputs.update(paths)
    sources, headers, public = [], [], []
    members[name] = sorted(paths)
    for p in members[name]:
        uid = ref(p)
        if p.suffix != ".h":
            sources.append(build(uid))
        elif not spec["public_header_files"] or p.name in spec["public_header_files"]:
            public.append(p.name)
            headers.append(build(uid, settings=dict(ATTRIBUTES=["Public"])))
    for resource in spec["resources"]:
        resources.append(build(ref(directory / resource)))
    cfg = dict(PRODUCT_NAME=name, PRODUCT_MODULE_NAME=name, PRODUCT_BUNDLE_IDENTIFIER="network.benson.native." + name,
               MACH_O_TYPE="staticlib", DEFINES_MODULE="YES", SKIP_INSTALL="YES", GENERATE_INFOPLIST_FILE="YES",
               CODE_SIGNING_ALLOWED="NO", SWIFT_VERSION=spec["swift"])
    if folder == "solaracore":
        require(set(public) == set(spec["public_header_files"]), "Core public API")
        cfg["HEADER_SEARCH_PATHS"] = ["$(inherited)", "$(SRCROOT)/../../../engine/solaracore/src/solara/core/public"]
        cfg["USER_HEADER_SEARCH_PATHS"] = "$(TARGET_BUILD_DIR)/$(PUBLIC_HEADERS_FOLDER_PATH)"
    phases = []
    if public:
        umbrella = out / "Native" / (name + "-umbrella.h")
        module = umbrella.with_suffix(".modulemap")
        outputs[umbrella] = "".join(f"#import <{name}/{h}>\n" for h in public)
        outputs[module] = f'framework module {name} {{\n  umbrella header "{umbrella.name}"\n  export *\n  module * {{ export * }}\n}}\n'
        ref(module)
        cfg["MODULEMAP_FILE"] = "Native/" + module.name
        headers.append(build(ref(umbrella), settings=dict(ATTRIBUTES=["Public"])))
        phases.append(phase(name, "Headers", headers))
    if folder == "shell":
        sentinel = out / "Native/SparkleRequired.swift"
        outputs[sentinel] = "import Sparkle\n"
        sources.append(build(ref(sentinel)))
    phases.append(phase(name, "Sources", sources))
    deps = spec["dependencies"]
    packages = [package(name, p) for p in kit_names] if folder in ("solaracore", "settings", "sync", "store", "import") else []
    if folder == "shell":
        packages.append(package(name, "Sparkle"))
    modes = dict(Debug=dict(cfg, SWIFT_OPTIMIZATION_LEVEL="-Onone"), Release=cfg)
    target(name, configs(name, modes), phases, deps, packages)

tracked = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "packages/*/ios/*"], text=True)
expected = {Path(p) for p in tracked.splitlines() if Path(p).is_file() and p.endswith((".swift", ".mm", ".m", ".h", ".cpp", ".c", ".metal"))}
require(inputs == expected, f"source membership drift {inputs ^ expected}")
members[app] = [Path(p) for p, _ in manifest["appFiles"]["Sources"]]
require(set(members[app]) == {p for p in (mac / app).rglob("*") if p.suffix in (".swift", ".m", ".mm", ".cpp", ".c")}, "app membership drift")
stage, embed = manifest["stage"], manifest["embed"]
packages = [package(app, p) for p in kit_names + ["Sparkle"]]
links = [build(uid) for uid in products] + [add("PBXBuildFile", p, productRef=p) for p in packages]
phases = [add(key="Stage", **stage), phase(app, "Sources", [build(ref(p)) for p in members[app]]),
          phase(app, "Frameworks", links), phase(app, "Resources", resources), add(key="Embed", **embed)]
target(app, configs(app, application), phases, list(targets), packages)
group = add("PBXGroup", "Products", name="Products", children=products, sourceTree="<group>")
main = add("PBXGroup", "Root", children=files + [group], sourceTree="<group>")
root = add("PBXProject", "Native", buildConfigurationList=configs("Project", shared, base),
           compatibilityVersion="Xcode 14.0", developmentRegion="en", knownRegions=["en", "Base"],
           hasScannedForEncodings="0", mainGroup=main, productRefGroup=group, projectDirPath="", projectRoot="",
           targets=list(targets.values()), packageReferences=[kit_id, sparkle_id])
body = "".join(f"\t\t{k} = {encode(v)};\n" for k, v in objects.items())
outputs[native / "project.pbxproj"] = "{\n\tarchiveVersion = 1;\n\tclasses = {};\n\tobjectVersion = 56;\n\tobjects = {\n" + body + "\t};\n\trootObject = " + root + ";\n}\n"
scheme = ET.parse(native / "xcshareddata/xcschemes/Solara-macOS.xcscheme")
refs = scheme.findall(".//BuildableReference")
require(refs and all(r.get("BlueprintIdentifier") == targets[app] and r.get("ReferencedContainer") == "container:Solara.xcodeproj" for r in refs), "scheme target")
pins = manifest["pins"]
require([p["state"]["version"] for p in pins] == ["7.11.1", "2.9.6"], "package versions")
outputs[mac / "Solara.xcworkspace/xcshareddata/swiftpm/Package.resolved"] = json.dumps(dict(pins=pins, version=2), indent=2) + "\n"


def surface(text):
    patterns = {
        "objc": r"@implementation\s+(\w+(?:\s*\(\w+\))?)|@objc\((\w+)\)\s+(?:(?:public|private|final|internal|open)\s+)*class\b",
        "exports": r'@_cdecl\("(\w+)"\)|extern "C" [^\n(]*?\b(\w+)\(',
        "engine": r'\b(ac_[a-zA-Z0-9_]+)(?="|\s*\()',
        "lookups": r'NSClassFromString\(@?"((?:Solara|AC)\w+)"',
    }
    return {key: sorted({next(filter(None, m.groups())) for m in re.finditer(pattern, text)}) for key, pattern in patterns.items()}


native_text = "\n".join(p.read_text() for paths in members.values() for p in paths)
after = surface(native_text)
require(not re.search(r"(?m)^\s*(?:import (?:Expo|React)|#import [<\"](?:React|Expo))", native_text), "guest import")
for element in ET.parse(mac / app / "Solara.sdef").iter("cocoa"):
    cls = element.get("class", "")
    if "method" in element.attrib:
        method = element.get("method").rstrip(":")
        require("@objc func " + method + "(" in native_text, method)
    if cls.startswith("AC"):
        require(cls in after["objc"], cls)
for marker in ["class AppDelegate", "open urls: [URL]", "willContinueUserActivityWithType", "continue userActivity:",
               "NSApp.servicesMenu = services", "Handoff.continue(activity)", "class BrowserWindow: NSWindow",
               "delegateHandlesKey", "appleScriptWindows", "appleScriptProfiles", "AppUpdater.shared.start()",
               "try updater.start()", "SPUUserDriver", "SolaraCoreServices", "ACChromeWindowHost"]:
    require(marker in native_text, marker)
print("Native membership", {k: len(v) for k, v in members.items()})
print("Source contracts", {k: len(v) for k, v in after.items()})
kit_sources = sorted(p for p in (kit / "Sources").rglob("*") if p.is_file() or p.is_symlink())
kit_text = "\n".join(p.read_text() for p in kit_sources if p.suffix == ".swift")
engine_headers = [Path("engine/solaracore/src/solara/core/public/SolaraCore.h"),
                  Path("engine/chromium/src/chrome/browser/solara/public/ac_engine.h")]
api = "\n".join(p.read_text() for p in engine_headers)
unresolved = set(after["lookups"]) - set(after["objc"]) - set(surface(kit_text)["objc"]) - set(re.findall(r"@interface (\w+)", api))
require(not unresolved, unresolved)
engine_dir = engine_headers[1].parents[1]
implementation = "\n".join(p.read_text() for p in sorted(engine_dir.glob("ac_*")) if p.suffix in (".cc", ".mm"))
implementation += (engine_headers[0].parents[1] / "solaracore_api.mm").read_text()
exports = set(re.findall(r"AC_ENGINE_CALL\((ac_\w+)\)\s*\{", implementation))
exports.update(re.findall(r"AC_ENGINE_EXPORT\s+[^;{]*?\b(ac_\w+)\s*\(", implementation))
exports.update(re.findall(r"\b(ac_\w+_v1)\s*\([^;{}]*\)\s*\{", implementation))
commands = {"ac_downloads_" + verb for verb in ("cancel", "pause", "resume", "keep", "remove")}
optional = {"ac_downloads_begin_private", "ac_downloads_end_private"}
require("return false;" in native_text.split("bool SolaraPrivateDownloadSourceFenceAvailable() {", 1)[1].split("}", 1)[0], "private download guard")
for symbol in optional:
    require(re.search(r'if \(!SolaraPrivateDownloadSourceFenceAvailable\(\)\) return;\s*\[self call:@"' + symbol, native_text), symbol)
require("ac_agent_record_v1" in exports and 'if (!record) return completion(' in native_text, "optional recording entry point")
required = (set(after["engine"]) | commands) - optional - {"ac_downloads_", "ac_agent_record_v1"}
require(not required - exports, f"missing engine definitions {required - exports}")
after["requiredEngineExports"] = sorted(required)
after["disabledEngineCalls"] = sorted(optional)
after["engineDeclarations"] = sorted(set(re.findall(r"\b(ac_\w+)\s*\(", api)))
after["kitObjc"] = surface(kit_text)["objc"]
after["headerDeclarations"] = sorted(re.findall(r'(?:FOUNDATION_EXPORT|extern)\s+([^;"{}]+);',
    "\n".join(p.read_text() for p in inputs if p.suffix == ".h")))
after["engineClasses"] = sorted(set(re.findall(r"@interface (SolaraCore\w+)", api)))
after["droppedPodProducts"] = manifest["droppedPodProducts"]
after["scripting"] = sorted({key + "=" + value for element in ET.parse(mac / app / "Solara.sdef").iter("cocoa")
                             for key, value in element.attrib.items()})
after["moduleClasses"] = ["Solara.AppDelegate", "Solara.BrowserWindow"]
after["swiftClasses"] = sorted({name + "." + cls for name, paths in members.items() for p in paths if p.suffix == ".swift"
                                for cls in re.findall(r"\bclass (\w+)\s*:\s*(?:NSObject|NSWindow|NSViewController|NSDocument|NSApplication)\b", p.read_text())
                                if name != app})
require("PRODUCT_MODULE_NAME = Solara" in (mac / "Identity.xcconfig").read_text(), "app module")
inventory = [mac / p for p in ["Identity.xcconfig", "AdHoc.xcconfig", "Dev.xcconfig", "Native/project.json",
             "ExportOptions-DeveloperID.plist", "PrivacyInfo.xcprivacy", "Solara-macOS/Solara.sdef"]]

inventory += list(mac.glob("Solara-macOS/*.entitlements"))
inventory += list(Path("packages/solaracore/scripts/signing").glob("*.entitlements")) + engine_headers
inventory += [kit / "Package.swift", kit / "Sources/SolaraDurability/include/module.modulemap",
              kit / "Sources/SolaraDurability/include/SolaraDurability.h", Path("packages/shell/docktile/build.sh"),
              Path("packages/shell/scripts/bundle-cli-installer.sh"), Path("packages/solaracore/scripts/embed.sh"),
              Path("packages/solaracore/scripts/stage-framework.sh"), Path("packages/solaracore/scripts/write-engine-pair.sh")]
inventory += list((mac.parent / "assets").glob("developer-stripes-*.png"))
after["shared"] = {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(inventory)}
trees = [kit / "Sources", mac / app / "Assets.xcassets", mac.parent / "assets/solara", mac.parent / "assets/site-icons",
         Path("packages/solaracore/extensions"), Path("packages/shell/docktile")]
for tree in trees:
    names = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", str(tree)], text=True).splitlines()
    names = [p for p in names if Path(p).is_file()]
    require(names, f"missing inputs under {tree}")
    after["shared"][str(tree) + "/"] = hashlib.sha256("\n".join(sorted(names)).encode()).hexdigest()
for name in ["apps/cli/install.sh", "packages/shell/ios/AppIcon.swift",
             "packages/solaracore/scripts/ubo.sh", "packages/solaracore/scripts/ubol.sh", "packages/solaracore/scripts/embed-ubol.sh"]:
    require(Path(name).is_file(), name)
outputs[out / "Native/contracts.json"] = json.dumps(after, indent=2, sort_keys=True) + "\n"
parser = argparse.ArgumentParser()
parser.add_argument("--write", action="store_true")
parser.add_argument("--compare", type=Path, default=out)
args = parser.parse_args()
for path, content in outputs.items():
    if args.write:
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists() or path.read_text() != content:
            path.write_text(content)
    else:
        candidate = args.compare / path.relative_to(out)
        require(candidate.is_file(), f"native drift: {candidate}")
        if candidate.name == "Package.resolved":
            require(json.loads(candidate.read_text())["pins"] == pins, f"native drift: {candidate}")
        else:
            require(candidate.read_text() == content, f"native drift: {candidate}")
require(parse(outputs[native / "project.pbxproj"])["objects"] == objects, "project round trip")
print("Verified", len(outputs), "native files")

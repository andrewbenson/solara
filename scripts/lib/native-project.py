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
shipping = mac / "Solara.xcodeproj"
out = mac.parent / "native-macos"
native = out / "SolaraNative.xcodeproj"
kit = Path("native/SolaraKit")
app = "Solara-macOS"
guest = set("""
solaracore/ChromeUIModule.swift solaracore/ExtensionsModule.swift solaracore/RNPageEventTap.swift
solaracore/RCTTouchHandler+Pages.mm solaracore/SolaraCorePixelGrid.mm shell/InlineCompletion.swift
store/RNPageReports.swift settings/Hosted/SolaraHostedView.swift settings/Omnibox/NativeOmniboxDriverView.swift
settings/SidePanel/NativeSidePanelSpacer.swift settings/TabPool/TabPoolModule.swift
settings/DockSelection/DockSelectionModule.swift settings/SitePanel/SitePanelModule.swift
""".split())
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


old = parse((shipping / "project.pbxproj").read_text())
src = old["objects"]
project = src[old["rootObject"]]
legacy, = [src[t] for t in project["targets"]]
require(legacy["name"] == app, legacy["name"])
parents = {child: obj for obj in src.values() for child in obj.get("children", [])}


def shipping_files(kind):
    p, = [src[i] for i in legacy["buildPhases"] if src[i]["isa"] == "PBX" + kind + "BuildPhase"]
    for item in p["files"]:
        uid = src[item]["fileRef"]
        f = src[uid]
        if f["path"].endswith("ExpoModulesProvider.swift") or f["path"] == "DisableFusebox.mm":
            continue
        base = parents[uid].get("path", "") if f["sourceTree"] == "<group>" else ""
        path = Path(os.path.normpath(mac / base / f["path"]))
        yield path, f.get("lastKnownFileType", "text.xml")


def settings(obj):
    return {src[i]["name"]: src[i]["buildSettings"].copy() for i in src[obj["buildConfigurationList"]]["buildConfigurations"]}


shared = settings(project)
application = settings(legacy)
for mode, cfg in shared.items():
    for key in ["REACT_NATIVE_PATH", "USE_HERMES", "IPHONEOS_DEPLOYMENT_TARGET"]:
        del cfg[key]
    cfg.update(SDKROOT="macosx", ARCHS="arm64", MACOSX_DEPLOYMENT_TARGET="26.0")
    a = application[mode]
    require(a.pop("OTHER_SWIFT_FLAGS") == "$(inherited) -D EXPO_CONFIGURATION_" + mode.upper(), mode)
    a["INFOPLIST_FILE"] = "Native-Info.plist"
    a["LD_GENERATE_MAP_FILE"] = "YES"
    a["LD_RUNPATH_SEARCH_PATHS"] += " @executable_path/../Frameworks @loader_path/../Frameworks"
    require((mac / a["CODE_SIGN_ENTITLEMENTS"]).is_file(), mode)
    a["CODE_SIGN_ENTITLEMENTS"] = "../macos/" + a["CODE_SIGN_ENTITLEMENTS"]

outputs[out / "Native.xcconfig"] = """#include "../macos/Identity.xcconfig"
SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) SOLARA_NATIVE_ONLY
GCC_PREPROCESSOR_DEFINITIONS = $(inherited) SOLARA_NATIVE_ONLY=1
SWIFT_INCLUDE_PATHS = $(inherited) "$(BUILT_PRODUCTS_DIR)" "$(SRCROOT)/../../../native/SolaraKit/Sources/SolaraDurability/include" "$(BUILD_DIR)/../../SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite" "$(BUILD_DIR)/../../../../../SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite"
"""
base = ref(out / "Native.xcconfig")
info = plistlib.loads((mac / app / "Info.plist").read_bytes())
del info["RCTNewArchEnabled"]
outputs[out / "Native-Info.plist"] = plistlib.dumps(info, sort_keys=False).decode()
ref(out / "Native-Info.plist")
podfile = (mac / "Podfile").read_text()
kit_names = re.search(r"kit_products = %w\[([^\]]+)\]", podfile)[1].split()
require(len(kit_names) == 10 and "MACOSX_DEPLOYMENT_TARGET'] = '26.0'" in podfile, "Podfile changed")
kit_id = add("XCLocalSwiftPackageReference", "Kit", relativePath="../../../native/SolaraKit")
sparkle_id = add("XCRemoteSwiftPackageReference", "Sparkle", repositoryURL="https://github.com/sparkle-project/Sparkle",
                 requirement=dict(kind="exactVersion", version="2.9.6"))


def package(name, product):
    return add("XCSwiftPackageProductDependency", name + product, productName=product,
               package=sparkle_id if product == "Sparkle" else kit_id)


def field(spec, key):
    match = re.search(r"^  s\." + key + r"\s*= (.*)$", spec, re.M)
    return re.findall("'([^']+)'", match[1]) if match else []


resources = [build(ref(p, t)) for p, t in shipping_files("Resources")]
frameworks = set()
seen_guest = set()
for folder in "solaracore shell shaders import sync store settings".split():
    directory = Path("packages") / folder / "ios"
    spec_path, = directory.glob("*.podspec")
    spec = spec_path.read_text()
    name, = field(spec, "name")
    paths = set()
    for pattern in field(spec, "source_files"):
        parts = re.fullmatch(r"(.*)\{(.*)\}", pattern)
        for glob in ([parts[1] + ext for ext in parts[2].split(",")] if parts else [pattern]):
            paths.update(directory.glob(glob))
    inputs.update(paths)
    excluded = {p for p in paths if folder + "/" + str(p.relative_to(directory)) in guest}
    seen_guest.update(folder + "/" + str(p.relative_to(directory)) for p in excluded)
    sources, headers, public = [], [], []
    members[name] = sorted(paths - excluded)
    for p in members[name]:
        uid = ref(p)
        if p.suffix != ".h":
            sources.append(build(uid))
        elif not field(spec, "public_header_files") or p.name in field(spec, "public_header_files"):
            public.append(p.name)
            headers.append(build(uid, settings=dict(ATTRIBUTES=["Public"])))
    for resource in field(spec, "resources"):
        resources.append(build(ref(directory / resource)))
    cfg = dict(PRODUCT_NAME=name, PRODUCT_MODULE_NAME=name, PRODUCT_BUNDLE_IDENTIFIER="network.benson.native." + name,
               MACH_O_TYPE="staticlib", DEFINES_MODULE="YES", SKIP_INSTALL="YES", GENERATE_INFOPLIST_FILE="YES",
               CODE_SIGNING_ALLOWED="NO", SWIFT_VERSION="6.0" if "'SWIFT_VERSION' => '6.0'" in spec else "5.0")
    if folder == "solaracore":
        require(set(public) == set(field(spec, "public_header_files")), "Core public API")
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
    deps = re.findall(r"s\.dependency '(Solara\w+)'", spec)
    packages = [package(name, p) for p in kit_names] if folder in ("solaracore", "settings", "sync", "store", "import") else []
    if folder == "shell":
        packages.append(package(name, "Sparkle"))
    modes = dict(Debug=dict(cfg, SWIFT_OPTIMIZATION_LEVEL="-Onone"), Release=cfg)
    target(name, configs(name, modes), phases, deps, packages)
    for key, flag in [("frameworks", "-framework"), ("weak_frameworks", "-weak_framework"), ("libraries", "-l")]:
        frameworks.update((flag, lib) for lib in field(spec, key))

require(seen_guest == guest, guest - seen_guest)
tracked = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "packages/*/ios/*"], text=True)
expected = {Path(p) for p in tracked.splitlines() if p.endswith((".swift", ".mm", ".m", ".h", ".cpp", ".c", ".metal"))}
require(inputs == expected, f"pod membership drift {inputs ^ expected}")
for cfg in application.values():
    for flag, lib in sorted(frameworks):
        cfg["OTHER_LDFLAGS"].extend([flag + lib] if flag == "-l" else [flag, lib])

members[app] = [p for p, _ in shipping_files("Sources")]
scripts = [src[i].copy() for i in legacy["buildPhases"] if src[i]["isa"] == "PBXShellScriptBuildPhase"]
stage, embed = [s for s in scripts if "packages/" in s["shellScript"]]
require("stage-framework.sh" in stage["shellScript"], "engine stage changed")
stage["shellScript"] = 'python3 "$PROJECT_DIR/../../../scripts/lib/native-engine.py"\n'
embed["shellScript"] = '''set -e
if [ "$SOLARA_COMPILE_ONLY" = 1 ]; then exit 0; fi
if [ "$CONFIGURATION" = Release ]; then
  assets="$PROJECT_DIR/../assets"
  destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/assets/assets"
  mkdir -p "$destination"
  cp -R "$assets/solara" "$assets/site-icons" "$assets/app-icon-solara.png" "$assets"/developer-stripes-*.png "$destination/"
fi
''' + embed["shellScript"]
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
scheme, = (shipping / "xcshareddata/xcschemes").glob("*.xcscheme")
outputs[native / "xcshareddata/xcschemes/SolaraNative.xcscheme"] = scheme.read_text().replace(project["targets"][0], targets[app]).replace("Solara.xcodeproj", native.name)
pin_path = "xcshareddata/swiftpm/Package.resolved"
pins = json.loads((mac / "Solara.xcworkspace" / pin_path).read_text())["pins"]
require([p["state"]["version"] for p in pins] == ["7.11.1"], "GRDB pin")
pins.append(dict(identity="sparkle", kind="remoteSourceControl", location=objects[sparkle_id]["repositoryURL"],
                 state=dict(revision="ac2def288cbff5cfc7df3ffef6abdf45b72bcb0a", version="2.9.6")))
outputs[native / "project.xcworkspace" / pin_path] = json.dumps(dict(pins=pins, version=2), indent=2) + "\n"


def variant(path, native_only):
    active = True
    stack = []
    lines = []
    for line in path.read_text().splitlines():
        directive = re.match(r"\s*#(if|ifdef|ifndef|else|elseif|endif)\b(.*)", line)
        if directive:
            op, expr = directive.groups()
            if op.startswith("if"):
                choice = None if "SOLARA_NATIVE_ONLY" not in expr else native_only != ("!" in expr)
                stack.append((active, choice))
                active = active and choice is not False
            elif op == "endif":
                active = stack.pop()[0]
            else:
                parent, choice = stack[-1]
                active = parent and choice is not True
        elif active:
            lines.append(line)
    return "\n".join(lines)


def surface(text):
    patterns = {
        "objc": r"@implementation\s+(\w+(?:\s*\(\w+\))?)|@objc\((\w+)\)\s+(?:(?:public|private|final|internal|open)\s+)*class\b",
        "exports": r'@_cdecl\("(\w+)"\)|extern "C" [^\n(]*?\b(\w+)\(',
        "engine": r'\b(ac_[a-zA-Z0-9_]+)(?="|\s*\()',
        "lookups": r'NSClassFromString\(@?"((?:Solara|AC)\w+)"',
    }
    return {key: sorted({next(filter(None, m.groups())) for m in re.finditer(pattern, text)}) for key, pattern in patterns.items()}


all_paths = sorted(inputs | set(members[app]) | {mac / app / "DisableFusebox.mm"})
legacy_text = "\n".join(variant(p, False) for p in all_paths)
native_text = "\n".join(variant(p, True) for paths in members.values() for p in paths)
before, after = surface(legacy_text), surface(native_text)
removed = {k: sorted(set(before[k]) - set(after[k])) for k in before}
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
    require(marker in native_text and marker in legacy_text, marker)
print("Native membership", {k: len(v) for k, v in members.items()})
print("Source contracts", {k: len(v) for k, v in after.items()}, "removed", removed)
require(removed == dict(objc=["ACDisableFusebox", "ACFieldTimingModule", "ACPixelGridModule", "RCTTouchHandler (Pages)"],
                        exports=[], engine=[], lookups=[]), removed)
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
required = (set(after["engine"]) | commands) - optional - {"ac_downloads_"}
require(not required - exports, f"missing engine definitions {required - exports}")
after["requiredEngineExports"] = sorted(required)
after["disabledEngineCalls"] = sorted(optional)
after["engineDeclarations"] = sorted(set(re.findall(r"\b(ac_\w+)\s*\(", api)))
after["kitObjc"] = surface(kit_text)["objc"]
after["headerDeclarations"] = sorted(re.findall(r'(?:FOUNDATION_EXPORT|extern)\s+([^;"{}]+);',
    "\n".join(p.read_text() for p in inputs if p.suffix == ".h")))
after["dropped"] = removed
after["engineClasses"] = sorted(set(re.findall(r"@interface (SolaraCore\w+)", api)))
after["guestFiles"] = sorted(guest | {"Solara-macOS/DisableFusebox.mm", "ExpoModulesProvider.swift"})
after["guestPhases"] = [s["name"] for s in scripts if s not in (stage, embed)]
after["droppedPodProducts"] = sorted(Path(path).name for script in scripts if script["name"].startswith("[CP]")
                                     for path in script.get("outputPaths", []) if path.endswith((".bundle", "hermes.framework")))
after["scripting"] = sorted({key + "=" + value for element in ET.parse(mac / app / "Solara.sdef").iter("cocoa")
                             for key, value in element.attrib.items()})
after["moduleClasses"] = ["Solara.AppDelegate", "Solara.BrowserWindow"]
after["swiftClasses"] = sorted({name + "." + cls for name, paths in members.items() for p in paths if p.suffix == ".swift"
                                for cls in re.findall(r"\bclass (\w+)\s*:\s*(?:NSObject|NSWindow|NSViewController|NSDocument|NSApplication)\b", variant(p, True))
                                if name != app})
after["droppedSettings"] = ["IPHONEOS_DEPLOYMENT_TARGET", "REACT_NATIVE_PATH", "USE_HERMES",
                            "OTHER_SWIFT_FLAGS=-D EXPO_CONFIGURATION_{DEBUG,RELEASE}", "Pods-Solara-macOS.*.xcconfig"]
after["droppedInfoKeys"] = ["RCTNewArchEnabled"]
require("PRODUCT_MODULE_NAME = Solara" in (mac / "Identity.xcconfig").read_text(), "app module")
inventory = [mac / p for p in ["Identity.xcconfig", "AdHoc.xcconfig", "Dev.xcconfig", "Podfile",
             "ExportOptions-DeveloperID.plist", "PrivacyInfo.xcprivacy", "Solara-macOS/Solara.sdef"]]
inventory += [shipping / "project.pbxproj", mac / "Podfile.lock"]
inventory += list(mac.glob("Solara-macOS/*.entitlements")) + list(Path("packages").glob("*/ios/*.podspec"))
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
    require(names and all(Path(p).exists() for p in names), f"missing inputs under {tree}")
    after["shared"][str(tree) + "/"] = hashlib.sha256("\n".join(sorted(names)).encode()).hexdigest()
for name in ["apps/cli/install.sh", "packages/shell/ios/AppIcon.swift", "apps/browser/src/nativeApi.tsx",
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

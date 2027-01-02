#!/usr/bin/env python3
"""Build four local Debug apps with Xcode signing disabled from an invited Apple kit and prepared public dependencies.

Run with python3 -IB. Use a private 0700 scratch directory outside the repository.
Pass an existing SwiftPM cache with its Package.resolved and a prepared MPVKit-DVFEL
package. No package downloads, signing, installation, launch or release actions.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
APP = ROOT / "app"
FILM_ORDERS = "webapp/src/lib/filmOrders.json"
TARGETS = {
    "VortXiOSNative": ("com.stremiox.app.native-dev", "generic/platform=iOS", "ios-arm64", "iphoneos"),
    "VortXMac": ("com.stremiox.mac-dev", "platform=macOS,arch=arm64", "macos-arm64", ""),
    "VortXTV": ("com.stremiox.tv-dev", "generic/platform=tvOS", "tvos-arm64", "appletvos"),
    "VortXTVLite": ("com.stremiox.tv.lite-dev", "generic/platform=tvOS", "tvos-arm64", "appletvos"),
}
EXTRAS = {"VortXTopShelf": "com.stremiox.tv-dev.topshelf", "VortXAetherKit": "com.stremiox.tv.aetherkit-dev"}
EMPTY = ("VORTX_EDGE_SECRET", "TRAKT_CLIENT_ID", "TRAKT_CLIENT_SECRET", "SIMKL_CLIENT_ID", "SIMKL_CLIENT_SECRET")
# Canonical JSON of the reviewed six public SwiftPM pins, independent of whitespace or pin order.
SWIFTPM = "356461a3acd346c97dac5c2f65f4c536e16b2d24448db94e3da6c4e51606f7c4"
# Relative names and digests of all eight localised manifests, including the Swift 5.5 variant.
MANIFESTS = "b7f60486a313b8d5f6fb7238c02e4cf8211181b359f22bb50252a5f40897e11f"
PACKAGES = {"MPVKit": ("MPVKit-DVFEL", "MPVKit-GPL"), "AetherEngine": ("AetherEngine", "AetherEngine"),
            "GoogleCast": ("google-cast-ios-sdk", "GoogleCastDynamic")}
PROJECT = "VortXLocal"
GATE = '''set -eu
test "$CONFIGURATION" = Debug
test "$ACTION" = build
test "$CODE_SIGNING_ALLOWED" = NO
test "$PRODUCT_BUNDLE_IDENTIFIER" = "%s"
'''


def require(value):
    if not value:
        raise ValueError("local build refused")


def sha(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def validate_paths(args):
    for path in (args.kit, args.record, args.scratch_root, args.packages, args.mpvkit, args.lock):
        require(path.is_absolute() and path.resolve(strict=True) == path)
        require(not re.search(r'[\x00-\x1f"$`\\]', str(path)))
    for path in (args.kit, args.record, args.scratch_root):
        require(not any(parent.samefile(ROOT) for parent in (path, *path.parents)))
    for folder in (args.kit, args.packages, args.mpvkit):
        require(folder.is_dir() and not args.scratch_root.is_relative_to(folder))
    require(args.lock.is_file() and args.record.is_file())
    root = args.scratch_root.stat()
    require(stat.S_ISDIR(root.st_mode) and root.st_uid == os.getuid() and stat.S_IMODE(root.st_mode) == 0o700)
    for pin, size in ((args.revision, 40), (args.record_sha256, 64)):
        require(len(pin) == size and re.fullmatch("[0-9a-f]+", pin) and pin != "0" * size)


def clean_env(work):
    return {"HOME": str(work / "home"), "CFFIXED_USER_HOME": str(work / "home"),
            "TMPDIR": str(work / "tmp"), "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0",
            "USER": "developer", "LOGNAME": "developer",
            "SWIFTPM_MODULECACHE_OVERRIDE": str(work / "modules"), "CLANG_MODULE_CACHE_PATH": str(work / "modules"),
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "GIT_CONFIG_NOSYSTEM": "1"}


def darwin_temp():
    root = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
                                        text=True, env={}).strip()).resolve(strict=True)
    require(re.fullmatch(r"/private/var/folders/[\w+-]+/[\w+-]+/T", str(root)))
    require(root.is_dir() and root.stat().st_uid == os.getuid())
    return root


def sandbox(work, read, *, generator=False, compiler=False):
    # Permit the OS and compiler toolchains, then just this phase's declared inputs.
    # Xcode's helpers need local IPC. No network sockets, credential agents or checkout writes.
    roots = ["/System", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec",
             "/usr/share", "/Applications/Xcode.app", "/Library/Developer", "/Library/Apple",
             "/Library/Frameworks/Python.framework", "/Library/Preferences", "/Library/Fonts",
             "/opt/homebrew/Cellar", "/usr/local/Cellar", "/private/etc/hosts", "/private/etc/passwd", "/private/etc/group",
             "/private/etc/localtime", "/private/etc/services", "/dev"]
    inputs = [Path(name) for name in roots] + list(read)
    clauses = ['(version 1)', '(allow default)', '(deny file-read-data)', '(deny file-write*)',
               '(deny network-outbound (remote ip "*:*"))', '(deny network-inbound (local ip "*:*"))',
               '(deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.security.agent"))',
               '(allow file-read-data (literal "/"))', '(allow file-write* (literal "/dev/null"))']
    for path in inputs:
        kind = "subpath" if path.is_dir() else "literal"
        clauses.append(f'(allow file-read-data ({kind} {json.dumps(str(path))}))')
    clauses.append(f'(allow file-read-data file-write* (subpath {json.dumps(str(work))}))')
    if generator or compiler:
        temp = darwin_temp()
        uuid = "-".join("[A-F0-9]" * n for n in (8, 4, 4, 4, 12))
    if generator:
        # XcodeGen stages its own workspace and Foundation's atomic replacements
        # in the OS temp directory, ignoring the supplied TMPDIR.
        for suffix in (uuid + "-[0-9]+-[A-F0-9]+/XcodeGen", "TemporaryItems/NSIRD_xcodegen_[a-zA-Z0-9_]+"):
            clauses.append(f'(allow file-read-data file-write* (regex #"^{temp}/{suffix}(/.*)?$"))')
        clauses.append(f'(allow file-read-data file-write* (regex #"^{temp}/{uuid}-[0-9]+-[A-F0-9]+$"))')
    if compiler:
        # Foundation's atomic writes and Swift Build's temporary plist directories
        # use the OS temp root even when HOME and TMPDIR are private.
        clauses.append(f'(allow file-read-data (literal "{temp}/xcrun_db"))')
        # Asset Catalog stages its database in a UUID-named directory. Allow
        # directory handling and just the catalogue files there, never its siblings.
        nonce = "[A-Za-z0-9]" * 8
        for directory in (uuid, "ibtoold-[0-9]+"):
            pattern = f'(regex #"^{temp}/{directory}$")'
            clauses.append(f'(allow file-write-create {pattern})')
            clauses.append(f'(allow file-read-data file-write-unlink (require-all (vnode-type DIRECTORY) {pattern}))')
        for catalog in ("Untitled-" + nonce, uuid + "/assets"):
            pattern = f'(regex #"^{temp}/{catalog}[.]uicatalog(-journal|-shm|-wal)?$")'
            clauses.append(f'(allow file-read-data file-write* {pattern})')
        for suffix in ("TemporaryItems/NSIRD_(xcodebuild|SWBBuildService|xcstringstool|ibtool)_[a-zA-Z0-9_]+",
                       "Large-AppIcon-Scratch-" + uuid + "[.]xcassets",
                       "actool-sprite-atlas-scratch-" + uuid, "ibtoold-[0-9]+/IB", "swbuild[.]tmp[.]" + nonce):
            clauses.append(f'(allow file-read-data file-write* (regex #"^{temp}/{suffix}(/.*)?$"))')
    return "\n".join(clauses)


def run(work, *command, log=None, read=()):
    compiler = command[0] == "/usr/bin/xcodebuild"
    profile = sandbox(work, read, generator=Path(command[0]).name == "xcodegen", compiler=compiler)
    if compiler:
        # macOS refuses a second sandbox for the Swift SDK macro server. Only
        # pass this to the compiler running inside the outer profile above.
        require(command[-1] == "build" and "CODE_SIGNING_ALLOWED=NO" in command)
        command = (*command[:-1], "OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -disable-sandbox", "build")
    return subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", profile, *map(str, command)], check=True,
        cwd=work, env=clean_env(work), stdin=subprocess.DEVNULL,
        stdout=log or subprocess.PIPE, stderr=log or subprocess.DEVNULL).stdout


def verify_kit(args, work):
    checker = SCRIPTS / "verify-local-engine-kit.py"
    # The verifier walks from the root with O_DIRECTORY and O_NOFOLLOW.
    # Python enumerates the scripts directory to locate the one permitted helper.
    # Grant the directory itself here, never recursive read access to its contents.
    parents = tuple(dict.fromkeys((SCRIPTS, *args.kit.parents, *args.record.parents)))
    profile = sandbox(work, (checker, SCRIPTS / "contributor_bundle.py", args.kit, args.record,
                              Path(sys.executable).resolve(), Path(sys.base_prefix)))
    profile += "".join(f'\n(allow file-read-data (literal {json.dumps(str(p))}))' for p in parents)
    result = subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", profile, sys.executable, "-IB", str(checker),
         "--platform", "apple", "--kit", str(args.kit), "--record", str(args.record),
         "--record-sha256", args.record_sha256, "--revision", args.revision],
        cwd=work, env=clean_env(work), check=True, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    require(result == b"Local engine kit verified.\n")


def public_pins(lock):
    pins = sorted(json.loads(lock.read_bytes())["pins"], key=lambda pin: pin["identity"])
    packed = json.dumps(pins, sort_keys=True, separators=(",", ":")).encode()
    require(hashlib.sha256(packed).hexdigest() == SWIFTPM)
    return {pin["identity"]: pin for pin in pins}


SOURCES = {
    "AetherEngine": ("Package.swift", "LICENSE", "Sources", "Tests", "Examples"),
    "FFmpegBuild": ("Package.swift", "LICENSE", "LICENSES", "Sources", "Tests"),
    "LibDovi": ("Package.swift", "LICENSE", "Dovi.xcframework"),
    "SMBClient": ("Package.swift", "Package@swift-5.5.swift", "LICENSE", "Sources", "Tests"),
    "gtm-session-fetcher": ("Package.swift", "LICENSE", "Sources", "SwiftPMTests", "UnitTests"),
    "google-cast-ios-sdk": ("Package.swift", "LICENSE", "GoogleCastDynamic.swift", "GoogleCastStatic.swift"),
    "MPVKit-DVFEL": ("Package.swift", "Sources", "artifacts"),
}

# SHA-256 manifests of the reviewed dependency inputs and expanded binary artifacts.
# Check both the supplied tree and the private staged bytes before compiling any manifest.
PINS = {
    "AetherEngine": "5aa1c79a85a242423e9da4acac0f1ae7e75c8d72ab5f7ee234bb78b3e423cc2c",
    "FFmpegBuild": "080ec71a2cabc2b30bcdac074a4570025ba6b7e890f222c89ad940a9d4b28ad6",
    "LibDovi": "9be5c0425c2109fd8a6a6e8907cb83d7c5c2fe2106d07985edfbfe4d95f28c1a",
    "SMBClient": "fe8fcd2b333dc775a5fcad58546eab95abcd3e5c0b4c218680005fff88394715",
    "gtm-session-fetcher": "024e69a838f70adecb8989c6ef36c47327758b9009dede8f3a212f2c36a82459",
    "google-cast-ios-sdk": "d61b64b5916e263c48fa46e59ca179fadf94cb6d555049585e2a33f477abc769",
    "MPVKit-DVFEL": "06345cb196ea8bd5f845eb9b9827dfdef0fbe8afd9fba1ec04fb3284eb2149c3",
    "artifacts/mpvkit-dvfel": "00fd30c1437b68c422d66d4aab0967a2f91d6da0e4a7cc99396c63414a42d309",
    "artifacts/google-cast-ios-sdk": "c1a678929beacbf61ed93fdc2d842b9b239fe14b0e4a2c5efb20fd6ea6c7f084",
}

def tree_pin(root, names):
    # Include each entry's relative path, type, executable bit, content or relative symlink target.
    require(root.is_dir() and root.resolve(strict=True) == root)
    h = hashlib.sha256()

    def visit(path):
        mode = path.lstat().st_mode
        rel = path.relative_to(root).as_posix()
        require(path.name not in {".git", ".swiftpm", ".build"})
        if stat.S_ISDIR(mode):
            for child in sorted(path.iterdir()):
                visit(child)
            return
        if stat.S_ISLNK(mode):
            dest = os.readlink(path)
            require(not os.path.isabs(dest) and path.resolve(strict=True).is_relative_to(root))
            kind, value = "link", dest
        else:
            require(stat.S_ISREG(mode))
            kind, value = "exec" if mode & 0o111 else "file", sha(path)
        h.update(json.dumps([rel, kind, value], separators=(",", ":")).encode() + b"\n")

    for name in sorted(names):
        require(name not in ("", ".", "..") and Path(name).name == name)
        visit(root / name)
    return h.hexdigest()


def stage_inputs(source, dest, names, pin):
    require(tree_pin(source, names) == pin and not dest.exists())
    dest.mkdir()
    for name in names:
        item = source / name
        require(not item.is_symlink())
        if item.is_dir():
            shutil.copytree(item, dest / name, symlinks=True, copy_function=shutil.copy)
        else:
            shutil.copy(item, dest / name, follow_symlinks=False)
    require(tree_pin(dest, names) == pin)


def local_manifest(folder, artifacts):
    # Change dependency locations only in the staged manifests. No Swift or binary payload changes.
    manifest = folder / "Package.swift"
    text = manifest.read_text()
    if folder.name == "AetherEngine":
        # The local project selects its reviewed traits explicitly. Keep optional TrueHD off.
        require(".default(enabledTraits: [])" in text)
        text, count = re.subn(r'(?m)^ +(?:\.package\(url: "[^"]+/LibTrueHD"|\.product\(name: "TrueHD", package: "LibTrueHD", condition: .+TrueHDObjectAudio).*$', "", text)
        require(count == 2)
    dependency = r'(?m)^([ ]*)\.package\(url: "https://github\.com/[^"]+/([^"/]+?)(?:\.git)?", \.upToNext(?:Major|Minor)\(from: "[0-9.]+"\)\)'
    def local(match):
        name = match[2]
        require(name in SOURCES and (folder.parent / name / "Package.swift").is_file())
        return match[1] + '.package(path: "../' + name + '")'
    text, n = re.subn(dependency, local, text)
    require(n == {"AetherEngine": 3, "google-cast-ios-sdk": 1}.get(folder.name, 0))
    if folder.name == "google-cast-ios-sdk":
        # Both Swift wrappers scan the package root. Keep the translations in their
        # own binary frameworks so SwiftPM does not compile every slice twice.
        sources = '      path: ".",\n      sources:'
        require(text.count(sources) == 2)
        text = text.replace(sources, '      path: ".",\n      exclude: ["LocalBinaries"],\n      sources:')

    def binary(match):
        name = match[1]
        require(name in artifacts)
        binary_name = "GoogleCast" if folder.name == "google-cast-ios-sdk" else name
        rel = f"LocalBinaries/{name}/{binary_name}.xcframework"
        require((folder / rel).is_dir())
        return f'.binaryTarget(name: "{name}", path: "{rel}")'
    text, count = re.subn(r'\.binaryTarget\(\s*name:\s*"([\w-]+)",\s*url:\s*"https://[^"]+",\s*checksum:\s*"[0-9a-f]{64}"\s*\)', binary, text)
    require(count == len(artifacts) and not re.search(r'(?m)^\s*(?:\.package\()?url:', text))
    manifest.chmod(0o600)
    manifest.write_text(text)


def verification_command(work):
    # Both pinned player checks use plain mktemp -d. Darwin can ignore TMPDIR
    # without a template, so give just those checks an explicit in-sandbox path.
    require(":" not in str(work))
    tools = work / "verify-tools"
    tools.mkdir(mode=0o700)
    helper = tools / "mktemp"
    helper.write_text('#!/bin/bash\n[[ $# == 1 && $1 == -d ]] || exit 64\n'
                      'exec /usr/bin/mktemp -d "$TMPDIR/tmp.XXXXXXXXXX"\n')
    helper.chmod(0o700)
    # macOS rejects a nested sandbox when SwiftPM evaluates a manifest. Keep
    # the outer sandbox in force and accept only the pinned player's dump.
    swift = tools / "swift"
    swift.write_text('#!/bin/bash\nset -eu\n'
                     '[[ $# == 4 && $1 == package && $2 == dump-package && $3 == --package-path '
                     '&& $4 == "$PWD/dependencies/MPVKit-DVFEL" ]] || exit 64\n'
                     'exec "$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" '
                     'package --disable-sandbox dump-package --package-path "$4"\n')
    swift.chmod(0o700)
    return ["/usr/bin/env", f"PATH={tools}:" + clean_env(work)["PATH"]]


def prepare_packages(args, work, pins):
    # Never execute the cache's git configuration or consult its mutable workspace-state.
    dest = work / "dependencies"
    dest.mkdir()
    require(set(pins) == {name.lower() for name in SOURCES if name != "MPVKit-DVFEL"})
    for name, names in SOURCES.items():
        source = args.mpvkit if name == "MPVKit-DVFEL" else args.packages / "checkouts" / name
        stage_inputs(source, dest / name, names, PINS[name])
    verifier = SCRIPTS / "verify-mpvkit-dvfel-artifacts.sh"
    tls = SCRIPTS / "verify-mpvkit-dvfel-apple-tls.sh"
    run(work, *verification_command(work), "/bin/bash", verifier, dest / "MPVKit-DVFEL", read=(verifier, tls))
    for name in SOURCES:
        folder = dest / name
        names = ()
        if name in ("MPVKit-DVFEL", "google-cast-ios-sdk"):
            key = "artifacts/" + name.lower()
            source = args.packages / key
            require(source.resolve(strict=True) == source)
            names = tuple(path.name for path in source.iterdir())
            stage_inputs(source, folder / "LocalBinaries", names, PINS[key])
        local_manifest(folder, names)
    return dest


def film_orders_file():
    path = ROOT / FILM_ORDERS
    require(path.is_file() and path.resolve(strict=True) == path)
    return path


def make_spec(spec, work, kit, mpvkit, revision, pins):
    # These constraints guide the online resolver. Locally the staged AetherEngine
    # manifest already refers to these dependencies by path, with no extra products.
    constraints = {"FFmpegBuild", "LibDovi", "SMBClient"}
    require(spec["packages"].keys() == PACKAGES.keys() | constraints)
    for name in constraints:
        pin = pins[name.lower()]
        require(spec["packages"][name] == {"url": pin["location"], "exactVersion": pin["state"]["version"]})
    aether_traits = spec["packages"]["AetherEngine"].get("traits")
    require(aether_traits == ["DolbyVisionFelCurves", "DolbyVisionStillReshaping", "DTSXObjectAudio", "DualLayerDolbyVision"])
    spec["name"] = PROJECT
    spec["options"]["createIntermediateGroups"] = False
    spec["packages"] = {
        key: {"path": os.path.relpath(mpvkit.parent / folder, work)}
        for key, (folder, _) in PACKAGES.items()
    }
    spec["packages"]["AetherEngine"]["traits"] = aether_traits
    spec["targets"] = {name: spec["targets"][name] for name in (*TARGETS, *EXTRAS)}
    spec["schemes"] = {name: {"build": {"targets": {name: ["run"]}},
                              "run": {"config": "Debug"}} for name in TARGETS}
    require("include" not in spec and "configFiles" not in spec)
    for name, target in spec["targets"].items():
        require(not set(target).intersection(("configFiles", "preBuildScripts", "postCompileScripts")))
        ident = TARGETS[name][0] if name in TARGETS else EXTRAS[name]
        settings = target["settings"]["base"]
        settings.update(PRODUCT_BUNDLE_IDENTIFIER=ident, CODE_SIGNING_ALLOWED="NO", CODE_SIGNING_REQUIRED="NO")
        target["preBuildScripts"] = [{"name": "Require local Debug with signing disabled", "script": GATE % ident,
                                      "basedOnDependencyAnalysis": False}]
        if "entitlements" in target:
            entitlement = target["entitlements"]
            entitlement["path"] = name + ".entitlements"
            if "com.apple.security.application-groups" in entitlement["properties"]:
                entitlement["properties"]["com.apple.security.application-groups"] = ["group.com.stremiox.tv.dev"]
        orders = {"path": "../" + FILM_ORDERS, "buildPhase": "resources"}
        require(target["sources"].count(orders) == int(name in TARGETS))
        for index, source in enumerate(target["sources"]):
            item = {"path": source} if isinstance(source, str) else source
            path = (APP / item["path"]).resolve()
            if item == orders:
                require(path == film_orders_file())
            else:
                require(path.is_relative_to(APP) or path == ROOT / "CHANGELOG.md")
            item["path"] = os.path.relpath(path, work)
            target["sources"][index] = item
        if "SWIFT_OBJC_BRIDGING_HEADER" in settings:
            settings["SWIFT_OBJC_BRIDGING_HEADER"] = str(APP / settings["SWIFT_OBJC_BRIDGING_HEADER"])
        if "INFOPLIST_FILE" in settings:
            source = (APP / settings["INFOPLIST_FILE"]).resolve(strict=True)
            require(source.is_relative_to(APP))
            info = plistlib.loads(source.read_bytes())
            info.update(VortXLocalContributor=True, VortXEngineSourceRevision=revision)
            for field in ("VortXEdgeSecret", "TraktClientId", "SIMKLClientId"):
                info.pop(field, None)
            settings["INFOPLIST_FILE"] = name + ".plist"
            settings.update(INFOPLIST_KEY_CFBundleDisplayName="VortX Lite Dev" if name == "VortXTVLite" else "VortX Dev",
                            VORTX_URL_SCHEME="vortx-lite-dev" if name == "VortXTVLite" else "vortx-dev")
            (work / settings["INFOPLIST_FILE"]).write_bytes(plistlib.dumps(info))
        if name not in TARGETS:
            continue
        flags = settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"].split()
        require(("VORTX_ENGINE_SERVER" in flags) == (name in ("VortXiOSNative", "VortXTV")))
        require(("VORTX_NO_EMBEDDED_SERVER" in flags) == (name == "VortXTVLite"))
        frameworks = [entry for entry in target["dependencies"] if "framework" in entry]
        require(frameworks == [{"framework": "Vendor/VortxEngine.xcframework", "embed": False}])
        frameworks[0]["framework"] = os.path.relpath(kit / "VortxEngine.xcframework", work)
        phases = target["postBuildScripts"]
        require(len(phases) == (2 if name == "VortXMac" else 1))
        require(phases[-1]["script"] == '"${SRCROOT}/../scripts/embed-aether-frameworks.sh"')
        phases[-1]["script"] = '"' + str(SCRIPTS / "embed-aether-frameworks.sh") + '"'
        if name == "VortXMac":
            daemon = str(kit / "vortx-streaming-server")
            require('${SRCROOT}/Vendor/vortx-streaming-server' in phases[0]["script"])
            phases[0]["script"] = phases[0]["script"].replace('${SRCROOT}/Vendor/vortx-streaming-server', daemon)
            phases[0]["inputFiles"] = [daemon]
        settings.update(LD_GENERATE_MAP_FILE="YES", LD_MAP_FILE_PATH="$(TARGET_TEMP_DIR)/local-engine.map",
                        ENABLE_DEBUG_DYLIB="NO")
    return spec


def build_inputs(args):
    app_inputs = ("Sources", "SourcesShared", "SourcesTV", "SourcesiOS", "SourcesAetherBridge",
                  "SourcesAetherKit", "Resources", "ResourcesTV")
    inputs = [APP / folder for folder in app_inputs]
    inputs.extend([ROOT / "CHANGELOG.md", film_orders_file(), SCRIPTS / "embed-aether-frameworks.sh",
                   args.kit / "VortxEngine.xcframework", args.kit / "vortx-streaming-server"])
    require(all(path.resolve(strict=True) == path for path in inputs))
    return inputs


def write_project(work, name, spec, read=()):
    specfile = work / (name + ".yml")
    specfile.write_text(json.dumps(spec, indent=2))
    xcodegen = shutil.which("xcodegen", path="/opt/homebrew/bin:/usr/local/bin:/usr/bin")
    require(xcodegen)
    run(work, Path(xcodegen).resolve(strict=True), "generate", "--spec", specfile, read=read)
    project = work / (spec["name"] + ".xcodeproj")
    resolved = project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    resolved.parent.mkdir(exist_ok=True, parents=True)
    resolved.write_text('{"pins": [], "version": 2}\n')
    return project


def generate(args, work, dependencies, pins):
    ruby = 'require "yaml"; require "json"; print JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))))'
    source = APP / "project.yml"
    data = run(work, "/usr/bin/ruby", "--disable-gems", "-e", ruby, source, read=(source,))
    spec = make_spec(json.loads(data), work, args.kit, dependencies / "MPVKit-DVFEL", args.revision, pins)
    project = write_project(work, "local", spec, read=build_inputs(args))
    policy = SCRIPTS / "native-apple-swift6-policy.rb"
    run(work, "/usr/bin/ruby", "--disable-gems", policy, project, "native", read=(policy,))
    return project


def xcode_options(project, packages, derived, target, destination):
    return ["/usr/bin/xcodebuild", "-project", project, "-scheme", target, "-configuration", "Debug",
            "-destination", destination, "-derivedDataPath", derived,
            "-clonedSourcePackagesDirPath", packages, "-disableAutomaticPackageResolution",
            "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates", "-jobs", "4",
            "ARCHS=arm64", "ONLY_ACTIVE_ARCH=NO", "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "DEVELOPMENT_TEAM=",
            *(key + "=" for key in EMPTY)]


def build_command(project, packages, derived, target):
    return [*xcode_options(project, packages, derived, target, TARGETS[target][1]), "build"]


def resolve_dependencies(work, packages):
    # SwiftPM must start its own native sandbox to evaluate the manifests.
    # Populate this build's private cache before we generate any app project.
    deps = work / "dependencies"
    manifests = {}
    for manifest in deps.glob("*/Package*.swift"):
        require(manifest.resolve(strict=True) == manifest and manifest.is_file())
        manifests[str(manifest.relative_to(deps))] = sha(manifest)
    require(hashlib.sha256(json.dumps(manifests, sort_keys=True).encode()).hexdigest() == MANIFESTS)
    name = "LocalDependencies"
    spec = {"name": name,
            "packages": {key: {"path": "dependencies/" + folder} for key, (folder, _) in PACKAGES.items()},
            "targets": {name: {"type": "library.static", "platform": "iOS", "deploymentTarget": "16.0",
                               "dependencies": [{"package": key, "product": product}
                                                for key, (_, product) in PACKAGES.items()]}}}
    project = write_project(work, "deps-local", spec)
    text = (project / "project.pbxproj").read_text()
    require(not any(token in text for token in ("XCRemoteSwiftPackageReference", "PBXShellScriptBuildPhase",
                                               "shellScript", "https:", "../", "/Users/", ".swift", "VortxEngine")))
    require(all("dependencies/" + folder in text for folder, _ in PACKAGES.values()))
    require(not list(project.rglob("*.xcscheme")))
    options = xcode_options(project, packages, work / name, name, "generic/platform=iOS")
    with (work / "dependencies.log").open("xb") as log:
        subprocess.run([*options, "-resolvePackageDependencies"], cwd=work, env=clean_env(work),
                       check=True, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
    resolved = project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    require(not resolved.exists() or json.loads(resolved.read_bytes())["pins"] == [])


def verify_map(path, archive, pin, server):
    require(archive.is_file() and not archive.is_symlink() and sha(archive) == pin)
    lines = path.read_bytes().splitlines()
    markers = (b"# Object files:", b"# Sections:", b"# Symbols:")
    require(all(lines.count(marker) == 1 for marker in markers))
    objects, sections, symbols = (lines.index(marker) for marker in markers)
    require(objects < sections < symbols)
    members, indexes = set(), set()
    for line in lines[objects + 1:sections]:
        row = re.fullmatch(rb"\[\s*(\d+)\]\s+(.+)", line)
        require(row and int(row[1]) not in indexes)
        indexes.add(int(row[1]))
        if b"libvortx_ffi.a" in row[2]:
            require(re.fullmatch(re.escape(os.fsencode(archive)) + rb"\([^()]+\)", row[2]))
            members.add(int(row[1]))
    require(members)
    live = b"\n".join(lines[symbols + 1:]).split(b"# Dead Stripped Symbols:", 1)[0]
    expected = {b"init_runtime", b"resolve_json", b"dispatch_json", b"resource_host_load_json"}
    if server:
        expected.add(b"server_start")
    found = set()
    for match in re.finditer(rb"\[\s*(\d+)\]\s+_vortx_(\w+)$", live, re.M):
        if match[2] in expected:
            require(int(match[1]) in members and match[2] not in found)
            found.add(match[2])
    require(found == expected)


def product(args, derived, target, receipt):
    identifier, _, slice_name, sdk = TARGETS[target]
    config = "Debug-" + sdk if sdk else "Debug"
    products = derived / "Build/Products" / config
    bundle = products / ((target if sdk else "VortX") + ".app")
    root = bundle if sdk else bundle / "Contents"
    plist = plistlib.loads((root / "Info.plist").read_bytes())
    require(plist["CFBundleIdentifier"] == identifier and plist["VortXLocalContributor"] is True)
    require(plist["VortXEngineSourceRevision"] == args.revision)
    require(not any(plist.get(field) for field in ("VortXEdgeSecret", "TraktClientId", "SIMKLClientId")))
    require(not (root / "_CodeSignature").exists() and not (root / "embedded.mobileprovision").exists())
    binary = (root if sdk else root / "MacOS") / plist["CFBundleExecutable"]
    require(binary.is_file() and not binary.is_symlink())
    require((root / "Frameworks/VortXAetherKit.framework").is_dir())
    require(not (root / "embedded.provisionprofile").exists())
    if target == "VortXTV":
        child = root / "PlugIns/VortXTopShelf.appex/Info.plist"
        require(plistlib.loads(child.read_bytes())["CFBundleIdentifier"] == EXTRAS["VortXTopShelf"])
    if not sdk:
        daemon = root / "Resources/vortx-streaming-server"
        require(sha(daemon) == receipt["vortx-streaming-server"] and os.access(daemon, os.X_OK))
    link = derived / "Build/Intermediates.noindex" / (PROJECT + ".build") / config / (target + ".build") / "local-engine.map"
    archive_pin = receipt["VortxEngine.xcframework/" + slice_name + "/libvortx_ffi.a"]
    verify_map(link, products / "libvortx_ffi.a", archive_pin, target in ("VortXiOSNative", "VortXTV"))
    return {"id": identifier, "engine": archive_pin, "binary": sha(binary), "map": sha(link)}


def build(args):
    require(sys.platform == "darwin")
    validate_paths(args)
    pins = public_pins(args.lock)
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(dir=args.scratch_root, prefix="VortXLocal-", suffix=".noindex"))
    print("Private local build directory", work, flush=True)
    for folder in ("home", "tmp"):
        (work / folder).mkdir()
    verify_kit(args, work)
    receipt = json.loads((args.kit / "BUNDLE-RECEIPT.json").read_bytes())["files"]
    print("Verifying and staging local dependencies", flush=True)
    dependencies = prepare_packages(args, work, pins)
    packages = work / "swiftpm"
    packages.mkdir()
    resolve_dependencies(work, packages)
    print("Generating private development project", flush=True)
    for name in ("ENGINE-BINARY-LICENSE.md", "ENGINE-THIRD-PARTY-NOTICES.txt"):
        shutil.copyfile(args.kit / name, work / name)
    project = generate(args, work, dependencies, pins)
    results = {}
    for target in TARGETS:
        print("Building local Debug", target, flush=True)
        verify_kit(args, work)
        derived = work / target
        with (work / (target + ".log")).open("xb") as log:
            run(work, *build_command(project, packages, derived, target), log=log, read=build_inputs(args))
        verify_kit(args, work)
        resolved = project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        require(not resolved.exists() or json.loads(resolved.read_bytes())["pins"] == [])
        results[target] = product(args, derived, target, receipt)
    (work / "local-only.json").write_text(json.dumps({"localOnly": True, "xcodeSigning": False, "targets": results}, indent=2) + "\n")
    print("Verified four local Debug apps. Keep all outputs private.")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid local app build arguments. See --help.\n")


def parse(argv):
    parser = Parser(description=__doc__, allow_abbrev=False)
    for name in ("kit", "record", "scratch-root", "packages", "lock", "mpvkit"):
        parser.add_argument("--" + name, type=Path, required=True)
    for name in ("record-sha256", "revision"):
        parser.add_argument("--" + name, required=True)
    args = parser.parse_args(argv)
    if sum(arg.startswith("--") for arg in argv) != 8:
        parser.error("duplicate option")
    return args


if __name__ == "__main__":
    try:
        build(parse(sys.argv[1:]))
    except subprocess.CalledProcessError as failure:
        # Never include the command arguments, sandbox profile or build output in public logs.
        program = Path(failure.cmd[3] if failure.cmd[0] == "/usr/bin/sandbox-exec" else failure.cmd[0]).name
        sys.exit(f"Local Apple build stopped during {program}. Check private build logs.")
    except (OSError, ValueError, KeyError, IndexError, TypeError, RuntimeError, subprocess.SubprocessError,
            plistlib.InvalidFileException):
        sys.exit("Local Apple build stopped. Check the kit, prepared dependencies and private build logs.")

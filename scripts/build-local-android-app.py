#!/usr/bin/env python3
"""Build two private, unsigned debug APKs from a verified invitation kit on macOS.

Run with python3 -IB. Use absolute, physical paths. Supply the unpacked kit
and independent pins from verify-local-engine-kit.py, a new empty 0700
scratch directory, the SDK's pinned NDK, a trusted JDK 21, the official
Gradle 9.9.4 binary ZIP matching the wrapper, the parent of an offline modules-2
dependency cache and the pinned upstream QuickJS archive. Acquire the public
mpv component as documented before this step. Never publish the outputs.
This does not install, launch, sign or test the app on a device.
"""
import argparse
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import zipfile

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
ANDROID = ROOT / "android"
ABIS = ("arm64-v8a", "armeabi-v7a", "x86_64")
ENGINE = "libvortx_ffi.so"
TASKS = (":app:assembleFullDebug", ":app:assemblePlayDebug")
APP_ID = "com.vortx.android.kitcheck"
SANDBOX = "/usr/bin/sandbox-exec"
GRADLE = "gradle-9.9.4"
GRADLE_SHA256 = "b2e9488498a2495d12f499d55c9a16fc48b1961ef051d384e13276e333de9f9b"
QUICKJS = "b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a"
FIELDS = {"TRAKT_CLIENT_ID", "TRAKT_CLIENT_SECRET", "SIMKL_CLIENT_ID", "SIMKL_CLIENT_SECRET"}
PROVIDER_ASSETS = (
    "jsproviders/cheerio.bundle.js",
    "jsproviders/crypto-js.min.js",
    "licenses/jsproviders/cheerio-MIT.txt",
    "licenses/jsproviders/cheerio-dependencies.txt",
    "licenses/jsproviders/crypto-js-MIT.txt",
)
BUILD_FILES = (
    "settings.gradle.kts", "build.gradle.kts", "gradle.properties", "gradle/libs.versions.toml",
    "mpv-component.properties", "app/build.gradle.kts", "mpv-seam/build.gradle.kts",
    "mpv-seam/consumer-rules.pro", "app/src/main/AndroidManifest.xml", "mpv-seam/src/main/AndroidManifest.xml",
)
SOURCE_DIRS = (
    "app/src/main/aidl", "app/src/main/assets", "app/src/main/cpp", "app/src/main/kotlin", "app/src/main/res",
    "app/src/full/assets", "app/src/full/kotlin", "app/src/play/kotlin",
    "mpv-seam/src/main/cpp", "mpv-seam/src/main/kotlin",
)

# The existing source resolver must never run, even during project configuration.
# The empty directory selects Gradle's normal no-Cargo debug case. Fail closed if
# the task would actually run. No task exclusions or release DSL changes.
INIT = r"""
def work = new File(System.getenv('KIT_WORK')).canonicalFile
def kit = new File(work, 'kit/jniLibs')
def required = [':app:assembleFullDebug', ':app:assemblePlayDebug']
def guard = { ok -> if (!ok) throw new GradleException('Local kit build refused') }
guard(gradle.startParameter.offline && gradle.startParameter.taskNames == required)
guard(gradle.startParameter.excludedTaskNames.empty && !gradle.startParameter.buildCacheEnabled)
gradle.beforeProject { p ->
    guard([':', ':app', ':mpv-seam'].contains(p.path))
    p.layout.buildDirectory.set(new File(work, 'out/' + p.name))
    if (p.path == ':') return
    def app = p.path == ':app'
    p.pluginManager.withPlugin(app ? 'com.android.application' : 'com.android.library') {
        p.extensions.getByName('androidComponents').finalizeDsl({ dsl ->
            dsl.externalNativeBuild.cmake.buildStagingDirectory = new File(work, 'cmake/' + p.name)
            if (app) {
                guard(p.findProperty('vortx.engine.coreDir') == new File(work, 'no-source').absolutePath)
                guard(!p.hasProperty('vortx.engine.recipe') && !p.hasProperty('vortx.requireEngine'))
                def debug = dsl.buildTypes.getByName('debug')
                debug.signingConfig = null
                debug.applicationIdSuffix = '.kitcheck'
                dsl.sourceSets.configureEach { s ->
                    s.jniLibs.setSrcDirs(s.name == 'main' ? [kit.absolutePath] : [])
                }
                dsl.packaging.jniLibs.keepDebugSymbols.add('**/libvortx_ffi.so')
                dsl.defaultConfig.externalNativeBuild.cmake.arguments.addAll([
                    '-DFETCHCONTENT_SOURCE_DIR_QUICKJS_SOURCE=' + new File(work, 'quickjs').absolutePath,
                    '-DFETCHCONTENT_FULLY_DISCONNECTED=ON'
                ])
            }
        } as org.gradle.api.Action)
    }
    if (app) {
        p.tasks.matching { it.name == 'cargoNdkBuildVortxFfi' }.configureEach {
            doFirst { throw new GradleException('Source build prohibited in local kit mode') }
        }
    }
}
gradle.taskGraph.whenReady { graph ->
    def paths = graph.allTasks.collect { it.path }
    guard(paths.containsAll(required + [':verifyMpvComponent', ':app:cargoNdkBuildVortxFfi',
        ':app:mergeFullDebugJniLibFolders', ':app:mergePlayDebugJniLibFolders']))
    guard(!graph.allTasks.any { it.name ==~ /(?i).*(release|upload|publish|install|connected|validateSigning).*/
        || it.name ==~ /(?i)^sign.*/ })
}
"""

# Gradle workers need loopback IPC. Refuse other IP connections, hide personal
# files and old build inputs, and keep all project writes outside the checkout.
PROFILE = r"""
(version 1)
(allow default)
(deny network-outbound (remote ip))
(allow network-outbound (remote ip "localhost:*"))
(deny network-inbound (local ip))
(allow network-inbound (local ip "localhost:*"))
(deny file-read-data (subpath (param "USER")))
(allow file-read-data (subpath (param "JAVA")) (subpath (param "SDK"))
    (subpath (param "DIST")) (subpath (param "MODULES")) (subpath (param "PROJECT"))
    (literal (param "CHANGELOG")) (subpath (param "WORK")))
(deny file-read-data (subpath (param "JNI")) (subpath (param "OLD_APP"))
    (subpath (param "OLD_MPV")) (subpath (param "OLD_CXX")) (subpath (param "OLD_SEAM"))
    (literal (param "LOCAL")))
(deny file-write* (subpath (param "USER")) (subpath (param "PROJECT"))
    (subpath (param "JAVA")) (subpath (param "SDK")) (subpath (param "MODULES")))
(allow file-write* (subpath (param "WORK")))
(deny file-write* (subpath (param "DIST")) (subpath (param "SNAPSHOT")) (subpath (param "SENTINEL"))
    (subpath (param "QUICKJS")) (subpath (param "PROVIDER_ASSETS")) (literal (param "INIT")))
"""


def require(condition):
    if not condition:
        raise ValueError("local Android build refused")


def physical(value):
    path = Path(value)
    require(path.is_absolute() and str(path) == str(value) and path.resolve(strict=True) == path)
    return path


def external(value):
    path = physical(value)
    require(not any(p.samefile(ROOT) for p in (path, *path.parents)))
    return path


def new_workspace(value):
    path = external(value)
    info = path.stat()
    require(path.is_dir() and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700)
    require(not any(path.iterdir()) and re.fullmatch(r"[/a-zA-Z0-9_.+-]+", str(path)))
    return path


def digest(file):
    result = hashlib.sha256()
    with file.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def verified_archive(archive, pin, limit_mib):
    # Never seek back to a mutable file after checking its digest.
    with os.fdopen(os.open(archive, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as raw:
        info = os.fstat(raw.fileno())
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit_mib * 1024 * 1024)
        data = raw.read(info.st_size + 1)
    require(len(data) == info.st_size and hashlib.sha256(data).hexdigest() == pin)
    return io.BytesIO(data)


def prepare_gradle(archive, work):
    wrapper = (ANDROID / "gradle/wrapper/gradle-wrapper.properties").read_text().splitlines()
    for key, value in (("distributionSha256Sum", GRADLE_SHA256),
                       ("distributionUrl", "https\\://services.gradle.org/distributions/" + GRADLE + "-bin.zip")):
        require([s for s in wrapper if s.lstrip().startswith(key)] == [key + "=" + value])
    dist = work / GRADLE
    launcher = dist / "bin/gradle"
    seen = set()
    with verified_archive(archive, GRADLE_SHA256, 256) as raw, zipfile.ZipFile(raw) as source:
        dist.mkdir(mode=0o700)
        for entry in source.infolist():
            parts = entry.filename.removesuffix("/").split("/")
            require(entry.orig_filename == entry.filename and parts[0] == GRADLE)
            require(all(s not in ("", ".", "..") and "\\" not in s and ":" not in s for s in parts))
            require(stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFDIR if entry.is_dir() else stat.S_IFREG))
            key = "/".join(parts).casefold()
            require(key not in seen)
            seen.add(key)
            if len(parts) > 1 and parts[1].casefold() == "init.d":
                require((entry.is_dir() and parts[1:] == ["init.d"]) or
                        (not entry.is_dir() and parts[1:] == ["init.d", "readme.txt"]))
            path = dist.joinpath(*parts[1:])
            if entry.is_dir():
                path.mkdir(mode=0o700, parents=True, exist_ok=True)
                continue
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            require(physical(path.parent).is_dir())
            with source.open(entry) as src, path.open("xb") as out:
                shutil.copyfileobj(src, out)
                os.fchmod(out.fileno(), 0o500 if path == launcher else 0o400)
    require(physical(launcher).is_file() and os.access(launcher, os.X_OK))
    require(physical(dist / "lib/gradle-launcher-9.9.4.jar").is_file())
    return dist


def prepare_quickjs(archive, output):
    with verified_archive(archive, QUICKJS, 4) as raw:
        output.mkdir()
        with tarfile.open(fileobj=raw, mode="r:xz") as source:
            for item in source:
                parts = Path(item.name).parts
                if len(parts) == 2 and (item.name.endswith((".c", ".h")) or parts[1] in ("LICENSE", "VERSION")):
                    require(parts[0] == "quickjs-2026-06-04" and item.isfile())
                    with (output / parts[1]).open("xb") as stream:
                        stream.write(source.extractfile(item).read())
    require((output / "quickjs.c").is_file() and (output / "LICENSE").is_file())


def preflight(args):
    require(sys.platform == "darwin" and Path(SANDBOX).is_file())
    require(not any(key in os.environ for key in ("VORTX_ENGINE_CORE_DIR", "VORTX_REQUIRE_ENGINE",
                "VORTX_KEYSTORE_PATH", "VORTX_KEYSTORE_PASSWORD", "VORTX_KEY_ALIAS", "VORTX_KEY_PASSWORD")))
    require(not os.path.lexists(ANDROID / "local.properties"))
    java, archive, cache, ndk = map(external, (args.java_home, args.gradle_archive, args.dependency_cache, args.ndk))
    require(ndk.parent.name == "ndk" and ndk.name == "30.0.16248370")
    sdk = ndk.parent.parent
    require(re.search(r'^JAVA_VERSION="21[."]', (java / "release").read_text(), re.M))
    require((java / "bin/javac").is_file() and (sdk / "build-tools/37.0.0/aapt2").is_file())
    require((sdk / "platforms/android-37.2/android.jar").is_file() and (sdk / "cmake/4.4.5/bin/cmake").is_file())
    require(physical(cache / "modules-2/files-2.1").is_dir())
    return java, archive, cache, sdk


def prepare_project(work):
    # Gradle checks canWrite on every project directory before applying the
    # build-directory override. Use empty descriptors and read-only inputs.
    project = work / "project"
    project.mkdir(mode=0o700)
    for name in (*BUILD_FILES, *SOURCE_DIRS):
        source = physical(ANDROID / name)
        if name in SOURCE_DIRS:
            require(source.is_dir())
            for root, dirs, files in os.walk(source, onerror=raise_walk_error):
                require(all(not (Path(root) / child).is_symlink() for child in dirs))
                require(all(stat.S_ISREG((Path(root) / child).lstat().st_mode) for child in files))
        else:
            require(source.is_file())
        link = project / name
        link.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        link.symlink_to(source)
    changelog = physical(ROOT / "CHANGELOG.md")
    require(changelog.is_file())
    (work / "CHANGELOG.md").symlink_to(changelog)
    # Stage only the shared JS modules and their notices, never the entire Apple resource tree.
    for name in PROVIDER_ASSETS:
        source = physical(ROOT / "app/Resources" / name)
        require(source.is_file() and source.stat().st_size > 0)
        staged = work / "app/Resources" / name
        staged.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        shutil.copyfile(source, staged)
        staged.chmod(0o400)

    # The public component gate requires a physical archive and checks its hash
    # again in Gradle. Never bind the checkout's whole Gradle cache.
    pins = re.findall(r"^sha256=([a-f0-9]{64})$", (project / "mpv-component.properties").read_text(), re.M)
    require(len(pins) == 1)
    name = Path(".gradle/vortx-mpv-components") / pins[0] / "libmpv.aar"
    public = physical(ANDROID / name)
    require(public.is_file())
    staged = project / name
    staged.parent.mkdir(mode=0o700, parents=True)
    shutil.copyfile(public, staged)
    require(digest(staged) == pins[0])
    staged.chmod(0o400)
    return project


def raise_walk_error(error):
    raise error


def environment(work, java, cache, sdk):
    return {
        "PATH": str(java / "bin") + ":/usr/bin:/bin:/usr/sbin:/sbin",
        "JAVA_HOME": str(java), "ANDROID_HOME": str(sdk), "KIT_WORK": str(work),
        "LANG": "en_US.UTF-8", "HOME": str(work / "home"), "CFFIXED_USER_HOME": str(work / "home"),
        "TMPDIR": str(work / "tmp"), "ANDROID_USER_HOME": str(work / "android-user"),
        "GRADLE_USER_HOME": str(work / "gradle"), "GRADLE_RO_DEP_CACHE": str(cache),
        "JAVA_TOOL_OPTIONS": "-Duser.home=" + str(work / "home") + " -Djava.io.tmpdir=" +
                             str(work / "tmp") + " -Djava.net.preferIPv4Stack=true -XX:-UsePerfData",
    }


def sandbox(work, java, dist, cache, sdk):
    paths = dict(USER=pwd.getpwuid(os.getuid()).pw_dir, PROJECT=ANDROID, JAVA=java, SDK=sdk, DIST=dist,
                 MODULES=cache / "modules-2", WORK=work, CHANGELOG=ROOT / "CHANGELOG.md", SNAPSHOT=work / "kit",
                 JNI=ANDROID / "app/src/main/jniLibs", OLD_APP=ANDROID / "app/build", OLD_MPV=ANDROID / "mpv-seam/build",
                 OLD_CXX=ANDROID / "app/.cxx", OLD_SEAM=ANDROID / "mpv-seam/.cxx", LOCAL=ANDROID / "local.properties",
                 PROVIDER_ASSETS=work / "app/Resources",
                 SENTINEL=work / "no-source", QUICKJS=work / "quickjs", INIT=work / "kit.init.gradle")
    return [SANDBOX, *[v for key, path in paths.items() for v in ("-D", key + "=" + str(path))], "-p", PROFILE]


def gradle_command(work):
    return [str(work / GRADLE / "bin/gradle"), "--offline", "--no-daemon", "--no-parallel", "--max-workers=2",
            "--project-dir", str(work / "project"),
            "--no-build-cache", "--no-configuration-cache", "--no-scan", "--no-watch-fs",
            "--project-cache-dir", str(work / "project-cache"), "-I", str(work / "kit.init.gradle"),
            "-Pvortx.engine.coreDir=" + str(work / "no-source"), "-Pkotlin.compiler.execution.strategy=in-process",
            "-Pkotlin.project.persistent.dir=" + str(work / "kotlin"), "-Pandroid.builder.sdkDownload=false", *TASKS]


def check_config(source):
    text = source.read_text()
    for name in FIELDS:
        values = re.findall(r"\bString\s+" + name + r"\s*=\s*([^;]*);", text)
        require(values == ['""'])


def check_apk(path, flavor, expected):
    require(flavor in ("full", "play"))
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)))
        require({"AndroidManifest.xml", "resources.arsc", "classes.dex"}.issubset(names))
        provider_files = {n for n in names if n.startswith(("assets/jsproviders/", "assets/licenses/jsproviders/"))}
        require(provider_files == {"assets/" + name for name in PROVIDER_ASSETS})
        for name in PROVIDER_ASSETS:
            source = physical(ROOT / "app/Resources" / name)
            entry = archive.getinfo("assets/" + name)
            require(0 < entry.file_size == source.stat().st_size and archive.read(entry) == source.read_bytes())
        require(not any(re.match(r"^META-INF/[^/]+\.(SF|RSA|DSA|EC)$", n, re.I) for n in names))
        with path.open("rb") as stream:
            stream.seek(archive.start_dir - 16)
            require(stream.read(16) != b"APK Sig Block 42")
        entries = {n for n in names if n.split("/")[-1] == ENGINE}
        require(entries == {"lib/" + abi + "/" + ENGINE for abi in ABIS})
        require(not any(n.endswith(("libstremiox_core.so", "libvortx_engine.so", "libplayer.so")) for n in names))
        if flavor == "play":
            require(not any(re.search(r"lib(mpv|avcodec|avformat|avutil|vortx_mpv_seam)\.so$", n) for n in names))
        for abi in ABIS:
            base = "lib/" + abi + "/"
            native = ["libvortx_community_js.so", "libvortx_storage.so"]
            if flavor == "full":
                native += ["libmpv.so", "libavcodec.so", "libvortx_mpv_seam.so"]
            require(all(archive.getinfo(base + n).file_size > 0 for n in native))
            require(hashlib.sha256(archive.read(base + ENGINE)).hexdigest() == expected[abi])


def verify_products(work, expected, command, sdk):
    app = work / "out/app"
    result = {}
    for flavor in ("full", "play"):
        config = app / "generated/source/buildConfig" / flavor / "debug/com/vortx/android/BuildConfig.java"
        check_config(physical(config))
        apk, = (app / "outputs/apk" / flavor / "debug").glob("*.apk")
        require(physical(apk).stat().st_nlink == 1)
        before = digest(apk)
        check_apk(apk, flavor, expected)
        badging = command(sdk / "build-tools/37.0.0/aapt2", "dump", "badging", apk).decode()
        require(re.findall(r"^package: name='([^']+)'", badging, re.M) == [APP_ID])
        require("application-debuggable" in badging and digest(apk) == before)
        result[flavor] = {"path": str(apk.relative_to(work)), "sha256": before}
    require(set((app / "outputs").rglob("*.apk")) == {work / row["path"] for row in result.values()})
    require(not any((app / "outputs").rglob("*.aab")) and not any(app.rglob("*.idsig")))
    return result


def check(args):
    work = new_workspace(args.scratch_root)
    java, archive, cache, sdk = preflight(args)
    spec = importlib.util.spec_from_file_location("local_link", SCRIPTS / "link-local-android-engine.py")
    link = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(link)
    link.verify(args, args.kit)
    link.tools(args.ndk)
    dist = prepare_gradle(archive, work)
    kit = work / "kit"
    link.snapshot(args.kit, kit)
    link.verify(args, str(kit))
    for name in ("tmp", "home", "android-user", "gradle", "no-source"):
        (work / name).mkdir()
    # The linker uses a second disposable, verified snapshot beside our copy.
    link.check(argparse.Namespace(**{**vars(args), "kit": str(kit)}))
    pins = {abi: digest(kit / "jniLibs" / abi / ENGINE) for abi in ABIS}
    project = prepare_project(work)
    prepare_quickjs(external(args.quickjs_archive), work / "quickjs")
    (work / "kit.init.gradle").write_text(INIT)
    env = environment(work, java, cache, sdk)
    wrapper = sandbox(work, java, dist, cache, sdk)

    def command(*args, log=subprocess.PIPE):
        return subprocess.run([*wrapper, *args], cwd=project, env=env, stdin=subprocess.DEVNULL,
                              stdout=log, stderr=subprocess.STDOUT, timeout=3600, check=True).stdout

    link.verify(args, str(kit))
    with (work / "gradle.log").open("xb") as log:
        command(*gradle_command(work), log=log)
    link.verify(args, str(kit))
    apks = verify_products(work, pins, command, sdk)
    link.verify(args, args.kit)
    require(not any((work / "no-source").iterdir()))
    receipt = {"app_id": APP_ID, "engine_revision": args.revision, "record_sha256": args.record_sha256,
               "engine_sha256": pins, "gradle_sha256": GRADLE_SHA256, "unsigned_debug": apks}
    with (work / "verified.json").open("x") as out:
        json.dump(receipt, out, indent=2, sort_keys=True)
        out.write("\n")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Expected one value per required option. See --help.\n")


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if hasattr(namespace, self.dest):
            parser.error("duplicate input")
        setattr(namespace, self.dest, values)


def main(argv=None):
    parser = Parser(description=__doc__, allow_abbrev=False, argument_default=argparse.SUPPRESS)
    for name in ("kit", "record", "record-sha256", "revision", "scratch-root", "ndk",
                 "java-home", "gradle-archive", "dependency-cache", "quickjs-archive"):
        parser.add_argument("--" + name, required=True, action=Once)
    args = parser.parse_args(argv)
    previous = os.umask(0o077)
    try:
        check(args)
    except Exception as error:
        where = "build inputs and final checks"
        if isinstance(error, subprocess.CalledProcessError):
            where = "local tool invocation and private log, if present"
        print("Local Android build refused. Check " + where + ". Do not use unverified outputs.", file=sys.stderr)
        return 1
    finally:
        os.umask(previous)
    print("Verified unsigned Full and Play debug APKs. See verified.json in the private scratch directory.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Silent fault injection into pinned, real mpv CoreAudio lifecycle functions.

Only three SHA-verified public source files are downloaded (once, into app/build).
No app, media, audio framework, HAL device, provider or private engine is opened.
CoreAudio entry points are fake implementations; lifecycle bodies are extracted
unchanged from upstream / the exact build patch, NOT reimplemented in this test.
"""

import hashlib
import http.client
import os
import pathlib
import re
import ssl
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "app/build/coreaudio-lifecycle"
PIN = "b0841e8c4d156b8403dc1876c4cbd9011eb583f3"
HASHES = {
    "ao_coreaudio.c": "cef78a42c26d4f4b9fd56198eb0d675592148baadc8fc8e433746b67b15649bc",
    "ao.c": "5fd091c800dbeb0d6f2c236ce9b1d88852266994c652f0c5317346ddc1d344e3",
    "buffer.c": "d0f2d8c1cc991d558d1a7667e0ca98c7d915e07a137766ad775e8548d40a7531",
}
PATCH_SHA = "6793cd0a34fce03f52aa0919672c0a529e7ce3ce6fb7ce123dd22f2d6376bd16"
# No other MPVKit patch changes ao_coreaudio.c, so this is also the assembled digest.
PATCHED_SOURCE_SHA = "7655570e00300778f6e7ba79e4388956a0870ef9316b926f76fde5764497e9c6"
UPSTREAM_HOST = "raw.githubusercontent.com"
MAX_SOURCE_BYTES = 1024 * 1024
# The build refuses every release ZIP that predates its own start marker. The CoreAudio lifetime fix
# rides in Libmpv and the rebuilt FFmpeg archive in Libavformat, so both stay in this exact set.
GATED_LIBRARIES = (
    "Libmpv", "Libavcodec", "Libavdevice", "Libavfilter", "Libavformat", "Libavutil",
    "Libswresample", "Libswscale", "Libplacebo", "lcms2", "Libdav1d", "Libssl", "Libcrypto",
    "gmp", "nettle", "hogweed", "gnutls", "Libsmbclient", "Libunibreak", "Libfribidi",
    "Libharfbuzz", "Libbluray", "Libfreetype", "Libdovi")
GATE_HEADER = "for library in " + " ".join(GATED_LIBRARIES) + "; do"


def verify_source(name, data):
    if name not in HASHES:
        raise ValueError("source name is not in the pinned allowlist")
    if not data or len(data) > MAX_SOURCE_BYTES:
        raise ValueError(f"source is empty or exceeds the byte limit: {name}")
    if hashlib.sha256(data).hexdigest() != HASHES[name]:
        raise ValueError(f"source drift: {name}")
    return data


def fetch_source(name):
    if name not in HASHES:
        raise ValueError("source name is not in the pinned allowlist")
    # HTTPSConnection accepts a host/path, never file:// or another caller-selected URL scheme.
    # Keep certificate/hostname verification and never follow a redirect to another destination.
    connection = http.client.HTTPSConnection(UPSTREAM_HOST, timeout=30,
                                             context=ssl.create_default_context())
    try:
        connection.request("GET", f"/mpv-player/mpv/{PIN}/audio/out/{name}",
                           headers={"Accept-Encoding": "identity"})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError(f"pinned source HTTP status is not 200: {response.status}")
        if response.getheader("Content-Encoding", "identity") != "identity":
            raise ValueError("pinned source has an unexpected content encoding")
        declared = response.getheader("Content-Length")
        if declared is not None:
            if not re.fullmatch(r"[0-9]+", declared) or not 0 < int(declared) <= MAX_SOURCE_BYTES:
                raise ValueError("pinned source has an invalid or excessive Content-Length")
        data = response.read(MAX_SOURCE_BYTES + 1)
        if declared is not None and len(data) != int(declared):
            raise ValueError("pinned source length differs from Content-Length")
        return verify_source(name, data)
    finally:
        connection.close()


def function(source, name):
    pattern = rf"^(?:static )?[\w *]+\b{re.escape(name)}\([^;]*?\)\s*\{{"
    match = re.search(pattern, source, re.M)
    assert match, f"missing production function {name}"
    start = source.index("{", match.start())
    depth = 1
    end = start + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[match.start():end]


def verify_archive_gate(build_script):
    # Execute the production shell gate, not a Python imitation of its rules.
    assert build_script.count(GATE_HEADER) == 1, "production archive gate is missing or duplicated"
    selected = re.search(rf"^{re.escape(GATE_HEADER)}\n.*?^done$", build_script, re.M | re.S)
    assert selected, "production archive gate is not one top-level loop"
    gate = selected.group()
    directory = BUILD / "archive-gate"
    archives = directory / "MPVKit/dist/release"
    archives.mkdir(parents=True, exist_ok=True)
    marker = directory / "started"
    marker.write_text("synthetic build marker\n")
    os.utime(marker, (1000, 1000))
    zips = {library: archives / f"{library}.xcframework.zip" for library in GATED_LIBRARIES}
    for path in zips.values():
        path.write_bytes(b"synthetic archive, not a framework")
        os.utime(path, (1001, 1001))
    environment = dict(os.environ, WORK=str(directory / "MPVKit"), BUILD_STARTED_MARKER=str(marker))

    def run():
        return subprocess.run(["bash", "-eu", "-c", gate], env=environment,
                              capture_output=True, text=True)

    admitted = run()
    assert admitted.returncode == 0, admitted.stderr
    for library, path in zips.items():
        os.utime(path, (999, 999))
        result = run()
        assert result.returncode != 0 and f"refusing stale {library} ZIP" in result.stderr, (
            library, result.stderr)
        os.utime(path, (1001, 1001))
    for library in ("Libmpv", "Libavformat"):
        zips[library].unlink()
        result = run()
        assert result.returncode != 0 and "missing rebuilt artifact" in result.stderr, (
            library, result.stderr)
        zips[library].write_bytes(b"synthetic archive, not a framework")
        os.utime(zips[library], (1001, 1001))
    assert run().returncode == 0
    print(f"PASS production archive gate: fresh set admitted; each of {len(zips)} stale ZIPs, "
          "mpv and FFmpeg included, independently refused")


def main():
    upstream = BUILD / "upstream" / PIN / "audio/out"
    upstream.mkdir(parents=True, exist_ok=True)
    sources = {}
    for name in HASHES:
        path = upstream / name
        if path.exists():
            with path.open("rb") as cached:
                data = cached.read(MAX_SOURCE_BYTES + 1)
        else:
            data = fetch_source(name)
            path.write_bytes(data)
        verify_source(name, data)
        sources[name] = data.decode()

    # Prove the generic driver's admission/free ordering used by the fixture.
    alloc = function(sources["ao.c"], "ao_init")
    assert alloc.index("ao->driver->init(ao)") < alloc.index("if (r < 0)")
    assert alloc.index("if (r < 0)") < alloc.index("ao->driver_initialized = true")
    assert "ao_uninit(ao);" in alloc
    generic_uninit = function(sources["buffer.c"], "ao_uninit")
    assert "if (ao->driver_initialized)\n        ao->driver->uninit(ao);" in generic_uninit

    variants = {"original": sources["ao_coreaudio.c"]}
    patch = ROOT / "scripts/mpv-coreaudio-hotplug-lifecycle.patch"
    assert patch.is_file(), "missing production CoreAudio lifetime patch"
    build_script = (ROOT / "scripts/build-mpvkit-dvfel.sh").read_text()
    assert ('copy_exact "$REPO/scripts/mpv-coreaudio-hotplug-lifecycle.patch" \\\n'
            '  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0005-coreaudio-hotplug-lifecycle.patch"') in build_script
    copy_helper = re.search(r"^copy_exact\(\) \{\n.*?^\}$", build_script, re.M | re.S).group()
    assert 'cmp -s "$source" "$destination" || fail' in copy_helper
    assert 'cp "$source" "$destination"' in copy_helper
    verify_archive_gate(build_script)
    assert hashlib.sha256(patch.read_bytes()).hexdigest() == PATCH_SHA, "CoreAudio patch drift"
    patched_root = BUILD / "patched"
    patched = patched_root / "audio/out/ao_coreaudio.c"
    patched.parent.mkdir(parents=True, exist_ok=True)
    patched.write_text(variants["original"])
    # Run relative to this isolated fixture even when app/build is inside a Git checkout.
    env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(BUILD))
    subprocess.run(["git", "apply", "--check", str(patch)], cwd=patched_root, env=env, check=True)
    subprocess.run(["git", "apply", str(patch)], cwd=patched_root, env=env, check=True)
    data = patched.read_bytes()
    assert hashlib.sha256(data).hexdigest() == PATCHED_SOURCE_SHA, "CoreAudio postimage drift"
    variants["patched"] = data.decode()

    fixture = (ROOT / "scripts/fixtures/mpv-coreaudio-lifecycle.c").read_text()
    names = ["reinit_device", "init", "init_audiounit", "cancel_and_release_idle_work",
             "uninit", "hotplug_cb", "hotplug_init", "hotplug_uninit",
             "register_hotplug_cb", "unregister_hotplug_cb"]
    # mpv 0.42 checks chmap before listener registration. It logs the default map
    # instead of setting it and requests a reload when the output device changes.
    upstream_red = ("unit-property", "hotplug-partial")
    failures = ("device", "chmap", "component", "unit-new", "unit-init", "unit-property",
                "unit-device", "unit-callback", "listener-first", "listener-second",
                "hotplug-partial", "hotplug-first", "retry-registration", "exclusive",
                "physical-format-failure")
    successes = ("success", "hotplug-success", "changed-device", "refcount", "physical-format",
                 "idle-work", "repeated-cleanup")
    for variant, source in variants.items():
        private = re.search(r"struct priv \{.*?\n\};", source, re.S).group()
        properties = re.search(r"static uint32_t hotplug_properties\[\] = \{.*?\n\};", source, re.S).group()
        bodies = "\n\n".join(function(source, name) for name in names)
        generated = fixture.replace("/* PRODUCTION_PRIV */", private)
        generated = generated.replace("/* PRODUCTION_FUNCTIONS */", properties + "\n" + bodies + "\n" + generic_uninit)
        c_path = BUILD / f"{variant}.c"
        binary = BUILD / f"{variant}-probe"
        c_path.write_text(generated)
        subprocess.run(["xcrun", "clang", "-std=c11", "-fblocks", "-g", "-O1",
                        "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                        "-Wall", "-Werror", "-Wno-unused-function",
                        str(c_path), "-o", str(binary)], check=True)
        linked = subprocess.check_output(["otool", "-L", str(binary)], text=True)
        assert "CoreAudio.framework" not in linked and "AudioToolbox.framework" not in linked
        cases = ("chmap", *upstream_red) if variant == "original" else failures + successes
        for case in cases:
            expected = "failure" if case in failures else "success"
            result = subprocess.run([str(binary), case, variant, expected], capture_output=True,
                                    text=True, timeout=60)
            (BUILD / f"{variant}-{case}.log").write_text(result.stdout + result.stderr)
            if variant == "original" and case in upstream_red:
                assert result.returncode != 0 and "heap-use-after-free" in result.stderr, (case, result.stderr)
                print(f"EXPECTED RED original {case}: ASan heap-use-after-free")
            else:
                assert result.returncode == 0 and "runtime error:" not in result.stderr, (
                    variant, case, result.stdout, result.stderr)
                print(f"PASS {variant} {case}")
    print(f"PASS: upstream chmap safe, {len(upstream_red)} native red controls, "
          f"{len(failures + successes)} patched lifecycle cases; no HAL/audio calls")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Pinned mpv AVFoundation audio feed: upstream busy loop and the carried backoff patch.

The pinned mpv source and MPVKit tvOS patch are SHA-verified and cached in app/build. No app, media,
audio device, AVFoundation renderer, provider or private engine is opened. The renderer and
synchronizer are fakes that re-invoke the request block while ready, as AVFoundation does; the
feed/start/stop/set_pause/uninit bodies and the patch's timer helpers are extracted unchanged from
the pinned source and the exact build patch, NOT reimplemented here.

The upstream variant is a red control: it must reproduce the busy loop on an empty read (and while
paused). The patched variant must poll at a bounded rate, recover promptly when data returns, never
re-arm a stopped or EOF renderer, never hold two requests at once, and never call back into freed
state after uninit (ASan/UBSan).
"""

import hashlib
import http.client
import os
import pathlib
import re
import ssl
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "app/build/avfoundation-feed"
PIN = "b0841e8c4d156b8403dc1876c4cbd9011eb583f3"
SOURCE_NAME = "audio/out/ao_avfoundation.m"
SOURCE_SHA = "ac889b4d41237c84e4a416043a96a6d80fcb0d556acc890d794173145c295193"
PATCH = ROOT / "scripts/mpv-avfoundation-feed-backoff.patch"
PATCH_SHA = "0a004d7dcba076987eebec2d3b72c2e208870e80f56252a536153640aa2de776"
PATCHED_SOURCE_SHA = "67ccb0aea7796085396afd56bf611df9859fb1a65f90221e2ab950fd6e33fb2d"
MPVKIT_PIN = "2103893078c5e339073b11737b86f7f22b9c4491"
TVOS_PATCH = "Sources/BuildScripts/patch/libmpv/0003-enable-avfoundation-ao-tvos.patch"
TVOS_PATCH_SHA = "693e8ace8057ac46c42195949777159c5aa37f9b7ce81f488758481973da9312"
GUARDED_SOURCE_SHA = "6662a6a9b05857c81d4a7e4c98853fe86a8f49a81206b6f464b6bf5c58d3c5dc"
ASSEMBLED_SOURCE_SHA = "1c8d8b7de183861b0a67830a1a38825cce973ea08fdc446e236ab0955754e67d"
GENERATED = "Sources/BuildScripts/patch/libmpv/0020-avfoundation-feed-backoff.patch"
FIXTURE = ROOT / "scripts/fixtures/mpv-avfoundation-feed.m"
UPSTREAM_HOST = "raw.githubusercontent.com"
MAX_SOURCE_BYTES = 1024 * 1024

COMMON_FUNCTIONS = ["CMTimeGetNanoseconds", "CMTimeFromNanoseconds", "feed", "start", "stop",
                    "set_pause", "uninit"]
PATCH_FUNCTIONS = ["disarm_feed", "park_feed", "unpark_feed", "feed_timer_init", "feed_timer_uninit"]
ORIGINAL_CASES = ["starved", "pause"]
PATCHED_CASES = ["starved", "pause", "recover", "stop-parked", "restart-parked", "eof",
                 "uninit-parked"]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify_source(data, *, tvos_patch=False):
    if not data or len(data) > MAX_SOURCE_BYTES:
        raise ValueError("pinned source is empty or exceeds the byte limit")
    if digest(data) != (TVOS_PATCH_SHA if tvos_patch else SOURCE_SHA):
        raise ValueError(f"pinned source drift: {TVOS_PATCH if tvos_patch else SOURCE_NAME}")
    return data


def fetch_source(*, tvos_patch=False):
    # HTTPSConnection accepts a host/path, never file:// or another caller-selected URL scheme.
    # Keep certificate/hostname verification and never follow a redirect to another destination.
    connection = http.client.HTTPSConnection(UPSTREAM_HOST, timeout=30,
                                             context=ssl.create_default_context())
    try:
        path = (f"/mpvkit/MPVKit/{MPVKIT_PIN}/{TVOS_PATCH}" if tvos_patch
                else f"/mpv-player/mpv/{PIN}/{SOURCE_NAME}")
        connection.request("GET", path, headers={"Accept-Encoding": "identity"})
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
        return verify_source(data, tvos_patch=tvos_patch)
    finally:
        connection.close()


def upstream_source(*, tvos_patch=False):
    cache = BUILD / "upstream" / (MPVKIT_PIN if tvos_patch else PIN) / (TVOS_PATCH if tvos_patch else SOURCE_NAME)
    if cache.exists():
        with cache.open("rb") as cached:
            data = cached.read(MAX_SOURCE_BYTES + 1)
    else:
        data = fetch_source(tvos_patch=tvos_patch)
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_bytes(data)
    return verify_source(data, tvos_patch=tvos_patch).decode()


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
    return match.start(), source[match.start():end]


def verify_build_wiring():
    build = (ROOT / "scripts/build-mpvkit-dvfel.sh").read_text()
    assert f'MPVKIT_REF="{MPVKIT_PIN}"' in build
    assert re.search(rf'{ASSEMBLED_SOURCE_SHA}\s*\\?\s*"\$MPV_OBSERVATION_SOURCE/{re.escape(SOURCE_NAME)}"', build), (
        "build must verify the assembled tvOS source, not the standalone patch")
    assert 'FEED_BACKOFF_PATCH="$REPO/scripts/mpv-avfoundation-feed-backoff.patch"' in build
    pin = re.search(r'^\[ "\$\{FEED_BACKOFF_HASH%% \*\}" = "([0-9a-f]{64})" \]', build, re.M)
    assert pin and pin.group(1) == PATCH_SHA, "build script hash pin differs from the reviewed patch"
    assert f'GENERATED_FEED_BACKOFF_PATCH="$MPVKIT_DIR/{GENERATED}"' in build
    assert f"'?? {GENERATED}'" in build, "re-run dirty-state allowlist lacks the generated patch"
    preflight = build.index('if [ "$PREFLIGHT_ONLY" = "1" ]; then\n  echo "build-mpvkit-dvfel: preflight-only')
    assert build.index('GENERATED_FEED_BACKOFF_PATCH="') < preflight, "generated copy is not preflight-validated"
    install = build.index('copy_exact "$FEED_BACKOFF_PATCH" "$GENERATED_FEED_BACKOFF_PATCH"')
    assert install > build.index('copy_exact "$READER_MPV_PATCH" "$GENERATED_READER_MPV_PATCH"')
    copy_helper = re.search(r"^copy_exact\(\) \{\n.*?^\}$", build, re.M | re.S).group()
    assert 'cmp -s "$source" "$destination" || fail' in copy_helper
    print("PASS build wiring: hash-pinned patch installed as libmpv 0020, preflight and re-run admitted")


def patched_source(original, *, assembled=False):
    patch = PATCH.read_bytes()
    assert digest(patch) == PATCH_SHA, "patch differs from the reviewed delta"
    root = BUILD / ("assembled" if assembled else "patched")
    target = root / SOURCE_NAME
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(original)
    env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(BUILD))
    if assembled:
        # Only this file from MPVKit 0003 overlaps the VortX 0020 patch.
        guard = upstream_source(tvos_patch=True)
        subprocess.run(["git", "apply", f"--include={SOURCE_NAME}", "-"], input=guard,
                       cwd=root, env=env, text=True, check=True)
        assert digest(target.read_bytes()) == GUARDED_SOURCE_SHA, "MPVKit tvOS source drift"
    subprocess.run(["git", "apply", "--check", str(PATCH)], cwd=root, env=env, check=True)
    subprocess.run(["git", "apply", str(PATCH)], cwd=root, env=env, check=True)
    data = target.read_bytes()
    expected = ASSEMBLED_SOURCE_SHA if assembled else PATCHED_SOURCE_SHA
    assert digest(data) == expected, "patched source differs from the reviewed composition"
    return data.decode()


def verify_patched_lifecycle(source):
    _, init = function(source, "init")
    assert init.index("dispatch_queue_create(") < init.index("if (!feed_timer_init(ao))")
    error = init[init.index("\nerror:"):]
    assert error.index("feed_timer_uninit(ao);") < error.index("if (p->queue) dispatch_release(p->queue);")
    _, uninit = function(source, "uninit")
    assert uninit.index("stop(ao);") < uninit.index("feed_timer_uninit(ao);") < uninit.index("[p->renderer release];")
    _, feed = function(source, "feed")
    assert "if (!eof && p->feed_armed)\n            park_feed(ao);" in feed
    print("PASS patched lifecycle: timer created after the queue, cancelled before it is released")


def generate(variant, source):
    private = re.search(r"struct priv \{.*?\n\};", source, re.S).group()
    patched = variant != "original"
    names = COMMON_FUNCTIONS + (PATCH_FUNCTIONS if patched else [])
    bodies = sorted(function(source, name) for name in names)
    macros = re.findall(r"^#define FEED_BACKOFF_\w+ .*$", source, re.M)
    assert len(macros) == (2 if patched else 0)
    fixture = FIXTURE.read_text()
    generated = fixture.replace("/* PRODUCTION_PRIV */", private + "\n" + "\n".join(macros))
    generated = generated.replace("/* PRODUCTION_FUNCTIONS */", "\n\n".join(body for _, body in bodies))
    c_path = BUILD / f"{variant}.m"
    binary = BUILD / f"{variant}-probe"
    c_path.write_text(generated)
    command = ["xcrun", "clang", "-x", "objective-c", "-fno-objc-arc", "-fblocks", "-std=gnu11",
               "-g", "-O1", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
               "-Wall", "-Werror", "-Wno-unused-function", str(c_path), "-o", str(binary),
               "-framework", "Foundation", "-framework", "CoreMedia"]
    if patched:
        command.insert(2, "-DVORTX_FIXTURE_PATCHED=1")
    subprocess.run(command, check=True)
    linked = subprocess.check_output(["otool", "-L", str(binary)], text=True)
    for framework in ("AVFoundation.framework", "CoreAudio.framework", "AudioToolbox.framework"):
        assert framework not in linked, f"fixture must not link {framework}"
    return binary


def main():
    BUILD.mkdir(parents=True, exist_ok=True)
    assert PATCH.is_file(), "missing production AVFoundation feed patch"
    verify_build_wiring()
    original = upstream_source()
    # The defect under test, in the exact upstream text.
    _, upstream_feed = function(original, "feed")
    assert "if (real_sample_count == 0) {\n        goto finish;\n    }" in upstream_feed
    _, upstream_start = function(original, "start")
    assert "requestMediaDataWhenReadyOnQueue" in upstream_start
    variants = {"original": original, "patched": patched_source(original),
                "assembled": patched_source(original, assembled=True)}
    for variant, source in variants.items():
        if variant != "original":
            verify_patched_lifecycle(source)
        binary = generate(variant, source)
        mode = "original" if variant == "original" else "patched"
        for case in ORIGINAL_CASES if mode == "original" else PATCHED_CASES:
            result = subprocess.run([str(binary), case, mode], capture_output=True, text=True,
                                    timeout=60)
            (BUILD / f"{variant}-{case}.log").write_text(result.stdout + result.stderr)
            assert result.returncode == 0 and "runtime error:" not in result.stderr, (
                variant, case, result.stdout, result.stderr)
            if variant == "original":
                print(f"EXPECTED RED original {case}: busy loop reproduced ({result.stdout.strip()})")
            else:
                print(f"PASS {variant} {case}: {result.stdout.strip()}")
    print("PASS: exact build patch; upstream busy loop reproduced in 2 controls; "
          f"{len(PATCHED_CASES)} feed cases each standalone and assembled; no audio device calls")


if __name__ == "__main__":
    main()

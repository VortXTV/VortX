#!/usr/bin/env bash
set -euo pipefail

# Hosted, manually requested candidate build only. Never installs into app/Vendor or publishes.
[[ ${GITHUB_ACTIONS:-} == true && ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]] || exit 1
[[ ${GITHUB_REPOSITORY:-} == VortXTV/VortX ]] || exit 1
lane=${1:?apple or android required}
[[ $lane == apple || $lane == android ]] || exit 1
root=$(cd "$(dirname "$0")/../.." && pwd -P)
[[ $root == "$GITHUB_WORKSPACE" && $(git -C "$root" rev-parse HEAD) == "$GITHUB_SHA" ]] || exit 1
[[ -z $(git -C "$root" status --porcelain --untracked-files=no) ]] || exit 1
cd "$root"
shasum -a 256 -c scripts/native-media-hosted/inputs.sha256
out="$root/_build/native-media/$lane"
mkdir -p "$out"
[[ ! -e "$out/result.json" ]] || { echo 'Refusing an existing build receipt' >&2; exit 1; }
if [[ $lane == apple ]]; then
    upstream="$root/_native-mpvkit"
    expected=2103893078c5e339073b11737b86f7f22b9c4491
else
    upstream="$root/_native-publisher"
    expected=fcf6745703dc1265bca88f12fee8fc355ddf251e
fi
[[ $(git -C "$upstream" rev-parse HEAD) == "$expected" ]] || exit 1
[[ -z $(git -C "$upstream" status --porcelain --untracked-files=all) ]] || exit 1
# URLContext's private layout grew. A clean Git status alone does not exclude
# ignored native objects/archives with the old allocation size. Require a fresh
# candidate native closure; fail rather than deleting or reusing unknown caches.
if [[ $lane == apple ]]; then
    cold_paths=(dist)
else
    cold_paths=(buildscripts/deps buildscripts/prefix libmpv/src/main/jniLibs libmpv/build)
fi
for relative in "${cold_paths[@]}"; do
    [[ ! -e "$upstream/$relative" && ! -L "$upstream/$relative" ]] || {
        echo "A fresh native candidate workspace is required: $relative" >&2
        exit 1
    }
done
finish() {
    result=$?
    trap - EXIT
    set +e
    python3 "$root/scripts/native-media-hosted/evidence.py" receipt "$lane" "$out" "$upstream" "$result"
    receipt_result=$?
    [[ $result != 0 || $receipt_result == 0 ]] || result=$receipt_result
    exit "$result"
}
trap finish EXIT
cp scripts/native-media-hosted/inputs.sha256 "$out/reviewed-inputs.sha256"
git -C "$upstream" archive HEAD | gzip > "$out/original-upstream-source.tar.gz"

if [[ $lane == apple ]]; then
    {
        xcodebuild -version
        xcrun --sdk macosx --show-sdk-version
        xcrun --sdk iphoneos --show-sdk-version
        xcrun --sdk appletvos --show-sdk-version
        swift --version
        brew list --versions
    } > "$out/toolchain.txt" 2>&1
    MPVKIT_DVFEL_WORK="$upstream" MPVKIT_DVFEL_DEST="$out/MPVKit-DVFEL" \
        bash scripts/build-mpvkit-dvfel.sh
    # Existing builder already runs these; explicit retained log identifies candidate acceptance only.
    bash scripts/verify-mpvkit-dvfel-artifacts.sh "$out/MPVKit-DVFEL" \
        --dependency-profile native-upgrades-openssl411-crypto-subtitles-bluray150-freetype2150-libdovi340-mpv042-ffmpeg91-v8 \
        --shaderc-inputs "$upstream/dist/libshaderc-2026.1.0" \
        --openssl-builds "$upstream/dist/openssl/vortx-openssl-builds.json" \
        --crypto-work "$upstream" > "$out/apple-artifact-gate.txt" 2>&1
    python3 scripts/native-media-hosted/evidence.py apple-sent-abi "$out/MPVKit-DVFEL" >> "$out/apple-artifact-gate.txt" 2>&1
    tar -czf "$out/apple-candidate.tar.gz" -C "$out" MPVKit-DVFEL
    # Keep the original per-library ZIP bytes used by assembly, separately from the assembled package.
    tar -cf "$out/apple-original-library-zips.tar" -C "$upstream/dist/release" \
        Libmpv.xcframework.zip Libavcodec.xcframework.zip Libavdevice.xcframework.zip \
        Libavfilter.xcframework.zip Libavformat.xcframework.zip Libavutil.xcframework.zip \
        Libswresample.xcframework.zip Libswscale.xcframework.zip Libplacebo.xcframework.zip lcms2.xcframework.zip Libdav1d.xcframework.zip Libssl.xcframework.zip Libcrypto.xcframework.zip \
        gmp.xcframework.zip nettle.xcframework.zip hogweed.xcframework.zip gnutls.xcframework.zip Libsmbclient.xcframework.zip \
        Libunibreak.xcframework.zip Libfribidi.xcframework.zip Libharfbuzz.xcframework.zip Libbluray.xcframework.zip Libfreetype.xcframework.zip Libdovi.xcframework.zip
    # Retain exact original published Shaderc inputs and the tool-bound comparison receipt.
    shaderc_inputs="$upstream/dist/libshaderc-2026.1.0"
    cp "$shaderc_inputs/libshaderc.zip" "$out/apple-shaderc-original-all.zip"
    cp "$shaderc_inputs/Libshaderc_combined.xcframework.zip" "$out/apple-shaderc-original-xcframework.zip"
    cp "$shaderc_inputs/vortx-shaderc-inputs.json" "$out/apple-shaderc-inputs.json"
    cp "$upstream/dist/openssl/vortx-openssl-builds.json" "$out/apple-openssl-builds.json"
    crypto_capture="$upstream/dist/crypto-capture"
    crypto_chain="$upstream/dist/crypto-chain/vortx-crypto-chain.json"
    [ -d "$crypto_capture/archives" ] && [ -f "$crypto_capture/crypto-release-sources.tar" ] &&
        [ -f "$crypto_capture/crypto-release-sources.json" ] || exit 1
    [ -f "$crypto_chain" ] || exit 1
    cp "$crypto_capture/archives/gmp-6.3.0.tar.xz" "$out/apple-crypto-source-gmp.tar.xz"
    cp "$crypto_capture/archives/nettle-4.0.tar.gz" "$out/apple-crypto-source-nettle.tar.gz"
    cp "$crypto_capture/archives/gnutls-3.8.14.tar.xz" "$out/apple-crypto-source-gnutls.tar.xz"
    cp "$crypto_capture/crypto-release-sources.tar" "$out/apple-crypto-release-sources.tar"
    cp "$crypto_capture/crypto-release-sources.json" "$out/apple-crypto-release-sources.json"
    cp "$crypto_chain" "$out/apple-crypto-chain.json"
    subtitle_capture="$upstream/dist/subtitle-capture"
    subtitle_builds="$upstream/dist/subtitle-builds/vortx-subtitle-builds.json"
    [ -d "$subtitle_capture/archives" ] && [ -f "$subtitle_capture/subtitle-release-sources.tar" ] &&
        [ -f "$subtitle_capture/subtitle-release-sources.json" ] || exit 1
    [ -f "$subtitle_builds" ] || exit 1
    cp "$subtitle_capture/archives/libunibreak-8.0.1.tar.gz" "$out/apple-subtitle-source-unibreak.tar.gz"
    cp "$subtitle_capture/archives/fribidi-1.0.18.tar.xz" "$out/apple-subtitle-source-fribidi.tar.xz"
    cp "$subtitle_capture/archives/harfbuzz-15.2.0.tar.xz" "$out/apple-subtitle-source-harfbuzz.tar.xz"
    cp "$subtitle_capture/archives/libbluray-1.5.0.tar.xz" "$out/apple-bluray-source.tar.xz"
    cp "$subtitle_capture/archives/freetype-37515cf56ba3349656049edbed89ffc6f6466f2d.tar.gz" "$out/apple-freetype-source.tar.gz"
    cp "$subtitle_capture/subtitle-release-sources.tar" "$out/apple-subtitle-release-sources.tar"
    cp "$subtitle_capture/subtitle-release-sources.json" "$out/apple-subtitle-release-sources.json"
    cp "$subtitle_builds" "$out/apple-subtitle-builds.json"
    cp "$upstream/dist/dovi-builds/vortx-dovi-builds.json" "$out/apple-dovi-builds.json"
    cp "$upstream/dist/dovi-inputs/vendor-crates.tar" "$out/apple-dovi-vendor-crates.tar"
else
    # Downstream make/meson generators invoke python3 from PATH. Verify that SAME isolated
    # interpreter and its complete pinned third-party closure before downloading/building.
    unset PYTHONPATH PYTHONHOME
    export PYTHONNOUSERSITE=1
    export PYTHON="$(command -v python3)"
    "$PYTHON" -I - "${RUNNER_TEMP:?hosted temporary directory required}/vortx-native-media-tools" \
        > "$out/python-toolchain.json" <<'PYTHON_TOOLCHAIN'
import importlib
import importlib.metadata
import json
from pathlib import Path
import platform
import site
import sys

tools = Path(sys.argv[1]).resolve()
if (Path(sys.prefix).resolve() != tools or sys.prefix == sys.base_prefix
        or sys.version_info[:2] != (3, 12) or platform.system() != "Linux"
        or platform.machine() != "x86_64" or site.ENABLE_USER_SITE is not False):
    raise SystemExit("Unexpected native media Python interpreter/isolation")
config = dict(line.strip().split(" = ", 1) for line in (tools / "pyvenv.cfg").read_text().splitlines()
              if " = " in line)
if config.get("include-system-site-packages") != "false":
    raise SystemExit("System site packages are not permitted")
packages = {}
for distribution, module_name, expected_version in [
        ("meson", "mesonbuild", "1.13.0"), ("Jinja2", "jinja2", "3.1.6"),
        ("MarkupSafe", "markupsafe", "3.0.4"), ("jsonschema", "jsonschema", "4.26.0"),
        ("attrs", "attrs", "26.1.0"),
        ("jsonschema-specifications", "jsonschema_specifications", "2025.9.1"),
        ("referencing", "referencing", "0.37.0"), ("rpds-py", "rpds", "2026.9.1"),
        ("typing-extensions", "typing_extensions", "4.16.0")]:
    module = importlib.import_module(module_name)
    origin = Path(module.__file__).resolve()
    metadata = importlib.metadata.distribution(distribution)
    if (metadata.version != expected_version or not origin.is_relative_to(tools)
            or not Path(metadata.locate_file("")).resolve().is_relative_to(tools)):
        raise SystemExit("Unexpected native media Python package/version/origin")
    packages[distribution] = {"version": metadata.version, "module": str(origin)}
# Exercise the actual generator libraries' ordinary APIs, not only metadata imports.
jinja_module = importlib.import_module("jinja2")
schema_module = importlib.import_module("jsonschema")
if jinja_module.Environment().from_string("{{ value|e }}").render(value="<probe>") != "&lt;probe&gt;":
    raise SystemExit("Jinja2 rendering preflight failed")
schema_module.validate({"bounded": True}, {"type": "object",
                       "properties": {"bounded": {"type": "boolean"}},
                       "required": ["bounded"], "additionalProperties": False})
json.dump({"executable": sys.executable, "python": sys.version, "basePrefix": sys.base_prefix,
           "platform": platform.platform(), "systemSitePackages": False,
           "userSitePackages": False, "packages": packages}, sys.stdout, indent=2, sort_keys=True)
sys.stdout.write("\n")
PYTHON_TOOLCHAIN
    overlay="$root/scripts/native-media-hosted/android"
    # Exact public checkout plus reviewed overlay; never use an existing dirty dependency directory.
    for relative in buildscripts/include/depinfo.sh buildscripts/include/download-deps.sh \
        buildscripts/include/download-lua.sh buildscripts/include/download-libunibreak.sh \
        buildscripts/scripts/ffmpeg.sh buildscripts/patch.sh \
        buildscripts/patches/ffmpeg/0001-emudhra-spki-distrust.patch; do
        mkdir -p "$upstream/$(dirname "$relative")"
        cp "$overlay/$relative" "$upstream/$relative"
    done
    # The release includes the previous audio, seek and edition fixes.
    # Keep the same HTTP interruption and local observation patches as Apple.
    mkdir -p "$upstream/buildscripts/patches/mpv"
    cp "$root/scripts/mpv-http-seek-interrupt.patch" "$upstream/buildscripts/patches/mpv/0001-http-seek-interrupt.patch"
    # Same original-source witness prerequisite as Apple; no renderer/consumer activation.
    cp "$root/scripts/mpv-original-local-file-witness.patch" "$upstream/buildscripts/patches/mpv/0004-original-local-file-witness.patch"
    # Same bounded decoder foundation as Apple; no renderer/host activation.
    cp "$root/scripts/mpv-owned-subtitle-constructor.patch" "$upstream/buildscripts/patches/mpv/0006-owned-subtitle-constructor.patch"
    # Same first-drain publication lifecycle as Apple; app caller ownership remains separate.
    cp "$root/scripts/mpv-owned-subtitle-publication.patch" "$upstream/buildscripts/patches/mpv/0007-owned-subtitle-publication.patch"
    # Same immutable INITIAL_REQUEST_ONLY prerequisite; no remote reader/node/UI activation.
    cp "$root/scripts/mpv-original-http-reference-recipe.patch" "$upstream/buildscripts/patches/mpv/0008-original-http-reference-recipe.patch"
    # Same original-cancel observer lifetime prerequisite as Apple; no reader activation.
    cp "$root/scripts/mpv-original-http-cancel-lifetime.patch" "$upstream/buildscripts/patches/mpv/0009-original-http-cancel-lifetime.patch"
    # Owned observation only; INITIAL_REQUEST_ONLY and reader admission remain unchanged.
    cp "$root/scripts/mpv-completed-response-observation.patch" "$upstream/buildscripts/patches/mpv/0010-completed-response-observation.patch"
    cp "$root/scripts/mpv-sent-request-evidence.patch" "$upstream/buildscripts/patches/mpv/0011-sent-request-evidence.patch"
    # Private bounded request material only; no duplicate open or reader activation.
    cp "$root/scripts/mpv-bounded-prefix-request.patch" "$upstream/buildscripts/patches/mpv/0012-bounded-prefix-request.patch"
    # Original route/TLS policy observation only; hidden native getter is not a public ABI.
    cp "$root/scripts/mpv-original-transport-evidence.patch" "$upstream/buildscripts/patches/mpv/0013-original-transport-evidence.patch"
    # Coherent finite reader and native owned publication follow the route prerequisite.
    cp "$root/scripts/mpv-finite-reference-reader.patch" "$upstream/buildscripts/patches/mpv/0014-finite-reference-reader.patch"
    cp "$root/scripts/mpv-android-build-rpath.patch" "$upstream/buildscripts/patches/mpv/0015-android-build-rpath.patch"
    # FFmpeg's sorted sequence keeps the existing TLS distrust patch first.
    # The same source bytes as Apple add optional paired response metadata only.
    cp "$root/scripts/ffmpeg-response-witness.patch" "$upstream/buildscripts/patches/ffmpeg/0002-response-witness.patch"
    cp "$root/scripts/ffmpeg-response-generation.patch" "$upstream/buildscripts/patches/ffmpeg/0003-response-generation.patch"
    cp "$root/scripts/ffmpeg-sent-request-evidence.patch" "$upstream/buildscripts/patches/ffmpeg/0004-sent-request-evidence.patch"
    cp "$root/scripts/ffmpeg-original-transport-evidence.patch" "$upstream/buildscripts/patches/ffmpeg/0005-original-transport-evidence.patch"
    cp "$root/scripts/ffmpeg-finite-reference-reader.patch" "$upstream/buildscripts/patches/ffmpeg/0006-finite-reference-reader.patch"
    cp "$root/scripts/ffmpeg-http-completeness.patch" "$upstream/buildscripts/patches/ffmpeg/0007-http-completeness.patch"
    git -C "$upstream" apply --check "$root/scripts/native-media-hosted/android-assembly.patch"
    git -C "$upstream" apply "$root/scripts/native-media-hosted/android-assembly.patch"
    # Use the hosted SDK; bypass upstream download-sdk.sh's moving gas-preprocessor/master fetch.
    : "${ANDROID_HOME:?hosted Android SDK required}"
    mkdir -p "$upstream/buildscripts/sdk/bin"
    ln -s "$ANDROID_HOME" "$upstream/buildscripts/sdk/android-sdk-linux"
    sdkmanager="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
    [[ -x $sdkmanager ]] || exit 1
    printf 'y\n' | "$sdkmanager" --sdk_root="$ANDROID_HOME" \
        'platforms;android-37.2' 'build-tools;37.0.0' 'ndk;30.0.16248370' 'cmake;4.4.5'
    gas="$upstream/buildscripts/sdk/bin/gas-preprocessor.pl"
    curl --fail --location --proto '=https' --proto-redir '=https' --max-time 120 \
        'https://raw.githubusercontent.com/FFmpeg/gas-preprocessor/ac1836309c2e77023c228b7184485597286289d3/gas-preprocessor.pl' -o "$gas"
    printf '%s  %s\n' 7124d70cdecba7c5612f9a71fbf3f28514dd9c2ca3022f58ad793f88bb925fcf "$gas" | shasum -a 256 -c -
    chmod +x "$gas"
    {
        java -version
        meson --version
        cmake --version
        ninja --version
        dpkg-query -W autoconf automake libtool pkgconf meson ninja-build nasm gperf python3-jinja2
        cat "$ANDROID_HOME/ndk/30.0.16248370/source.properties"
    } > "$out/toolchain.txt" 2>&1
    cd "$upstream/buildscripts"
    bash -e include/download-deps.sh
    bash patch.sh
    # Require the exact reviewed HTTP afterimage before any native compilation.
    [[ $(git -C deps/ffmpeg rev-parse HEAD) == 74e4393595cf2b5857f0da925c4e0dd74ea306e5 ]] || exit 1
    printf '%s  %s\n' 86b00312739e8cde6de4e59b98fc4f881d07e868305da02ac1f30f946a6d3dc1 \
        deps/ffmpeg/libavformat/http.c | shasum -a 256 -c -
    # Layout and actual TLS producer changes must come from the same full source build.
    printf '%s  %s\n' \
        d6550a6eed6f0737f3d5eb30a35172fd16ad3b60131105c0aba185ca103e8d13 deps/ffmpeg/libavformat/url.h \
        08afc970c1bc636c6a1e3997349fb8b182106398cf1202f07fa034686466f70c deps/ffmpeg/libavformat/avio.c \
        cc9c11534ff5017d5931bb06788f95f10e9809953e5ec1cc03114a3a877cdcce deps/ffmpeg/libavformat/tcp.c \
        0f07be92b62cefb53c6db5552951c658c756fac36ce22b03ccca8a044f1911f2 deps/ffmpeg/libavformat/tls.c \
        bbde2968fa89c0fc5933ba8e366ac67783767eff80bc1038d1858a0c2d409255 deps/ffmpeg/libavformat/tls.h \
        3df90e29c83d353a302014ba08969e80b621273412a9e059a7a9d03cd5b046ae deps/ffmpeg/libavformat/tls_securetransport.c \
        8ba2b789fd04c7e2771a82908d310d0049426831197f43dc94af96db3b993fe3 deps/ffmpeg/libavformat/tls_mbedtls.c \
        a8c74f929942423550dba65f738fd4d2ad2d63d975665f64e6da1b00f5001645 deps/ffmpeg/libavformat/vortx_reference_reader.inc \
        e0ccea8466e28169d0882fd664081baa09d3a39626d5351a31804b6dc4bb4e94 deps/ffmpeg/libavformat/vortx_reference_pin.h \
        adaeb9d58c20ba3305bce4784205c20d6276ba67a758a9ec7207c850c7ba8d87 deps/ffmpeg/libavformat/vortx_reference_reader_stream.h \
        fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c deps/ffmpeg/libavformat/vortx_reference_sparse.h \
        0e3201c26657765a1e6e7a15fe9db1bcac5cf96a8cb7e9d691533e0f4bf3f15f deps/ffmpeg/libavformat/vortx_reference_sparse.inc | shasum -a 256 -c -
    [[ $(git -C deps/mpv rev-parse HEAD) == b0841e8c4d156b8403dc1876c4cbd9011eb583f3 ]] || exit 1
    printf '%s  %s\n' \
        c9fa0d57ff5aef513cea5b1037398624888b9ef13d65c2380d2a8ab845aba849 deps/mpv/demux/demux.c \
        110c9aa0f898d126a5dceeb803fcd2c8b7d29c6f23017f571a1d7663822898be deps/mpv/demux/demux.h \
        df6861e43945f5228e09fa4389f5db00b10c5adfef31d060e418bab90440e655 deps/mpv/demux/demux_lavf.c \
        222ec8920d38971d386470d8172e45a89a52350eb352124ddf954be9409b792b deps/mpv/demux/reference_reader.c \
        59d669fb370bc12f01856031b8f9d908eb1d50a927d955ecb1fe0b4484c2407d deps/mpv/demux/reference_reader.h \
        ded5dc02785e98934a966de87df4337e4c6aed0275bce26da2017883917f4c8d deps/mpv/demux/reference_reader_internal.h \
        becaef445d66e7944fdcd4b5f58a3b362af042aae591b01be0b67699d2283be1 deps/mpv/stream/stream_lavf.c \
        1f606a977b55f18fdb9f9fc7f5e4549b5774bef10a06c33b06ab945531909b29 deps/mpv/stream/reference_source.h \
        adaeb9d58c20ba3305bce4784205c20d6276ba67a758a9ec7207c850c7ba8d87 deps/mpv/stream/vortx_reference_reader_stream.h \
        0718687edaa9004652b7dcbb361d92c7e0116fed4f18b710dddb1ff92915955c deps/mpv/meson.build \
        014b93845488ef873a4d29c4c8dd4ada69d244626e7a7b38bac82809989c6b29 deps/mpv/player/owned_subtitle.c \
        8d2f0ee5c972d1da69213cd80fbe249bcf3f19d9de8a2ef87e241d2f08f06284 deps/mpv/player/owned_subtitle.h \
        50f21728b79f4a2ee1a9a7248271b6b493a7505fe8aae967897152aec66a3020 deps/mpv/player/command.c \
        23ac96bfedefcab2234afa2a6f329a36fac6735effca6798b4043d777b060217 deps/mpv/player/reference_owned.inc \
        63c498dd4bdc9fa9c6d128f1be8f37d7cdf377c853888342897f6639601662f6 deps/mpv/sub/owned_text_slot.h \
        92fb7a7d7d5d8497dad82b5b091e9765b43c405ce7b94022add92d85ecb61fff deps/mpv/sub/osd.c \
        6e2137b90fe7f2915a528bdd83426448afbd099229f65342dbfd85d1ba1d347b deps/mpv/sub/dec_sub.c \
        6606f2627f28b934a385be54bbf1f6a1b8a8fc8ecd903b6784ed705b61edb6c5 deps/mpv/sub/dec_sub.h \
        092ebb86c000764be223526b31fd461bdc922fce934191f70bad1e188934220b deps/mpv/demux/demux_mkv.c \
        38df7814efc3aa7434e5afe269406a989ab6a5fa22a200aa28149a3ab68e46d9 deps/mpv/demux/reference_mkv.h \
        8059cd92571f6d4ee0a0bb141c2b5c610573c4447123b0e1d59da11e9bd6db02 deps/mpv/demux/reference_mkv_reader.c \
        4b013b6e794257a576bc01f6becb9d120cb878e0851b2e0bdd2225dcf7b18df2 deps/mpv/demux/reference_mkv_sparse.h \
        e36c6a879138b26e125f647c9254b41674b22b338ab12838376fe8d38bdae056 deps/mpv/demux/reference_mkv_sparse_planner.c \
        c88597a42186ceb81f45f1f44b3734469cf06889ea3bf91e4853b861943e84fe deps/mpv/demux/reference_mkv_sparse_planner.h \
        5deae68bf3c680aa4898ca6c8e0c0e76aa4628bffa693d0ae2d6dd287d9a5e64 deps/mpv/demux/reference_mkv_sparse_worker.c \
        fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c deps/mpv/stream/vortx_reference_sparse.h | shasum -a 256 -c -
    for private_header in deps/ffmpeg/libavformat/vortx_http_request.h deps/mpv/stream/vortx_http_request.h; do
        [[ -f "$private_header" && ! -L "$private_header" ]] || exit 1
        printf '%s  %s\n' d7730cc3492f6eaf6f6f1134fa50331c13e251fb1ddab8e577e1b912b8679dc9 "$private_header" | shasum -a 256 -c -
    done
    cmp -s deps/ffmpeg/libavformat/vortx_http_request.h deps/mpv/stream/vortx_http_request.h
    cmp -s deps/ffmpeg/libavformat/vortx_reference_reader_stream.h deps/mpv/stream/vortx_reference_reader_stream.h
    for sparse_header in deps/ffmpeg/libavformat/vortx_reference_sparse.h deps/mpv/stream/vortx_reference_sparse.h; do
        [[ -f "$sparse_header" && ! -L "$sparse_header" ]] || exit 1
        printf '%s  %s\n' fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c "$sparse_header" | shasum -a 256 -c -
    done
    cmp -s deps/ffmpeg/libavformat/vortx_reference_sparse.h deps/mpv/stream/vortx_reference_sparse.h
    # Retain exactly the reviewed native source/patch state before any compiler runs.
    git -C deps/ffmpeg diff --binary > "$out/ffmpeg-applied.patch"
    cp deps/ffmpeg/libavformat/tls_mbedtls_vortx_distrust.h "$out/tls_mbedtls_vortx_distrust.h"
    # Includes non-Git Lua/libunibreak and submodule contents; captured before generated build files.
    tar -czf "$out/android-corresponding-sources.tar.gz" --exclude=.git -C "$upstream/buildscripts" deps
    # Autoconf and FFmpeg outputs live outside their Git roots. The final
    # capture can still reject every unapproved source, including new files.
    export cores=2 CMAKE_BUILD_PARALLEL_LEVEL=2
    for arch in armv7l arm64 x86_64; do bash -e build.sh --arch "$arch" mpv; done
    cd "$upstream"
    # assemble only: no signing credentials, Maven publication, tests or upload to any package registry.
    ./gradlew --no-daemon --max-workers=2 :libmpv:assembleRelease
    cp libmpv/build/outputs/aar/libmpv-release.aar "$out/libmpv-release-candidate.aar"
    python3 "$root/scripts/native-media-hosted/evidence.py" android "$out" "$upstream" "$ANDROID_HOME"
    # Source manifests are not a substitute for corresponding-source packaging at public distribution.
    tar -czf "$out/android-build-configs.tar.gz" -C buildscripts/deps/.vortx-outputs/ffmpeg \
        _build/ffbuild/config.mak _build/config.h \
        _build-arm64/ffbuild/config.mak _build-arm64/config.h \
        _build-x64/ffbuild/config.mak _build-x64/config.h
fi

# Native release packaging

Release packages use only the VortX engine and fail closed when its required state or artifacts
are unavailable. Both `app/project.yml` and the shipping generator use the native target roster,
and the generator binds the pinned source and player inputs. Choosing the native sources does not
by itself prove playback on a device, signing or publication: every build, content and artifact
check below must pass before a release is published.

## Pinned shipping inputs

The checkout and post-checkout checks in [Apple](../.github/workflows/release-tvos.yml),
[Android](../.github/workflows/android.yml) and [Android release](../.github/workflows/android-release.yml)
select the same engine revision. Use the exact commit in those workflows when comparing a build
with its source. After a revision change, repeat the build, content and signing checks on the
combined source before shipping.

The desktop app records its revision separately in [Cargo.toml](../desktop/src-tauri/Cargo.toml)
and [Cargo.lock](../desktop/src-tauri/Cargo.lock). This update aligns it with Apple and Android.
Build and check desktop separately from the seven Apple and Android packages. Native packages
must reject the previous engine and its Node runtime if either payload reappears.

For a downloaded release, read its pin from that exact source tag and its build output rather than
assuming this page describes every older package.

Apple shipping and secretless validation use the same player archive:

- URL: `https://github.com/VortXTV/VortX/releases/download/vendor-mpvkit-dvfel-ffmpeg9-20261021/mpvkit-dvfel-ffmpeg-9.0.2-candidate.zip`
- SHA-256: `f4e4fcc25a61997ee4e74a7ad155d46192f4d86d7953ce1a352da796b8765672`

The FFmpeg 9 and SecureTransport content checks and the architecture and minimum-OS checks still
run after extraction. The retired FFmpeg 8 and GnuTLS digest stays explicitly rejected, and an
override cannot bypass that. Only public dependency downloads have a broad Cargo cache fallback.
Native Apple SDK caches use exact, content-addressed keys tied to the fetched engine source and
build helper, and Android's engine build cache key includes the fetched source contents. Cached
artifacts still go through ABI, minimum-OS, link-input and packaged-content checks; an older run's
SDK, APK or IPA is not proof for a new pin.

The tagless `android.yml` build produces debug APKs for both Android builds (mpv and Media3) and,
when signing is configured, a production-signed mpv APK and AAB. It does not replace
`android-release.yml`, which binds to an existing release tag and checks the production-signed
universal APKs, the Media3 AAB, normalized native payloads, signer, version, GPL boundary and
provenance before attaching them to a draft. The Android workflow cannot publish on its own.
Coordinated releases keep their cross-platform draft, feed and publication checks. Direct-download
beta workflows bind their own build output and final asset set and do not change stable update
feeds. See [Release artifacts](RELEASE-ARTIFACTS.md) for the current published layout.

## Apple

`scripts/generate-native-apple-project.rb` generates `app/.native-project.yml` from the retained
spec. It keeps the native iOS, Mac and Apple TV app targets (VortX and VortX Lite), the Top Shelf
extension and the `VortXAetherKit` framework that embeds the AetherEngine player, with the
state, resource and data bridge and an exact engine source revision. The iOS app and VortX on
Apple TV also select the in-process streaming server. VortX Lite keeps its no-embedded-server
boundary. The Mac app uses a separate native helper process and targets the arm64 SDK. The
generated project omits the legacy core framework, NodeMobile, `server.js`, the Node executable and
the Node fetch phase.

The generator requires an explicit path to an MPVKit package that passed the FFmpeg 9,
`dovi_split`, architecture and SecureTransport checks. It keeps the iOS 16, tvOS 18 and macOS 14
minimums and does not change the version or build numbers from the retained spec.

```sh
ruby scripts/generate-native-apple-project.rb \
  --engine-revision <40-hex-engine-revision> \
  --mpvkit <verified-MPVKit-package> --output "$PWD/app/.native-project.yml"
(cd app && xcodegen generate --spec .native-project.yml)
```

After the SDK and player content checks pass, `verify-native-apple-package.py snapshot` records
all five native archives and headers, every rebuilt MPV framework slice, the package manifest and,
for Mac, the helper process. Take the snapshot before compiling the app. The `verify` command
needs the app's exact linker map and checks the static archive hashes that went into the app, the
native state, resource and server symbols, source-selection metadata, platform, architecture and
minimum OS. It rejects changed inputs and legacy core or Node contributions. The `verify-archive`
command compares the extracted IPA or mounted DMG with the accepted app payload, allowing only the
expected signing step; mounted Mac apps must also pass a deep, strict signature check. The helper
needs Python 3.9 or newer and Apple's binary and signing tools.

The protected Apple workflow keeps the `native_only` input for compatibility and requires it to be
true. Push events also use the native selection; an explicit `false` fails before a build. Native
builds use the pinned MPV archive and SHA-256; an optional override must supply both and still
passes the content check. ABI, deployment target, simulator launch, dSYM, signing and distribution
checks continue to run. The input, app and final package records travel with the build output,
and later steps never rewrite them.

A direct-download beta is published only after its final provenance and complete draft are checked
by content, and its public downloads are checked again after publication. Packages from another
source or tag are never reused.

## Android

Every Android build selects the native engine with `jni,server,resource-host`. The former
`vortx.nativeEngine` and `vortx.nativeResourceHost` selectors are accepted only as an explicit
`true` for script compatibility; `false`, blank and malformed values fail configuration. There is
no legacy repository, legacy Cargo task or legacy output, and packages reject
`libstremiox_core.so`.

The protected Android workflows check the pinned engine source before promotion and build with
`jni,server,resource-host`. The native-only archive checker requires exactly the three supported
ABI entries, callable JNI, resource and server exports, and the absence of the legacy library. It
compares the packaged code with the freshly built output after normalizing both with the pinned NDK
strip tool, and records the exact source, features and per-ABI hashes. Production signer, version,
draft checks and the check that the Media3 build carries no GPL player libraries still apply.

The mpv build and its native player bridge use the same checksum-addressed Android player AAR,
declared in `android/mpv-component.properties`. There is no Maven libmpv fallback: an empty or
partial descriptor fails Gradle configuration and the acquisition script. Its source and provenance
manifest record the producer build and the original dependency sources. It uses the same mpv and
libplacebo as the Apple player and carries FFmpeg 9.0.2. Selecting it is not a device playback or
live TLS result; the final app must still pass the native bridge, ABI, signing and packaged-content
checks.

Optional Stremio account import is a separate integration in each app. Native catalog selection
must not route that account flow through the legacy data engine or hide it.

## Proportionate checks

```sh
ruby scripts/test-native-apple-project.rb
python3 scripts/tests/test_native_apple_package.py
bash scripts/test-android-native-release-contracts.sh
bash scripts/test-release-orchestration-contracts.sh
```

`test-native-android-artifact-content.py` also accepts already built JNI libraries and the pinned
NDK tools. It exercises APK and AAB ZIP layouts and negative stale-code, extra-ABI and
legacy-payload cases without compiling native source. Its ZIP fixtures are not installable apps.
Real optimized app builds and package checks are still required before a release.

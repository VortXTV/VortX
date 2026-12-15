# Build and source boundaries

This public repository contains the app code and integration code. The VortX engine is private, so **a complete shipping build is not available from a public clone alone.** Do not copy proprietary engine source into this repository to make it build.

If you want to use VortX, install the [official packages](INSTALLING.md). Contributors can still review public code, documentation, policies and suitable fixture tests without engine access.

The [contributor engine guide](CONTRIBUTOR-ENGINE.md) explains how to request compiled libraries for local development under the [engine binary licence](../ENGINE-BINARY-LICENSE.md). Use the kit matching the app revision. Check its digest against the value the maintainer gave you separately. Keep the kit outside the source tree and keep local builds private.

## Apple project generation

`app/project.yml` is the project specification. Release packaging uses `scripts/generate-native-apple-project.rb` to pin the exact engine revision, player package and linker-map provenance before XcodeGen runs. Components used by earlier releases are not build options.

The generator requires an explicit engine revision and a verified MPVKit package. It selects the iPhone and iPad, Mac, VortX on Apple TV and VortX Lite targets, and the Top Shelf extension for VortX on Apple TV. Required native SDKs, headers and the Mac daemon must already exist and pass their input gates.

```sh
ruby scripts/generate-native-apple-project.rb \
  --engine-revision <40-character-engine-revision> \
  --mpvkit <verified-player-package-path> \
  --output "$PWD/app/.native-project.yml"
(cd app && xcodegen generate --spec .native-project.yml)
```

This is project generation, not a complete release command. Consult the exact source revision's `.github/workflows/release-tvos.yml` and [native packaging contract](native-release-packaging.md) for SDK preparation, ABI checks, deployment floors, compilation, signing and content verification. Do not edit generated `.xcodeproj` files or silently substitute an SDK/player from an older run.

The main Apple apps are not all migrated to Swift 6. Changing the language-mode flag is not a substitute for integrating and testing actor/storage/caller ownership across the actual targets.

## Android

The Android project is under `android/`. Its Gradle configuration defines two builds, the mpv build (Gradle flavour `full`) and the Media3 build (Gradle flavour `play`), each containing the phone and TV interfaces. Shipping native mode requires the exact engine/resource-host outputs and matching JNI payloads for every supported ABI.

Use the toolchain versions and commands in the exact source's `.github/workflows/android.yml` and `.github/workflows/android-release.yml`. A debug APK or an ephemeral test signer is not a production-signed release. See [Release artifacts](RELEASE-ARTIFACTS.md) for version, signer and GPL-boundary checks.

The native engine is the source default. The workflows also pass
`-Pvortx.nativeEngine=true -Pvortx.nativeResourceHost=true` (or the matching
`VORTX_NATIVE_ENGINE` and `VORTX_NATIVE_RESOURCE_HOST` environment variables). These are
true-valued compatibility inputs only: false, blank or malformed values fail configuration.
`scripts/verify-native-android-artifacts.sh --native-only` checks the packaged engine slice of
every shipped ABI against the freshly staged bytes before upload.

For host-only checks without engine sources, compile both builds with `compilePlayDebugKotlin`
and `compileFullDebugKotlin`, then run the focused `VortxNative*Test` JVM suites with
`cargoNdkBuildVortxFfi` and mpv `externalNativeBuildDebug` excluded. Set `VORTX_JNI_LIBRARY` to a
host JNI library to run the real-JNI tests, and also set `VORTX_JNI_SYNC=1` for the JNI session
test. These host tests do not replace signed-package or device checks.

## Browser and TV wrappers

The [browser client](../webapp/README.md) is a separate frontend with browser playback limits. The [webOS/Tizen wrappers](../platforms/README.md) reuse that output and need platform SDKs/signing plus physical-TV validation. Neither is a substitute for proving the native player or private engine.

## Contributing safely

Follow [CONTRIBUTING.md](../CONTRIBUTING.md), keep a change focused and run proportionate checks. Install/check the engine-source guard through `scripts/install-git-hooks.sh`; do not disable it to push a contribution. Keep credentials, raw customer logs, private URLs and generated engine artifacts out of commits.

Source review, fixture tests, full compilation, package inspection, signing, publication and device behavior are different gates. Document which ones actually passed rather than labeling a partial build fully verified.

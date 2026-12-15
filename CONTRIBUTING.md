# Contributing to VortX

Contributions are welcome, and the bar to clear is low. The project has merged
community pull requests within hours of them opening, and contributors are
credited by name in the release notes for the version their work ships in. This
guide covers the few things that keep that fast.

## Licensing and the CLA

The public app code is covered by the [license in LICENSE](LICENSE).
The VortX name and logo are separate from the code licence and are covered by the
brand-use policy in [TRADEMARK.md](TRADEMARK.md).

Before your first contribution can be merged, we ask you to sign the project's
**Contributor License Agreement** ([CLA.md](CLA.md)). It is short and it is not
hostile:

- You keep the copyright in everything you write. The CLA does not assign or
  transfer your copyright.
- You grant the project a broad, lasting licence to use your contribution, which
  is what lets the project keep its licensing options open over time.

### How to sign

Open a pull request that adds your signed record to the bottom of [CLA.md](CLA.md),
filling in the signature block (full name, GitHub username, email, and date). One
signature covers all of your present and future contributions, so you only do this
once. If you prefer a different submission path, ask in your pull request or an
issue and the maintainer will confirm the process. An automated CLA check may be
added later; until then this manual path is the way to sign.

## Pull request mechanics

- Keep each pull request focused on one thing.
- Include before and after screenshots for anything visual. The existing pull
  requests set the pattern.
- Use the SDK/toolchain selected by the relevant workflow and retain the declared
  minimum OS versions. Newer APIs need availability handling for supported systems.
- State what you actually checked. A fixture test is not a full app build or a
  physical-device playback/sync result. Never include credentials or raw private logs.
- Keep public updates in the project's voice, without tool-brand signatures or
  generated co-author trailers. Preserve real contributor and third-party credits.

### Commit messages

Use conventional commit titles, scoped by platform, for example:

```
feat(tvos): add a resume button to the series hero
fix(ios): stop the player straddling the previous title
chore: bump the fetch script pins
```

### Using the Contributor Engine

[Request a kit in the access discussion](https://github.com/orgs/VortXTV/discussions/335) and read the [local build guide](docs/CONTRIBUTOR-ENGINE.md). You can contribute documentation and run many tests without a kit.

Read the [engine binary licence](ENGINE-BINARY-LICENSE.md) before building. Keep the kit and any apps you build with it local. Share your app source changes and test results without attaching binaries, credentials or private logs.

### Engine source never reaches this repo

The engine layer is proprietary and lives in a private repository. A `pre-push`
hook blocks any push to a public remote whose commits carry engine source, and a
nightly CI sweep re-checks every branch and tag here for the same thing. Both use
one detector, `scripts/scan-proprietary-engine.sh`, which reads the trees of the
commits being pushed rather than the branch or tag name.

`./scripts/fetch-server-deps.sh` installs the hook, so a fresh clone is covered by
the normal setup. Confirm it any time with `scripts/install-git-hooks.sh --check`.

### No em dashes

Do not use em dashes in any prose, including code comments, commit messages,
pull request descriptions, changelog entries, and documentation. Use commas,
colons, periods, or parentheses instead.

## The Xcode project is generated

`app/project.yml` is the retained project specification. The current native shipping
path derives `app/.native-project.yml` through `scripts/generate-native-apple-project.rb`
with explicit engine/player inputs. Generated `.xcodeproj` files are not the place to
make source changes.

Commit the relevant specification/generator change, not a generated project. Read
[Build and source boundaries](docs/BUILDING.md) before attempting a full build: the
shipping engine requires private dependencies, and the old Node/server setup is not
the current native release recipe.

## Android conventions

These rules apply to the app under `android/`. Code comments refer to them by
section name.

### Secrets

Account tokens and identifiers, debrid keys and profile PIN hashes are stored
only in Android Keystore-backed storage (the pattern `FailClosedCredentialStore`
provides), never in plain `SharedPreferences`. Data that is not secret, such as
per-profile recent searches, may use plain preferences.

### One package per flavor

The `distribution` flavor dimension is the licensing boundary and nothing else.
`full` carries the GPL libmpv player, with Media3 as its fallback. `play` ships
Media3 only and never includes GPL native libraries. Code that needs GPL
libraries belongs in `fullImplementation` dependencies or `src/full/`, with a
no-op twin in `src/play/`.

Each flavor is one APK or AAB with the same application id, `com.vortx.android`,
and it serves phones, tablets and Android TV. TV is a runtime interface chosen
by form-factor detection, not a separate build, flavor or package.

### Apple look, Android behavior

Match the Apple apps' features, hierarchy and look (see
[DESIGN-SYSTEM.md](docs/DESIGN-SYSTEM.md)) while using the Android platform's
own equivalents:

| Apple apps | Android |
| --- | --- |
| Keychain | Android Keystore-backed storage |
| Tab bar | Material 3 navigation bar (phone) or navigation rail (tablet, foldable) |
| Swipe back, tvOS Menu | Predictive back |
| Launch splash | AndroidX SplashScreen API into the VortX splash |
| Reduce Motion | `Settings.Global.ANIMATOR_DURATION_SCALE` of 0, read through `ui/theme/Motion.kt` |
| Now Playing | MediaSession and the playback notification |
| AirPlay | Cast, with Picture in Picture for keep-watching on phones |
| SF Symbols | Material icons |
| Haptics | `HapticFeedback` and `View.performHapticFeedback` |
| App icon | Adaptive icon with a monochrome layer for themed icons |

### Material You is an accent only

Material You dynamic color is offered as one optional accent next to the curated
VortX accents. It supplies only the accent pair. Surfaces and layout always come
from the VortX palette (`ui/theme/VortXAccent.kt`, `ui/theme/VortXColors.kt`).

## Focused checks

Some regression checks are not part of CI and run by hand from the repository
root. They need macOS with Xcode; each script's header says what else it uses.

```sh
bash scripts/test-native-cutover-bridges.sh      # native bridge lifecycle, projection and cancellation
bash scripts/test-native-watched-archive.sh      # watched-history archive migration
bash scripts/test-apple-legacy-bootstrap.sh      # legacy profile bootstrap
bash scripts/test-native-website-addon-edits.sh  # website add-on edits
bash scripts/test-native-own-account-producer.sh # own-account producer
node scripts/test-tv-upnext-precheck.cjs baseline                      # Apple TV Up Next: record a baseline
node scripts/test-tv-upnext-precheck.cjs current <stage-printed-above>  # then check the current source
```

The Android counterpart of the bridge check runs from `android/`:
`./gradlew :app:testPlayDebugUnitTest --tests com.vortx.android.engine.VortxNativeBridgeTest`.
Exclude the native build tasks (for example `-x cargoNdkBuildVortxFfi`) when
testing the pure bridge without engine sources. Both sides read
`test/fixtures/native-resource-contract.json`.

The Watchlist register format shared by the Apple and Android apps is described
in [docs/native-watchlist.md](docs/native-watchlist.md).

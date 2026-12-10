# VortX release artifacts

Use a named [official release](https://github.com/VortXTV/VortX/releases) as the package boundary. Do not mix files from different tags or assume an update feed or download redirect follows every beta.

## Release notes and update discovery

Release notes follow the shape of [0.5.7](https://github.com/VortXTV/VortX/releases/tag/v0.5.7): a short summary of the build, user-visible changes under **Fixed**, **New** or **Changed**, then **Please test** and **Install**. They list the packages actually attached to that release and call out platform-specific steps.

The build number appears in the GitHub release title as `(Build 302)` and as plain `Build 302` near the top of the body, using that release's actual number. Installed Apple apps read that spelling to find an update even when the update feed is behind GitHub, so distribution and provenance markers must stay intact when published notes are edited.

## Apple packages

| Package pattern | Device and contents |
| --- | --- |
| `VortX-iOS-<tag>-ci.ipa` | iPhone and iPad, iOS/iPadOS 16+ |
| `VortX-tvOS-<tag>-ci.ipa` | Apple TV, tvOS 18+: VortX, with the embedded native streaming transport and Top Shelf |
| `VortX-tvOS-lite-<tag>-ci.ipa` | Apple TV, tvOS 18+: VortX Lite, Direct Links Only, no embedded transport or Top Shelf |
| `VortX-macOS-<tag>-ci.dmg` | Apple-silicon Mac, macOS 14+ |

The IPAs need compatible sideload signing. The Mac app is ad-hoc signed, not notarized. VortX and VortX Lite use different application identities; they are not interchangeable in-place updates. Archive sizes are not fixed support guarantees.

## Android dimensions

An Android variant describes its **player and distribution**, not a device split. Both APKs contain phone/tablet and Android TV interfaces, including the TV launcher entry.

Both variants contain the phone AND the Android TV activities; neither is a device-specific build.

| Artifact pattern | Contents |
| --- | --- |
| `VortX-<version>-full-mpv-universal.apk` | Sideload build with the mpv player (GPL libmpv) and Media3 routes |
| `VortX-<version>-play-media3-universal.apk` | Media3/ExoPlayer-only build, without the GPL mpv libraries |
| `VortX-<version>-play-media3.aab` | Distribution App Bundle, not directly installable |

Current APKs support Android 8.0/API 26+ and include `arm64-v8a`, `armeabi-v7a`, and `x86_64`. A Play-oriented filename does not mean a Google Play listing is available. Use the same variant and signer when updating; do not uninstall to work around a rejected update.

There are no current phone-only or TV-only release APKs. Old filenames using those labels were misleading. Anything that pins an asset name, digest or channel has to be updated when naming changes; renaming is not automatically safe for a redirect or feed.

| Historical name | Canonical equivalent |
| --- | --- |
| `VortX-x.y.z-phone.apk` | `VortX-x.y.z-full-mpv-universal.apk` |
| `VortX-x.y.z-tv.apk` | `VortX-x.y.z-play-media3-universal.apk` |
| `VortX-x.y.z-play.aab` | `VortX-x.y.z-play-media3.aab` |

## Checksums, signing and provenance

Release layouts have changed over time. For **0.5.7, Build 302**, the release has seven packages (four Apple, three Android) and these files:

- `SHA256SUMS.txt`, the SHA-256 of all seven packages.
- `SHA256SUMS-ci.txt`, the SHA-256 of the four Apple packages.
- `SHA256SUMS-android.txt`, the SHA-256 of the three Android packages.
- `SIGNING_PROVENANCE.txt`, the Android signing check: signer, release-tag commit and version.
- `VortX-CI-Provenance.json`, tying the packages to the exact source and build runs.

Older releases can carry a different set; each release's own files describe it. A build that failed a check stays recorded as failed; its records are never rewritten to look successful.

Before upload, the Android signing checks require APK Signature Scheme v2, one signer, no Android Debug certificate and the project's expected production signer. APK and AAB manifests must match the Gradle version and application ID. Packaged native payloads, supported ABIs and the absence of GPL libraries from the Media3 build are checked separately. Apple checks cover the native inputs linked into each app, minimum OS, package content and signature validation where it applies.

Checksums prove that bytes match a manifest, not that a file is safe. A green workflow or a familiar filename is not enough on its own: the source, build run, extracted content, versions, signer and final public bytes must agree. See [Native release packaging](native-release-packaging.md).

## Installing the Mac app

Mac release notes tell people to drag VortX into Applications and, if macOS blocks the official download, to run:

```sh
xattr -dr com.apple.quarantine /Applications/VortX.app
```

This is only for the official VortX app. Removing the quarantine flag does not notarize the app or prove it safe. See [Installation](INSTALLING.md).

## Release channels and pull-request checks

A coordinated release and a direct-download beta are published by different workflows. A direct-download beta does not change stable update feeds, download routing, the website or backend services.

Pull-request packaging checks run without release secrets. They use fixture data and, for Android signing exercises, a temporary keystore, so they cannot prove the shipping engine, the production signer or playback on a device. The Apple pull-request check generates the native-only project and checks compiling, linking and bundling for all four app targets, including both VortX Lite simulator architectures, using clearly marked stand-ins for the engine and the Mac helper. Those stand-ins are not the real engine and cannot be used by a release build. Engine behaviour is tested separately against the engine source. Apple sideload and ad-hoc checks are never described as Developer ID notarization or App Store acceptance.

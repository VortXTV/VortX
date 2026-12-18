# VortX release artifacts

Use a named [official release](https://github.com/VortXTV/VortX/releases) as the package boundary. Do not mix files from different tags or assume an update feed or download redirect follows every beta.

## Release notes and update discovery

Release notes follow the shape of [0.5.7](https://github.com/VortXTV/VortX/releases/tag/v0.5.7): a short summary of the build, user-visible changes under **Fixed**, **New** or **Changed**, then **Please test** and **Install**. They list the packages actually attached to that release and call out platform-specific steps.

The build number appears in the GitHub release title as `(Build 302)` and as plain `Build 302` near the top of the body, using that release's actual number. Installed Apple apps read that spelling to find an update even when the update feed is behind GitHub, so distribution and provenance markers must stay intact when published notes are edited.

## Apple packages

| Package pattern | Device and contents |
| --- | --- |
| `VortX-iOS-<tag>-ci.ipa` | iPhone and iPad, iOS/iPadOS 16+ |
| `VortX-tvOS-<tag>-ci.ipa` | Apple TV, tvOS 18+: VortX, with the built-in streaming server and Top Shelf |
| `VortX-tvOS-lite-<tag>-ci.ipa` | Apple TV, tvOS 18+: VortX Lite, Direct Links Only, no built-in streaming server or Top Shelf |
| `VortX-macOS-<tag>-ci.dmg` | Apple-silicon Mac, macOS 14+ |

The IPAs need compatible sideload signing. The Mac app is ad-hoc signed, not notarized. VortX and VortX Lite are separate apps, so installing one does not update the other. Archive sizes are not fixed support guarantees.

## Android dimensions

An Android build is named for its **player and distribution**, not for a device. Both variants contain the phone AND the Android TV activities, including the TV launcher entry; neither is a device-specific build.

| Artifact pattern | Contents |
| --- | --- |
| `VortX-<version>-full-mpv-universal.apk` | The mpv build: the mpv player (GPL libmpv) as well as Media3 |
| `VortX-<version>-play-media3-universal.apk` | The Media3 build: Media3 player only, without the GPL mpv libraries |
| `VortX-<version>-play-media3.aab` | Distribution App Bundle, not directly installable |

Current APKs support Android 8.0/API 26+ and include `arm64-v8a`, `armeabi-v7a`, and `x86_64`. The word `play` in a filename does not mean VortX is on Google Play. Use the same variant and signer when updating; do not uninstall to work around a rejected update.

There are no current phone-only or TV-only release APKs. Old filenames using those labels were misleading. Anything that pins an asset name, digest or channel has to be updated when naming changes; renaming is not automatically safe for a redirect or feed.

| Historical name | Canonical equivalent |
| --- | --- |
| `VortX-x.y.z-phone.apk` | `VortX-x.y.z-full-mpv-universal.apk` |
| `VortX-x.y.z-tv.apk` | `VortX-x.y.z-play-media3-universal.apk` |
| `VortX-x.y.z-play.aab` | `VortX-x.y.z-play-media3.aab` |

## Checksums, signing and provenance

For [0.5.8 Beta 3, Build 307](https://github.com/VortXTV/VortX/releases/tag/v0.5.8-beta.3), use `SHA256SUMS.txt` for all seven packages. `SHA256SUMS-apple.txt` and `SHA256SUMS-android.txt` list the four Apple and three Android files separately. The corresponding CI records are `VortX-apple-CI.json` and `VortX-android-CI.json`.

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

### Publish notes first for a future beta

Use this route for a GitHub **prerelease** when the source and notes can go public before the packages. Each platform attaches independently after its own CI checks and release approval. This route leaves Latest, AltStore, Android redirects and deployment unchanged. Use the coordinated draft route when those channels need to move together.

1. Land the release workflows on `main` first. Review the exact final `vX.Y.Z-beta.N` tag and add its entry to `PACKAGES_BY_REF` in `scripts/verify-protected-apple-aether.py` and the matching test roster in `scripts/tests/test_protected_apple_aether.py`. The first supported policy uses the reviewed Aether 7.82 graph, engine revision and native test rosters. Review those checks again before changing engines or package pins. All six Apple targets and Android must agree on the version and a build above 306. Build 306, earlier tags, candidates and stable releases stay on their existing paths.
2. On the reviewed source, set `TAG` to that final tag. Run `python3 -B scripts/verify_prerelease_build.py preflight "$TAG"`. Put both HTML comments it prints on separate lines in the notes. Include the build number in the title and opening lines. Tell readers that each platform's packages appear under Assets as its checks finish. Leave out other distribution, platform and channel markers.
3. After source review, create the protected tag on the approved commit reachable from `main`. Ensure `engine-ci` allows the reviewed tag and `release-approval` allows the completion workflow on `main`. This route requires mutable prerelease assets. Use the draft route if the repository locks published assets.
4. Set `SHA` to the full reviewed commit, `TITLE` to the release title and `NOTES` to the prepared notes file. Confirm that the existing tag peels to `SHA`. Publish the notes and GitHub source archives once, then verify that **Verify the opted-in public prerelease before platform attachments** succeeds.

```bash
repo=VortXTV/VortX
gh release create "$TAG" --repo "$repo" --verify-tag --target "$SHA" \
  --prerelease --latest=false --title "$TITLE" --notes-file "$NOTES"
```

5. Dispatch both builds against the same tag and numeric release ID. Keep the Apple `release_tag` blank and Android `release_tag` equal to `TAG`. The `prerelease_id` input is separate from the Apple draft's `release_id`. Keep all other inputs at their defaults.

```bash
rid="$(gh api "repos/$repo/releases/tags/$TAG" --jq .id)"
gh workflow run release-tvos.yml --repo "$repo" --ref "$TAG" -f prerelease_id="$rid"
gh workflow run android-release.yml --repo "$repo" --ref "$TAG" \
  -f prerelease_id="$rid" -f release_tag="$TAG" -f publish_release=false
```

6. Review the `engine-ci` deployments. Each successful run starts **Attach verified prerelease assets**. Review its `release-approval` deployment after the read-only verifier and `validate-output` jobs pass. If GitHub suppresses the verified plan or tag, `validate-output` fails before approval. Inspect the verifier logs for skipped outputs before retrying. The writer checks the tag, build, original run and authenticated ZIP again, adds only missing files and hashes every public download. Look for four Apple packages, three Android packages, `SHA256SUMS-apple.txt`, `SHA256SUMS-android.txt`, `VortX-apple-CI.json` and `VortX-android-CI.json`.

**If a build fails**, its packages stay pending. Start a fresh dispatch for that platform on the same unchanged tag and ID once the problem is resolved. If the source must change, cut a new beta. **If attachment fails**, rerun the failed attachment workflow against the original successful run while its evidence is available. Matching existing files are safe to retry. A changed tag, release state, attempt, verifier, marker, missing receipt, partial GitHub asset or conflicting digest stops the job. Investigate conflicts before proceeding. The workflow never overwrites files, changes notes, publishes a draft or promotes a release.

Run `python3 -B scripts/tests/test_prerelease_assets.py` for offline fixtures. When the writer changes, review it and update its SHA-256 pin in `.github/workflows/prerelease-assets.yml` in the same change.

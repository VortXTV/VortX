# VortX feed edge

This Cloudflare Worker serves the three public release-feed routes that installed apps and
sideloading tools read:

- `/altstore.json`
- `/vortx-altstore.json`
- `/appcast.json`

The feed routes accept only `GET` and `HEAD`. Release workflows talk to the Worker through a
separate authenticated `/__release/receipt` endpoint.

## How a release reaches the feed

1. The release workflow builds a content-addressed feed generation for a draft GitHub release and
   checks every asset through the authenticated release API.
2. It stages that generation in the Worker as a signed record keyed by release ID, tag and
   generation. Staging does not change the public routes.
3. It promotes the staged generation, checks the bytes served by the source and appcast routes, and
   only then publishes the GitHub draft. Public asset checks after publication are read-only.

A single `FeedCoordinator` Durable Object holds the staged generations, the active generation,
exact rollback snapshots and an append-only audit trail. KV is not used as the source of truth for
release state. A rollback names both the current generation and the generation to restore, and an
unverified rollback is reported as a failure.

The signing secret (`RELEASE_FEED_RECEIPT_SECRET`) is configured as a Cloudflare secret and in the
protected release environment. It is never committed.

## Android entries

Android is `null` in a generation until a signed Android artifact with its signer, build, URL,
size and digest is added. A protected workflow can then add the Android entry through the
`augment-android` action. It reads the active record with `read-active-receipt`, and proceeds only
when the Apple source, appcast and record digests match the values it was given.

The Android `build` and `versionCode` come from exactly one `Android versionCode: N` marker in the
signed provenance, alongside exactly one `Android versionName: X.Y.Z` marker. Older entries without
an explicit `versionCode` still work but are not treated as a numeric Android version.

## Beta releases marked Latest

A strict `vX.Y.Z-beta.N` tag can be published as Latest when its release body carries the matching
channel marker. Its record then has `prerelease: false`, and the appcast must agree. Release
candidate and nightly tags cannot use this path. Feed `notes` are a short summary, so the Worker
never looks for the marker there.

## Legacy feed repair

The `repair` action exists only to move one older feed generation, recorded before the Durable
Object existed, into Durable Object storage. The Worker accepts it only when no active generation
exists yet, and only when the request names the same generation and digest as the
`LEGACY_OBSERVED_GENERATION` and `LEGACY_OBSERVED_DIGEST` settings. It also checks the release ID,
tag, source commit and every asset ID, and refuses a generation that was already repaired.

`scripts/repair-release-feed.mjs` prepares that request. By default it only writes a local file;
nothing is sent unless it is run with `--execute` and the signing secret.

## Tests

```sh
node --test workers/vortx-appcast/test/index.test.mjs
```

These tests run on pull requests that touch this folder (`.github/workflows/source-contracts.yml`).

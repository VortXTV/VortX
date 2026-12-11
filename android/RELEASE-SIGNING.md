# VortX Android release signing

Every VortX Android release APK/AAB is signed under one persistent upload identity so consecutive
builds share the same signing certificate. This document explains how the signing config is wired,
how to generate the keystore, and how the values are supplied on a dev box and in CI.

The keystore and its passwords are secrets. They are NEVER committed (the tree is public). The
`android/.gitignore` blocks `*.jks` and `*.keystore`. Back the keystore up
somewhere durable and private (a password manager or an encrypted vault): if it is lost, sideload
updates can no longer install over an existing VortX install, because Android refuses an update
signed by a different certificate.

## How the build resolves the signing inputs

`android/app/build.gradle.kts` reads exactly four environment variables:

| Input                     | Meaning                                                                 |
| ------------------------- | ----------------------------------------------------------------------- |
| `VORTX_KEYSTORE_PATH`     | Absolute path to the decoded keystore file used by Gradle.             |
| `VORTX_KEYSTORE_PASSWORD` | The store password.                                                     |
| `VORTX_KEY_ALIAS`         | The key alias inside the keystore.                                      |
| `VORTX_KEY_PASSWORD`      | The private-key password.                                               |

When any Release task is requested, all four values are mandatory. A missing value, a missing or
empty keystore, or an invalid credential fails configuration before packaging. Release tasks never
fall back to an unsigned artifact or the debug signing identity. Debug builds remain independent and
continue to use the generated debug keystore.

## Generate the upload keystore (one time)

Run this once and keep the output file safe. A 4096-bit RSA key with a long validity is the standard
upload key shape.

```bash
keytool -genkeypair -v \
  -keystore vortx-upload.jks \
  -storetype PKCS12 \
  -alias vortx-upload \
  -keyalg RSA -keysize 4096 -validity 10000 \
  -dname "CN=VortX, OU=VortX, O=VortX, C=US"
```

`keytool` prompts for the credentials. Record both the store password and the private-key password,
even when they are intentionally the same. Gradle requires both inputs and does not infer one from
the other. The alias here is `vortx-upload`; use the alias actually stored in the keystore as
`VORTX_KEY_ALIAS`.

## Local dev signing

Supply the four signing variables only in the process environment. Do not put credentials in Gradle
properties, source files, shell startup files, or command-line arguments:

```bash
export VORTX_KEYSTORE_PATH=/private/path/vortx-upload.jks
export VORTX_KEYSTORE_PASSWORD='from-your-secret-store'
export VORTX_KEY_ALIAS='vortx-upload'
export VORTX_KEY_PASSWORD='from-your-secret-store'
./gradlew assembleFullRelease
./gradlew bundleFullRelease
```

Outputs land at `android/app/build/outputs/apk/full/release/*.apk` and
`android/app/build/outputs/bundle/fullRelease/*.aab`. Verify the signature with the SDK's
`apksigner`:

```bash
"$ANDROID_HOME"/build-tools/*/apksigner verify --verbose \
  android/app/build/outputs/apk/full/release/*.apk
```

## CI signing

Release signing in CI uses protected secrets that never enter the repository. When the keystore
secret is absent, as on forks and pull requests, `.github/workflows/android.yml` skips only its
optional signed-release proof steps. A requested Gradle Release task still fails closed when any of
its four signing inputs is missing.

Both release APKs and the Play AAB must pass `scripts/verify-android-release-signing.sh`. That verifier
requires the pinned production certificate, rejects the Android Debug identity, requires APK
Signature Scheme v2 for APKs, and performs strict signed-entry verification for the AAB.

## Rotating or replacing the keystore

Because sideloaded updates must be signed by the same certificate, replacing the keystore breaks
in-place updates for existing installs (users would have to uninstall and reinstall). Rotate only when
you accept that break, or use the Android signing key rotation flow (`apksigner rotate`) if you have
adopted an APK Signature Scheme v3 rotation lineage. A keystore change also requires updating the
pinned certificate that the verifier checks. A successful CI build is not sufficient proof unless the
produced APKs and AAB pass the pinned-signer verification step.

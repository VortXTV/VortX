# Contributor Engine

Want to test a change to the Apple or Android app? You can request a compiled copy of the VortX engine for local development. The kit is available by invitation. The engine source stays private.

**[Request access in GitHub Discussions](https://github.com/orgs/VortXTV/discussions/335)**. Tell us which platform you work on and what you plan to change. A link to an existing issue or pull request helps. Keep account details, logs and download links out of the discussion.

If you just want to watch, [install VortX](INSTALLING.md). You can also [contribute](../CONTRIBUTING.md) documentation, review code and run many tests without a kit.

## Choose a kit

| Kit | Local app targets | Development tools |
| --- | --- | --- |
| Apple | iPhone and iPad, Mac, Apple TV and Apple TV Lite | A Mac with Xcode, the matching SDKs and XcodeGen |
| Android | Full with mpv and Play with Media3, each covering phones, tablets and TV | A Mac with JDK 21, the matching Android SDK and NDK, and the pinned Gradle and QuickJS archives |

Both build tools use Python 3.11 or later and a macOS sandbox. Prepare the platform dependencies listed in your invitation before starting. The kit supplies the engine libraries. You also need the matching public app checkout and its player dependencies.

## From invitation to local build

1. Read the [engine binary licence](https://github.com/VortXTV/VortX/blob/v0.5.8-beta.2/ENGINE-BINARY-LICENSE.md). Keep the archive, its licence and third-party notices in a private directory outside the repository.
2. Check out the **app revision** in your invitation. The tools take a separate **engine revision** as `--revision`. Check the archive and compatibility record against the SHA-256 values supplied separately by a maintainer. Stop if a value differs.
3. Follow the unpacking instructions in the invitation. Run the [kit verifier](https://github.com/VortXTV/VortX/blob/v0.5.8-beta.2/scripts/verify-local-engine-kit.py) and the [Apple](https://github.com/VortXTV/VortX/blob/v0.5.8-beta.2/scripts/check-local-apple-engine-link.py) or [Android](https://github.com/VortXTV/VortX/blob/v0.5.8-beta.2/scripts/link-local-android-engine.py) link check. These confirm that your tools can use the engine.
4. Use a fresh private build directory for the full Debug build. The commands below list the required inputs. Your invitation explains where to find each one.

```sh
python3 -IB scripts/build-local-apple-app.py --help
python3 -IB scripts/build-local-android-app.py --help
```

Use the scripts from your invited revision. The links above show the [Build 306 public source](https://github.com/VortXTV/VortX/tree/v0.5.8-beta.2) for reference.

The local tools keep release signing off. The Apple linker can add an ad hoc signature. Android APKs use a separate application ID and need local signing before installation. A successful build checks that the app links to the matching engine. Test the behaviour you changed separately, and say which devices you used.

## Share your change

Open a pull request with the source changes, steps to reproduce the problem and a short summary of the tests you ran. If a check fails, share the step and a redacted error. Keep the kit, local apps, build directories, compatibility records and private logs off GitHub and shared build systems.

If you change app revisions or a library no longer matches, ask for the corresponding kit. See [build and source boundaries](BUILDING.md) for the rest of the app setup.

# Install and update VortX

[Apple TV](https://vortx.tv/docs/apple-tv) · [iPhone and iPad](https://vortx.tv/docs/iphone-ipad) · [Mac](https://vortx.tv/docs/mac) · [Android](https://vortx.tv/docs/android) · [Web](https://vortx.tv/docs/web) · [Discord](https://discord.gg/p4cyzFYfNm)

Download only from the [official VortX releases](https://github.com/VortXTV/VortX/releases). For a particular beta, open its named release page and use the assets on that page. A website link, update feed or download redirect can follow a different channel.

## Pick the right package

| Device | Download | Requirements |
| --- | --- | --- |
| iPhone / iPad | `VortX-iOS-<tag>-ci.ipa` | iOS / iPadOS 16+, compatible sideload signing |
| Apple TV, VortX | `VortX-tvOS-<tag>-ci.ipa` | tvOS 18+, compatible sideload signing |
| Apple TV, VortX Lite | `VortX-tvOS-lite-<tag>-ci.ipa` | tvOS 18+, direct links and debrid sources only, no Top Shelf |
| Mac | `VortX-macOS-<tag>-ci.dmg` | Apple silicon, macOS 14+ |
| Android, mpv build | the APK ending in `-mpv-universal.apk` | Android 8.0+, mpv and Media3 players |
| Android, Media3 build | the APK ending in `-play-media3-universal.apk` | Android 8.0+, Media3 player only |

Names describe the current package layout; older releases can use different names. Both Android APKs include phone/tablet and Android TV interfaces. An `.aab` is for a distribution workflow, not direct installation. See [Release artifacts](RELEASE-ARTIFACTS.md).

## iPhone, iPad and Apple TV

The release IPAs are unsigned and require compatible sideloading/signing. Choose a tool that supports your device and follow its current instructions. Common routes include [Sideloadly](https://sideloadly.io/), [AltStore](https://altstore.io/), [SideStore](https://sidestore.io/) and signing services such as [Signulous](https://www.signulous.com/). They are independent services, not VortX support channels; device support, renewal requirements and terms vary.

1. Download the iOS IPA for an iPhone/iPad, or the appropriate tvOS IPA for Apple TV.
2. Sign and install it using your chosen compatible tool. Follow that tool's device-pairing and trust instructions.
3. Open VortX and sign into your VortX account, or use the available local setup.

VortX on Apple TV includes the built-in streaming server and Top Shelf. VortX Lite always uses Direct Links Only and has neither. They are separate apps, so installing one does not update or replace the other.

Re-signing can change access to Keychain/app-group data and extensions. Keep the same app variant and signing identity for updates where possible. No signing method guarantees that every credential or device-local setting will survive an identity change. Export a backup first if the current app can open, and do not uninstall simply to update.

### Top Shelf on Apple TV

Dynamic Top Shelf comes inside the **Full tvOS IPA**. There is no separate extension download.

1. Install Full with a tvOS signer that keeps the embedded extension. Use the same signing identity when updating.
2. Move VortX to the first row on the Apple TV Home Screen. Open an eligible profile with an unfinished title in Continue Watching.
3. In Settings, open **Appearance & Navigation**, choose **Show** for **Continue Watching on the TV Home screen** and select **Refresh TV Home screen**. Return Home and highlight VortX.

If you see only the logo, check the status beside the refresh control. The signer needs to sign both the app and its extension and give them access to the same App Group. A list of selected entitlements for the main app alone cannot confirm that. If you need help, share the tvOS version, app build and signing tool in [Discord](https://discord.gg/p4cyzFYfNm). Keep signing files, profiles, account details and raw logs private.

## Mac

1. Open the official `.dmg` and drag **VortX** into **Applications**.
2. Run the copy in Applications, not the app inside the mounted disk image.
3. If macOS blocks this official download, use **System Settings > Privacy & Security > Open Anyway** when offered, or remove its quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/VortX.app
```

Run that command only for the official VortX app you intentionally downloaded. It removes a download quarantine flag; it does not notarize the app, repair its signature or prove it safe. Current Mac packages are ad-hoc signed, not Developer ID notarized. Do not disable system-wide security protections.

Replace the app in Applications when updating. A changed ad-hoc signature can cause macOS to ask permission to access saved VortX Keychain items. Approve only a prompt you expect that names VortX. Repeated prompts or denied access should be reported with the version/build; **do not delete Keychain items as a troubleshooting shortcut**.

## Android phone, tablet and TV

1. Download the build you want. The mpv build includes the mpv player as well as Media3; the Media3 build uses only Android's Media3 player.
2. Open the APK and allow installation from that browser/file manager if Android asks.
3. Open VortX. Both builds contain the phone and TV interfaces.

To update, install the newer APK of the same build over the existing app. If Android rejects the update, record the exact message rather than uninstalling and losing local data. `dl.vortx.tv` is a shortcut and can point to an older release, so check the version on the release page before you install.

## After installation

- Check the version/build in Settings and compare it with the release page.
- A local save is not the same as completed account sync. Check **VortX account & sync** if data does not appear on another device.
- Optional **Integrations > Stremio** is separate from the VortX sign-in.
- If profiles cannot open, export diagnostics from the sign-in/profile recovery screen where available. See [Help and diagnostics](SUPPORT.md) before resetting or reinstalling anything.

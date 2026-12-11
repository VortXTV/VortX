# Third-party notices

VortX builds on the components below. Each is owned by its respective authors and used under its own license. VortX claims no ownership of any of them.

## In current releases

- **Rust crates in the VortX engine** (each under its own license: mostly MIT and Apache-2.0, plus BSD, ISC, Zlib, Unicode, CDLA-Permissive-2.0 and MPL-2.0). The VortX engine in the Apple and Android apps, the Mac streaming daemon included, is proprietary, is not under the GPL and is not part of this repository. It is built with third-party Rust crates; the engine's own crates are not listed. `scripts/generate-engine-notices.py` writes the full list, with every license text, into `ENGINE-THIRD-PARTY-NOTICES.txt` from the dependency graphs the engine is built from. **option-ext** (Simon Ochsenreither) is the MPL-2.0 crate among them: that file names the exact release and its crates.io source, currently https://crates.io/crates/option-ext/0.2.0, and the upstream repository is https://github.com/soc/option-ext
- **MPVKit / mpv / libplacebo / FFmpeg**. The MPVKit-GPL build is used, under the GPL, which is why the application code is under the license in [LICENSE](LICENSE). VortX no longer consumes MPVKit's published binaries: it builds them from pinned upstream sources so Dolby Vision Profile 7 enhancement-layer playback works, which needs a newer mpv and libplacebo than those binaries carry. The exact pins (mpv `8c67647b5005` from master, libplacebo `275f7dea2792` at v7.387.0, FFmpeg `946fcce07b6d` at n9.0.2), the build changes, and the script that reproduces the whole thing are in `scripts/build-mpvkit-dvfel.sh` and `scripts/mpvkit-dvfel.patch`. mpv is GPL-2.0-or-later (built with `-Dgpl=true`), libplacebo is LGPL-2.1-or-later, FFmpeg is GPL-3.0-or-later as configured here. https://github.com/mpvkit/MPVKit, https://github.com/mpv-player/mpv, https://code.videolan.org/videolan/libplacebo
- **AetherEngine** (Vincent Herbst, LGPL-3.0 with an App Store / DRM exception). The optional AetherEngine player on Apple TV (tvOS 18), iPhone and iPad (iOS 18) and Mac (macOS 15), a player choice under Settings > Playback > Player engine. It is pinned to 7.53.0 and linked only into its own framework (VortXAetherKit), apart from the libmpv player. Its dependencies ship with it: **FFmpegBuild** (dynamic `AetherLib*` frameworks: FFmpeg under LGPL-2.1-or-later, configured without GPL parts; libzvbi under LGPL-2.0-or-later with its `ure.c` under MIT; dav1d under BSD-2-Clause; zimg under WTFPL; the license texts are in that repository's `LICENSES` folder), **LibDovi** (MIT), and **SMBClient** (Kishikawa Katsumi, MIT). https://github.com/superuser404notfound/AetherEngine, https://github.com/superuser404notfound/FFmpegBuild, https://github.com/superuser404notfound/LibDovi, https://github.com/kishikawakatsumi/SMBClient
- **Google Cast SDK** (Google, under Google's Cast SDK terms). Google Cast on iPhone and iPad (`google-cast-ios-sdk` 4.8.6) and on Android (`play-services-cast-framework`). https://developers.google.com/cast
- **GTMSessionFetcher** (Google, Apache-2.0). The Google Cast SDK package brings it into the iPhone and iPad app (3.x, the exact release resolved when the app is built). The `google-cast-ios-sdk` Swift package manifest is also Apache-2.0; the Cast SDK binaries themselves stay under Google's Cast SDK terms. The Apache-2.0 text and a README with these details are bundled in the app under `licenses/google-cast/`. https://github.com/google/gtm-session-fetcher, https://github.com/googlecast/google-cast-ios-sdk
- **AndroidX and Jetpack libraries** (Google, Apache-2.0), including **Media3** for the Media3 player, Jetpack Compose, Compose for TV and WorkManager. https://developer.android.com/jetpack/androidx
- **Coil** (Apache-2.0). Image loading for the Android app's poster/backdrop art (`io.coil-kt.coil3`). https://github.com/coil-kt/coil
- **OkHttp** (Square, Apache-2.0), **Tink** (Google, Apache-2.0), **ZXing** (Apache-2.0) and **SMBJ** (Apache-2.0) in the Android app, for networking, encryption, QR codes and network shares. https://github.com/square/okhttp, https://github.com/tink-crypto/tink-java, https://github.com/zxing/zxing, https://github.com/hierynomus/smbj
- **Lora** (SIL Open Font License 1.1). The bundled serif typeface for the Android app's hero/screen-title
  type and wordmark (`android/app/src/main/res/font/`), standing in for the Apple apps' New York/Iowan Old
  Style serif, as the closest OFL match available for bundling. https://fonts.google.com/specimen/Lora,
  full license text: https://openfontlicense.org/
- **libmpv-android** (Jarne Demeulemeester, MIT). The Android libmpv JNI glue (`android/mpv-seam/`)
  is forked from this project at tag v1.0.0 and patched to carry `mpv_event_end_file` reason/error
  to Kotlin; the fork's provenance and exact deltas are documented in
  `android/mpv-seam/README.md`, and its MIT license text ships as `android/mpv-seam/LICENSE`. The
  heavy mpv/ffmpeg binaries the glue drives still come from the `dev.jdtech.mpv:libmpv` artifact
  built from that same project's buildscripts (GPL, in the mpv build only). The vendored
  `android/mpv-seam/src/main/cpp/include/mpv/*.h` client-API headers come from mpv v0.41.0 (ISC).
  https://github.com/jarnedemeulemeester/libmpv-android
- **hls.js** (Apache-2.0) and **node-qrcode** (MIT) in the web app, for HLS playback and QR codes. https://github.com/video-dev/hls.js, https://github.com/soldair/node-qrcode

## Used by earlier releases

These were part of earlier VortX releases and are not included in current packages. Older releases that are still available for download contain them.

- **stremio-core** (Stremio, MIT). The Rust engine earlier Apple releases ran on. https://github.com/Stremio/stremio-core
- **stremio-web** (Stremio, open-source, see its repository for the license). The web interface early iPhone and iPad releases hosted. https://github.com/Stremio/stremio-web
- **server.js**, Stremio's streaming server (Stremio, proprietary). Stremio distributes it for free inside their own apps. Earlier releases bundled it unmodified, and VortX claims no rights to it. https://www.stremio.com/
- **nodejs-mobile** (MIT, plus the Node.js license). The embedded runtime that hosted that streaming server. https://github.com/nodejs-mobile/nodejs-mobile

If you are a rights holder and want something changed or removed, open an issue and it will be handled promptly.

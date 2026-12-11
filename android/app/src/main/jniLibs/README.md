# Engine library (`libvortx_ffi.so`)

This folder is where the Android build looks for the VortX engine library, one copy per ABI
(`arm64-v8a/`, `armeabi-v7a/` and `x86_64/`). `src/main/jniLibs` is the default Android Gradle
source set for native libraries, so any `libvortx_ffi.so` placed here is packaged into the APK.

The `.so` files are never committed (see `android/.gitignore`). Only this README is tracked.

## What uses it

One library serves the Kotlin bridges in `com.vortx.android.engine`:

- `VortxCore`: the engine's state, add-on resource loading and viewing history functions.
- `VortxServer`: the streaming server that runs inside the app and plays torrent sources that
  have not been resolved by a debrid service.

Both bridges load the library lazily and report it as unavailable instead of crashing when it is
missing. Features that need the engine do not work in a build without it.

## Building it

The engine source is not part of this public repository. A public clone can build and run the
Android interface, but it cannot produce the engine library or a complete shipping APK.

If you have an engine checkout, point Gradle at it and every assemble builds and packages the
library (task `cargoNdkBuildVortxFfi` in `android/app/build.gradle.kts`):

```sh
export VORTX_ENGINE_CORE_DIR=<path-to-engine-checkout>   # or -Pvortx.engine.coreDir=<path>
./gradlew :app:assembleDebug   # debug APKs of both the mpv and Media3 builds
```

This needs `cargo`, `cargo-ndk`, the Rust Android targets and the NDK version set by `ndkVersion` in
`android/app/build.gradle.kts`. The task builds with `--features jni,server,resource-host` for
API level 26 and every ABI in the root project's `vortxAndroidAbis` list.

When neither the variable nor the property is set, or `cargo` is not on `PATH`, the task prints a
warning and skips the build, and the APK packages whatever is already in this folder. Set
`VORTX_REQUIRE_ENGINE=1` (or `-Pvortx.requireEngine=true`) to make a missing engine fail the build
instead. Release builds do this.

To check that the streaming server functions made it into a build:

```sh
llvm-nm -D --defined-only arm64-v8a/libvortx_ffi.so | grep VortxServer
```

The output should list `nativeStart`, `nativePort`, `nativeBaseUrl` and `nativeStop`.

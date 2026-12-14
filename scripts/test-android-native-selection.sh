#!/usr/bin/env bash
set -euo pipefail

# Configure the real Android model and Cargo task with synthetic selection inputs. No native
# compilation or app assembly runs. The engine/resource host are mandatory; retired false/blank
# selections and malformed inputs must fail, while properties still take precedence over env.
if (($#)) && [[ "${1:-}" != --recipe || "${2:-}" != 1 || $# != 2 ]]; then
    printf 'Usage: bash scripts/test-android-native-selection.sh [--recipe 1]\n' >&2
    exit 2
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$repo_root/android/app/build"
test_dir="$(mktemp -d "$repo_root/android/app/build/native-selection.XXXXXX")"
cd "$repo_root/android"
gradle_args=(--no-daemon --max-workers=1 -Dorg.gradle.jvmargs=-Xmx1g
    --init-script "$repo_root/scripts/fixtures/android-native-selection.gradle"
    :app:verifyNativeSelectionFixture)
cases=0
fixture_env=(env -u VORTX_NATIVE_ENGINE -u VORTX_NATIVE_RESOURCE_HOST)

selection() {
    local engine_env="$1" host_env="$2"
    shift 2
    local environment=("${fixture_env[@]}")
    [[ "$engine_env" == absent ]] || environment+=("VORTX_NATIVE_ENGINE=$engine_env")
    [[ "$host_env" == absent ]] || environment+=("VORTX_NATIVE_RESOURCE_HOST=$host_env")
    "${environment[@]}" ./gradlew "${gradle_args[@]}" "$@"
}

accept() {
    local label="$1"
    shift
    if ! selection "$@" > "$test_dir/$label.log" 2>&1; then
        tail -50 "$test_dir/$label.log"
        exit 1
    fi
    printf '%s: ' "$label"
    grep -F 'native-selection: native-only, features=' "$test_dir/$label.log"
    cases=$((cases + 1))
}

reject() {
    local label="$1" diagnostic="$2"
    shift 2
    if selection "$@" > "$test_dir/$label.log" 2>&1; then
        printf 'FAIL: invalid configuration was accepted: %s\n' "$label" >&2
        exit 1
    fi
    grep -F "$diagnostic" "$test_dir/$label.log" >/dev/null
    printf 'rejected: %s\n' "$label"
    cases=$((cases + 1))
}

# ORG_GRADLE_PROJECT_ values are properties; do not let the caller silently change a fixture.
for key in ORG_GRADLE_PROJECT_vortx.nativeEngine ORG_GRADLE_PROJECT_vortx.nativeResourceHost ORG_GRADLE_PROJECT_vortx.engine.recipe; do
    if printenv "$key" >/dev/null; then
        printf 'Unset injected Gradle property %s before this fixture.\n' "$key" >&2
        exit 1
    fi
done

if (($#)); then
    # Recipe 1 is an explicit, configuration-only fixture. The existing release check uses no arguments.
    source "$repo_root/scripts/native-engine-recipe.sh"
    test_dir="$(cd "$test_dir" && pwd -P)"
    fake_engine_dir="$test_dir/engine"
    fake_home="$test_dir/home"
    mkdir -p "$fake_engine_dir/crates/ffi" "$fake_home/.cargo" "$fake_home/.rustup" \
        "$test_dir/cargo" "$test_dir/rustup" "$test_dir/with space"
    touch "$fake_engine_dir/Cargo.toml" "$fake_engine_dir/Cargo.lock" "$fake_engine_dir/crates/ffi/Cargo.toml"
    ln -s "$test_dir/cargo" "$test_dir/cargo-link"
    gradle_args=(--offline --no-daemon --max-workers=1 --no-configuration-cache --dry-run -Dorg.gradle.jvmargs=-Xmx1g
        --init-script "$repo_root/scripts/fixtures/android-native-selection.gradle" :app:cargoNdkBuildVortxFfi)
    clean=(env -u VORTX_NATIVE_ENGINE -u VORTX_NATIVE_RESOURCE_HOST -u CARGO_HOME -u RUSTUP_HOME
        -u RUSTFLAGS -u CARGO_ENCODED_RUSTFLAGS -u VORTX_ENGINE_CORE_DIR -u VORTX_ENGINE_DIR
        -u CARGO_BUILD_RUSTFLAGS -u RUSTC_WRAPPER -u RUSTC_WORKSPACE_WRAPPER
        -u ORG_GRADLE_PROJECT_vortx.engine.coreDir -u VORTX_KEYSTORE_PATH -u VORTX_KEYSTORE_PASSWORD
        -u VORTX_KEY_ALIAS -u VORTX_KEY_PASSWORD -u TRAKT_CLIENT_ID -u TRAKT_CLIENT_SECRET
        -u SIMKL_CLIENT_ID -u SIMKL_CLIENT_SECRET
        "HOME=$fake_home" "GRADLE_USER_HOME=${GRADLE_USER_HOME:-$HOME/.gradle}" FIXTURE_PRIVATE_SENTINEL=synthetic)
    explicit=("VORTX_ENGINE_CORE_DIR=$fake_engine_dir" "CARGO_HOME=$test_dir/cargo" "RUSTUP_HOME=$test_dir/rustup")
    expected="$(CARGO_HOME="$test_dir/cargo" RUSTUP_HOME="$test_dir/rustup" vortx_engine_rustflags "$fake_engine_dir")"
    fixture_env=("${clean[@]}" "${explicit[@]}" "FIXTURE_EXPECTED_RUSTFLAGS=$expected")
    # Exercise the production file selector on synthetic pairs in the same offline Gradle invocation.
    output_fixture="$test_dir/recipe-output.init.gradle.kts"
    {
        printf '%s\n' 'import java.nio.file.Files' 'import java.nio.file.LinkOption'
        sed -n '/^fun stageContributorJni(/,/^}/p' app/build.gradle.kts
        cat "$repo_root/scripts/fixtures/android-contributor-output.gradle.kts"
    } > "$output_fixture"
    accept contributor-recipe absent absent -Pvortx.engine.recipe=1 --init-script "$output_fixture"
    grep -F 'native-selection: isolated cargo output checks passed' "$test_dir/contributor-recipe.log"
    reject invalid-recipe 'vortx.engine.recipe must be 0 or 1' absent absent -Pvortx.engine.recipe=2
    reject recipe-with-app 'Recipe 1 requires only :app:cargoNdkBuildVortxFfi' absent absent -Pvortx.engine.recipe=1 :app:assembleFullDebug
    fixture_env=("${clean[@]}" "VORTX_ENGINE_CORE_DIR=$fake_engine_dir"
        "FIXTURE_EXPECTED_RUSTFLAGS=$(unset CARGO_HOME RUSTUP_HOME; HOME="$fake_home" vortx_engine_rustflags "$fake_engine_dir")")
    accept contributor-home-fallback absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}" "${explicit[@]}" RUSTFLAGS=-Cdebuginfo=0 FIXTURE_EXPECTED_RUSTFLAGS=-Cdebuginfo=0)
    accept ordinary-default absent absent
    accept ordinary-zero absent absent -Pvortx.engine.recipe=0
    reject inherited-rustflags 'Recipe 1 requires unset Rust flags' absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}" "${explicit[@]}" CARGO_ENCODED_RUSTFLAGS=)
    reject inherited-encoded 'Recipe 1 requires unset Rust flags' absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}")
    reject absent-source 'Recipe 1 requires an explicit engine directory' absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}" "VORTX_ENGINE_CORE_DIR=$test_dir/engine/crates/ffi")
    reject incomplete-source 'Recipe 1 requires the locked engine workspace' absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}" "VORTX_ENGINE_CORE_DIR=$fake_engine_dir/")
    reject noncanonical-source 'Recipe 1 requires distinct canonical directories' absent absent -Pvortx.engine.recipe=1
    fixture_env=("${clean[@]}" "VORTX_ENGINE_CORE_DIR=$fake_engine_dir" CARGO_HOME=/)
    reject root-home 'Recipe 1 requires distinct canonical directories' absent absent -Pvortx.engine.recipe=1
    for bad in 'with space' cargo-link rustup; do
        fixture_env=("${clean[@]}" "VORTX_ENGINE_CORE_DIR=$fake_engine_dir" "CARGO_HOME=$test_dir/$bad" "RUSTUP_HOME=$test_dir/rustup")
        reject "invalid-home-${bad// /-}" 'Recipe 1 requires distinct canonical directories' absent absent -Pvortx.engine.recipe=1
    done
    printf 'All %s Android recipe checks passed. Receipts: %s\n' "$cases" "$test_dir"
    exit 0
fi

accept default absent absent
accept environment-on true 1
accept engine-property-over-environment false absent -Pvortx.nativeEngine=true
accept host-property-over-environment absent false -Pvortx.nativeResourceHost=true
accept paired-properties absent absent -Pvortx.nativeEngine=1 -Pvortx.nativeResourceHost=1
reject environment-engine-off 'selected the removed legacy engine build' false absent
reject environment-host-off 'selected the removed legacy engine build' absent false
reject property-engine-off 'selected the removed legacy engine build' true absent -Pvortx.nativeEngine=false
reject property-host-off 'selected the removed legacy engine build' absent true -Pvortx.nativeResourceHost=0
reject blank-engine-property 'selected the removed legacy engine build' true absent -Pvortx.nativeEngine=
reject blank-host-property 'selected the removed legacy engine build' absent true -Pvortx.nativeResourceHost=
reject paired-comparison 'selected the removed legacy engine build' absent absent -Pvortx.nativeEngine=0 -Pvortx.nativeResourceHost=0
reject malformed-engine-property 'must be true/false or 1/0' absent absent -Pvortx.nativeEngine=invalid
reject malformed-host-property 'must be true/false or 1/0' absent absent -Pvortx.nativeResourceHost=invalid
reject malformed-engine-environment 'must be true/false or 1/0' invalid absent
reject malformed-host-environment 'must be true/false or 1/0' absent invalid
printf 'All %s real Gradle native-only selection fixtures passed. Receipts: %s\n' "$cases" "$test_dir"

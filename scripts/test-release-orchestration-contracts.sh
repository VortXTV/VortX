#!/usr/bin/env bash
set -euo pipefail

# REL-02 + REL-03 executable contracts for the release orchestration surface. Run anywhere with
# bash + git; greps are anchored to the exact invariants the audit requires, so a regression in
# artifact naming, event/ref binding, secretless PR validation, or the no-debug-fallback posture
# fails here instead of surfacing during a real release.

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly RELEASE_WF="$REPO_ROOT/.github/workflows/android-release.yml"
readonly VALIDATION_WF="$REPO_ROOT/.github/workflows/release-packaging-validation.yml"
readonly ANDROID_CI_WF="$REPO_ROOT/.github/workflows/android.yml"
readonly CODEQL_WF="$REPO_ROOT/.github/workflows/codeql.yml"
readonly APPLE_RELEASE_WF="$REPO_ROOT/.github/workflows/release-tvos.yml"
readonly RECOVERY_WF="$REPO_ROOT/.github/workflows/recover-release-feed.yml"
readonly ANDROID_AUGMENT_WF="$REPO_ROOT/.github/workflows/augment-android-release-feed.yml"
readonly ROOT_GRADLE_BUILD="$REPO_ROOT/android/build.gradle.kts"
readonly GRADLE_BUILD="$REPO_ROOT/android/app/build.gradle.kts"
readonly MPV_SEAM_BUILD="$REPO_ROOT/android/mpv-seam/build.gradle.kts"
readonly ARTIFACTS_DOC="$REPO_ROOT/docs/RELEASE-ARTIFACTS.md"
readonly VERSION_CHECK="$REPO_ROOT/scripts/verify-android-release-version.sh"
readonly CHANGELOG="$REPO_ROOT/CHANGELOG.md"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

ok() {
    printf 'ok: %s\n' "$1"
}

require_grep() {
    local description="$1" pattern="$2" file="$3"
    grep -Eq -- "$pattern" "$file" || fail "$description"
    ok "$description"
}

require_absent() {
    local description="$1" pattern="$2" shift_file="$3"
    if grep -Eq "$pattern" "$shift_file"; then
        fail "$description"
    fi
    ok "$description"
}

# Extract the YAML `on:` trigger block (from the `on:` line up to the next top-level key) so
# trigger assertions cannot be fooled by prose mentions inside comments.
trigger_block() {
    awk '/^on:/{flag=1} flag && /^[a-zA-Z_-]+:/ && !/^on:/{exit} flag{print}' "$1"
}

[[ -f "$RELEASE_WF" ]] || fail "release workflow missing: $RELEASE_WF"
[[ -f "$VALIDATION_WF" ]] || fail "secretless validation workflow missing: $VALIDATION_WF"

# The app has one engine. Keep native source-pinning checks below, and ensure no protected
# platform lane can restore the removed legacy checkout.
for wf in "$APPLE_RELEASE_WF" "$ANDROID_CI_WF" "$RELEASE_WF"; do
    require_absent "$(basename "$wf") never checks out the removed engine" \
        'repository: VortXTV/stremiox-core|STREMIOX_CORE_DIR|path: core$' "$wf"
done
candidate_signing_step="$(awk '/name: Verify signed release artifacts against the pinned production signer/{active=1; next}
    active && /^[[:space:]]+- name:/{exit} active{print}' "$ANDROID_CI_WF")"
require_grep "signed candidate APK and AAB both verify complete engine ABIs" \
    'verify-native-android-artifacts\.sh .*--native-only|--native-only --staged-dir android/app/src/main/jniLibs' \
    <(printf '%s\n' "$candidate_signing_step")
native_pin="$(awk '/^      NORMAL_NATIVE_REVISION:/{print $2}' "$APPLE_RELEASE_WF")"
[[ "$native_pin" = a3664c3cbea4d76655b3a3524178fcad5f6e7cdb ]] || fail "Apple normal native pin differs from the reviewed revision"
apple_native_ref="$(awk '/repository: VortXTV\/vortx-core/{active=1; next}
    active && /^[[:space:]]+ref:/{sub(/^[[:space:]]+ref: /, ""); print; exit}' "$APPLE_RELEASE_WF")"
[[ "$apple_native_ref" = '${{ steps.native_source.outputs.revision }}' ]] || fail "Apple checkout must consume the authenticated source selection"
for wf in "$ANDROID_CI_WF" "$RELEASE_WF"; do
    pin="$(awk '/repository: VortXTV\/vortx-core/{active=1; next}
        active && /^[[:space:]]+ref:/{print $2; exit}' "$wf")"
    [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || fail "$(basename "$wf") native engine pin must be immutable"
    [[ "$native_pin" = "$pin" ]] || fail "normal Apple/Android native engine pins differ"
done
ok "normal Apple and both Android lanes use one exact native engine revision; historical Apple recovery is separately authenticated"
/bin/bash "$REPO_ROOT/scripts/test-android-native-release-contracts.sh"

# A directly invoked gate must survive Git checkout as executable; otherwise CI fails before its
# artifact checks run. Inspect the actual workflow commands and tracked modes, not a prose list.
direct_helpers=0
while IFS= read -r helper; do
    [[ "$helper" =~ ^\./scripts/[A-Za-z0-9._-]+\.sh$ ]] || fail "unsafe direct Apple helper path: $helper"
    relative="${helper#./}"
    mode="$(git -C "$REPO_ROOT" ls-files -s -- "$relative" | awk '{print $1}')"
    [[ "$mode" == 100755 && -x "$REPO_ROOT/$relative" ]] \
        || fail "Apple directly executes a non-executable tracked helper: $relative (mode $mode)"
    direct_helpers=$((direct_helpers + 1))
done < <(awk '/^[[:space:]]*(run: )?\.\/scripts\// {
    for (i=1; i<=NF; i++) if ($i ~ /^\.\/scripts\/.*\.sh$/) print $i
}' "$APPLE_RELEASE_WF" | sort -u)
[[ "$direct_helpers" -gt 0 ]] || fail "Apple direct-helper contract inspected no commands"
ok "all actual direct Apple build and artifact-gate helpers have executable Git modes"

# Execute only the real MPV selection prefix, stopping before its first network/download command.
# This proves the reviewed default works with empty push/dispatch inputs, overrides are atomic,
# and the retired digest remains rejected independently of the new EXPECTED digest.
readonly REVIEWED_MPV_SHA='f4e4fcc25a61997ee4e74a7ad155d46192f4d86d7953ce1a352da796b8765672'
readonly REVIEWED_MPV_URL='https://github.com/VortXTV/VortX/releases/download/vendor-mpvkit-dvfel-ffmpeg9-20261021/mpvkit-dvfel-ffmpeg-9.0.2-candidate.zip'
readonly LEGACY_MPV_SHA='6b22848743a9744dc4d61edadf6ae82eac583ea6802e2d154f4a6fbc9aa03fc1'
mpv_selection="$(awk '
    /name: Fetch the MPVKit-DVFEL artifacts \(pinned, sha256-verified\)/ { step=1; next }
    step && /^        run: \|$/ { script=1; next }
    script && /curl -sfL/ { exit }
    script { sub(/^          /, ""); print }
' "$APPLE_RELEASE_WF")"
[[ "$mpv_selection" == *'LEGACY_MPVKIT_SHA256='* && "$mpv_selection" == *'EXPECTED='* ]] \
    || fail "MPV selection prefix is missing"
mpv_selected_pair() {
    REVIEWED_MPVKIT_URL="$1" REVIEWED_MPVKIT_SHA256="$2" \
        bash -c "$mpv_selection"$'\n''printf "%s\\n%s\\n" "$URL" "$EXPECTED"'
}
expected_mpv_pair="$REVIEWED_MPV_URL"$'\n'"$REVIEWED_MPV_SHA"
[[ "$(mpv_selected_pair '' '')" = "$expected_mpv_pair" ]] \
    || fail "empty MPV inputs do not select the pinned fresh package"
[[ "$(mpv_selected_pair "$REVIEWED_MPV_URL" "$REVIEWED_MPV_SHA")" = "$expected_mpv_pair" ]] \
    || fail "valid explicit fresh MPV pair was rejected"
for invalid in url-only sha-only bad-sha foreign-url old-sha; do
    case "$invalid" in
        url-only) override_url="$REVIEWED_MPV_URL"; override_sha='' ;;
        sha-only) override_url=''; override_sha="$REVIEWED_MPV_SHA" ;;
        bad-sha) override_url="$REVIEWED_MPV_URL"; override_sha='latest' ;;
        foreign-url) override_url='https://example.com/player.zip'; override_sha="$REVIEWED_MPV_SHA" ;;
        old-sha) override_url="$REVIEWED_MPV_URL"; override_sha="$LEGACY_MPV_SHA" ;;
    esac
    if mpv_selected_pair "$override_url" "$override_sha" >/dev/null 2>&1; then
        fail "MPV selector accepted $invalid override"
    fi
done
require_grep "secretless Apple validation uses the same reviewed MPV digest" \
    "MPVKIT_ARTIFACTS_SHA256: \"$REVIEWED_MPV_SHA\"" "$VALIDATION_WF"
grep -Fq "$REVIEWED_MPV_URL" "$VALIDATION_WF" \
    || fail "secretless Apple validation uses a different MPV URL"
require_grep "secretless Apple validation retains actual player content verification" \
    'bash scripts/verify-mpvkit-dvfel-artifacts\.sh "\$DEST"' "$VALIDATION_WF"
ok "actual MPV selector accepts the reviewed fallback/pair and rejects partial, foreign and legacy inputs"

# Exercise the real native-only selector, removed-mode rejection, and generator shell using
# inert command boundaries. Production compile/link/package is covered by the native shell lane.
node --input-type=module - "$APPLE_RELEASE_WF" "$REPO_ROOT" <<'NODE'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {spawnSync} from 'node:child_process';
const [workflow, root] = process.argv.slice(2);
const source = readFileSync(workflow, 'utf8');
const input = source.match(/^      native_only:\n([\s\S]*?)(?=^      [a-z_]+:)/m)?.[1];
assert.ok(input, 'compatibility input must exist');
assert.match(input, /^        type: boolean$/m);
const defaultValue = input.match(/^        default: (true|false)$/m)?.[1];
assert.equal(defaultValue, 'true', 'dispatch must default to native-only');
const build = source.match(/^  build-tvos:\n([\s\S]*?)^  attach-release:/m)?.[1];
assert.ok(build, 'build job must remain distinct from the release-write job');
const expression = build.match(/^      VORTX_NATIVE_ONLY: \$\{\{ (.+) \}\}$/m)?.[1];
assert.ok(expression, 'build job must define its single compatibility selector');
assert.equal((build.split('    runs-on: xcode-27')[1].match(/inputs\.native_only/g) ?? []).length, 1,
  'build consumers must not route independently from absent push inputs');
const evaluate = new Function('github', 'inputs', 'return (' + expression + ');');
const step = (name) => {
  const block = build.split(/^      - /m).find(value => value.startsWith('name: ' + name + '\n'));
  assert.ok(block, name + ': required step missing');
  return block;
};
const run = (block) => {
  const script = block.split('        run: |\n')[1];
  assert.ok(script, 'fixture requires the actual step shell');
  return script.split('\n').filter(line => line.startsWith('          '))
    .map(line => line.slice(10)).join('\n');
};
assert.equal((build.match(/^          NATIVE_ONLY:/gm) ?? []).length, 0,
  'removed engine selector must not gate a native shell or package proof');
assert.doesNotMatch(step('Capture exact native SDK and player inputs before app compilation'), /^        if:/m);
assert.match(step('Verify exact native app selection and linked inputs'),
  /^        if: \(matrix\.apple_job == 'build-tvos' \|\| matrix\.apple_job == 'ios-device' \|\| matrix\.apple_job == 'macos-device'\)$/m, 'must always verify on the runner that built the devices');
for (const name of ['Generate the Xcode project', 'Smoke-test tvOS launch in a simulator (fail closed)',
  'Gate iOS-simulator link + dSYM (fail closed)', 'Package Full tvOS test IPA', 'Package the IPAs']) {
  assert(!/\$NATIVE_ONLY|\$VORTX_NATIVE_ONLY/.test(run(step(name))),
    name + ': no compatibility-mode branch may bypass native processing');
}
assert(run(step('Capture exact native SDK and player inputs before app compilation'))
  .includes('verify-native-apple-package.py snapshot'));
assert(run(step('Verify exact native app selection and linked inputs'))
  .includes('verify-native-apple-package.py verify'));
for (const name of ['Package Full tvOS test IPA', 'Package the IPAs']) {
  assert(run(step(name)).includes('verify-native-apple-package.py verify-archive'),
    name + ': archive content proof must remain enabled');
}
const removedMode = step('Reject removed legacy comparison builds');
const removedCondition = removedMode.match(/^        if: (.+)$/m)?.[1];
assert.equal(removedCondition, "env.VORTX_NATIVE_ONLY != 'true'");
const rejectRequired = new Function('env', 'return (' + removedCondition + ');');
assert(build.indexOf('name: Reject removed legacy comparison builds') <
  build.indexOf('name: Preflight the engine token (fail closed)'),
  'removed modes must be rejected before any private-source fetch');
const generator = run(step('Generate the Xcode project'));
const commands = 'ruby() { printf "ruby:%s\\n" "$*"; }\nxcodegen() { printf "xcodegen:%s\\n" "$*"; }\n';
for (const [name, event, inputs, expected] of [
  ['push without inputs', 'push', {}, true],
  ['push ignores dispatch-only value', 'push', {native_only: false}, true],
  ['default dispatch', 'workflow_dispatch', {native_only: defaultValue === 'true'}, true],
  ['explicit native dispatch', 'workflow_dispatch', {native_only: true}, true],
  ['removed comparison dispatch', 'workflow_dispatch', {native_only: false}, false],
]) {
  const selected = evaluate({event_name: event}, inputs);
  assert.equal(selected, expected, name);
  const env = {VORTX_NATIVE_ONLY: String(selected)};
  assert.equal(rejectRequired(env), !expected, name + ': removed-mode guard');
  const script = (rejectRequired(env) ? run(removedMode) + '\n' : '') + commands + generator;
  const routed = spawnSync('bash', ['-euo', 'pipefail', '-c', script], {cwd: root, encoding: 'utf8',
    env: {...process.env, ...env, VORTX_ENGINE_SOURCE_REVISION: '0'.repeat(40)}});
  assert(!routed.error && routed.signal === null, name + ': fixture did not finish normally');
  if (expected) {
    assert.equal(routed.status, 0, name + ': ' + routed.stderr);
    assert.match(routed.stdout, /ruby:..\/scripts\/generate-native-apple-project\.rb --engine-revision 0{40} /);
    assert.match(routed.stdout, /xcodegen:generate --spec \.native-project\.yml\n/);
    assert(!/^xcodegen:generate$/m.test(routed.stdout), 'base-project fallback returned');
  } else {
    assert.notEqual(routed.status, 0, name + ': removed mode must fail');
    assert(!/^(ruby|xcodegen):/m.test(routed.stdout), 'removed mode reached project generation');
  }
}
NODE
ok "Apple native-only routing rejects removed dispatch modes before fetch and keeps every native proof enabled"

require_grep "Apple builds the native resource host" \
    'run: ./scripts/build-ffi-xcframework.sh --resource-host$' "$APPLE_RELEASE_WF"
native_abi_step="$(awk '/name: Verify complete native engine ABI/{active=1; next}
    active && /^[[:space:]]+- name:/{exit} active{print}' "$APPLE_RELEASE_WF")"
for native_abi_literal in \
    'EXPECTED_NATIVE_REVISION: ${{ steps.native_source.outputs.revision }}' \
    'a3664c3cbea4d76655b3a3524178fcad5f6e7cdb)' \
    './scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework protected-recovery ;;' \
    '4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac)' \
    '2ea2e0f27dd2e53b7b28228435ca35a70f92831f)' \
    './scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework owner-history ;;' \
    '0c201563c6aa54eeb0545b55ad01582c0c3bcae3)' \
    './scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework resource-host ;;' \
    '*) echo "::error::native ABI mode has no admitted source revision"; exit 1 ;;'; do
    grep -Fq -- "$native_abi_literal" <<< "$native_abi_step" || fail "Apple native ABI selection lost $native_abi_literal"
done
require_grep "Apple server slices require the protected control ABI" \
    'expected.*vortx_server_protected_v1' "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
for recovery_symbol in vortx_server_protected_capabilities_v1 vortx_server_recovery_control_v1 vortx_server_recover_file_v1; do
    require_grep "Full Apple slices require $recovery_symbol" \
        "expected.*$recovery_symbol" "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
done
for owner_history_symbol in vortx_owner_history_canonicalize_evidence_json \
    vortx_owner_history_session_open vortx_owner_history_session_fork \
    vortx_owner_history_session_json vortx_owner_history_session_free; do
    require_grep "Apple owner-history ABI requires $owner_history_symbol" "$owner_history_symbol" \
        "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
done
require_grep "Apple owner-history ABI keeps existing resource symbols" \
    'mode.*== state.*expected.*resource_symbols' "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
require_grep "Apple owner-history ABI is an explicit additional symbol gate" \
    'mode.*!= owner-history.*expected.*owner_history_symbols' "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
require_grep "Mac server is built from the same pinned private workspace" \
    'run: ./scripts/build-mac-server.sh$' "$APPLE_RELEASE_WF"
require_grep "Android engine always compiles the resource host" \
    'add\("jni,server,resource-host"\)' "$GRADLE_BUILD"
for wf in "$ANDROID_CI_WF" "$RELEASE_WF"; do
    require_grep "$(basename "$wf") requires a freshly built engine" \
        'VORTX_REQUIRE_ENGINE: "1"' "$wf"
    require_absent "$(basename "$wf") never selects a removed engine mode" \
        'vortx\.native(Engine|ResourceHost)=false|VORTX_NATIVE_(ENGINE|RESOURCE_HOST):' "$wf"
    require_grep "$(basename "$wf") invokes native-only staged/package verification" \
        '--native-only --staged-dir android/app/src/main/jniLibs' "$wf"
done
require_grep "native-only Android verifier invokes its source-selected extended ABI" \
    'verify-native-engine-abi\.sh.*android.*\$abi_mode' "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
for native_abi_literal in \
    'fcd724faaa237604e6309a83b09c471b0d847dc8) abi_mode=protected-recovery ;;' \
    'a3664c3cbea4d76655b3a3524178fcad5f6e7cdb) abi_mode=protected-recovery ;;' \
    '4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac) abi_mode=owner-history ;;' \
    '2ea2e0f27dd2e53b7b28228435ca35a70f92831f) abi_mode=owner-history ;;' \
    'd2ca37b89556c732da6edc1e5ca1f5908cf5d508) abi_mode=owner-history ;;' \
    '0c30f4782aee544a2b7e33169ad60d03630d4097) abi_mode=owner-history ;;' \
    'af29b22e4c45740a1f5b6cb415b81f8430f55b9f) abi_mode=resource-host ;;' \
    '*) echo "native-only ABI mode has no admitted source revision" >&2; exit 1 ;;'; do
    grep -Fq -- "$native_abi_literal" "$REPO_ROOT/scripts/verify-native-android-artifacts.sh" ||
        fail "Android native ABI selection lost $native_abi_literal"
done
for method in nativeOwnerHistoryCanonicalize nativeOwnerHistoryOpen nativeOwnerHistoryFork nativeOwnerHistoryRequest nativeOwnerHistoryClose; do
    require_grep "all-ABI owner-history gate requires $method" "$method" "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
done
require_grep "native-only verifier rejects legacy Stremio JNI packaging" \
    'native-only artifact still contains legacy libstremiox_core\.so' "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
require_grep "Android quality analysis uses the NDK-aware traced build" \
    'queries: \./\.github/codeql/java-quality\.qls' "$CODEQL_WF"
require_grep "Android quality suite retains GitHub's maintained selector" \
    'apply: code-quality-selectors\.yml' "$REPO_ROOT/.github/codeql/java-quality.qls"

# The traced Kotlin compile resolves every Gradle plugin and library before CodeQL extracts anything.
# With an empty Gradle home each run fetched all of them from Maven Central, and a refused or failed
# request there failed the java-kotlin analysis. The CodeQL lane therefore uses the same pinned
# setup-gradle as the other Android lanes, before tracing starts, so main saves the Gradle home and
# pull requests restore it. The traced compile skips the build cache so a restored home can never
# turn the compile CodeQL extracts from into a cache hit.
lane_gradle_pins="$(cat "$ANDROID_CI_WF" "$RELEASE_WF" "$VALIDATION_WF" | grep -v '^[[:space:]]*#' |
    grep -Eo 'gradle/actions/setup-gradle@[^[:space:]]+' | sort -u || true)"
first_line_matching() { grep -En -m1 -- "$1" | cut -d: -f1 || true; }
check_codeql_kotlin_gradle_cache() {
    local job setup_line init_line compile_line step_start setup_step cache_inputs pin compile
    job="$(awk '/^  analyze-java-kotlin:[[:space:]]*$/{active=1; print; next}
        active && /^  [A-Za-z0-9_-]+:/{exit} active && !/^[[:space:]]*#/{print}' "$1")"
    [[ -n "$job" ]] || fail "codeql.yml has no analyze-java-kotlin job"
    setup_line="$(first_line_matching 'uses: gradle/actions/setup-gradle@' <<<"$job")"
    init_line="$(first_line_matching 'uses: github/codeql-action/init@' <<<"$job")"
    compile_line="$(first_line_matching 'run: \./gradlew :app:compilePlayDebugKotlin ' <<<"$job")"
    [[ -n "$init_line" && -n "$compile_line" ]] \
        || fail "CodeQL Kotlin lane lost its CodeQL init or traced compile step"
    [[ -n "$setup_line" ]] || fail "CodeQL Kotlin lane must set up Gradle so its Gradle home is cached"
    [[ "$(grep -Ec 'uses: gradle/actions/setup-gradle@' <<<"$job")" = 1 ]] \
        || fail "CodeQL Kotlin lane must set up Gradle exactly once"
    (( setup_line < init_line && init_line < compile_line )) \
        || fail "CodeQL Kotlin lane must set up Gradle before tracing starts and trace the compile after it"
    ok "CodeQL Kotlin lane sets up Gradle once, before it traces the Kotlin compile"
    # Read the whole setup step from its own '- ' line, so inputs written before 'uses:' count too.
    step_start="$(awk -v at="$setup_line" 'NR <= at && /^      - /{start=NR} END{print start + 0}' <<<"$job")"
    (( step_start > 0 )) || fail "CodeQL Kotlin lane setup-gradle step has no step start"
    setup_step="$(awk -v start="$step_start" 'NR > start && /^      - /{exit} NR >= start{print}' <<<"$job")"
    require_absent "CodeQL Kotlin lane always runs its Gradle setup" \
        '^[[:space:]]+(- )?(if|continue-on-error)[[:space:]]*:' <(printf '%s\n' "$setup_step")
    # A cache switch may only be written as false and the provider may only name this action's own
    # caches, so neither a literal nor an expression can turn the Gradle home cache off.
    cache_inputs="$(grep -E 'cache-(disabled|read-only|write-only|provider)[[:space:]]*:' <<<"$setup_step" |
        grep -Ev "^[[:space:]]+cache-(disabled|read-only|write-only):[[:space:]]*[\"']?false[\"']?[[:space:]]*(#.*)?$" |
        grep -Ev "^[[:space:]]+cache-provider:[[:space:]]*[\"']?(enhanced|basic)[\"']?[[:space:]]*(#.*)?$" || true)"
    [[ -z "$cache_inputs" ]] || fail "CodeQL Kotlin lane keeps the setup-gradle Gradle home cache on"
    ok "CodeQL Kotlin lane keeps the setup-gradle Gradle home cache on"
    pin="$(grep -Eo 'gradle/actions/setup-gradle@[^[:space:]]+' <<<"$job" | sort -u || true)"
    [[ "$pin" =~ ^gradle/actions/setup-gradle@[0-9a-f]{40}$ ]] \
        || fail "CodeQL Kotlin lane must pin setup-gradle to one immutable commit"
    [[ "$pin" = "$lane_gradle_pins" ]] \
        || fail "CodeQL Kotlin lane must use the same setup-gradle pin as the Android lanes"
    ok "CodeQL Kotlin lane uses the Android lanes' pinned setup-gradle"
    compile="$(sed -n "${compile_line}p" <<<"$job")"
    require_grep "CodeQL traces the Play Kotlin compile with the native engine flags" \
        'run: \./gradlew :app:compilePlayDebugKotlin -Pvortx\.nativeEngine=true -Pvortx\.nativeResourceHost=true( |$)' \
        <(printf '%s\n' "$compile")
    require_grep "CodeQL traced Kotlin compile never reads the Gradle build cache" \
        '[[:space:]]--no-build-cache([[:space:]]|$)' <(printf '%s\n' "$compile")
    require_absent "CodeQL Kotlin lane never turns the Gradle build cache on" \
        '[[:space:]]--build-cache([[:space:]]|$)|org\.gradle\.caching' <(printf '%s\n' "$job")
}
check_codeql_kotlin_gradle_cache "$CODEQL_WF"

# Run the same check on edited copies of codeql.yml. Each way of skipping the Gradle setup, switching
# its Gradle home cache off, or letting the build cache stand in for a traced compile must stay
# rejected, each for its own reason, and the narrow 'cache-cleanup: never' fallback must stay allowed.
codeql_cache_edit() {
    local setup='      - name: Set up Gradle\n' uses='(        uses: gradle\/actions\/setup-gradle\@[^\n]*\n)'
    case "$1" in
        setup-removed) codeql_cache_reason='must set up Gradle so its Gradle home is cached'
            codeql_cache_expression="s/${setup}        uses: [^\n]*\n//" ;;
        setup-after-init) codeql_cache_reason='must set up Gradle before tracing starts'
            codeql_cache_expression="s/(${setup}        uses: [^\n]*\n\n)(.*?)(      - name: Compile Android Kotlin for CodeQL\n)/\$2\$1\$3/s" ;;
        setup-twice) codeql_cache_reason='must set up Gradle exactly once'
            codeql_cache_expression="s/(        uses: (gradle\/actions\/setup-gradle\@[0-9a-f]+)[^\n]*\n)(.*?)(      - name: Compile Android Kotlin for CodeQL\n)/\$1\$3      - name: Set up Gradle again\n        uses: \$2\n        with:\n          cache-disabled: true\n\n\$4/s" ;;
        setup-if-false) codeql_cache_reason='always runs its Gradle setup'
            codeql_cache_expression="s/(${setup})/\$1        if: false\n/" ;;
        setup-continue-on-error) codeql_cache_reason='always runs its Gradle setup'
            codeql_cache_expression="s/(${setup})/\$1        continue-on-error: true\n/" ;;
        cache-disabled-before-uses) codeql_cache_reason='keeps the setup-gradle Gradle home cache on'
            codeql_cache_expression="s/(${setup})/\$1        with:\n          cache-disabled: true\n/" ;;
        cache-disabled|cache-read-only|cache-write-only) codeql_cache_reason='keeps the setup-gradle Gradle home cache on'
            codeql_cache_expression="s/${uses}/\$1        with:\n          $1: true\n/" ;;
        cache-disabled-expression) codeql_cache_reason='keeps the setup-gradle Gradle home cache on'
            codeql_cache_expression="s/${uses}/\$1        with:\n          cache-disabled: \\\${{ true }}\n/" ;;
        cache-provider-external) codeql_cache_reason='keeps the setup-gradle Gradle home cache on'
            codeql_cache_expression="s/${uses}/\$1        with:\n          cache-provider: external\n/" ;;
        setup-tag-pin) codeql_cache_reason='must pin setup-gradle to one immutable commit'
            codeql_cache_expression='s/(setup-gradle\@)[0-9a-f]{40}/${1}v6.4.1/' ;;
        build-cache-read) codeql_cache_reason='traced Kotlin compile never reads the Gradle build cache'
            codeql_cache_expression='s/(run: \.\/gradlew :app:compilePlayDebugKotlin [^\n]*) --no-build-cache/$1/' ;;
        build-cache-on) codeql_cache_reason='never turns the Gradle build cache on'
            codeql_cache_expression='s/(:app:testPlayDebugUnitTest)/$1 --build-cache/' ;;
        build-cache-property) codeql_cache_reason='never turns the Gradle build cache on'
            codeql_cache_expression='s/(run: \.\/gradlew :app:compilePlayDebugKotlin [^\n]*--no-build-cache)/$1 -Dorg.gradle.caching=true/' ;;
        cleanup-never) codeql_cache_reason=''
            codeql_cache_expression="s/${uses}/\$1        with:\n          cache-disabled: false\n          cache-cleanup: never\n/" ;;
        *) fail "unknown codeql.yml edit $1" ;;
    esac
}
codeql_cache_fixtures="$(mktemp -d)"
trap 'rm -rf "$codeql_cache_fixtures"' EXIT
codeql_cache_misses=''
for codeql_cache_case in setup-removed setup-after-init setup-twice setup-if-false setup-continue-on-error \
    cache-disabled-before-uses cache-disabled cache-read-only cache-write-only cache-disabled-expression \
    cache-provider-external setup-tag-pin build-cache-read build-cache-on build-cache-property cleanup-never; do
    codeql_cache_edit "$codeql_cache_case"
    codeql_cache_fixture="$codeql_cache_fixtures/$codeql_cache_case.yml"
    perl -0pe "$codeql_cache_expression" "$CODEQL_WF" > "$codeql_cache_fixture"
    cmp -s "$CODEQL_WF" "$codeql_cache_fixture" && fail "codeql.yml edit $codeql_cache_case did not apply"
    if codeql_cache_verdict="$( (check_codeql_kotlin_gradle_cache "$codeql_cache_fixture") 2>&1 >/dev/null )"; then
        [[ -z "$codeql_cache_reason" ]] || codeql_cache_misses+=" $codeql_cache_case(accepted)"
    elif [[ -z "$codeql_cache_reason" || "$codeql_cache_verdict" != *"$codeql_cache_reason"* ]]; then
        codeql_cache_misses+=" $codeql_cache_case(${codeql_cache_verdict#FAIL: })"
    fi
done
rm -rf "$codeql_cache_fixtures"
trap - EXIT
[[ -z "$codeql_cache_misses" ]] || fail "CodeQL Kotlin Gradle cache check misjudged:$codeql_cache_misses"
ok "CodeQL Kotlin Gradle cache check rejects each skipped, disabled or cache-replaced setup for its own reason"

# setup-android's default includes the removed standalone 'tools' package. Validate the actual
# action block, not a matching comment elsewhere, in every SDK lane before any native build starts.
for wf in "$ANDROID_CI_WF" "$RELEASE_WF" "$VALIDATION_WF" "$CODEQL_WF"; do
    sdk_setup="$(awk '/uses: android-actions\/setup-android@/{active=1}
        active && /^[[:space:]]*-[[:space:]]/{exit} active{print}' "$wf")"
    require_grep "$(basename "$wf") installs supported explicit Android SDK packages" \
        '^[[:space:]]+packages: "platform-tools platforms;android-37\.2 build-tools;37\.0\.0 cmake;4\.4\.5"$' \
        <(printf '%s\n' "$sdk_setup")
done

# Native configuration must see the same pinned NDK before defaultConfig or flavors can resolve
# a CXX model. A later second android block must not silently leave earlier configuration on AGP's
# default version. Installation is still required separately; this is not an autobuild workaround.
readonly NDK_PIN="30.0.16248370"
app_ndk_pin="$(awk '/^android \{/{active=1}
    active && /^[[:space:]]+defaultConfig \{/{exit}
    active && /^[[:space:]]+ndkVersion[[:space:]]*=/{print $3}' "$GRADLE_BUILD")"
[[ "$app_ndk_pin" = "\"$NDK_PIN\"" ]] || fail "app NDK pin must precede its first defaultConfig"
[[ "$(grep -Ec '^[[:space:]]*ndkVersion[[:space:]]*=' "$GRADLE_BUILD")" -eq 1 ]] \
    || fail "app must declare exactly one NDK pin"
ok "app declares one pinned NDK before native variant configuration"
require_grep "mpv seam uses the same pinned NDK" \
    "^[[:space:]]+ndkVersion = \"${NDK_PIN//./\\.}\"$" "$MPV_SEAM_BUILD"
for wf in "$ANDROID_CI_WF" "$RELEASE_WF" "$VALIDATION_WF" "$CODEQL_WF"; do
    require_grep "$(basename "$wf") installs the pinned native toolchain" \
        "sdkmanager \"ndk;${NDK_PIN//./\\.}\"" "$wf"
done

# --- Contract 1 (REL-02): artifacts are labeled by their real dimensions -------------------------

require_grep "staging emits the full-mpv universal APK name" \
    'dist/VortX-\$\{version\}-full-mpv-universal\.apk' "$RELEASE_WF"
require_grep "staging emits the play-media3 universal APK name" \
    'dist/VortX-\$\{version\}-play-media3-universal\.apk' "$RELEASE_WF"
require_grep "staging emits the play-media3 AAB name" \
    'dist/VortX-\$\{version\}-play-media3\.aab' "$RELEASE_WF"

for stale in '-phone\.apk' '-tv\.apk'; do
    if grep -rqE -e "$stale" "$REPO_ROOT/.github/workflows"; then
        fail "misleading device-class artifact label '$stale' still referenced under .github/workflows"
    fi
done
ok "no phone/tv artifact labels remain under .github/workflows"

require_grep "release binds Android version to all packaged manifests" \
    'bash scripts/verify-android-release-version.sh' "$RELEASE_WF"
require_grep "AAB metadata inspector is digest-pinned" \
    'a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29.*sha256sum --check' "$RELEASE_WF"
require_grep "version evidence inspects protobuf AAB version code" \
    'xpath=.*/manifest/@android:versionCode' "$VERSION_CHECK"
require_grep "version evidence requires two APKs and one AAB" \
    'apk_count.*= 2.*bundle_count.*= 1' "$VERSION_CHECK"
require_grep "secretless packaging runs version evidence fixtures" \
    'python3 scripts/tests/test_android_release_version.py' "$VALIDATION_WF"
require_grep "secretless packaging checks the Android build-input security pins" \
    '^[[:space:]]+run: python3 scripts/tests/test_android_build_pins\.py$' "$VALIDATION_WF"
require_grep "secretless packaging runs the resolved OkHttp blocklist floor test" \
    '^[[:space:]]+--tests com\.vortx\.android\.net\.OkHttpCertificateBlocklistFloorTest$' "$VALIDATION_WF"

require_grep "SHA256SUMS covers the full-mpv universal APK" \
    'full-mpv-universal\.apk' "$RELEASE_WF"
require_grep "release notes explain engine/distribution naming" \
    'named by engine and distribution' "$RELEASE_WF"

[[ -f "$ARTIFACTS_DOC" ]] || fail "docs/RELEASE-ARTIFACTS.md is missing"
require_grep "docs define the full-mpv dimension" 'full-mpv' "$ARTIFACTS_DOC"
require_grep "docs define the play-media3 dimension" 'play-media3' "$ARTIFACTS_DOC"
require_grep "docs define the universal ABI dimension" 'universal' "$ARTIFACTS_DOC"
require_grep "docs state both variants carry phone and Android TV UI" \
    'contain the phone AND the Android TV activities' "$ARTIFACTS_DOC"
require_grep "docs map the old misleading names to canonical ones" \
    'VortX-x\.y\.z-phone\.apk' "$ARTIFACTS_DOC"
require_grep "gradle still declares the distribution flavor dimension" \
    'flavorDimensions \+= "distribution"' "$GRADLE_BUILD"

# The universal label is only honest when every native producer and verifier carries the same ABI
# set. In particular, armeabi-v7a must never be enabled at packaging level without the VortX engine,
# the source-built libmpv seam, CI rust-std installation, and artifact inspection following it.
require_grep "root Gradle contract includes the 32-bit Fire TV ABI" \
    'vortxAndroidAbis.*arm64-v8a.*armeabi-v7a.*x86_64' "$ROOT_GRADLE_BUILD"
require_grep "app ABI filter consumes the shared native ABI contract" \
    'abiFilters \+= androidAbis' "$GRADLE_BUILD"
require_grep "mpv seam ABI filter consumes the shared native ABI contract" \
    'abiFilters \+= androidAbis' "$MPV_SEAM_BUILD"
for wf in "$ANDROID_CI_WF" "$RELEASE_WF"; do
    require_grep "$(basename "$wf") installs the armv7 Rust target" \
        'targets: aarch64-linux-android,armv7-linux-androideabi,x86_64-linux-android' "$wf"
    require_grep "$(basename "$wf") invokes the shared native-only artifact verifier" \
        'verify-native-android-artifacts\.sh' "$wf"
done
for abi in arm64-v8a armeabi-v7a x86_64; do
    require_grep "native-only verifier explicitly requires $abi" "$abi/libvortx_ffi\.so" \
        "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
done
for method in nativeResourceHostAbiVersion nativeResourceHostNew nativeResourceHostLoadJson nativeResourceHostFree; do
    require_grep "native-only engine ABI gate checks $method" "$method" \
        "$REPO_ROOT/scripts/verify-native-engine-abi.sh"
done
require_grep "native-only verifier rejects non-little-endian engines" 'Data:.*little endian' \
    "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
require_grep "native-only verifier rejects non-shared-object engines" 'Type:.*DYN' \
    "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
# Keep the original executable JNI predicate negatives after moving the workflow's inline
# checker into shared helpers. A text match or archive path can never replace callable exports.
for helper in "$REPO_ROOT/scripts/verify-native-android-artifacts.sh" "$REPO_ROOT/scripts/verify-native-engine-abi.sh"; do
    symbol_predicate="$(sed -n "s/.*awk -v wanted=.* '\\(.*\\)' <<<.*/\\1/p" "$helper" | awk 'NR == 1 { print }')"
    [[ -n "$symbol_predicate" ]] || fail "$(basename "$helper") callable JNI predicate missing"
    valid_symbol='1: 0000000000000100 64 FUNC GLOBAL DEFAULT 12 nativeResourceHostNew'
    awk -v wanted=nativeResourceHostNew "$symbol_predicate" <<<"$valid_symbol" \
        || fail "$(basename "$helper") rejects a defined visible JNI function"
    for invalid_symbol in \
        '1: 0000000000000000 0 FUNC GLOBAL DEFAULT UND nativeResourceHostNew' \
        '1: 0000000000000100 64 FUNC LOCAL DEFAULT 12 nativeResourceHostNew' \
        '1: 0000000000000100 64 FUNC GLOBAL HIDDEN 12 nativeResourceHostNew' \
        '1: 0000000000000100 64 OBJECT GLOBAL DEFAULT 12 nativeResourceHostNew'; do
        if awk -v wanted=nativeResourceHostNew "$symbol_predicate" <<<"$invalid_symbol"; then
            fail "$(basename "$helper") accepts a non-callable JNI entry"
        fi
    done
    ok "$(basename "$helper") JNI predicate rejects undefined/local/hidden/object symbols"
done
require_grep "release verifies engines inside the Play AAB as well as both APKs" \
    '\*\.aab\) prefix=base/lib' "$REPO_ROOT/scripts/verify-native-android-artifacts.sh"
require_grep "candidate verifies exactly one Full and one Play APK" \
    '\$\{#full_apks\[@\]\} -ne 1.*\$\{#play_apks\[@\]\} -ne 1' "$ANDROID_CI_WF"
require_grep "secretless packaging proves libmpv for all three shipped ABIs" \
    'for abi in arm64-v8a armeabi-v7a x86_64' "$VALIDATION_WF"
require_grep "release docs name all three universal APK ABIs" \
    'arm64-v8a.*, `armeabi-v7a`.*, and `x86_64`' "$ARTIFACTS_DOC"

# --- Contract 2: event/ref binding ----------------------------------------------------------------

require_grep "release checkout is bound to the requested tag input" \
    'ref: \$\{\{ inputs\.release_tag \}\}' "$RELEASE_WF"
require_grep "release tag must pass git check-ref-format" 'git check-ref-format' "$RELEASE_WF"
ref_line="$(awk '/ref: \$\{\{ inputs.release_tag \}\}/{ print NR; exit }' "$RELEASE_WF")"
tag_gate_line="$(awk '/source_commit" != "\$tag_commit/{ print NR; exit }' "$RELEASE_WF")"
build_line="$(awk '/gradlew :app:assembleFullRelease/{ print NR; exit }' "$RELEASE_WF")"
[[ -n "$ref_line" && -n "$tag_gate_line" && "$ref_line" -lt "$tag_gate_line" ]] \
    || fail "tag binding does not precede the commit-equality gate"
[[ -n "$tag_gate_line" && -n "$build_line" && "$tag_gate_line" -lt "$build_line" ]] \
    || fail "commit-equality gate does not precede the release build"
ok "checkout binds the tag, verifies ref format and commit equality, then builds"

require_absent "privileged android-release workflow has no pull_request trigger" \
    'pull_request' <(trigger_block "$RELEASE_WF")
require_absent "privileged android CI workflow has no pull_request trigger" \
    'pull_request' <(trigger_block "$ANDROID_CI_WF")
require_absent "privileged Apple release workflow has no pull_request trigger" \
    'pull_request' <(trigger_block "$APPLE_RELEASE_WF")

# The Apple coordinator keeps the full tag in Apple asset URLs, but Android artifact names are
# keyed by Android's numeric versionName. The production Android-asset gate must remove only a
# prerelease suffix before it checks those names; otherwise a beta tag asks for impossible
# VortX-x.y.z-beta.N-*.apk files even though Android stages VortX-x.y.z-*.apk.
require_grep "Apple Android-asset gate first removes the v prefix" \
    '^[[:space:]]*VERSION="\$\{TAG#v\}"$' "$APPLE_RELEASE_WF"
require_grep "Apple Android-asset gate removes a prerelease suffix before Android lookup" \
    '^[[:space:]]*VERSION="\$\{VERSION%%-\*\}"$' "$APPLE_RELEASE_WF"

android_asset_version_from_production_gate() {
    local tag="$1" version
    # Keep this exactly equal to the two normalization assignments above. The grep assertions bind
    # the executable examples below to the production workflow rather than a separately invented
    # release-tag parser.
    VERSION="${tag#v}"
    VERSION="${VERSION%%-*}"
    version="$VERSION"
    printf '%s\n' "$version"
}

[[ "$(android_asset_version_from_production_gate 'v0.4.0')" = '0.4.0' ]] \
    || fail "stable tag does not map to Android numeric artifact version"
[[ "$(android_asset_version_from_production_gate 'v0.4.0-beta.1')" = '0.4.0' ]] \
    || fail "beta tag does not map to Android numeric artifact version"
ok "Apple Android-asset gate maps stable and beta tags to Android numeric artifact names"

validation_triggers="$(trigger_block "$VALIDATION_WF")"
grep -Eq '^\s+pull_request:' <<<"$validation_triggers" \
    || fail "validation workflow does not run on pull requests"
ok "secretless validation runs on every pull request"

# --- Contract 3 (REL-03): mandatory secretless validation exercises packaging ---------------------

if grep -q '\${{ secrets\.' "$VALIDATION_WF"; then
    fail "secretless validation workflow references secrets"
fi
ok "validation workflow references zero secrets"
for forbidden in 'ENGINE_REPO_TOKEN' 'TRAKT_CLIENT' 'SIMKL_CLIENT' 'VortXTV/stremiox-core' 'VortXTV/vortx-core'; do
    if grep -qF "$forbidden" "$VALIDATION_WF"; then
        fail "secretless validation workflow references '$forbidden'"
    fi
done
ok "validation workflow touches no private-repo token or sync credentials"

require_grep "validation builds the full release variant" 'assembleFullRelease' "$VALIDATION_WF"
require_grep "validation builds the play release variant" 'assemblePlayRelease' "$VALIDATION_WF"
require_grep "validation bundles the play AAB" 'bundlePlayRelease' "$VALIDATION_WF"
require_grep "validation requires APK Signature Scheme v2" \
    'Verified using v2 scheme \(APK Signature Scheme v2\): true' "$VALIDATION_WF"
require_grep "validation derives APK identity from a PEM certificate" \
    'print-certs-pem' "$VALIDATION_WF"
require_grep "validation requires exactly one APK PEM signer certificate" \
    'exactly one PEM signer certificate' "$VALIDATION_WF"
require_grep "validation rejects Android Debug certificates" 'Android Debug' "$VALIDATION_WF"
require_grep "validation uses strict jarsigner verification on the AAB" \
    'jarsigner" -verify -strict' "$VALIDATION_WF"
require_grep "validation runs signer parsing and strict-verification fixtures" \
    'bash scripts/test-android-release-signing\.sh' "$VALIDATION_WF"
adhoc_fp_parser="$(awk '/expected_fp=/{active=1} active{print} active && /head -n1/{exit}' "$VALIDATION_WF")"
grep -Fq "sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p'" <<<"$adhoc_fp_parser" \
    || fail "validation ephemeral-keystore fingerprint parser ignores indented SHA256 lines"
ok "validation ephemeral-keystore fingerprint parser admits real keytool indentation"
adhoc_bundle_verification="$(awk '/jarsigner_out=/{active=1} active{print}
    active && /bundle.*2>\&1/{exit}' "$VALIDATION_WF")"
require_grep "validation binds strict self-signed verification to the generated keystore" \
    '-keystore "\$RUNNER_TEMP/adhoc-signing/adhoc-release\.jks"' \
    <(printf '%s\n' "$adhoc_bundle_verification")
require_grep "validation enforces the GPL boundary on the play flavor" \
    'GPL native library found in play release APK' "$VALIDATION_WF"
require_grep "validation generates an explicitly non-debug ad-hoc identity" \
    'CN=VortX CI Ad-hoc Release' "$VALIDATION_WF"
require_grep "validation shreds the ephemeral keystore" 'Shred ephemeral ad-hoc keystore' "$VALIDATION_WF"
require_grep "candidate CI invokes the shared pinned signer verifier" \
    'scripts/verify-android-release-signing\.sh verify' "$ANDROID_CI_WF"
require_grep "validation exercises the release-feed script contract" \
    'node scripts/tests/release-feed\.test\.mjs' "$VALIDATION_WF"
require_grep "validation exercises the AltStore source generator contract" \
    'python3 scripts/tests/test_gen_altstore_source\.py' "$VALIDATION_WF"
require_grep "validation exercises the IPA repackaging contract" \
    'bash scripts/tests/repackage-ipa\.test\.sh' "$VALIDATION_WF"

# --- Contract 3b: Apple shell packaging exercises real compile/link/package -----------------------
# The secretless lane must go beyond script fixtures: it must generate the Xcode project, build
# every native platform shell (tvOS, iOS, macOS), and verify each produced .app carries the
# expected bundle ID and a Mach-O executable with resolved engine symbols. This is what proves
# the packaging pipeline works end-to-end without private source.

require_grep "validation installs pinned XcodeGen" \
    'xcodegen.*--version' "$VALIDATION_WF"
require_grep "validation generates CI-only stub engine xcframeworks" \
    'build-stub-engine-xcframeworks\.sh' "$VALIDATION_WF"
require_absent "validation never generates the removed legacy engine" \
    'StremioXCore\.xcframework|stremiox_core_schema_version|fetch-node-macos\.sh' "$VALIDATION_WF"
require_grep "validation verifies the CI-only Mac daemon marker" \
    'vortx-streaming-server\.STUB-CI-ONLY\.txt' "$VALIDATION_WF"
require_grep "validation verifies VortxEngine stub marker" \
    'VortxEngine\.xcframework/STUB-CI-ONLY\.txt' "$VALIDATION_WF"
require_grep "validation proves the supported Full tvOS arm64 simulator link" \
    'dd-tv".*in-process arm64' "$VALIDATION_WF"
require_grep "validation proves the Lite x86_64 tvOS simulator link" \
    'dd-tvlite-x86.*native x86_64' "$VALIDATION_WF"
require_grep "stub engine preserves the real nested module map destination" \
    'header_dir="\$header_dir/vortx"' "$REPO_ROOT/scripts/build-stub-engine-xcframeworks.sh"
require_grep "stub frameworks provide a universal simulator slice" \
    'tvos-arm64_x86_64-simulator.*x86_64-apple-tvos' "$REPO_ROOT/scripts/build-stub-engine-xcframeworks.sh"
require_grep "stub framework plist declares x86_64 simulator support" \
    'architectures.*x86_64' "$REPO_ROOT/scripts/build-stub-engine-xcframeworks.sh"
require_grep "validation uses one supported PKCS12 password for store and key" \
    'ADHOC_KEY_PASS: vortx-adhoc-ci-store' "$VALIDATION_WF"
require_grep "validation generates the native Xcode project" \
    'xcodegen generate --spec \.native-ci-project\.yml' "$VALIDATION_WF"
require_grep "validation invokes the same native generator as release packaging" \
    'ruby ../scripts/generate-native-apple-project\.rb' "$VALIDATION_WF"
require_grep "validation uses an explicit CI-only source sentinel" \
    'engine-revision 0000000000000000000000000000000000000000' "$VALIDATION_WF"
require_grep "validation builds tvOS shell via xcodebuild" \
    'build_shell VortXTV ' "$VALIDATION_WF"
require_grep "validation builds tvOS Lite shell via xcodebuild" \
    'build_shell VortXTVLite' "$VALIDATION_WF"
require_grep "validation builds iOS native shell via xcodebuild" \
    'build_shell VortXiOSNative' "$VALIDATION_WF"
require_grep "validation builds macOS shell via xcodebuild" \
    'build_shell VortXMac' "$VALIDATION_WF"
require_grep "validation disables code signing for secretless builds" \
    'CODE_SIGNING_ALLOWED=NO' "$VALIDATION_WF"
require_grep "validation verifies bundle IDs of produced apps" \
    'CFBundleIdentifier' "$VALIDATION_WF"
require_grep "validation reads the macOS nested bundle plist" \
    'info_plist="\$products_dir/Contents/Info.plist"' "$VALIDATION_WF"
require_grep "validation inspects the macOS nested executable directory" \
    'executable_dir="\$products_dir/Contents/MacOS"' "$VALIDATION_WF"
require_grep "validation reads bundle metadata from the selected plist" \
    'CFBundleExecutable.*"\$info_plist"' "$VALIDATION_WF"
require_grep "validation resolves engine symbols from the selected executable" \
    'nm -gU "\$executable_dir/\$exe"' "$VALIDATION_WF"
require_grep "validation verifies Mach-O executables in produced apps" \
    'Mach-O' "$VALIDATION_WF"
require_grep "validation verifies linked native state symbols are resolved" \
    '_vortx_init_from_state_json' "$VALIDATION_WF"
require_grep "validation verifies linked native resource-host symbols are resolved" \
    '_vortx_resource_host_new' "$VALIDATION_WF"
require_grep "validation verifies linked in-process server symbols are resolved" \
    '_vortx_server_start' "$VALIDATION_WF"
require_grep "validation checks for unresolved engine symbols" \
    'unresolved engine symbols' "$VALIDATION_WF"

# Compare the minimal hand-written stub declarations to the actual tracked public Swift calls.
# This detects source/stub drift; it is not private ABI or runtime proof.
node --input-type=module - "$REPO_ROOT" <<'NODE'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {join} from 'node:path';
const root = process.argv[2];
const stub = readFileSync(join(root, 'scripts/build-stub-engine-xcframeworks.sh'), 'utf8');
const header = stub.split('cat > "$ENGINE_STUB_SRC/vortx/vortx_ffi.h" <<\'EOF\'\n')[1]?.split('\nEOF')[0];
assert.ok(header, 'actual CI header heredoc missing');
const calls = text => new Set([...text.matchAll(/\bvortx_[A-Za-z0-9_]+\s*\(/g)].map(m => m[0].replace(/\s*\($/, '')));
const publicSwift = ['VortxNativeRuntime.swift', 'VortxResourceBridge.swift',
  'OwnerHistorySessionRuntime.swift', 'VortxNativeServer.swift'].map(name =>
    readFileSync(join(root, 'app/SourcesShared', name), 'utf8')).join('\n');
assert.deepEqual([...calls(header)].sort(), [...calls(publicSwift)].sort(),
  'CI declarations must cover exactly the public Swift C call sites');
assert.equal(calls(header).size, 24, 'review changed native stub surface explicitly');
assert(!/CORE_STUB_SRC|generate_stub_framework "StremioXCore"/.test(stub),
  'removed legacy stub generation returned');
assert(stub.includes('int main(void) { return 78; }'), 'CI-only Mac executable must always fail closed');
assert(stub.includes('vortx-streaming-server.STUB-CI-ONLY.txt'), 'CI-only Mac marker is required');
NODE
ok "CI stub surface covers all 24 public Swift calls and the Mac daemon stays unavailable"

# --- Contract 3c: CI-only stub isolation (stubs never enter protected release lanes) ---------------
# The stub engine xcframeworks exist ONLY for the secretless PR lane. Protected workflows
# (android-release.yml, release-tvos.yml, android.yml) must NEVER reference the stub script or
# its marker file, because that would mean a release could ship with no-op engine stand-ins.

readonly STUB_SCRIPT="$REPO_ROOT/scripts/build-stub-engine-xcframeworks.sh"
[[ -f "$STUB_SCRIPT" ]] || fail "stub engine script missing: $STUB_SCRIPT"
for wf in "$RELEASE_WF" "$APPLE_RELEASE_WF" "$ANDROID_CI_WF"; do
    require_absent "protected $(basename "$wf") never references the stub engine script" \
        'build-stub-engine-xcframeworks' "$wf"
    require_absent "protected $(basename "$wf") never references the STUB-CI-ONLY marker" \
        'STUB-CI-ONLY' "$wf"
done
ok "stub engine artifacts are isolated to the secretless validation lane"

# --- Contract 3d: android.yml release signing-variable mapping ------------------------------------
# The Gradle signing config reads exactly four env vars (build.gradle.kts:38-43). The workflow
# must export all four under the correct names, and must never carry the old misnamed variable
# VORTX_KEYSTORE_FILE (which silently missed the Gradle contract before it was caught).

require_grep "android CI exports VORTX_KEYSTORE_PATH (not KEYSTORE_FILE)" \
    'VORTX_KEYSTORE_PATH:' "$ANDROID_CI_WF"
# The misnamed VORTX_KEYSTORE_FILE must never appear as an env-var export (indented key: value).
# Mentions inside assertion scripts or comments are acceptable (the inline contract test itself
# references the name to verify its absence); only an actual env binding is a regression.
if grep -Eq '^[[:space:]]+VORTX_KEYSTORE_FILE:' "$ANDROID_CI_WF"; then
    fail "android CI exports the misnamed VORTX_KEYSTORE_FILE as an env var (must be VORTX_KEYSTORE_PATH)"
fi
ok "android CI never exports the misnamed VORTX_KEYSTORE_FILE as an env var"
require_grep "android CI asserts the release signing-variable mapping inline" \
    'Assert release signing-variable mapping' "$ANDROID_CI_WF"
for var in VORTX_KEYSTORE_PATH VORTX_KEYSTORE_PASSWORD VORTX_KEY_ALIAS VORTX_KEY_PASSWORD; do
    require_grep "android CI signing-variable mapping assertion checks $var" \
        "$var" "$ANDROID_CI_WF"
done

# Execute the assertion embedded in android.yml itself against disposable fixtures. This catches
# self-scans: a forbidden value mentioned by the assertion must not make the clean workflow fail,
# while an actual YAML signing key or Gradle signing-input map drift must fail closed.
assertion_script="$(mktemp)"
trap 'rm -f "$assertion_script"' EXIT
awk '
    /^      - name: Assert release signing-variable mapping \(exact four canonical vars\)$/ { in_step=1; next }
    in_step && /^        run: \|$/ { in_script=1; next }
    in_script && /^      - name:/ { exit }
    in_script { sub(/^          /, ""); print }
' "$ANDROID_CI_WF" > "$assertion_script"
[[ -s "$assertion_script" ]] || fail "could not extract android CI signing-contract assertion"

run_signing_assertion_fixture() {
    local fixture="$1"
    mkdir -p "$fixture/.github/workflows" "$fixture/android/app"
    cp "$ANDROID_CI_WF" "$fixture/.github/workflows/android.yml"
    cp "$GRADLE_BUILD" "$fixture/android/app/build.gradle.kts"
    (cd "$fixture" && bash "$assertion_script")
}

fixture_root="$(mktemp -d)"
trap 'rm -rf "$fixture_root"; rm -f "$assertion_script"' EXIT
run_signing_assertion_fixture "$fixture_root/clean" >/dev/null
ok "android CI signing-variable mapping assertion accepts the real workflow and Gradle configuration"

run_signing_assertion_fixture "$fixture_root/misnamed-env" >/dev/null
perl -0pi -e 's/(          VORTX_KEYSTORE_PATH:.*\n)/$1          VORTX_KEYSTORE_FILE: injected-test-value\n/' \
    "$fixture_root/misnamed-env/.github/workflows/android.yml"
if (cd "$fixture_root/misnamed-env" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted a misnamed keystore env key"
fi
ok "android CI signing-variable mapping assertion rejects a misnamed keystore env key"

run_signing_assertion_fixture "$fixture_root/missing-env" >/dev/null
perl -0pi -e 's/^          VORTX_KEY_PASSWORD:.*\n//m' \
    "$fixture_root/missing-env/.github/workflows/android.yml"
if (cd "$fixture_root/missing-env" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted a missing env key"
fi
ok "android CI signing-variable mapping assertion rejects a missing env key"

run_signing_assertion_fixture "$fixture_root/extra-env" >/dev/null
perl -0pi -e 's/(          VORTX_KEY_PASSWORD:.*\n)/$1          VORTX_KEY_EXTRA: injected-test-value\n/' \
    "$fixture_root/extra-env/.github/workflows/android.yml"
if (cd "$fixture_root/extra-env" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted an extra env key"
fi
ok "android CI signing-variable mapping assertion rejects an extra env key"

run_signing_assertion_fixture "$fixture_root/digit-env" >/dev/null
perl -0pi -e 's/(          VORTX_KEY_PASSWORD:.*\n)/$1          VORTX_KEY2_EXTRA: injected-test-value\n/' \
    "$fixture_root/digit-env/.github/workflows/android.yml"
if (cd "$fixture_root/digit-env" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted a digit-bearing extra env key"
fi
ok "android CI signing-variable mapping assertion rejects a digit-bearing extra env key"

run_signing_assertion_fixture "$fixture_root/extra-signing-input" >/dev/null
perl -0pi -e 's/(    "VORTX_KEY_PASSWORD" to signingSecret\("VORTX_KEY_PASSWORD"\),\n)/$1    "VORTX_EXTRA_SIGNING_INPUT" to\n        signingSecret("VORTX_EXTRA_SIGNING_INPUT"),\n/' \
    "$fixture_root/extra-signing-input/android/app/build.gradle.kts"
if (cd "$fixture_root/extra-signing-input" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted a fifth signing input"
fi
ok "android CI signing-variable mapping assertion rejects a fifth signing input"

run_signing_assertion_fixture "$fixture_root/missing-signing-input" >/dev/null
perl -0pi -e 's/^    "VORTX_KEY_PASSWORD" to signingSecret\("VORTX_KEY_PASSWORD"\),\n//m' \
    "$fixture_root/missing-signing-input/android/app/build.gradle.kts"
if (cd "$fixture_root/missing-signing-input" && bash "$assertion_script") >/dev/null 2>&1; then
    fail "android CI signing-variable mapping assertion accepted a missing signing input"
fi
ok "android CI signing-variable mapping assertion rejects a missing signing input"

run_signing_assertion_fixture "$fixture_root/whitespace-only-signing-input" >/dev/null
perl -0pi -e 's/(    "VORTX_KEYSTORE_PATH") to (signingSecret\("VORTX_KEYSTORE_PATH"\),)/$1\n        to\n        $2/' \
    "$fixture_root/whitespace-only-signing-input/android/app/build.gradle.kts"
(cd "$fixture_root/whitespace-only-signing-input" && bash "$assertion_script") >/dev/null \
    || fail "android CI signing-variable mapping assertion rejected harmless Gradle map whitespace"
ok "android CI signing-variable mapping assertion accepts harmless Gradle map whitespace"

permissions_block="$(awk '/^permissions:/{flag=1} flag && /^[a-zA-Z_-]+:/ && !/^permissions:/{exit} flag{print}' "$VALIDATION_WF")"
grep -Eq 'contents:\s*read' <<<"$permissions_block" \
    || fail "validation workflow must hold contents: read only"
ok "validation workflow holds contents: read only"

# --- Contract 4: no debug-signing fallback anywhere in the release path ---------------------------

for wf in "$RELEASE_WF" "$ANDROID_CI_WF" "$APPLE_RELEASE_WF" "$VALIDATION_WF"; do
    # The string "debug-signed" may appear inside an inline contract-assertion step (a grep that
    # CHECKS for the marker). Only a USE of the marker outside such an assertion is a regression.
    # A line containing 'debug-signed' that also contains 'grep' or '#' is part of an assertion,
    # not an actual fallback.
    if grep -E 'debug-signed' "$wf" | grep -vEq 'grep|#'; then
        fail "debug-signed fallback marker found outside assertion logic in $(basename "$wf")"
    fi
    ok "no debug-signed fallback marker in $(basename "$wf")"
done
require_absent "gradle never selects the debug signing config for release" \
    'signingConfigs\.getByName\("debug"\)' "$GRADLE_BUILD"
require_grep "gradle fails configuration when release signing inputs are absent" \
    'Release signing inputs are required' "$GRADLE_BUILD"
require_grep "release preflight gate exists before build" \
    'Preflight release signing inputs \(fail closed\)' "$RELEASE_WF"
preflight_line="$(awk '/Preflight release signing inputs/{ print NR; exit }' "$RELEASE_WF")"
verify_line="$(awk '/Verify pinned production signer/{ print NR; exit }' "$RELEASE_WF")"
upload_line="$(awk '/gh release upload/{ print NR; exit }' "$RELEASE_WF")"
[[ -n "$preflight_line" && -n "$build_line" && "$preflight_line" -lt "$build_line" ]] \
    || fail "signing preflight is not before the release build"
[[ -n "$verify_line" && -n "$upload_line" && "$verify_line" -lt "$upload_line" ]] \
    || fail "signer verification is not before release upload"
ok "preflight precedes build and pinned signer verification precedes upload"

# --- Contract 5: release feed artifact validation (t22) ------------------------------------------
# The release-feed.mjs must export validateReleaseFeedArtifact with split Android validation,
# client-compatible caps, tag/versionName coherence, and flat-root rejection.

readonly FEED_SCRIPT="$REPO_ROOT/scripts/release-feed.mjs"
readonly FEED_TEST="$REPO_ROOT/scripts/tests/release-feed.test.mjs"
[[ -f "$FEED_SCRIPT" ]] || fail "release-feed.mjs missing: $FEED_SCRIPT"
[[ -f "$FEED_TEST" ]] || fail "release-feed test missing: $FEED_TEST"

require_grep "release-feed exports validateReleaseFeedArtifact" \
    'export function validateReleaseFeedArtifact' "$FEED_SCRIPT"
require_grep "release-feed exports FEED_CAPS" \
    'export const FEED_CAPS' "$FEED_SCRIPT"
require_grep "release-feed enforces schemaVersion exactly 2" \
    'schemaVersion must be exactly|schemaVersion.*FEED_ARTIFACT_SCHEMA' "$FEED_SCRIPT"
require_grep "release-feed validates split android.full" \
    'android\.full|validateAndroidFlavorEntry.*full|VALID_ANDROID_FLAVORS' "$FEED_SCRIPT"
require_grep "release-feed validates split android.play" \
    'android\.play|validateAndroidFlavorEntry.*play' "$FEED_SCRIPT"
require_grep "release-feed rejects flat root.android metadata" \
    'flat root\.android|split flavor entries' "$FEED_SCRIPT"
require_grep "release-feed enforces manifest size cap (512 KiB)" \
    'manifestBytes.*512|512.*1024' "$FEED_SCRIPT"
require_grep "release-feed enforces artifact size cap (1 GiB)" \
    'artifactBytes.*1024.*1024.*1024|1.*GiB' "$FEED_SCRIPT"
require_grep "release-feed enforces version length cap (64)" \
    'versionLength.*64' "$FEED_SCRIPT"
require_grep "release-feed enforces name length cap (200)" \
    'nameLength.*200' "$FEED_SCRIPT"
require_grep "release-feed enforces notes length cap (20000)" \
    'notesLength.*20.000|notesLength.*20000' "$FEED_SCRIPT"
require_grep "release-feed requires lower-case 64-hex SHA-256" \
    'lower-case 64-character hex|\[0-9a-f\]\{64\}' "$FEED_SCRIPT"
require_grep "release-feed requires HTTPS artifact URL" \
    'HTTPS URL|https://' "$FEED_SCRIPT"
require_grep "release-feed requires compact pinned signer" \
    'signer.*compact|signer is too long' "$FEED_SCRIPT"
require_grep "release-feed asserts tag version equals Android versionName" \
    'tag version|tag-derived version|tagVersion' "$FEED_SCRIPT"
require_grep "release-feed requires exact applicationId" \
    'applicationId.*com\.vortx\.android|ANDROID_APPLICATION_ID' "$FEED_SCRIPT"
require_grep "release-feed requires engine field per flavor" \
    'engine.*mpv|engine.*media3' "$FEED_SCRIPT"
require_grep "release-feed requires an exact declared flavor per entry" \
    'entry\.flavor !== flavor' "$FEED_SCRIPT"
require_grep "release-feed requires artifactType field" \
    'artifactType.*apk|VALID_ANDROID_ARTIFACT_TYPES' "$FEED_SCRIPT"
require_grep "release-feed exposes validate-android-feed CLI command" \
    'validate-android-feed' "$FEED_SCRIPT"

# Test coverage for the new validation function
require_grep "test covers positive full+play Android fixture" \
    'full+play Android|full.*VALID_ANDROID_FULL.*play.*VALID_ANDROID_PLAY' "$FEED_TEST"
require_grep "test covers Apple+Android combined fixture" \
    'Apple.*Android|hasApple.*true' "$FEED_TEST"
require_grep "test covers Android-only fixture" \
    'Android-only|hasApple.*false' "$FEED_TEST"
require_grep "test covers flat root.android rejection" \
    'flat root\.android|split flavor entries' "$FEED_TEST"
require_grep "test covers schemaVersion rejection" \
    'wrong schemaVersion|schemaVersion must be exactly 2' "$FEED_TEST"
require_grep "test covers client cap enforcement" \
    'exceeding.*cap|exceeds.*characters|exceeds maximum' "$FEED_TEST"
require_grep "test covers lower-case SHA-256 enforcement" \
    'upper-case SHA-256|lower-case 64-character' "$FEED_TEST"
require_grep "test covers tag/versionName coherence" \
    'version mismatch with tag|tag version' "$FEED_TEST"

# --- Contract 6: every workflow-driven publication reaches a read-only verifier ------------------
# A release published by GITHUB_TOKEN does not emit a recursive release event. The verifier must
# therefore be a downstream job in the same dispatch run, keyed by the immutable release ID emitted
# by attach-release. Keep the external release-event path too, but neither verifier path may receive
# write authority or execute repository-controlled code.

verify_published_block="$(awk '
    /^  verify-published:$/ { in_job=1 }
    in_job { print }
' "$APPLE_RELEASE_WF")"
[[ -n "$verify_published_block" ]] || fail "Apple published-release verifier job is missing"

grep -Fq 'needs: [attach-release]' <<<"$verify_published_block" \
    || fail "published-release verifier does not depend on attach-release"
ok "published-release verifier depends on attach-release"
grep -Fq 'always()' <<<"$verify_published_block" \
    || fail "published-release verifier can silently skip after an eligible dispatch publication"
grep -Fq "github.event_name == 'workflow_dispatch'" <<<"$verify_published_block" \
    || fail "published-release verifier has no workflow-dispatch path"
grep -Fq 'inputs.publish_release == true' <<<"$verify_published_block" \
    || fail "published-release verifier is not gated on actual publication"
grep -Fq "needs.attach-release.result == 'success'" <<<"$verify_published_block" \
    || fail "published-release verifier does not require successful publication"
ok "workflow-driven publication always reaches the downstream verifier after successful attachment"
grep -Fq "github.event_name == 'release'" <<<"$verify_published_block" \
    || fail "published-release verifier no longer accepts external published-release events"
ok "external published-release events retain independent verification"
grep -Fq "!startsWith(github.event.release.tag_name, 'vendor-')" <<<"$verify_published_block" \
    || fail "dependency-only vendor release events must not enter app/feed verification"
VERIFY_PUBLISHED_BLOCK="$verify_published_block" node --input-type=module <<'NODE'
import assert from 'node:assert/strict';
const block = process.env.VERIFY_PUBLISHED_BLOCK;
const expression = block.match(/^    if: >-\n([\s\S]*?)^    concurrency:/m)?.[1];
assert.ok(expression, 'published-release job must have its own condition');
// GitHub expressions accept hyphenated properties; use equivalent JS bracket access.
const jsExpression = expression.replaceAll('needs.attach-release', "needs['attach-release']");
const evaluate = new Function('github', 'inputs', 'needs', 'always', 'startsWith', 'contains', `return (${jsExpression});`);
const eligible = (event, tag, publish = false, result = 'skipped') => evaluate(
  {event_name: event, event: {release: {tag_name: tag, body: ''}}}, {publish_release: publish},
  {'attach-release': {result}}, () => true,
  (value, prefix) => String(value).toLowerCase().startsWith(String(prefix).toLowerCase()),
  // GitHub's contains() is case-insensitive substring search, like startsWith() above.
  (value, part) => String(value).toLowerCase().includes(String(part).toLowerCase()),
);
for (const tag of ['v0.5.0', 'v0.5.0-beta.1', 'v0.5.0-vendor-test', 'other-release']) {
  assert.equal(eligible('release', tag), true, `${tag}: retain external app verification`);
}
for (const tag of ['vendor-mpvkit-dvfel-2', 'vendor-fonts-1', 'VENDOR-nodemobile-1']) {
  assert.equal(eligible('release', tag), false, `${tag}: dependency-only event`);
}
assert.equal(eligible('workflow_dispatch', 'v0.5.0-beta.1', true, 'success'), true);
assert.equal(eligible('workflow_dispatch', 'vendor-mpvkit-dvfel-2', true, 'success'), true,
  'vendor event guard must never suppress a dispatch publication verifier');
for (const result of ['failure', 'cancelled', 'skipped']) {
  assert.equal(eligible('workflow_dispatch', 'v0.5.0-beta.1', true, result), false);
}
assert.equal(eligible('workflow_dispatch', 'v0.5.0-beta.1', false, 'success'), false);
assert.equal(eligible('push', 'v0.5.0-beta.1', true, 'success'), false);
NODE
ok "actual verifier condition isolates vendor events and preserves app/dispatch gates"
require_grep "attach-release exposes immutable release ID to the downstream verifier" \
    'release_id: \$\{\{ steps\.identity\.outputs\.release_id \}\}' "$APPLE_RELEASE_WF"
grep -Fq 'needs.attach-release.outputs.release_id' <<<"$verify_published_block" \
    || fail "downstream verifier does not consume attach-release's immutable release ID"
ok "downstream verifier consumes the immutable release ID"
numeric_release_id_guards="$(grep -Fc 'if [[ "$RELEASE_ID_INPUT" =~ ^[0-9]+$ ]]; then' "$APPLE_RELEASE_WF")"
[[ "$numeric_release_id_guards" -eq 2 ]] \
    || fail "Apple release workflow must validate both supplied draft release IDs as numeric before direct lookup"
ok "Apple release workflow rejects nonnumeric draft release IDs and falls back to tag lookup"
require_grep "Apple coordinator derives prerelease state from the tag" \
    'IS_PRERELEASE=false; \[\[ "\$TAG" == \*-\* \]\] && IS_PRERELEASE=true' "$APPLE_RELEASE_WF"
require_grep "latest beta channel requires the durable exact marker" \
    "LATEST_BETA_MARKER='<!-- vortx-channel: latest-beta -->'" "$APPLE_RELEASE_WF"
require_grep "latest beta channel is restricted to strict beta tags" \
    'latest-beta marker is allowed only on strict beta tags' "$APPLE_RELEASE_WF"
require_grep "feed artifact carries the computed prerelease state" \
    '--prerelease "\$IS_PRERELEASE"' "$APPLE_RELEASE_WF"
require_grep "Android lane refuses partial publication" \
    'Refuse Android-only publication' "$RELEASE_WF"
require_grep "Android checksum lists downloadable basenames" \
    "sed 's#  dist/#  #' > dist/SHA256SUMS-android.txt" "$RELEASE_WF"
require_grep "Apple coordinator exposes an Apple-only dispatch boolean" \
    '^      apple_only:$' "$APPLE_RELEASE_WF"
apple_only_input_block="$(awk '
    /^      apple_only:$/ { capture=1 }
    capture && /^      [A-Za-z_][A-Za-z_]*:$/ && !/^      apple_only:$/ { exit }
    capture { print }
' "$APPLE_RELEASE_WF")"
grep -Eq '^        type: boolean$' <<<"$apple_only_input_block" \
    && grep -Eq '^        default: false$' <<<"$apple_only_input_block" \
    || fail "Apple-only dispatch must be a default-false boolean"
ok "Apple-only dispatch defaults to the full-platform path"
require_grep "Apple-only changelog declares the same platform contract" \
    'vortx-platforms:[[:space:]]*apple' "$CHANGELOG"
apple_only_tag_regexes="$(awk -F"'" '/^[[:space:]]*APPLE_ONLY_TAG_RE=/{ print $2 }' "$APPLE_RELEASE_WF")"
apple_only_marker_regexes="$(awk -F"'" '/^[[:space:]]*APPLE_ONLY_MARKER_RE=/{ print $2 }' "$APPLE_RELEASE_WF")"
[[ "$(sed '/^$/d' <<<"$apple_only_tag_regexes" | wc -l | tr -d ' ')" -eq 2 ]] \
    && [[ "$(sed '/^$/d' <<<"$apple_only_tag_regexes" | sort -u | wc -l | tr -d ' ')" -eq 1 ]] \
    || fail "Apple-only tag regex must be declared identically for dispatch and publication verification"
[[ "$(sed '/^$/d' <<<"$apple_only_marker_regexes" | wc -l | tr -d ' ')" -eq 2 ]] \
    && [[ "$(sed '/^$/d' <<<"$apple_only_marker_regexes" | sort -u | wc -l | tr -d ' ')" -eq 1 ]] \
    || fail "Apple-only marker regex must be declared identically for dispatch and publication verification"
apple_only_tag_re="$(head -n 1 <<<"$apple_only_tag_regexes")"
apple_only_marker_re="$(head -n 1 <<<"$apple_only_marker_regexes")"
for accepted_tag in v0.4.0-beta.2; do
    [[ "$accepted_tag" =~ $apple_only_tag_re ]] || fail "Apple-only beta tag regex rejected $accepted_tag"
done
for rejected_tag in v0.4.0 v0.4.0-rc.1 v0.4.0-alpha.1; do
    [[ ! "$rejected_tag" =~ $apple_only_tag_re ]] || fail "Apple-only beta tag regex accepted $rejected_tag"
done
for valid_marker in 'vortx-platforms: apple' '<!-- vortx-platforms: apple -->'; do
    grep -Eq "$apple_only_marker_re" <<<"$valid_marker" || fail "Apple-only marker regex rejected a valid declaration: $valid_marker"
done
for malformed_marker in '<!-- vortx-platforms: apple' 'vortx-platforms: apple -->'; do
    grep -Eq "$apple_only_marker_re" <<<"$malformed_marker" && fail "Apple-only marker regex accepted malformed declaration: $malformed_marker"
done
ok "Apple-only release mode accepts only beta tags and complete bare or paired markers"
require_grep "Apple-only dispatch is rejected for non-beta tags" \
    'Apple-only publication is allowed only for beta tags' "$APPLE_RELEASE_WF"
require_grep "Apple coordinator keeps the full Android checksum gate" \
    'Android checksum asset is missing' "$APPLE_RELEASE_WF"
require_grep "Apple coordinator skips Android only through its explicit Apple-only branch" \
    'if \[ "\$APPLE_ONLY" != true \]; then' "$APPLE_RELEASE_WF"
require_grep "published verifier derives Apple-only state from the release body" \
    'PLATFORM_APPLE=false' "$APPLE_RELEASE_WF"
require_grep "published verifier reads the release-body platform declaration" \
    'RELEASE_BODY=.*\.body' "$APPLE_RELEASE_WF"
require_grep "published verifier rejects Apple-only declarations on non-beta tags" \
    'Apple-only release declaration is valid only on a beta tag' "$APPLE_RELEASE_WF"
require_grep "published verifier checks the actual Android feed before downloading it" \
    'HAS_ANDROID=false' "$APPLE_RELEASE_WF"
require_grep "published verifier rejects partial Android feeds" \
    'appcast Android feed is partial or malformed' "$APPLE_RELEASE_WF"
require_grep "published verifier retains byte proof for a present inherited Android feed" \
    'if \[ "\$HAS_ANDROID" = true \]; then' "$APPLE_RELEASE_WF"
require_grep "Stable publish sends GitHub's string-valued latest mode" \
    'gh api --method PATCH -f make_latest=true' "$APPLE_RELEASE_WF"
require_grep "Publication sends a typed draft Boolean in a separate request" \
    'gh api --method PATCH -F draft=false' "$APPLE_RELEASE_WF"
require_absent "Publication and Latest must be separate proven transitions" \
    'draft=false.*make_latest=true' "$APPLE_RELEASE_WF"
require_absent "Stable publish must not encode make_latest as a JSON boolean" \
    '[-]F make_latest=true' "$APPLE_RELEASE_WF"
require_absent "numeric release objects must not use the non-existent is_latest field" '\.is_latest' "$APPLE_RELEASE_WF"
latest_identity_checks="$(grep -Fc 'repos/$GH_REPO/releases/latest' "$APPLE_RELEASE_WF")"
[[ "$latest_identity_checks" -eq 3 ]] || fail "stable publication, readiness, and verifier must each query /releases/latest"
ok "stable release identity uses the separate latest-release endpoint in every verifier"
require_grep "staged publication does not byte-compare the dynamic appcast worker" \
    'combined Apple\+Android view' "$APPLE_RELEASE_WF"
require_grep "live appcast validation binds to worker tag provenance" \
    '_generatedFromTag == \$tag' "$APPLE_RELEASE_WF"
require_grep "published-release readiness derives prerelease state from event tag" \
    'IS_PRERELEASE=false; \[\[ "\$EVENT_TAG" == \*-\* \]\] && IS_PRERELEASE=true' "$APPLE_RELEASE_WF"

event_tag_prerelease() {
    local event_tag="$1"
    local is_prerelease=false
    [[ "$event_tag" == *-* ]] && is_prerelease=true
    printf '%s\n' "$is_prerelease"
}
[[ "$(event_tag_prerelease v0.3.15)" = false ]] || fail "stable event tag did not derive prerelease=false"
[[ "$(event_tag_prerelease v0.3.14-beta.31)" = true ]] || fail "beta event tag did not derive prerelease=true"
ok "published-release readiness derives stable and beta prerelease bits from the event tag"
[[ -f "$RECOVERY_WF" ]] || fail "published feed recovery workflow is missing"
require_grep "published feed recovery uses protected release approval" 'environment: release-approval' "$RECOVERY_WF"
require_grep "published feed recovery requires immutable source commit" 'source commit must be immutable' "$RECOVERY_WF"
require_grep "published feed recovery verifies release latest identity" 'repos/\$GH_REPO/releases/latest' "$RECOVERY_WF"
require_grep "published feed recovery signs the recover action" 'action:"recover"' "$RECOVERY_WF"
require_grep "published feed recovery binds the signed target source digest" 'targetSourceSha256:\$source' "$RECOVERY_WF"
require_grep "published feed recovery CASes main source bytes" '--arg sha "\$CURRENT_SHA"' "$RECOVERY_WF"
require_grep "published feed recovery marks edge mutation attempted before the POST" 'EDGE_ATTEMPTED=1' "$RECOVERY_WF"
require_grep "published feed recovery marks source mutation attempted before the PUT" 'SOURCE_ATTEMPTED=1' "$RECOVERY_WF"
require_grep "published feed recovery compensates an edge mutation on later failure" 'rollback_edge' "$RECOVERY_WF"
require_grep "published feed recovery compensates a source mutation on later failure" 'rollback_source' "$RECOVERY_WF"
require_grep "published feed recovery traps failure after recovery" 'trap on_failure EXIT' "$RECOVERY_WF"
require_grep "published feed recovery handles ambiguous mutation acknowledgement by readback" 'recovery response was ambiguous' "$RECOVERY_WF"
require_grep "published feed recovery emits an incident for incomplete compensation" 'incident: release recovery compensation was incomplete' "$RECOVERY_WF"
require_absent "published feed recovery must never redraft a public release" 'draft=true|draft: true' "$RECOVERY_WF"
ok "published feed recovery is protected, authenticated, source-CAS-bound, and never redrafts"
[[ -f "$ANDROID_AUGMENT_WF" ]] || fail "Android feed augmentation workflow is missing"
require_grep "Android feed augmentation uses protected release approval" 'environment: release-approval' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation is read-only to repository contents" 'contents: read' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation signs the narrow coordinator action" 'action augment-android' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation binds the active receipt digest" 'expectedReceiptSha256:\$receipt' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation binds source bytes" 'expectedSourceSha256:\$source' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation binds Apple-only appcast bytes" 'expectedAppcastSha256:\$appcast' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation pins the production signer" 'FC22B87ECD9E4FA26930A1C3E227D8F7D918C646B216032B5DA820EF1AC218CA' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation validates release asset digests" '\.digest \| sub\("\^sha256:"' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation preserves Apple appcast entries" "jq -S 'del\(\.android\)'" "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation marks mutation attempted before the POST" 'MUTATION_ATTEMPTED=1' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation resolves ambiguous commits through authenticated operation status" 'action:"operation-status"' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation binds predecessor status to its exact receipt" '\.active\.generation == \$generation and \.active\.receiptSha256 == \$receipt' "$ANDROID_AUGMENT_WF"
require_grep "Android feed compensation checks the exact untouched predecessor receipt" 'if status_is_exact_predecessor "\$status"' "$ANDROID_AUGMENT_WF"
require_grep "Android feed rollback readback checks the exact predecessor receipt" 'status_is_exact_predecessor "\$readback"' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation compensates later verification failure" '^          compensate\(\)' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation verifies exact predecessor bytes after compensation" 'cmp -s "\$RUNNER_TEMP/before-appcast.json" "\$RUNNER_TEMP/compensated-appcast.json"' "$ANDROID_AUGMENT_WF"
require_grep "Android feed augmentation hard-fails incomplete compensation" 'incident: Android feed augmentation compensation was incomplete' "$ANDROID_AUGMENT_WF"
mutation_line="$(grep -n 'MUTATION_ATTEMPTED=1' "$ANDROID_AUGMENT_WF" | cut -d: -f1)"
post_line="$(grep -n 'RESPONSE=.*curl --fail-with-body' "$ANDROID_AUGMENT_WF" | head -1 | cut -d: -f1)"
[[ -n "$mutation_line" && -n "$post_line" && "$mutation_line" -lt "$post_line" ]] || fail "Android augmentation must mark mutation attempted before its POST"
ok "Android augmentation marks ambiguous mutation before the network call"
forward_status_line="$(grep -n 'FORWARD_STATUS="\$(operation_status)' "$ANDROID_AUGMENT_WF" | cut -d: -f1)"
public_convergence_line="$(grep -n 'DEADLINE=.*date.*90' "$ANDROID_AUGMENT_WF" | cut -d: -f1)"
[[ -n "$forward_status_line" && -n "$public_convergence_line" && "$forward_status_line" -lt "$public_convergence_line" ]] || fail "forward ambiguity must resolve authenticated operation status before public convergence"
ok "forward ambiguity uses authenticated operation status before public route readback"
require_absent "Android feed augmentation must not check out or mutate repository source" 'actions/checkout|contents: write|gh api --method (PUT|PATCH|DELETE)|gh release (edit|upload|delete)' "$ANDROID_AUGMENT_WF"
ok "Android feed augmentation is protected, authenticated, CAS-bound, rollbackable, and release-read-only"
grep -Eq '^    permissions:$' <<<"$verify_published_block" \
    && grep -Eq '^      contents: read$' <<<"$verify_published_block" \
    || fail "published-release verifier must hold contents: read only"
if grep -Eq 'contents:\s*write|actions/checkout' <<<"$verify_published_block"; then
    fail "published-release verifier has write authority or executes repository code"
fi
ok "published-release verifier has least privilege and runs no repository code"

# --- Full tvOS test lane stays TV-only and cannot publish ------------------------------------------
node - "$APPLE_RELEASE_WF" <<'NODE'
const fs = require('node:fs'), assert = require('node:assert/strict');
const workflow = fs.readFileSync(process.argv[2], 'utf8');
function step(name) {
    const start = workflow.indexOf('      - name: ' + name + '\n');
    assert(start >= 0, name);
    const end = workflow.indexOf('\n      - ', start + 1);
    return workflow.slice(start, end < 0 ? undefined : end);
}
for (const name of ['Build tvOS (Lite)', 'Build iOS', 'Gate iOS-simulator link + dSYM (fail closed)', 'Build macOS', 'Package the IPAs', 'Retain app dSYMs to the private symbols vault (guarded)']) {
    assert(step(name).includes('if: inputs.tvos_test_only != true'), name + ' must be excluded from TV-only tests');
}
for (const name of ['Build tvOS (Full)', 'Smoke-test tvOS launch in a simulator (fail closed)', 'Verify Apple engine artifacts (fail closed)', 'Verify tvOS device artifact metadata (fail closed)', 'Audit bundle symlinks (fail closed)']) {
    assert(!step(name).includes('if: inputs.tvos_test_only'), name + ' must remain enabled');
}
const packaging = step('Package Full tvOS test IPA');
assert(packaging.includes('unzip -tqq out/VortX-tvOS-ci.ipa'));
assert(packaging.includes('shasum -a 256 out/VortX-tvOS-ci.ipa'));
assert(!/hdiutil|VortXTVLite|VortXiOSNative/.test(packaging));
const guard = step('Constrain Full tvOS test mode to artifact-only builds');
for (const check of ['[ -z "$TEST_RELEASE_TAG" ]', '[ -z "$TEST_RELEASE_ID" ]', '[ "$TEST_PUBLISH" != "true" ]', 'exit 1']) assert(guard.includes(check));
console.log('ok: Full tvOS test lane preserves TV gates, skips other app builds, packages only TV, and refuses release writes');
const publicPackaging = step('Package the IPAs');
assert(publicPackaging.includes('set -euo pipefail'));
const payloadCleanup = publicPackaging.indexOf('rm -rf out/full/Payload');
for (const asset of ['VortX-tvOS-ci.ipa', 'VortX-tvOS-lite-ci.ipa', 'VortX-iOS-ci.ipa']) {
    const verified = publicPackaging.indexOf('unzip -tqq out/' + asset);
    assert(verified >= 0 && verified < payloadCleanup, asset + ' must verify before cleanup');
}
const inputCleanup = publicPackaging.indexOf('rm -rf app/Vendor/MPVKit-DVFEL/artifacts');
const signCheck = publicPackaging.indexOf('codesign --verify --deep --strict "$MAC_APP"');
const dmg = publicPackaging.search(/^ +bash scripts\/package-macos-dmg\.sh /m);
assert(payloadCleanup < inputCleanup && inputCleanup < signCheck && signCheck < dmg);
assert(!publicPackaging.includes('rm -rf app/build/ci-mac'));
const packager = fs.readFileSync(require('node:path').join(require('node:path').dirname(process.argv[2]), '../../scripts/package-macos-dmg.sh'), 'utf8');
const measure = packager.indexOf('SOURCE_KIB="$(du -A -l -P -s -k');
const size = packager.indexOf('DMG_MIB=');
const free = packager.indexOf('AVAILABLE_KIB="$(df -Pk');
const create = packager.indexOf('hdiutil create -volname VortX -size "${DMG_MIB}m"');
assert(measure >= 0 && measure < size && size < free && free < create);
assert(packager.includes('SOURCE_MIB * 5 + 3') && packager.includes('/ 4 + 1024'));
assert(packager.includes('"$AVAILABLE_KIB" -ge "$REQUIRED_KIB"'));
assert(packager.includes('refusing to overwrite an existing disk image'));
assert(packager.indexOf('hdiutil verify "$OUTPUT"') > create);
assert(packager.includes('hdiutil attach -readonly -nobrowse -noautoopen'));
assert(packager.includes('codesign --verify --deep --strict "$MOUNT/VortX.app"'));
assert(packager.includes('audit-bundle-symlinks.sh" "$MOUNT/VortX.app"'));
assert(packager.includes('"$MOUNT_HASH" == "$SOURCE_HASH"'));
assert(packager.includes('hdiutil detach "$MOUNT"') && packager.includes('trap cleanup EXIT'));
assert(!/rm\s+-r/.test(packager));
console.log('ok: public packaging verifies IPAs before cleanup and creates an explicitly sized, mounted and signature-verified Mac DMG');
NODE

bash -n "$REPO_ROOT/scripts/package-macos-dmg.sh"

# Keep the shared settings deployment floor and release-feed commit identity explicit.
require_grep "shared settings availability fixture runs before app packaging" \
    'app/Tests/ServerConfigViewAvailabilityTests.swift app/SourcesShared/ValueChangeObservation.swift app/SourcesShared/ServerConfigView.swift' "$APPLE_RELEASE_WF"
require_grep "shared settings fixture uses strict Swift 6 at supported iOS 16" \
    'swiftc -typecheck -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 -target arm64-apple-ios16.0' "$APPLE_RELEASE_WF"
require_grep "release feed commits retain Mamaclapper authorship" \
    'author:\{name:"Mamaclapper",email:"mamaclapper@users.noreply.github.com"\}' "$APPLE_RELEASE_WF"
require_grep "release feed commits retain Mamaclapper committer identity" \
    'committer:\{name:"Mamaclapper",email:"mamaclapper@users.noreply.github.com"\}' "$APPLE_RELEASE_WF"

# --- Workflow YAML parses --------------------------------------------------------------------------

node --test "$REPO_ROOT/scripts/tests/release-resume-contract.test.mjs"
node --test "$REPO_ROOT/scripts/tests/release-upload-provenance.test.mjs"
node --test "$REPO_ROOT/scripts/tests/release-source-recovery-contract.test.mjs"
node --test "$REPO_ROOT/scripts/tests/engine-cache-scope.test.mjs"
node --test "$REPO_ROOT/scripts/tests/pinned-ripgrep.test.mjs"
node --test "$REPO_ROOT/scripts/tests/android-feed-055-alias.test.mjs"
# Protected release refs keep their reviewed graphs. Packaging checks the selected
# AetherEngine 7.85.0 and FFmpegBuild 4.2.2 pair, with LibTrueHD absent or exact.
# Unlisted release, beta and candidate refs must fail before resolving.
python3 -B "$REPO_ROOT/scripts/tests/test_protected_apple_aether.py"
# The hosted beta checker itself: every protected tag's gates, the raw transport capability probe and the
# preflight receipts. The frozen release trees it reads must be present (source-contracts.yml fetches them).
python3 -B "$REPO_ROOT/scripts/tests/test_ci_direct_beta.py"
python3 -B "$REPO_ROOT/scripts/tests/test_ci_direct_beta_preflight.py"

# --- One reviewed Xcode for every Apple lane that builds the app ------------------------------------
# Exactly Xcode 27.2 build 27B52 with the 27.2 SDKs, selected by its real path, with no newest-Xcode sort,
# no xcode-select -p fallback and no glob that could admit a preview or the image default.
readonly SELECT_XCODE="$REPO_ROOT/scripts/select-release-xcode.sh"
bash -n "$SELECT_XCODE"
require_grep "release Xcode pin names the exact app" '^readonly XCODE_APP=/Applications/Xcode_27\.2\.app$' "$SELECT_XCODE"
require_grep "release Xcode pin names the exact version" '^readonly XCODE_VERSION=27\.2$' "$SELECT_XCODE"
require_grep "release Xcode pin names the exact build" '^readonly XCODE_BUILD=27B52$' "$SELECT_XCODE"
require_grep "release Xcode pin names the exact SDK version" '^readonly SDK_VERSION=27\.2$' "$SELECT_XCODE"
require_grep "release Xcode pin checks all five platform SDKs" \
    '^readonly SDKS=\(appletvos appletvsimulator iphoneos iphonesimulator macosx\)$' "$SELECT_XCODE"
require_absent "release Xcode pin never sorts installed Xcodes" 'sort -V' "$SELECT_XCODE"
require_absent "release Xcode pin has no xcode-select -p fallback" 'xcode-select -p' "$SELECT_XCODE"
require_absent "release Xcode pin never globs installed Xcodes" 'Xcode_\*|Xcode_\[' "$SELECT_XCODE"
python3 -B "$REPO_ROOT/scripts/tests/test_select_release_xcode.py"
# Each lane that builds the app runs on the arm64 xcode-27 image and selects the pinned Xcode as the first
# step after checkout, so no swiftc or xcodebuild call can reach the image default first.
python3 - "$REPO_ROOT" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
LANES = (
    (".github/workflows/release-packaging-validation.yml", "apple-shell-packaging", "Select the pinned release Xcode"),
    (".github/workflows/source-contracts.yml", "apple-policies", "Select the pinned release Xcode"),
    # Dispatch only, but it compiles current app sources with swiftc too.
    (".github/workflows/source-contracts.yml", "apple-hotfix-checks", "Select the pinned release Xcode"),
    # The hosted beta checkers freeze this historical step name; it now runs the shared exact selection.
    (".github/workflows/release-tvos.yml", "build-tvos", "Select the newest Xcode on the runner"),
)
TOOLCHAIN = re.compile(r"\b(?:swiftc|xcodebuild|xcrun)\b|test-native-watched-retry\.sh|test-native-migration-phase-a\.sh")
for path, job, name in LANES:
    text = (root / path).read_text()
    match = re.search(r"^  " + re.escape(job) + r":\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text, re.M | re.S)
    assert match, f"{path}: missing job {job}"
    block = match.group(1)
    assert re.findall(r"^    runs-on: (.+)$", block, re.M) == ["xcode-27"], f"{job} must run on xcode-27"
    # Comments never count as toolchain calls.
    code = "\n".join(line for line in block.split("\n    steps:\n", 1)[1].splitlines()
                     if not line.lstrip().startswith("#"))
    steps = re.split(r"(?m)^      - ", code)[1:]
    checkout = next(index for index, step in enumerate(steps) if step.startswith("uses: actions/checkout@"))
    select = steps[checkout + 1]
    assert select.startswith(f"name: {name}\n"), f"{job}: the first step after checkout must be '{name}'"
    assert "bash scripts/select-release-xcode.sh" in select, f"{job}: '{name}' must run the shared selection"
    assert sum("select-release-xcode.sh" in step for step in steps) == 1, f"{job}: select the Xcode once"
    for step in steps[:checkout + 1]:
        assert not TOOLCHAIN.search(step), f"{job}: a toolchain step runs before the Xcode selection"
    for step in steps:
        assert "sort -V" not in step and "xcode-select -p" not in step, f"{job}: no other Xcode selection"
    print(f"ok: {job} runs on xcode-27 and selects the pinned Xcode first after checkout")
PY
# The release build holds the toolchain and its products to the exact pin, not to a floor.
show_toolchain="$(awk '/^      - name: Show toolchain$/ {step=1; print; next} step && /^      - / {exit} step {print}' "$APPLE_RELEASE_WF")"
tvos_metadata="$(awk '/^      - name: Verify tvOS device artifact metadata \(fail closed\)$/ {step=1; print; next} step && /^      - / {exit} step {print}' "$APPLE_RELEASE_WF")"
require_grep "release build requires exactly Xcode 27.2" '^          XCODE_REQUIRED="27\.2"$' <(printf '%s\n' "$show_toolchain")
require_grep "release build requires exactly build 27B52" '^          XCODE_BUILD_REQUIRED="27B52"$' <(printf '%s\n' "$show_toolchain")
require_grep "release build requires exactly tvOS SDK 27.2" '^          TVOS_SDK_REQUIRED="27\.2"$' <(printf '%s\n' "$show_toolchain")
require_grep "release build compares the whole xcodebuild -version output" \
    'if \[ "\$XCODE_INFO" != "Xcode \$XCODE_REQUIRED"' <(printf '%s\n' "$show_toolchain")
require_grep "packaged tvOS executables carry exactly tvOS SDK 27.2" '^          TVOS_SDK_REQUIRED="27\.2"$' <(printf '%s\n' "$tvos_metadata")
require_grep "packaged tvOS executables compare their SDK exactly" 'if \[ "\$sdk" != "\$TVOS_SDK_REQUIRED" \]' <(printf '%s\n' "$tvos_metadata")
require_grep "packaged tvOS executables keep the 18.0 deployment floor" '^          EXPECTED_MINOS="18\.0"$' <(printf '%s\n' "$tvos_metadata")
require_grep "packaged VortXTV loads MetalFX only weakly" \
    '^          assert_metalfx_weak_only "VortXTV" "app/build/ci/Build/Products/Release-appletvos/VortXTV\.app"$' <(printf '%s\n' "$tvos_metadata")
require_grep "packaged VortXTVLite loads MetalFX only weakly" \
    'assert_metalfx_weak_only "VortXTVLite" "app/build/ci-lite/Build/Products/Release-appletvos/VortXTVLite\.app"$' <(printf '%s\n' "$tvos_metadata")
require_grep "a strong MetalFX load fails the release" "grep -qvx 'LC_LOAD_WEAK_DYLIB'" <(printf '%s\n' "$tvos_metadata")
for toolchain_step in "$show_toolchain" "$tvos_metadata"; do
    require_absent "release toolchain checks keep no at-least floor" 'XCODE_FLOOR|TVOS_SDK_FLOOR|version_at_least' \
        <(printf '%s\n' "$toolchain_step")
done
# The tvOS launch smoke boots the simulator runtime that equals the exact tvOS SDK the toolchain step verified,
# never merely the newest one installed, and still refuses a runtime below the 18.0 app floor. Only the
# device selection runs here, with simctl replaced by a fixture: never the step's cleanup trap, which deletes
# simulator runtimes.
python3 - "$APPLE_RELEASE_WF" <<'PY'
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

workflow = Path(sys.argv[1]).read_text()
build = re.search(r"^  build-tvos:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", workflow, re.M | re.S).group(1)


def step(name):
    match = re.search(r"^      - name: " + re.escape(name) + r"\n(.*?)(?=^      - |\Z)", build, re.M | re.S)
    assert match, f"missing build-tvos step: {name}"
    return match.group(1)


SMOKE = "Smoke-test tvOS launch in a simulator (fail closed)"
environment, body = step(SMOKE).split("        run: |\n", 1)
script = "\n".join(line[10:] if line.startswith("          ") else line for line in body.splitlines()) + "\n"
END = 'echo "selected tvOS $SIM_RUNTIME simulator: $SIM_NAME ($SIM_UDID)"\n'
selection = script[script.index("version_at_least() {"):script.index(END) + len(END)]
assert not re.search(r"\b(?:rm|sudo|trap|xcodebuild)\b", selection), "the selection fragment must stay side effect free"
assert 'version_at_least "$SIM_RUNTIME" "18.0"' in selection, "the 18.0 app floor check stays"


def runtime(version):
    return "com.apple.CoreSimulator.SimRuntime.tvOS-" + version.replace(".", "-")


def device(udid, available=True):
    return {"udid": udid, "name": "Apple TV " + udid, "isAvailable": available}


def select(devices, sdk):
    with tempfile.TemporaryDirectory() as temporary:
        tools = Path(temporary)
        (tools / "devices.json").write_text(json.dumps({"devices": devices}))
        xcrun = tools / "xcrun"
        xcrun.write_text('#!/bin/bash\n[ "$*" = "simctl list devices available -j" ] || exit 97\n'
                         'cat "$(dirname "$0")/devices.json"\n')
        xcrun.chmod(0o755)
        return subprocess.run(["bash", "-c", "set -euo pipefail\n" + selection],
                              env={"PATH": f"{tools}:/usr/bin:/bin", "TVOS_SDK": sdk},
                              capture_output=True, text=True, timeout=60)


installed = {runtime("26.0"): [device("OLDER")], runtime("27.2"): [device("EXACT")],
             runtime("28.0"): [device("NEWER")], "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [device("PHONE")]}
result = select(installed, "27.2")
assert result.returncode == 0, result.stdout + result.stderr
assert "selected tvOS 27.2 simulator: Apple TV EXACT (EXACT)" in result.stdout, result.stdout
missing = {key: value for key, value in installed.items() if key != runtime("27.2")}
for devices in (missing, {**installed, runtime("27.2"): []}, {**installed, runtime("27.2"): [device("EXACT", False)]}):
    result = select(devices, "27.2")
    assert result.returncode != 0, result.stdout
    assert "::error::no tvOS 27.2 simulator runtime" in result.stdout, result.stdout + result.stderr
result = select(installed, "")
assert result.returncode != 0 and "::error::" in result.stdout, "an empty toolchain SDK output must fail"
result = select({runtime("17.4"): [device("FLOOR")]}, "17.4")
assert result.returncode != 0 and "below the app floor 18.0" in result.stdout, result.stdout + result.stderr
# The SDK comes from the toolchain step, which verified it, and that step runs first.
assert "\n          TVOS_SDK: ${{ steps.toolchain.outputs.tvos_sdk }}\n" in environment, "smoke must read the verified SDK"
toolchain = step("Show toolchain")
assert toolchain.startswith("        id: toolchain\n"), "the toolchain step keeps its id"
assert '\n          echo "tvos_sdk=$TVOS_SDK" >> "$GITHUB_OUTPUT"\n' in toolchain, "the toolchain step outputs its SDK"
assert build.index("      - name: Show toolchain\n") < build.index(f"      - name: {SMOKE}\n")
print("ok: tvOS launch smoke boots the runtime equal to the verified tvOS SDK, never the newest, above the 18.0 floor")
PY
# Hosted Apple builds use the arm64 Xcode 27 image selected for the current AetherEngine graph.
# grep exits 1 only when it read every workflow and found no match; a match (0) or a read error (2) fails.
intel_runner_status=0
grep -rEq 'runs-on: *macos-[0-9]+-intel' "$REPO_ROOT/.github/workflows" || intel_runner_status=$?
[ "$intel_runner_status" -eq 1 ] || fail "no workflow runs on an Intel macOS image"
ok "no workflow runs on an Intel macOS image"
# Swift source tests compile with the Xcode the job selected (DEVELOPER_DIR), never a hardcoded app path. Each
# holds that refusal rule itself, so a change to it re-runs the source contracts on pull requests and on main.
readonly SOURCE_CONTRACTS_WF="$REPO_ROOT/.github/workflows/source-contracts.yml"
source_contract_paths() {
    awk -v trigger="  $1:" '$0 == trigger {list=1; next} /^  [a-z_-]+:$/ {list=0} list && /^      - "/' "$SOURCE_CONTRACTS_WF"
}
pull_request_paths="$(source_contract_paths pull_request)"
push_paths="$(source_contract_paths push)"
[ -n "$pull_request_paths" ] && [ -n "$push_paths" ] || fail "source-contracts.yml path filters not found"
for swift_test in test-native-qr-join.cjs test-subtitle-mount-owner.cjs test-tv-upnext-precheck.cjs; do
    require_absent "$swift_test uses the selected Xcode" '/Applications/Xcode\.app' "$REPO_ROOT/scripts/$swift_test"
    require_grep "$swift_test reads DEVELOPER_DIR" 'process\.env\.DEVELOPER_DIR' "$REPO_ROOT/scripts/$swift_test"
    require_grep "$swift_test re-runs source contracts on pull requests" "^      - \"scripts/${swift_test//./\\.}\"\$" \
        <(printf '%s\n' "$pull_request_paths")
    require_grep "$swift_test re-runs source contracts on main" "^      - \"scripts/${swift_test//./\\.}\"\$" \
        <(printf '%s\n' "$push_paths")
done
# In CI an unset DEVELOPER_DIR (no Xcode selection) fails the Swift source test before anything compiles.
developer_dir_status=0
developer_dir_output="$(cd "$REPO_ROOT" && env -u DEVELOPER_DIR GITHUB_ACTIONS=true node scripts/test-native-qr-join.cjs 2>&1)" ||
    developer_dir_status=$?
[ "$developer_dir_status" -ne 0 ] && grep -q 'DEVELOPER_DIR is unset: select the release Xcode first' <<<"$developer_dir_output" ||
    fail "Swift source tests refuse to run in CI without the selected Xcode"
ok "Swift source tests refuse to run in CI without the selected Xcode"

if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
    for wf in "$RELEASE_WF" "$VALIDATION_WF" "$ANDROID_CI_WF" "$APPLE_RELEASE_WF" "$RECOVERY_WF" "$ANDROID_AUGMENT_WF" "$CODEQL_WF"; do
        python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$wf" \
            || fail "$(basename "$wf") is not valid YAML"
        ok "$(basename "$wf") parses as valid YAML"
    done
else
    printf 'skip: pyyaml unavailable; YAML syntax not re-checked\n'
fi

printf 'all release orchestration contract tests passed\n'

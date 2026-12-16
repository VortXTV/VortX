#!/usr/bin/env bash
set -euo pipefail

# Use the same compiler, dependency graph and source sets as the two Android apps.
# Keep these tests offline and independent of a packaged APK or a running device.
cd "$(dirname "$0")/../android"
if [[ -n "${VORTX_TEST_JAVA:-}" ]]; then
    export JAVA_HOME
    JAVA_HOME="$(cd "$(dirname "$VORTX_TEST_JAVA")/.." && pwd -P)"
fi
filters=()
for suite in \
    engine.NativeSearchBatchTest \
    engine.NativeProviderBatchTest \
    engine.VortxResourceFailureTest \
    engine.VortxResourceAddonIdentityTest \
    player.PlayerSourceSwitchingTest \
    player.PlayerRecoveryParityTest \
    ui.viewmodel.EpisodeResolutionBudgetTest \
    ui.viewmodel.PlaybackResolveFenceTest; do
    filters+=(--tests "com.vortx.android.$suite")
done

exec ./gradlew --offline --no-daemon --no-parallel --max-workers=1 \
    -Pkotlin.compiler.execution.strategy=in-process \
    :app:testPlayDebugUnitTest --rerun "${filters[@]}" \
    :app:testFullDebugUnitTest --rerun "${filters[@]}"

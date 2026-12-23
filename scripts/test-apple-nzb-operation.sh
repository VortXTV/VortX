#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
nzb_operation_dir=$(mktemp -d app/build/apple-nzb-operation.XXXXXX)
printf 'Apple NZB operation evidence: %s\n' "$nzb_operation_dir"
baseline_flag=()
additional_sources=()
protected_test=0
if [[ ${1:-} == --protected ]]; then
  protected_test=1
  shift
fi
warm_baseline=""
fallback_baseline=""
if [[ ${1:-} == --warm-baseline ]]; then
  warm_baseline=$2
  shift 2
fi
if [[ ${1:-} == --fallback-baseline ]]; then
  fallback_baseline=$2
  shift 2
fi
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
swift_language=6
if [[ $# -gt 0 || -n $warm_baseline || -n $fallback_baseline ]]; then
  swift_language=5
  printf '%s\n' 'Historical mixed-source compatibility run; NOT current Swift 6 migration proof.'
fi
swift_flags=(-parse-as-library -swift-version "$swift_language" -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk"
  -module-cache-path "$nzb_operation_dir/module-cache")
if [[ $# -gt 0 ]]; then
  git show "$1:app/SourcesShared/UsenetNodeClient.swift" > "$nzb_operation_dir/client.swift"
  baseline_flag=(-D NZB_OPERATION_BASELINE)
else
  cp app/SourcesShared/UsenetNodeClient.swift "$nzb_operation_dir/client.swift"
  baseline_flag=(-D NZB_OPERATION_FIXTURE)
  if [[ -n $warm_baseline ]]; then baseline_flag+=(-D NZB_WARM_CAPTURE_BASELINE); fi
  {
    printf '%s\n' 'import Foundation'
    printf '%s\n' '#if !VORTX_PROTECTED_CONTROL_TEST' 'enum UsenetViewerFence { static func capture() -> (@Sendable () -> Bool)? { { true } } }' '#endif'
    sed -n '/^enum UsenetLocalResolver {/,/^\/\/ MARK: - Settings screen/p' app/SourcesShared/UsenetProvider.swift | sed '$d'
    sed -n '/^struct DebridPlaybackRef: /,/^}/p' app/SourcesShared/DebridResolver.swift
    # Exercise the actual receipt code, backed only by the in-memory fixture.
    printf '%s\n' 'import CryptoKit' '@MainActor final class DebridKeys { static let shared = DebridKeys(); var revision: UInt64 = 0 }' 'extension CredentialScopeRegistry.Capture { var namespace: String { generation.uuidString } }' 'enum DebridResolve {'
    sed -n '/^    @TaskLocal static var submissionOwner:/p' app/SourcesShared/DebridResolver.swift
    printf '%s\n' '}'
    sed -n '/^enum Keychain {/,/^}/p' app/Tests/DebridPlayAuthorityTests.swift
    printf '%s\n' 'extension FixtureStream {'
    sed -n '/^    struct IndexerEvidence: /,/^    }/p' app/SourcesShared/CoreModels.swift
    printf '%s\n' '}'
    sed -n '/^struct DebridProviderEvidence:/,/^}/p' app/SourcesShared/DebridResolver.swift
    sed -n '/^struct DebridProviderSnapshot:/,/^}/p' app/SourcesShared/DebridResolver.swift
    printf '%s\n' 'extension FixtureEvidenceCache {'
    sed -n '/^    func providerEvidence(for stream:/,/^    }/p' app/SourcesShared/DebridResolver.swift
    printf '%s\n' '}'
    sed -n '/^enum DebridSubmissionReceipt {/,/^}/p' app/SourcesShared/DebridResolver.swift
    printf '%s\n' 'actor CoordinatorFixture {' \
      'static let resolveTimeout: Duration = .seconds(5)' \
      'static let shared = CoordinatorFixture()' \
      'let warmGate: FixtureWarmGate?; let failureGate: FixtureWarmGate?; let savedServers: [UsenetProviderServer]?' \
      'init(warmGate: FixtureWarmGate? = nil, failureGate: FixtureWarmGate? = nil, savedServers: [UsenetProviderServer]? = []) { self.warmGate = warmGate; self.failureGate = failureGate; self.savedServers = savedServers }' \
      'func warmIfNeeded() async { await warmGate?.wait() }' \
      'var hasUsenetResolver: Bool { get async { true } }' \
      'var torboxUsenet: FixtureCloudResolver? { FixtureCloudResolver.shared }' \
      'func recordBreakerFailure(_ error: Error, provider: String, sourceID: String, phase: ProviderCircuitBreaker.Phase) async {}' \
      'func currentAuthorityCapture() -> CredentialScopeRegistry.Capture? { CredentialScopeRegistry.shared.capture() }' \
      'var latestCredentialRevision: UInt64 { 0 }' \
      'func isCurrent(_ capture: CredentialScopeRegistry.Capture, revision: UInt64) -> Bool { CredentialScopeRegistry.shared.isCurrent(capture) }' \
      'func runProvider<T: Sendable>(capture: CredentialScopeRegistry.Capture, revision: UInt64, operation: @Sendable () async throws -> T) async throws -> T { do { return try await operation() } catch { await failureGate?.wait(); throw error } }'
    sed -n '/^    static func shouldRecordProviderFailure(/,/^    }/p' app/SourcesShared/DebridResolver.swift
    sed -n '/^    private final class UsenetAttempt {$/,/^    }/p' app/SourcesShared/DebridResolver.swift
    sed -n '/^    private func claimSubmission(/,/^    }/p' app/SourcesShared/DebridResolver.swift
    sed -n '/^    private func continuingOwner(/,/^    }/p' app/SourcesShared/DebridResolver.swift
    if [[ -n $warm_baseline ]]; then
      # Original actor entry/signature, warm-before-capture order, and local-create block, not a
      # simulation of the new ownership policy. Other provider branches are inert fixture seams.
      sed -n '/    func resolvedPlaybackRef(/,/        let selectionEpisode = episode.map/p' "$warm_baseline" | sed '$d'
      printf '%s\n' 'let selectionEpisode = episode; let nzb = stream.usenetURLs[0]'
      awk '/    func resolvedPlaybackRef\(/ { in_method = 1 }
           in_method && /            await warmIfNeeded\(\)/ { remaining = 3 }
           remaining { print; remaining--; if (remaining == 0) exit }' "$warm_baseline"
    else
      if [[ -n $fallback_baseline ]]; then
        # Old worker, with only the new argument's shape added (unused). No owner checks supplied.
        sed -n '/    func resolveUsenet(nzbUrl:/,/^    }/p' "$fallback_baseline" \
          | sed '1s/) async throws -> URL {/, inheritedNativeOwner: UsenetLocalResolver.NativeOwner? = nil, wait: TorBoxUsenetWait? = nil) async throws -> URL {/'
      else
        sed -n '/    func resolveUsenet(nzbUrl:/,/^    }/p' app/SourcesShared/DebridResolver.swift
      fi
      sed -n '/^enum TorBoxUsenetCacheGate {/,/^}/p' app/SourcesShared/DebridResolver.swift
      printf '%s\n' 'var hasAnyResolver: Bool { get async { true } }'
      sed -n '/^    enum WatchResolution:/,/^    }/p' app/SourcesShared/DebridResolver.swift
      printf '%s\n' '    @MainActor'
      sed -n '/^    func resolveFirstPlayable(/,/^    }/p' app/SourcesShared/DebridResolver.swift
      sed -n '/    enum ExplicitUsenetResolution:/,/^    }/p' app/SourcesShared/DebridResolver.swift
      sed -n '/    func resolveExplicitUsenetPlayback(/,/^    }/p' app/SourcesShared/DebridResolver.swift
      sed -n '/    @MainActor func recoverUsenetPlayback(/,/^    }/p' app/SourcesShared/DebridResolver.swift
      sed -n '/    @MainActor func resolvedPlaybackRef(/,/^    }/p' app/SourcesShared/DebridResolver.swift
      sed -n '/    private func warmNativeUsenet(/,/^    }/p' app/SourcesShared/DebridResolver.swift
      # Count entry on the coordinator actor, before installed-service and scoped resolution.
      printf '%s\n' 'private(set) var resolverEntries = 0'
      sed -n '/    private func resolvePlaybackRef(/,/        let selectionEpisode = episode.map/p' app/SourcesShared/DebridResolver.swift \
        | sed '$d; s/^        let origin = stream.installedServiceID$/        resolverEntries += 1; let origin = stream.installedServiceID/'
      printf '%s\n' 'let selectionEpisode = episode'
      sed -n '/^        if stream.url == nil,$/,/^            var nativeFallbackOwner: UsenetLocalResolver.NativeOwner?/p' app/SourcesShared/DebridResolver.swift
      sed -n '/            let ownsNativeAttempt = /,/            let usenetRevision = latestCredentialRevision/p' \
        app/SourcesShared/DebridResolver.swift \
        | sed '/^[[:space:]]*#else$/,/^[[:space:]]*#endif$/d; /^[[:space:]]*#if/d; /^[[:space:]]*#endif/d'
      rg -Fq 'if resumingCloudJob { nativeFallbackOwner = nativeOwner }' app/SourcesShared/DebridResolver.swift
      sed -n '/            let resolverAtCapture = /,/            if resumingCloudJob { nativeFallbackOwner = nativeOwner }/p' app/SourcesShared/DebridResolver.swift
    fi
    if [[ -n $warm_baseline ]]; then
      printf '%s\n' 'let usenetSavedServers = savedServers ?? []' 'do {'
      sed -n '/                    let nativeOwnerIsCurrent = /,/usenetRoute: local.route, nativeUsenetLease: local.nativeLease)/p' "$warm_baseline"
      printf '%s\n' '}' 'return nil' '} catch { return nil }' '}' '}'
    else
      # Actual local result/error and cloud fallback, including the inherited-owner worker.
      sed -n '/            let torBoxHasItCached = /,/        \/\/ Raw torrent only:/p' \
        app/SourcesShared/DebridResolver.swift | sed '$d; /^[[:space:]]*#endif/d; /^[[:space:]]*#if !VORTX_NO_EMBEDDED_SERVER$/d; s/UsenetProviderStore.loadEnabledServers(ownerCapture: usenetCapture)/savedServers/'
      printf '%s\n' 'return nil' '}' '}'
    fi
  } > "$nzb_operation_dir/resolver.swift"
  additional_sources=("$nzb_operation_dir/resolver.swift" app/Tests/AppleNZBOwnerFixture.swift
    app/SourcesShared/PlaybackPreparationState.swift
    app/SourcesShared/InstalledDebridAccess.swift app/SourcesShared/UsenetStreamValidation.swift app/SourcesShared/UsenetProviderConfiguration.swift
    app/SourcesShared/UsenetRoutingPolicy.swift app/SourcesShared/UsenetIndexerRefusals.swift
    app/SourcesShared/UsenetPlaybackDiagnostics.swift app/SourcesShared/UsenetReleaseMemory.swift
    app/SourcesShared/UsenetReleaseOutcomes.swift app/SourcesShared/TorBoxUsenetWait.swift)
fi
{
  printf '%s\n' 'import Foundation' '@MainActor final class PlaybackHooks {'
  if [[ $# -gt 0 ]]; then
    printf '%s\n' 'struct Reference { let nativeUsenetLease: UsenetNodeClient.OperationLease? }'
  else
    printf '%s\n' 'typealias Reference = DebridPlaybackRef'
  fi
  printf '%s\n' 'struct Pending { let debridRef: Reference? }' \
    'var curDebridRef: Reference?' 'var pendingAdvance: Pending?' \
    'func replacementCallback() -> (UsenetNodeClient.OperationLease?, UsenetNodeClient.OperationLease?) -> Void {'
  if [[ $# -gt 0 ]]; then
    printf '%s\n' 'return { _, _ in }'
  else
    sed -n '/.onValueChange(of: curDebridRef?.nativeUsenetLease)/,/^        }/p' app/Sources/PlayerScreen.swift \
      | sed '1c\
return { oldLease, newLease in'
  fi
  printf '%s\n' '}'
  for method in presentTerminalLoadFailure leavePlayback; do
    printf 'func %s() {\n' "$method"
    if [[ $# -eq 0 ]]; then
      sed -n "/func $method()/,/^    }/p" app/Sources/PlayerScreen.swift \
        | sed -n '/nativeUsenetLease?.close()/p'
    fi
    printf '%s\n' '}'
  done
  printf '%s\n' '}'
} > "$nzb_operation_dir/hooks.swift"
# TV and handheld hooks must remain equivalent in lease behavior. Only the observed-value
# header differs: the iOS16-compatible helper supplies the previous value explicitly on newer OSes.
if [[ $# -eq 0 ]]; then
  rg -Fq '.onValueChange(of: curDebridRef?.nativeUsenetLease) { oldLease, newLease in' app/Sources/PlayerScreen.swift
  rg -Fq '.onChange(of: curDebridRef?.nativeUsenetLease) { oldLease, newLease in' app/SourcesTV/TVPlayerView.swift
  rg -Fq 'onChange(of: value, initial: false, action)' app/SourcesShared/ValueChangeObservation.swift
  rg -Fq 'onChange(of: value) { [value] newValue in action(value, newValue) }' app/SourcesShared/ValueChangeObservation.swift
  for method in presentTerminalLoadFailure leavePlayback; do
    diff -u \
      <(sed -n "/func $method()/,/^    }/p" app/Sources/PlayerScreen.swift | sed -n '/nativeUsenetLease?.close()/p') \
      <(sed -n "/func $method()/,/^    }/p" app/SourcesTV/TVPlayerView.swift | sed -n '/nativeUsenetLease?.close()/p')
  done
  diff -u \
    <(sed -n '/.onValueChange(of: curDebridRef?.nativeUsenetLease)/,/^        }/p' app/Sources/PlayerScreen.swift | sed '1d') \
    <(sed -n '/.onChange(of: curDebridRef?.nativeUsenetLease)/,/^        }/p' app/SourcesTV/TVPlayerView.swift | sed '1d')
fi
if [[ $# -eq 0 && -z $warm_baseline && -z $fallback_baseline ]]; then
  for marker in 'enum UsenetLocalResolver {' 'enum TorBoxUsenetCacheGate {' 'func resolvedPlaybackRef(' 'func recoverUsenetPlayback(' 'nativeUsenetLease: local.nativeLease'; do
    rg -Fq "$marker" "$nzb_operation_dir/resolver.swift"
  done
  rg -Fq 'let ownsNativeAttempt = !services.contains(.torBox) || !TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)' "$nzb_operation_dir/resolver.swift"
  [[ $(rg -Fc 'let torBoxHasItCached = services.contains(.torBox) && TorBoxUsenetCacheGate.isCached(nzb, confirmed: confirmedUsenetURLs, marked: torBoxCachedUsenetURLs)' "$nzb_operation_dir/resolver.swift") == 1 ]]
  rg -Fq 'claimFallbackCreate(nzbURL: nzb' "$nzb_operation_dir/resolver.swift"
  rg -Fq 'if !allowCloudCreate, !resumingCloudJob { attempt?.cloudWithheld = true }' "$nzb_operation_dir/resolver.swift"
  [[ $(rg -Fc 'let resolverAtCapture = services.contains(.torBox) ? torboxUsenet : nil' "$nzb_operation_dir/resolver.swift") == 1 ]]
  rg -Fq 'return { oldLease, newLease in' "$nzb_operation_dir/hooks.swift"
  rg -Fq 'oldLease?.close()' "$nzb_operation_dir/hooks.swift"
  rg -Fq 'UsenetProviderStore.loadEnabledServers(ownerCapture: usenetCapture)' app/SourcesShared/DebridResolver.swift
  rg -Fq 'savedServers' "$nzb_operation_dir/resolver.swift"
fi
if [[ $protected_test == 1 ]]; then
  # Keep production lifecycle, owner checks, provider routing and request parsing. Only the
  # linked C ABI, filesystem root and the surrounding app services are inert on the host.
  sed '1d;$d;/^import VortxEngine$/d;s/ProtectedNzbControl.linked()/MobileProbe.linked()/g;s/ProtectedNzbControl.protectedFeatures/MobileProbe.protectedFeatures/g;s/NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first/ProcessInfo.processInfo.environment["VORTX_TEST_NATIVE_CACHES"]/g' \
    app/SourcesShared/VortxNativeServer.swift > "$nzb_operation_dir/MobileServer.swift"
  {
    printf '%s\n' 'import Foundation' 'import os'
    sed -n '/^private final class Fixture:/,/^}/p' app/Tests/ProtectedNzbControlTests.swift | sed '1s/private //'
    printf '%s\n' 'extension UsenetProviderStore {' '@MainActor'
    sed -n '/^    static func save(_ list: UsenetProviderServerList, ownerCapture/,/^    }/p' app/SourcesShared/UsenetProvider.swift
    printf '%s\n' '@MainActor'
    sed -n '/^    static func clear(ownerCapture/,/^    }/p' app/SourcesShared/UsenetProvider.swift
    printf '%s\n' '}' 'enum StremioServer {' 'static var nativeTransportBase: String? { VortxNativeServer.publishedBaseURL }'
    sed -n '/    static var usenetEndpoint:/,/^    }/p' app/SourcesShared/StremioServer.swift
    printf '%s\n' '}'
    # Keep the exact source-list owner capture and the Settings receipt path
    # under strict concurrency checks. Only style tokens and surrounding UI
    # actions are inert in this harness.
    printf '%s\n' 'import SwiftUI' '@MainActor final class HistorySourceFixture {'
    sed -n '/^    private lazy var releaseLookups: UsenetReleaseLookups = {$/,/^    }()$/p' app/SourcesShared/SourceListModel.swift
    printf '%s\n' 'func source() -> UsenetReleaseLookups { releaseLookups }' '}' \
      '@MainActor struct HistorySettingsFixture: View {' 'var body: some View { rememberedReleasesSection }'
    sed -En '/^    @State private var (ownerCapture|statusMessage|isError|rememberedReleases|forgetOrigin|forgetRequest)/p' \
      app/SourcesShared/UsenetProvider.swift
    printf '%s\n' 'func boundaryReset() {}' 'func fail(_ message: String) {}' 'func loadHistoryOrigin() {'
    sed -n '/^        forgetOrigin = nil$/,/^        }$/p' app/SourcesShared/UsenetProvider.swift
    printf '%s\n' '}'
    sed -n '/^    private static var rememberedReleasesNote: String {$/,/^    }$/p; /^    private var rememberedReleasesSection:/,/^    }$/p; /^    private static var engineMayRemember:/,/^    }$/p; /^    private static func forgetEngineReleases()/,/^    }$/p' \
      app/SourcesShared/UsenetProvider.swift | sed 's/Theme.Space.md/10/g;s/Theme.Typography.label/Font.body/g;s/Theme.Palette.textTertiary/Color.secondary/g;s/ChipButtonStyle(selected: false)/PlainButtonStyle()/g'
    printf '%s\n' '}'
    # Read through the common AV/Aether/MPV coordinator, then exercise the
    # delayed MPV load after the first-mount read has already returned.
    printf '%s\n' '@MainActor final class SurfaceFixture {' 'weak var nativePlaybackLease: UsenetNodeClient.OperationLease?' \
      'private var requestedPlayURL: URL?'
    sed -n '/^        var playUrl : URL?/,/^        var playHeaders:/p' app/Sources/Player/MPVMetalPlayerView.swift | sed '$d'
    printf '%s\n' 'var player: (any PlayerEngine)?' \
      'var onPropertyChange: ((any PlayerEngine, String, Any?, PlayerLoadToken) -> Void)?'
    sed -n '/^        func propertyChange(propertyName:/,/^        }/p' app/Sources/Player/MPVMetalPlayerView.swift
    printf '%s\n' '}' 'typealias PlayerLoadToken = Int' 'enum PlayerLoadProvenanceState {'
    sed -n '/^    static func accepts(callbackToken:/,/^    }/p' app/SourcesShared/CoreModels.swift
    printf '%s\n' '}' '@MainActor protocol PlayerEngine { var activeLoadToken: PlayerLoadToken? { get } }' \
      '@MainActor protocol PlexMultipartDecoder { var multipartPlayback: NoMultipart? { get } }' \
      'struct NoMultipart { func event(_ name: String, data: Any?, token: Int, on: any PlexMultipartDecoder) -> (String, Any?)? { fatalError("unexpected Plex event") } }' \
      '@MainActor class TestEngine: PlayerEngine { let activeLoadToken: Int? = 1; var nativeMediaAdmission: (@Sendable () -> Bool)? }' \
      'final class AVPlayerEngineController: TestEngine {}' 'final class MPVMetalViewController: TestEngine {}'
    sed -n '/^struct UsenetMediaGapRow: View {$/,/^}/p' app/SourcesShared/UsenetProvider.swift
    printf '%s\n' 'extension GapHostFixture {'
    sed -n '/^    private func callbackBelongsToCommittedMedia(/,/^    }/p' app/Sources/PlayerScreen.swift
    sed -n '/^    private var selectedMissingParts: Int? {$/,/^    }/p' app/Sources/PlayerScreen.swift \
      | sed 's/private var selectedMissingParts/var handheldMissingParts/'
    sed -n '/^    private var selectedMissingParts: Int? {$/,/^    }/p' app/SourcesTV/TVPlayerView.swift \
      | sed 's/private var selectedMissingParts/var tvMissingParts/'
    printf '%s\n' '}'
    printf '%s\n' '@MainActor final class DelayedMountFixture {' \
      'weak var nativePlaybackLease: UsenetNodeClient.OperationLease?' 'var playUrl: URL?' 'var loaded: URL?' \
      'var playStartOrigin: Double?' 'var playHeaders: [String: String]?' 'var playUrlLive = false' \
      'var playAudioSidecarURL: URL?' 'func configureLoadStartOrigin(seconds: Double) {}' \
      'func loadFile(_ url: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?) { loaded = url }' \
      'weak var acceptedPlaybackLease: UsenetNodeClient.OperationLease?'
    sed -n '/^    private func admitsNativeLoad(/,/^    }/p' app/Sources/Player/MPVMetalViewController.swift | sed '1s/private //'
    printf '%s\n' 'func mount() {'
    sed -n '/^        if let url = playUrl[ ,]/,/^        }/p' app/Sources/Player/MPVMetalViewController.swift
    printf '%s\n' '}' '}'
    printf '%s\n' '@MainActor final class AVAdmissionFixture {' \
      'var nativeMediaAdmission: (@Sendable () -> Bool)?' 'var nextNativeMediaAdmission: (@Sendable () -> Bool)?' \
      'var lastLoadURL: URL?' 'let activeLoadToken = 1' 'let itemGeneration: UInt64 = 1'
    sed -n '/^    private func admitNativeLoad(/,/^    }/p; /^    private func pendingLoadIsCurrent(/,/^    }/p' \
      app/Sources/Player/AVPlayerEngine.swift | sed 's/private func /func /;s/loadToken: PlayerLoadToken/loadToken: Int/'
    printf '%s\n' '}'
  } > "$nzb_operation_dir/ProtectedFixture.swift"
  nice -n 15 xcrun swiftc "${swift_flags[@]}" "${baseline_flag[@]}" \
    -D VORTX_ENGINE_SERVER -D VORTX_PROTECTED_CONTROL_TEST \
    app/SourcesShared/NativeTransportPolicy.swift "$nzb_operation_dir/client.swift" "${additional_sources[@]}" \
    app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/ProtectedNzbControl.swift app/SourcesShared/ProtectedNzbSession.swift \
    "$nzb_operation_dir/ProtectedFixture.swift" "$nzb_operation_dir/MobileServer.swift" \
    app/SourcesShared/ProfileAddonPreferences.swift app/SourcesShared/UsenetViewerFence.swift \
    app/SourcesShared/UsenetDownloadRepair.swift app/SourcesShared/ValueChangeObservation.swift app/SourcesiOS/UsenetRepairView.swift \
    app/Tests/AppleDownloadRepairTests.swift app/Tests/AppleProtectedNzbIntegrationTests.swift -o "$nzb_operation_dir/embedded"
  export VORTX_TEST_NATIVE_CACHES="$PWD/$nzb_operation_dir"
  "$nzb_operation_dir/embedded"
  "$nzb_operation_dir/embedded" --fixture-recovery
  "$nzb_operation_dir/embedded" --fixture-recovery -stremiox-no-server
  "$nzb_operation_dir/embedded" --fixture-limits-request
  "$nzb_operation_dir/embedded" --fixture-limits-revoked
  "$nzb_operation_dir/embedded" --fixture-limits-request
  "$nzb_operation_dir/embedded" --fixture-limits-consume
  "$nzb_operation_dir/embedded" --fixture-limits-spent
  "$nzb_operation_dir/embedded" --vortx-protected-usenet-control -stremiox-no-server
  "$nzb_operation_dir/embedded" --vortx-protected-usenet-control --fixture-refusal
  "$nzb_operation_dir/embedded" --vortx-protected-usenet-control --fixture-history
  "$nzb_operation_dir/embedded" --vortx-protected-usenet-control
  exit 0
fi
nice -n 15 xcrun swiftc "${swift_flags[@]}" "${baseline_flag[@]}" \
  app/SourcesShared/NativeTransportPolicy.swift "$nzb_operation_dir/client.swift" app/SourcesShared/OwnerHistoryExactJSON.swift \
  "$nzb_operation_dir/hooks.swift" "${additional_sources[@]}" app/Tests/AppleNZBOperationTests.swift -o "$nzb_operation_dir/operation"
python3 test/apple-nzb-operation-http.py "$nzb_operation_dir/operation"

import assert from 'node:assert/strict';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { createServer } from 'node:http';
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { createInterface } from 'node:readline';
import { createHash } from 'node:crypto';
import { join } from 'node:path';
import xperienceInputs from './xperience-harness-inputs.cjs';
import guardedInputs from './addon-guarded-presentation-inputs.cjs';

const sha256 = value => createHash('sha256').update(value).digest('hex');
if (process.argv[2] === '--extract') {
  const output = process.argv[3];
  await mkdir(output, { recursive: true });
  const receipts = [];
  const productionMatches = [];
  async function source(path) {
    const text = await readFile(path, 'utf8');
    if (process.env.VORTX_RECEIVE_PRODUCTION_REF) {
      const { stdout } = await promisify(execFile)('git', ['show', `${process.env.VORTX_RECEIVE_PRODUCTION_REF}:${path}`], { maxBuffer: 16 * 1024 * 1024 });
      assert.equal(sha256(text), sha256(stdout), `production source differs from requested ref: ${path}`);
      productionMatches.push({ path, SHA256: sha256(text), ref: process.env.VORTX_RECEIVE_PRODUCTION_REF });
    }
    return { path, text };
  }
  function slice(file, marker, endMarker, includeEnd = false) {
    const start = file.text.indexOf(marker); assert(start >= 0, `missing ${file.path}: ${marker}`);
    assert.equal(file.text.indexOf(marker, start + marker.length), -1, `ambiguous ${marker}`);
    const end = file.text.indexOf(endMarker, start + marker.length); assert(end > start, `missing end of ${marker}`);
    const selected = file.text.slice(start, end + (includeEnd ? endMarker.length : 0));
    receipts.push({ path: file.path, marker, firstLine: file.text.slice(0, start).split('\n').length,
      lastLine: file.text.slice(0, start + selected.length).split('\n').length,
      sourceSHA256: sha256(file.text), sliceSHA256: sha256(selected) });
    return selected;
  }
  function member(file, marker) {
    let start = file.text.indexOf(marker); assert(start >= 0, `missing ${marker}`);
    assert.equal(file.text.indexOf(marker, start + marker.length), -1, `ambiguous ${marker}`);
    const markerStart = start;
    // Attributes are semantic source, including MainActor on bridge merge/profile publication.
    while (start > 0) {
      const priorStart = file.text.lastIndexOf('\n', start - 2) + 1;
      if (!file.text.slice(priorStart, start).trim().startsWith('@')) break;
      start = priorStart;
    }
    const firstLineEnd = file.text.indexOf('\n', start);
    const markerLineEnd = file.text.indexOf('\n', markerStart);
    const end = file.text.slice(markerStart, markerLineEnd).trimEnd().endsWith('}')
      ? markerLineEnd : file.text.indexOf('\n    }', markerStart) + 6;
    assert(end > markerStart, `unterminated member ${marker}`);
    const selected = file.text.slice(start, end);
    receipts.push({ path: file.path, marker, firstLine: file.text.slice(0, start).split('\n').length,
      lastLine: file.text.slice(0, end).split('\n').length, sourceSHA256: sha256(file.text), sliceSHA256: sha256(selected) });
    return selected;
  }
  const [manager, core, profiles, discovery, models, target, catalog, home] = await Promise.all([
    source('app/SourcesShared/VortXSyncManager.swift'), source('app/SourcesShared/CoreBridge.swift'),
    source('app/SourcesShared/Profiles.swift'), source('app/SourcesShared/ProfileDiscoveryPreferences.swift'),
    source('app/SourcesShared/CoreModels.swift'), source('app/SourcesShared/StremioAccount.swift'),
    source('app/SourcesShared/CatalogPreferences.swift'), source('app/SourcesShared/HomeRailPreferences.swift')]);
  const managerMethods = ['    private static func sawDocV2(', '    private static func markSawDocV2(',
    '    private func accountReconnectRequired(for capture:', '    private func clearAccountReconnectFailure(for capture:',
    '    private func backupUploadReconnectRequired(for capture:', '    private func finishSyncWaiters(', '    private func finishSyncDown(',
    '    private func conditionalReceiveVersion(', '    private func rememberCompletedNativeReceive(',
    '    private func completedFileRestoreReceive(',
    '    private func hasPendingReceivedProviderApply(', '    private func receivedProviderOwnerIsCurrent(',
    '    private func receivedProviderTargetIsCurrent(', '    private func receivedProviderSource(',
    '    private func captureReceivedProviderCloudAuthority(', '    private func requireReceivedProviderCloudSource(',
    '    private func reserveReceivedProviders(', '    private func finishReceivedProviderApply(',
    '    static func receivedProviderSettingsExclusions(', '    private func receivedProviderSettingsAreCovered(',
    '    private func settleReceivedProviders(', '    private func fileRestoreStatusOwnerIsCurrent(',
    '    private func openSyncDocument(', '    nonisolated private static func decodeDecryptedSyncDocument(', '    private static func documentVersion(',
    '    private actor LegacyArchiveWorker {', '    private func checkedLegacyRead<Value: Sendable>(',
    '    nonisolated private static func nativeWebsiteEvents(', '    nonisolated private static func nativeWebsiteAddonEvents(',
    '    private func checkedWebsiteEdits(',
    '    private func pullDocVersionedResult(', '    private func pullDocVersionedRetrying(',
    '    private struct RenewalClaims {', '    private static func decodeCanonicalBase64URL(',
    '    private static func exactSafeUnsignedInteger(', '    private static func sessionNowMilliseconds()',
    '    private struct UploadRejection {', '    private func pushSyncDocAt(', '    private func commitNativePulledDocument(', '    private func applyNativeGlobals(',
    '    static func ownedAddons(', '    func syncDown(', '    private func handle(', '    private func startPoll()'];
  let combined = await readFile('app/Tests/AppleSyncReceivePublicationPeer.swift', 'utf8');
  // Keep fileprivate mirror publishers and their exact production namespace in Combined.swift.
  // The split UserProfile.swift input below contains only model declarations and imports.
  combined += '\n' + slice(profiles, 'enum ProfileSelectionRead {', '\n/// The profile roster and the active selection.')
    + '\nextension ProfileStore {\n' + member(profiles, '    private func selectionReadSnapshot()') + '\n}\n';
  function exactDeclaration(expression, label) {
    const matches = [...manager.text.matchAll(expression)];
    assert.equal(matches.length, 1, `missing or ambiguous ${label}`);
    const selected = matches[0][0];
    receipts.push({ path: manager.path, marker: label, sourceSHA256: sha256(manager.text), sliceSHA256: sha256(selected) });
    return selected;
  }
  const storedDeclarations = [
    exactDeclaration(/^    private let receivedProviderCloudEpoch = ReceivedProviderCloudEpoch\(\)$/gm, 'provider cloud source epoch'),
    exactDeclaration(/^    private var pendingReceivedProviderApply: PendingReceivedProviderApply\?$/gm, 'pending received provider source'),
    exactDeclaration(/^    private var nativeDocumentCommitGeneration: UInt64 = 0$/gm, 'conversion generation'),
    exactDeclaration(/^    private var nativeCheckpointGeneration = UUID\(\)$/gm, 'native checkpoint generation'),
    exactDeclaration(/^    private var ws: URLSessionWebSocketTask\?.*$/gm, 'poll socket'),
    exactDeclaration(/^    private var wsHeardAt: Date\?.*$/gm, 'last socket frame'),
    exactDeclaration(/^    private var lastPollPullAt: Date\?.*$/gm, 'last poll pull')
  ];
  const managerAnchor = '@MainActor final class VortXSyncManager {';
  assert.equal(combined.split(managerAnchor).length, 2, 'unique manager environment');
  combined = combined.replace(managerAnchor, managerAnchor + '\n' + storedDeclarations.join('\n'));
  const conversionMembers = ['    private struct NativeLegacyPreparation {', '    private func nativeLegacyConversionDigest(',
    '    private func nativeLegacyConversionKey(', '    private func nativeLegacyConversionDecision(',
    '    private func recordNativeLegacyConversion('].map(marker => member(manager, marker));
  conversionMembers.push(exactDeclaration(/^    private static let nativeExportKeys = \[[^\]]+\]/gm, 'native export keys'));
  if (manager.text.includes('private struct NativeWebsiteAccountAdoption {')) {
    conversionMembers.push(member(manager, '    private struct NativeWebsiteAccountAdoption {'));
    conversionMembers.push(`    // Existing receive and causal-repair scenarios hold a real, preexisting roster.
    private func authorizedWebsiteAccountAdoption(_ document: [String: Any], plaintext: Data, revision: Int,
        capture: CredentialScopeRegistry.Capture, requiringCheckpoint: Bool) throws -> NativeWebsiteAccountAdoption? { nil }
    private func prepareNativeLegacyMaterial(_ document: [String: Any], capture: CredentialScopeRegistry.Capture,
        sourcePlaintext: Data, cloudAuthority: ReceivedProviderCloudAuthority,
        carriers: VortxNativeOwnerHistoryIngress.Carriers?) async throws -> NativeLegacyPreparation {
        try cloudAuthority.withActive {}
        guard let carriers else { throw VortxNativeError.invalidSnapshot }
        let strict = try Self.decodeDecryptedSyncDocument(sourcePlaintext)
        precondition((carriers.native != nil) == (strict["nativeSync"] != nil))
        precondition((carriers.host != nil) == (strict["nativeHostPreferences"] != nil))
        return try await prepareNativeLegacyMaterial(document, capture: capture, sourcePlaintext: sourcePlaintext)
    }`);
  }
  if (manager.text.includes('private func promoteUnpublishedWebsiteRoster(')) {
    conversionMembers.push(`    // Established-account receive fixtures do not publish a first roster.
    private func promoteUnpublishedWebsiteRoster(_ pulled: VersionedPull, capture: CredentialScopeRegistry.Capture,
        authority: ReceivedProviderCloudAuthority) async -> VersionedPull { pulled }`);
  }
  const observation = xperienceInputs.observationProperty(manager.text);
  if (observation) receipts.push({ path: manager.path, marker: 'exact Xperience observation property',
    sourceSHA256: sha256(manager.text), sliceSHA256: sha256(observation) });
  const restoreValues = await source('app/SourcesShared/VortxAccountFileRestore.swift');
  receipts.push({path:restoreValues.path,marker:'declared local completion helper input',sourceSHA256:sha256(restoreValues.text)});
  const repairValues = await source('app/SourcesShared/VortxAccountFileRepairService.swift');
  const credentialValues = await source('app/SourcesShared/CredentialScope.swift');
  receipts.push({path:credentialValues.path,marker:'declared canonical account scope input',sourceSHA256:sha256(credentialValues.text)});
  const credentialDeclarations = [
    'enum CredentialScope: Equatable, Hashable, Sendable {',
    'enum CredentialMutationResult: Equatable, Sendable {',
    'enum CredentialDurableReadResult: Equatable, Sendable {',
    'enum CredentialPublicationOutboxState: Equatable, Sendable {',
    'enum CredentialPublicationOutbox {',
  ].map(marker => {
    const selected = xperienceInputs.extractDeclaration(credentialValues.text, marker);
    receipts.push({path:credentialValues.path,marker,
      sourceSHA256:sha256(credentialValues.text),sliceSHA256:sha256(selected)});
    return selected;
  });
  const ownerHistoryCarriers = xperienceInputs.ownerHistoryCarriers(manager.text);
  for (const { signature, bytes } of ownerHistoryCarriers.declarations) {
    receipts.push({path:manager.path,marker:signature,
      sourceSHA256:sha256(manager.text),sliceSHA256:sha256(bytes)});
  }
  combined += '\n' + credentialDeclarations.join('\n')
    + '\nenum VortxAccountFileRestore {\n'
    + member(restoreValues, '    static func hasUnacknowledgedProviderCarrier(')
    + '\n' + member(restoreValues, '    static func digest(') + '\n}\nenum VortxAccountFileRepairService {\n'
    + member(repairValues, '    static func digest(') + '\n}\n';
  // This existing publication lane has no file intents; it observes the new call without
  // inventing journal success. The dedicated local-adoption suite executes the actual journal.
  combined += '\nactor VortxAccountFileRestoreJournal { static let shared=VortxAccountFileRestoreJournal()\n'
    + 'func recordLocalAdoption(_ completed: VortXSyncManager.CompletedFileRestoreReceive) throws -> [UUID] { [] }\n}\n';
  combined += '\nextension VortXSyncManager {\n'
    + observation + '\n'
    + conversionMembers.join('\n') + '\n'
    + ['    private final class ReceivedProviderCloudEpoch:', '    private struct ReceivedProviderCloudAuthority:', '    private struct ReceivedProviderSource {', '    private struct FailedReceivedProvider {', '    private struct PendingReceivedProviderApply {', '    private struct CompletedReceivedProviders {', '    private struct FileRestoreStatusOwner {', '    struct CompletedFileRestoreReceive: Sendable {', '    private struct NativeReceiveReceipt {', '    private struct OwnerHistoryMergedAccount {', '    private enum VersionedPull ', '    private enum PushOutcome ', '    private struct PendingDebridApply:',
      '    private enum ProviderApplyService:', '    private enum ProviderApplyValue:', '    private struct PendingProviderApply:']
      .map(marker => member(manager, marker)).join('\n')
    + '\n' + managerMethods.map(marker => member(manager, marker)).join('\n')
    + `
    func uploadForFixture(_ document: [String: Any], version: Int) async -> Bool {
        let capture = credentialAuthority.capture()
        let capturedKey = dataKey
        let base: Int?
        switch await pullDocVersionedResult(credentialCapture: capture) {
        case .empty: base = nil
        case .doc(_, let revision, _, _, _): base = revision
        case .ownerHistory, .failed, .unchanged: return false
        }
        guard isCurrent(capture), dataKey == capturedKey,
              SyncDocumentRevisionPolicy.next(after: base) == version else { return false }
        if case .accepted = await pushSyncDocAt(document, version: version, baseRevision: base,
            credentialCapture: capture, sourceIsCurrent: { self.dataKey == capturedKey }) { return true }
        return false
    }
    func invalidateConversionReceiptForFixture() {
        UserDefaults.standard.removeObject(forKey: nativeLegacyConversionKey(credentialAuthority.capture()))
    }
}
`;
  combined += '\nextension VortXSyncManager {\n'
    + '    func broadcastForFixture(version: Int) { handle(.string("{\\"type\\":\\"updated\\",\\"version\\":\\(version)}"), credentialCapture: credentialAuthority.capture()) }\n'
    + '    func pollForFixture() { startPoll() }\n}\n';
  // CURRENT exact source lane. Do not revive the removed callback/scheduler.
  assert(core.text.includes('private final class MetadataPresentation'),
    'Current owned presentation source cut required; no legacy-handle fallback');
  const exactSlices = [];
  function currentMember(marker) {
    const selected = guardedInputs.exact(core.text, marker, exactSlices, core.path);
    receipts.push({path:core.path, marker, sourceSHA256:sha256(core.text), sliceSHA256:sha256(selected)});
    return selected;
  }
  // The real loadLibrary debouncer belongs to the fixture bridge as stored state.
  const bridgeDeclaration = 'final class CoreBridge: @unchecked Sendable {';
  assert.equal(combined.split(bridgeDeclaration).length, 2);
  combined = combined.replace(bridgeDeclaration, bridgeDeclaration + '\n'
    + currentMember('private struct LibraryLoadIdentity:') + '\n'
    + slice(core, '    @MainActor private var libraryLoadInFlight:', '\n'));
  const coreMembers = ['func hasCertifiedNativeSession(', 'func captureNativePlaybackTarget(',
    'func nativePlaybackTargetIsCurrent(', 'private func currentNativePlaybackBinding(',
    'func captureNativeViewerTarget(', 'func nativeViewerTargetIsCurrent(', 'private func currentNativeViewerBinding(', 'private func nativeViewerBinding(',
    'private func nativePlaybackBinding(', 'func mergeNativeAccountDocument(', 'func mergeNativeAccountDocumentReceipt(',
    'private func refreshNativeProfiles(', 'private func retainedLibraryRead(', 'private func nativeInstalledSourceOrigin(', 'func loadLibrary()',
    '@MainActor func nativeWatchlist()', 'struct NativeWatchlistTarget:', 'private func captureNativeWatchlistTarget()',
    'struct NativeNavigationTarget:', 'func captureNativeNavigationTarget()', 'func nativeWatchlistTargetIsCurrent(',
    'func nativeNavigationTargetIsCurrent(', 'struct NativeLibraryOwner:', 'private func currentLibraryOwner(',
    'struct NativeOwnerHistoryRead {', 'struct NativeSubtitleOwnerProof:', '@MainActor var hasOwnerHistorySession:',
    '@MainActor func cancelNativeOwnerHistoryRead(', 'private var enginePublicationBlocked:', 'private func capturePublicationToken()',
    'private func publicationStillCurrent(', 'private func publicationEpochMatches(',
    'func stateData(_ field:', 'func decode<T:', 'private func playerActiveSnapshot()', 'private func recordAcceptedHistoryReceipt(',
    'private func refreshAddons()', 'private func refreshAddons(capturedPublicationToken',
    'func hydrateAddonsFromAccount(', 'private func addonMutationStillAllowed(',
    'private func ensureCatalogOrderRangeLoaded(', 'private func widenBoardRange(',
    'private struct NativeCallbackOrigin:', 'private func nativeCallbackSourceIsCurrent(',
    'private func nativeCallbackOriginIsCurrent(', 'private func nativeLegacyReceiptIsCurrent(',
    'private func publishNativeLegacyHistory(', 'private func publishNativeLegacyContext(', 'private func receiveNativeLegacyHostSeed(',
    'private static func nativeLegacyFoundationValue(', 'private func recordNativeLegacyCoarseEvent(',
    'fileprivate final class NativePlaybackReadLifetime:', 'struct NativePlaybackReadCapability:',
    'func captureNativePlaybackReadCapability('];
  const lifetime = currentMember('private struct NativeCallbackLifetime:');
  combined += '\n' + lifetime + '\nextension CoreBridge {\n'
    + coreMembers.map(currentMember).join('\n')
    + '\n' + slice(core, '    @MainActor private var currentSearchLibrary:', '\n    }', true)
    + '\n' + slice(core, '    @MainActor static let decoder:', '\n    }()', true)
    + '\n' + slice(core, '    @MainActor\n    func rebuildContinueWatching()', '\n    /// Record an owner-tagged history receipt')
    + '\n    @MainActor func refreshProfilesForFixture() throws { try refreshNativeProfiles() }\n}\n';
  const historyFixture = await source('app/Tests/AppleHistoryFixture.swift');
  combined += '\n' + historyFixture.text;
  const stations = await source('app/SourcesShared/LiveStationLocks.swift');
  combined += '\n' + slice(stations, 'extension Array where Element == CoreCWItem {', '\n}', true)
    + '\n' + slice(stations, 'extension CoreLibrary {', '\n}', true) + '\n';
  receipts.push({path:historyFixture.path,marker:'whole explicit fixture source-event/host plumbing',
    sourceSHA256:sha256(historyFixture.text),sliceSHA256:sha256(historyFixture.text)});
  const [traktProducer, traktConsumer, traktShadow, simklReader, simklShadow] = await Promise.all([
    source('app/SourcesShared/TraktHomeNextEpisodeProducer.swift'),
    source('app/SourcesShared/TraktNextEpisodeConsumer.swift'),
    source('app/SourcesShared/TraktPlaybackShadow.swift'),
    source('app/SourcesShared/SIMKLContinueWatching.swift'),
    source('app/SourcesShared/SIMKLContinueWatchingShadow.swift')]);
  function providerDeclaration(file, marker) {
    const selected = xperienceInputs.extractDeclaration(file.text, marker);
    receipts.push({path:file.path, marker, sourceSHA256:sha256(file.text), sliceSHA256:sha256(selected)});
    return selected;
  }
  function unavailableProviderMethod(file, marker, operation) {
    return slice(file, marker, ' {', true)
      + `\n        fatalError(${JSON.stringify(`${operation} is outside the receive/causal fixture`)})\n    }`;
  }
  // The real offer method also runs on ordinary local Home reads. Preserve its owner check and
  // entire result assembly, and refuse unexpected access at the Trakt-only cache boundary.
  combined += '\n' + providerDeclaration(traktConsumer, 'struct TraktNextEpisodeTarget: Equatable, Sendable {')
    + '\n' + slice(traktProducer, 'struct TraktNextEpisodeOffer: Identifiable, Sendable {', '\n\n    /// Source pages must validate') + '\n}\n'
    + '\nextension TraktHomeNextEpisodeProducer {\n'
    + providerDeclaration(traktProducer, '    private struct Owner: Hashable, Sendable {') + '\n'
    + providerDeclaration(traktProducer, '    func offers(intent:') + '\n'
    + unavailableProviderMethod(traktProducer, '    @MainActor\n    func requestRefresh(intent:', 'Trakt Home provider refresh') + '\n}\n'
    + '\nextension TraktNextEpisodeConsumer {\n'
    + providerDeclaration(traktConsumer, '    struct Row: Identifiable, Sendable {') + '\n'
    + unavailableProviderMethod(traktConsumer, '    func rows(owner expectedOwner:', 'Trakt Home cache read') + '\n}\n'
    + '\nextension TraktPlaybackShadow {\n'
    + slice(traktShadow, '    typealias ContinueWatchingSource = ContinueWatchingService', '\n\n') + '\n'
    + providerDeclaration(traktShadow, '    struct ContinueWatchingSelection: Sendable {') + '\n'
    + providerDeclaration(traktShadow, '    func refreshIfStale(context:') + '\n'
    + unavailableProviderMethod(traktShadow, '    private func refreshIfStale(context:', 'Trakt playback refresh') + '\n'
    + unavailableProviderMethod(traktShadow, '    func continueWatchingSelection(', 'Trakt playback snapshot') + '\n}\n'
    + '\n' + providerDeclaration(simklReader, 'struct SIMKLContinueWatchingSeed: Equatable, Sendable {')
    + '\nactor SIMKLContinueWatchingReader {\n'
    + providerDeclaration(simklReader, '    struct Snapshot: Sendable {') + '\n}\n'
    + '\nenum SIMKLContinueWatchingFold {\n'
    + providerDeclaration(simklReader, '    static func unavailableReason(') + '\n}\n'
    + '\nextension SIMKLContinueWatchingShadow {\n'
    + unavailableProviderMethod(simklShadow, '    func snapshot(context expected:', 'SIMKL playback snapshot') + '\n'
    + unavailableProviderMethod(simklShadow, '    @discardableResult\n    func refresh(context expected:', 'SIMKL playback refresh') + '\n}\n';
  combined += '\nextension PlaybackMutationTarget {\n'
    + slice(target, '    static func capture(core: CoreBridge)', '\n    func stillOwnsAccountContext(') + '\n}\n';
  // Full typed projection declarations; unrelated player/source models are excluded.
  await writeFile(join(output, 'Models.swift'), slice(models, 'import Foundation', '// MARK: Continue-Watching exact-source resume')
    + '\nenum CoreMeta {\n' + member(models, '    struct LiveAllowance: ') + '\n}\n'
    + slice(models, 'struct CoreLibrary:', '// MARK: round-trippable requests')
    + slice(models, 'struct CoreLibraryRequest:', '// MARK: - VortX account-owned add-on')
    + slice(models, 'struct CoreCtx:', '// MARK: assembled UI row')
    + slice(models, 'struct VortXOwnedAddon {', '// MARK: - Complete decoded metadata value equivalence')
    + slice(models, 'extension CoreCWItem: Equatable {}', 'extension CoreResourcePath: Equatable {}'));
  await writeFile(join(output, 'UserProfile.swift'), slice(profiles, 'import Foundation', '/// Process-local selection facts'));
  receipts.push({ path: discovery.path, marker: 'entire Foundation-only discovery persistence bridge', sourceSHA256: sha256(discovery.text), sliceSHA256: sha256(discovery.text) });
  await writeFile(join(output, 'Discovery.swift'), discovery.text);
  // Include the actual observable cache, not just static reads from the backing store:
  // globals can arrive after profile discovery, leaving an already-open view stale.
  await writeFile(join(output, 'CatalogConsumers.swift'), 'import Foundation\nimport Combine\n'
    + slice(catalog, 'enum PosterWidthPreset:', '\n/// A Discover HUB category')
    + slice(catalog, 'enum CatalogPrefsStore {', '\n/// Editor: every catalog')
    + slice(catalog, 'struct DiscoverFilters:', '\n/// Static option catalogs'));
  receipts.push({ path: home.path, marker: 'entire Home rail preference consumer', sourceSHA256: sha256(home.text), sliceSHA256: sha256(home.text) });
  await writeFile(join(output, 'HomeRails.swift'), home.text);
  await writeFile(join(output, 'OwnerHistoryFixtureCarriers.swift'), ownerHistoryCarriers.source, { flag: 'wx' });
  await writeFile(join(output, 'Combined.swift'), combined);
  await writeFile(join(output, 'extraction.json'), JSON.stringify({ sourceHEAD: process.env.VORTX_RECEIVE_SOURCE_HEAD, receipts, productionMatches,
    ownerHistoryCarriersSHA256: sha256(ownerHistoryCarriers.source),
    boundaries: ['Synthetic keys and owned encrypted checkpoint directories', 'Loopback HTTP request environment',
      'ProfileStore RAM sink initializes the real mirror once and brackets roster/activeID mutations; actual scalar projector and discovery apply are extracted; real Combine publication, quarantine/admission and UI board rendering are not exercised',
      'Actual Facade/Session emit typed SourceEvent; exact original-origin/lifetime/history/context/coarse helpers execute with explicit fixture decode/generation/host plumbing. Actual05 worker/board/search and metadata pipeline do not execute; no fabricated SourceEvent initializer or engine symbols',
      'Fresh fixture sessions perform genuine deterministic empty legacy import and exact receipt replay; no real-account preparation, provider fetch or open-detail refresh exercised',
      'Real typed ingress, exact carriers, native owner-history implementations and CoreBridge routing are compiler inputs. The fixture refuses cold app mount and typed peer mutation. Ordinary receive/causal export retain the actual manager and host-receipt declarations',
      'The exact local Home selection and Trakt offer reader execute with actual value declarations and owner checks. Trakt detail navigation is outside the fixture, and provider refresh and cache access refuse unexpected entry',
      'Actual subtitle credential retirement outbox, epoch fence and scalar proof type. The fixture retains its isolated credential registry and Keychain, and does not exercise subtitle mounting',
      'Explicit fixture uploader obtains an authenticated GET witness and requires exact create0/base-plus-one; it does not perform the manager upload merge'],
    combinedSHA256: sha256(combined) }, null, 2));
  process.exit(0);
}

const [binary, root] = process.argv.slice(2);
const run = promisify(execFile);
let stored = null;
const wire = [];
let conditionalReply = 'normal';
const server = createServer(async (req, res) => {
  assert.equal(req.url, '/v1/backup'); assert.equal(req.headers.authorization, 'Bearer synthetic-fixture-only');
  res.setHeader('content-type', 'application/json');
  if (req.method === 'GET') {
    const validator = req.headers['if-none-match'] ?? null;
    const tag = stored ? `"${stored.version}"` : null;
    const unchanged = stored && (validator === tag || conditionalReply === 'unsolicited');
    wire.push({ method: 'GET', version: stored?.version, validator, status: unchanged ? 304 : stored ? 200 : 404 });
    if (unchanged) {
      if (conditionalReply !== 'missing') res.setHeader('ETag', conditionalReply === 'weak' ? `W/${tag}` : conditionalReply === 'wrong' ? '"999"' : tag);
      res.statusCode = 304; res.end(); return;
    }
    res.statusCode = stored ? 200 : 404; res.end(stored ? JSON.stringify(stored) : undefined); return;
  }
  assert.equal(req.method, 'PUT');
  let bytes = ''; for await (const part of req) bytes += part;
  const body = JSON.parse(bytes);
  assert.deepEqual(Object.keys(body).sort(), ['baseRevision', 'document', 'version']);
  assert(body.document.startsWith('v2.')); assert(Number.isSafeInteger(body.version) && body.version >= 0);
  assert(body.baseRevision === null || (Number.isSafeInteger(body.baseRevision) && body.baseRevision >= 0));
  assert.equal(body.version, body.baseRevision === null ? 0 : body.baseRevision + 1);
  const previousVersion = stored?.version ?? null;
  const accepted = body.baseRevision === previousVersion;
  if (accepted) stored = { document: body.document, version: body.version };
  wire.push({ method: 'PUT', accepted, baseRevision: body.baseRevision, version: body.version, previousVersion });
  res.end(JSON.stringify({ accepted, version: stored?.version ?? null }));
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const baseURL = `http://127.0.0.1:${server.address().port}`;
async function peer(name, mode, extra = {}, directoryName = name) {
  const directory = join(root, directoryName); await mkdir(directory, { recursive: true });
  const command = join(root, `${name}.json`); await writeFile(command, JSON.stringify({ mode, directory, baseURL, ...extra }));
  const { stdout } = await run(binary, [command], { maxBuffer: 8 * 1024 * 1024, timeout: 45_000 });
  const result = JSON.parse(stdout); await writeFile(join(root, `${name}-result.json`), JSON.stringify(result, null, 2)); return result;
}
async function warmReceiver(name = 'sequence-b') {
  const directory = join(root, name); await mkdir(directory);
  const command = join(root, `${name}.json`); await writeFile(command, JSON.stringify({ mode: 'receive-sequence', directory, baseURL }));
  const child = spawn(binary, [command], { stdio: ['pipe', 'pipe', 'pipe'] });
  const lines = []; const waiters = []; let failure = null; let stderr = '';
  const reader = createInterface({ input: child.stdout });
  reader.on('line', line => { const resolve = waiters.shift(); if (resolve) resolve(JSON.parse(line)); else lines.push(JSON.parse(line)); });
  child.stderr.on('data', value => { stderr += value; });
  const finished = new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('exit', code => {
      if (code === 0) resolve(); else { failure = new Error(`warm receiver exited ${code}: ${stderr}`); reject(failure); }
    });
  });
  // Attach immediately so a protocol failure does not leave a rejected promise unobserved.
  finished.catch(() => {});
  async function next() {
    if (failure) throw failure;
    if (lines.length) return lines.shift();
    let timer;
    try { return await Promise.race([new Promise(resolve => waiters.push(resolve)), finished.then(() => { throw new Error('receiver exited before response'); }),
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`receiver response timeout: ${stderr}`)), 45_000); })]); }
    finally { clearTimeout(timer); }
  }
  const ready = await next(); assert(ready.ready);
  assert.deepEqual(ready.homeOrderBeforeReceive, [], 'actual Home consumer is warm before the first remote order');
  assert.deepEqual(ready.homeHiddenBeforeReceive, [], 'actual Home hidden consumer is warm before the first remote hidden set');
  return { ready, async send(instruction) { child.stdin.write(`${instruction}\n`); return next(); },
    async close() { child.stdin.end('close\n'); await finished; }, abort() { child.kill(); } };
}
let checks = 0;
function check(condition, label) { assert(condition, label); checks++; console.log(`PASS ${label}`); }
try {
  const seed = await peer('baseline-seed', 'seed-empty');
  assert(seed.accepted && seed.version === 0);
  const upload = await peer('peer-a', 'upload');
  check(upload.accepted && upload.stamped === 1 && upload.version === 1, 'actual encrypted uploader acknowledges exact peer-A document revision');
  const received = await peer('peer-b', 'receive');
  check(received.profileID === '10000000-0000-0000-0000-000000000041', 'real profile projection preserves active owner UUID');
  check(received.receivedViewer === 'Received Viewer' && received.accountGenerationAdvanced && received.accountGenerationCertified,
    'actual bridge refresh publishes remote roster and certifies advanced facade account generation');
  check(received.library.includes('tt-receive-fixture'), 'actual NewState main-queue publication exposes received Library title');
  assert(received.searchableLibrary, 'published Library is available to title search for the same acknowledged viewer');
  check(received.watchlist.includes('tt-receive-fixture'), 'actual bridge/native-host projection exposes received profile Watchlist membership');
  check(received.watchlistAddedAt === 200.5, 'received Watchlist preserves fractional membership timestamp');
  check(received.cw.includes('tt-receive-fixture'), 'actual CW publication exposes received in-progress title');
  check(received.selectionCurrent && received.selection.length === 1, 'real Home selector accepts published owner-bound local CW state');
  check(received.selection[0].id === 'tt-receive-fixture' && received.selection[0].type === 'series'
    && received.selection[0].videoId === 'tt-receive-fixture:1:7', 'Home selection retains exact title/type/episode identity');
  check(received.selection[0].offset === 234000 && received.selection[0].duration === 1200000, 'Home selection retains exact native progress milliseconds');
  check(received.version === 1 && received.stamped === 1 && received.hasApplied && received.outcome === 'completed', 'actual syncDown acknowledges version and success only after committed native document');
  check(received.historyReceipts >= 2, 'actual accepted library/CW history receipt functions ran');
  check(received.revision > 0 && received.changedFields.includes('library') && received.changedFields.includes('continue_watching_preview'), 'actual typed-source coarse tail publishes history changed fields and revision');
  check(received.staleLibraryRejected && received.staleCWRejected && received.staleReceiptRejected, 'late main-queue library/CW/receipt callbacks reject changed credential owner');
  check(received.staleSelectionRejected, 'captured Home intent rejects changed credential owner');
  check(wire.length === 5 && wire[0].method === 'GET' && wire[0].status === 404
    && wire[1].method === 'PUT' && wire[1].baseRevision === null && wire[1].version === 0
    && wire[2].method === 'GET' && wire[2].version === 0
    && wire[3].method === 'PUT' && wire[3].baseRevision === 0 && wire[3].version === 1
    && wire[4].method === 'GET', 'create0 uses authenticated bodyless404; upload1 uses exact GET base0 before actual receive');
  const baseline = { checks, wire: [...wire], upload, received };
  assert.equal(checks, 16, 'original acceptance case count must remain unchanged');
  stored = null; wire.length = 0;
  const sequenceSeed = await peer('sequence-seed', 'seed-empty');
  assert(sequenceSeed.accepted && sequenceSeed.version === 0);
  const urls = Object.fromEntries(['a', 'b', 'c', 'd'].map(id => [id, `https://synthetic.invalid/${id}/manifest.json`]));
  const row = url => url + '|movie|popular';
  const receiver = await warmReceiver();
  const revisions = [];
  let stale;
  try {
    for (const stage of [1, 2, 3, 4]) {
      if (stage === 3) {
        const edited = await receiver.send('dirty-appearance');
        check(edited.dirty && edited.width === 'comfort', 'visible local poster-width edit is seeded before later remote globals');
      }
      const sent = await peer(`sequence-a-v${stage}`, 'upload-sequence', { stage, version: stage }, 'sequence-a');
      check(sent.accepted && sent.version === stage && sent.stamped === 1, `revision ${stage} acknowledged by actual encrypted uploader`);
      const pulled = await receiver.send(stage === 2 ? 'broadcast-while-pending' : 'pull'); revisions.push(pulled);
      assert(pulled.searchableLibrary, 'revision ' + stage + ' has an acknowledged searchable Library');
      if (stage === 2) {
        check(pulled.broadcastDeferredDuringUpload && pulled.pollDeferredWhileQueued,
          'actual updated handler and poll refuse receive while upload is busy and while local push remains pending');
        check(pulled.pollCaughtUpAfterQueueDrained && pulled.malformedStampRetained,
          'actual poll catches up after transport queue drains while malformed local value and dirty stamp remain quarantined');
      }
      await writeFile(join(root, `sequence-b-v${stage}-result.json`), JSON.stringify(pulled, null, 2));
      check(pulled.version === stage && pulled.certified && pulled.hasApplied && pulled.outcome === 'completed', `revision ${stage} actual syncDown ACK follows certified native receive`);
      check(pulled.profileID === '10000000-0000-0000-0000-000000000041' && pulled.selectionCurrent,
        `revision ${stage} retains active owner and current Home selection`);
      check(pulled.visibleHomeLayout === (stage === 2 ? 'wall' : 'rails')
        && pulled.visibleLandscape === (stage !== 2)
        && pulled.visiblePosterWidth === (stage >= 3 ? 'comfort' : stage === 2 ? 'large' : 'compact')
        && pulled.visiblePosterRadius === (stage === 2 ? 'pill' : 'sharp')
        && pulled.visibleHideLabels === (stage === 2),
        `revision ${stage} refreshes the actual observable catalog appearance without reopening the app`);
      if (stage >= 3) check(pulled.pendingWidthEdit, `revision ${stage} preserves the unsaved local width stamp while receiving other globals`);
      if (stage === 1) {
        check(pulled.viewerName === 'Sequence Viewer' && pulled.viewerAvatar === '🐱', 'remote profile creation and host avatar publish on peer B');
        check(JSON.stringify(pulled.inventory) === JSON.stringify([urls.c, urls.a, urls.b]), 'remote native installed inventory uses intentional reorder rather than install order');
        check(JSON.stringify(pulled.addons) === JSON.stringify([urls.c, urls.a]) && pulled.rawAddons.length === 2, 'actual typed/raw add-on publication applies owner visibility without uninstalling hidden member');
        check(JSON.stringify(pulled.catalogOrder) === JSON.stringify([urls.c, urls.a, urls.b].map(row)) && pulled.catalogHidden[0] === row(urls.b), 'real discovery apply and catalog consumers expose received per-profile catalog order/hidden preferences');
        const savedHomeOrder = ['addonCatalogs', 'topPicks'];
        const arrangedHomeOrder = ['forYou', 'smartCollections', 'collectionsHub', 'addonCatalogs',
          'editorialCollections', 'importedLists', 'topPicks', 'becauseYouWatched', 'traktWatchlist',
          'simklWatchlist', 'mediaServers', 'upcomingEpisodes', 'upcomingMovies'];
        check(pulled.homeLayout === 'rails'
          && JSON.stringify(pulled.homeStoredOrder) === JSON.stringify(savedHomeOrder)
          && JSON.stringify(pulled.homeSavedOrder) === JSON.stringify(savedHomeOrder)
          && JSON.stringify(pulled.homeRails) === JSON.stringify(arrangedHomeOrder)
          && pulled.homeStoredHidden.join(',') === 'collectionsHub'
          && pulled.homeHidden.join(',') === 'collectionsHub',
          'actual global apply persists and reloads Home order/hidden; arrangement inserts missing platform defaults without changing saved order');
      } else if (stage === 2) {
        check(!pulled.pendingPush, 'matching received carrier joins without requesting a causal-repair push');
        check(pulled.viewerName === 'Edited Viewer' && pulled.viewerAvatar === '🐯' && pulled.viewerKids
          && pulled.viewerDisabled.join(',') === urls.d, 'later remote profile native edits and host avatar converge exactly');
        check(JSON.stringify(pulled.inventory) === JSON.stringify([urls.d, urls.c, urls.b]) && pulled.removedAtPresent && pulled.removedClockDistinct,
          'new install survives and removed add-on retains a durable native removal clock');
        check(JSON.stringify(pulled.addons) === JSON.stringify([urls.d, urls.b]) && pulled.rawAddons.join(',') === [urls.b, urls.d].sort().join(','),
          'new remote order and visibility publish as one typed/raw receipt');
        check(pulled.library.includes('tt-receive-movie') && pulled.library.includes('tt-receive-fixture')
          && pulled.watchlist.join(',') === 'tt-receive-movie' && pulled.watchlistAddedAt[0] === 2000.75,
          'Library add and independent Watchlist remove/add registers converge without losing series history');
        check(pulled.selection.length === 1 && pulled.selection[0].id === 'tt-receive-fixture'
          && pulled.selection[0].videoId === 'tt-receive-fixture:1:7' && pulled.selection[0].offset === 678000,
          'newer peer-A progress is accepted exactly by idle refresh and real Home selector');
        check(pulled.homeLayout === 'wall' && pulled.catalogRanks[3] === 0 && pulled.catalogRanks[2] === 1,
          'newer global wall layout and exact catalog row ranks replace older preferences');
        const repeated = await receiver.send('pull'); revisions.push({ repeated });
        await writeFile(join(root, 'sequence-b-v2-repeated-result.json'), JSON.stringify(repeated, null, 2));
        check(repeated.version === 2 && repeated.stamped === pulled.stamped && repeated.outcome === 'completed' && !repeated.restored,
          'same-version actual syncDown acknowledges no-op without advancing success stamp');
        check(JSON.stringify(repeated.selection) === JSON.stringify(pulled.selection) && JSON.stringify(repeated.cw) === JSON.stringify(pulled.cw)
          && repeated.historyReceipts === pulled.historyReceipts && repeated.accountGeneration === pulled.accountGeneration,
          'same-version refresh does not erase CW/history receipt or move episode/account generation');
        check(JSON.stringify(repeated.addons) === JSON.stringify(pulled.addons) && JSON.stringify(repeated.watchlist) === JSON.stringify(pulled.watchlist),
          'same-version refresh retains add-on and Watchlist published state');
      } else {
        check(JSON.stringify(pulled.inventory) === JSON.stringify([urls.c, urls.d, urls.b]) && pulled.removedAtPresent
          && !pulled.inventory.includes(urls.a) && pulled.inventory.includes(urls.d), `revision ${stage} cannot resurrect removal or lose newer installed add-on`);
        check(JSON.stringify(pulled.addons) === JSON.stringify([urls.c, urls.d, urls.b]), `revision ${stage} retains latest intentional order and visible roster`);
        check(pulled.selection.length === 1 && pulled.selection[0].videoId === 'tt-receive-fixture:1:8'
          && pulled.selection[0].offset === 345000 && pulled.selection[0].duration === 1200000,
          `revision ${stage} retains newest exact episode/progress in actual Home selector`);
        check(!pulled.library.includes('tt-receive-movie') && pulled.library.includes('tt-receive-fixture')
          && pulled.watchlist.join(',') === 'tt-receive-fixture,tt-receive-movie', `revision ${stage} retains independent Library removal and both Watchlist memberships`);
        check(pulled.catalogHidden.join(',') === row(urls.d) && pulled.catalogRanks[2] === 0 && pulled.catalogRanks[3] === 1
          && pulled.homeLayout === 'rails' && pulled.homeHidden.join(',') === 'topPicks', `revision ${stage} retains newest profile and global catalog/Home layout`);
        if (stage === 4) check(pulled.pendingPush, 'newer relay revision carrying older native/host state arms actual causal repair after retained join');
      }
    }
    const roster = await receiver.send('edit-other-viewer');
    assert(roster.add_profileAccount && roster.add_profileRetired && roster.delete_profileRetired, 'a roster edit must retire the old Library identity');
    assert(roster.add_profileCurrent && roster.delete_profileCurrent, 'unchanged saved titles return after adding and deleting another viewer');
    assert(roster.ownerRestored && roster.otherIsolated, 'switch restores the saved Library and keeps the empty viewer isolated');
    stale = await receiver.send('stale');
    await writeFile(join(root, 'sequence-b-stale-result.json'), JSON.stringify(stale, null, 2));
    check(stale.staleLibraryRejected && stale.staleCWRejected && stale.staleReceiptRejected && stale.staleAddonsRejected,
      'late actual library/CW/add-on publication rejects changed credential owner after all revisions');
    check(stale.staleSelectionRejected, 'late captured Home intent rejects changed owner after newest progress');
    check(revisions.filter(value => !value.repeated).every(value => value.installationActor === '00000000-0000-4000-8000-000000000042'
      && value.hostActor === '00000000-0000-4000-8000-000000000041'), 'persisted peer-B host actor stays distinct from actual received peer-A register actor');
    check(wire.filter(value => value.method === 'PUT').length === 5 && wire.filter(value => value.method === 'GET').length === 10,
      'revision sequence uses one create0, four GET-bound uploads, and five actual manager receive pulls');
    await receiver.close();
  } catch (error) { receiver.abort(); throw error; }
  const sequenceWire = [...wire];
  stored = null; wire.length = 0;
  const conditionalSeed = await peer('conditional-seed', 'seed-empty');
  assert(conditionalSeed.accepted && conditionalSeed.version === 0);
  await peer('conditional-a-v1', 'upload-sequence', { stage: 1, version: 1 }, 'conditional-a');
  const conditional = await warmReceiver('conditional-b');
  const conditionalResults = [];
  async function receiveConditional(instruction = 'conditional') {
    const value = await conditional.send(instruction); conditionalResults.push({ instruction, ...value });
    await writeFile(join(root, 'conditional-results.json'), JSON.stringify({ wire, conditionalResults }, null, 2));
    return value;
  }
  try {
    conditionalReply = 'unsolicited';
    const refused = await receiveConditional();
    check(refused.outcome === 'failed' && refused.version === 0 && wire.at(-1).validator === null,
      'unsolicited 304 cannot bootstrap first restore or acknowledge a document');
    conditionalReply = 'normal';
    await conditional.send('persisted-highwater');
    let full = await receiveConditional();
    check(full.version === 1 && full.outcome === 'completed' && full.stamped === 1 && full.historyReceipts > 0
      && full.selection[0].offset === 234000 && wire.at(-1).validator === null,
      'persisted equal revision without completed mount receipt fully decrypts, commits and publishes');
    let unchanged = await receiveConditional();
    check(wire.at(-1).status === 304 && wire.at(-1).validator === '"1"' && unchanged.outcome === 'completed',
      'routine receive sends exact completed revision and admits matching bodyless 304');
    check(unchanged.stamped === full.stamped && unchanged.historyReceipts === full.historyReceipts && unchanged.accountGeneration === full.accountGeneration
      && JSON.stringify(unchanged.selection) === JSON.stringify(full.selection),
      '304 skips native merge and visible publication without advancing success stamp or changing episode state');
    for (const bad of ['weak', 'wrong', 'missing']) {
      conditionalReply = bad;
      const invalid = await receiveConditional();
      check(invalid.outcome === 'failed' && invalid.stamped === unchanged.stamped, `${bad} ETag cannot acknowledge unchanged response`);
      conditionalReply = 'normal';
      full = await receiveConditional();
      check(wire.at(-1).validator === null && full.outcome === 'completed', `${bad} ETag invalidates receipt and next receive fully fetches/applies`);
      unchanged = await receiveConditional();
    }
    for (const instruction of ['forced', 'pending-apply', 'replace-mount']) {
      full = await receiveConditional(instruction);
      check(wire.at(-1).validator === null && wire.at(-1).status === 200, `${instruction} takes full GET despite remembered revision`);
      await receiveConditional();
    }
    const failedApply = await receiveConditional('fail-prepare');
    check(failedApply.outcome === 'failed' && wire.at(-1).validator === null, 'failed native prepare cannot create completed receive receipt');
    full = await receiveConditional();
    check(full.outcome === 'completed' && wire.at(-1).validator === null, 'retry after failed native prepare performs full fetch');
    const replacedBeforeAck = await receiveConditional('mount-before-ack');
    check(replacedBeforeAck.outcome === 'failed' && replacedBeforeAck.stamped === full.stamped,
      'mount replaced after native commit cannot acknowledge old-mount publication or mint a receive receipt');
    full = await receiveConditional();
    check(full.outcome === 'completed' && wire.at(-1).validator === null, 'post-publication replacement requires a complete receive on current mount');
    for (const instruction of ['mount-during', 'aba-during']) {
      const invalid = await receiveConditional(instruction);
      check(invalid.outcome === 'failed' && wire.at(-1).status === 304, `${instruction} rejects delayed 304 against retired receipt`);
      full = await receiveConditional();
      check(full.outcome === 'completed' && wire.at(-1).validator === null, `${instruction} replacement takes full receive before reusing a validator`);
    }
    const pending = await receiveConditional('pending-during');
    check(pending.outcome === 'failed' && pending.pendingPush && wire.at(-1).status === 304,
      'local edit arriving during 304 stays pending and prevents completion');
    await conditional.send('clear-pending');
    full = await receiveConditional();
    check(wire.at(-1).validator === null && full.outcome === 'completed', 'cleared transport pending state still needs a full completed receive');
    await peer('conditional-a-v2', 'upload-sequence', { stage: 2, version: 2 }, 'conditional-a');
    const newer = await receiveConditional();
    check(wire.at(-1).validator === '"1"' && wire.at(-1).status === 200 && newer.version === 2
      && newer.selection[0].offset === 678000 && newer.outcome === 'completed', 'newer 200 still decrypts, commits and publishes exact peer progress');
    const edited = await conditional.send('dirty-appearance');
    assert(edited.dirty && edited.width === 'comfort');
    await conditional.send('pause-uploads');
    await peer('conditional-a-v3', 'upload-sequence', { stage: 3, version: 3 }, 'conditional-a');
    const changedDuringPause = await receiveConditional();
    check(changedDuringPause.outcome === 'completed' && changedDuringPause.version === 3
      && changedDuringPause.pendingPush && changedDuringPause.pendingWidthEdit && changedDuringPause.visiblePosterWidth === 'comfort'
      && changedDuringPause.visibleHomeLayout === 'rails' && changedDuringPause.selection[0].offset === 345000,
      'paused uploads allow peer progress and other settings through while retaining the queued local edit');
    const sameDuringPause = await receiveConditional();
    check(sameDuringPause.outcome === 'completed' && wire.at(-1).status === 304 && wire.at(-1).validator === '"3"'
      && sameDuringPause.stamped === changedDuringPause.stamped && sameDuringPause.historyReceipts === changedDuringPause.historyReceipts
      && sameDuringPause.pendingPush && sameDuringPause.pendingWidthEdit && sameDuringPause.visiblePosterWidth === 'comfort',
      'a paused upload does not invalidate a complete receive or acknowledge an unsent edit');
    await conditional.close();
  } catch (error) { conditional.abort(); throw error; }
  const beforeWebsiteCheck = wire.length;
  const website = await peer('website-source', 'website-source');
  check(website.mismatch && website.invalid && wire.length === beforeWebsiteCheck,
    'validated website edits reject a byte-different source and malformed profile queues before publication');
  const baselineChecks = baseline.checks;
  await writeFile(join(root, 'receipt.json'), JSON.stringify({ result: 'PASS', checks, baselineChecks, extendedChecks: checks - baselineChecks,
    baseline, wire: sequenceWire, conditionalWire: wire, conditionalResults, revisions, stale, receiverActor: receiver.ready.actor,
    binarySHA256: sha256(await readFile(binary)), limits: ['macOS static C ABI and extracted Apple source',
      'ProfileStore sink invokes actual discovery apply but excludes full dirty/quarantine admission and rendered catalog board resource content',
      'Exact updated handler and poll bodies run with a shortened injected poll interval; upload-busy and queue-drained flags are fixture inputs, independently proved by manager upload tests',
      'UserDefaults notifications and sync observer/self-echo suppression are not exercised by the RAM environment',
      'Stale carrier test proves retained join and queued causal-repair marker; automatic repair upload is not exercised',
      'Synthetic empty first-import and exact receipt replay are exercised; real-account migration preparation, provider credentials/fetch, detail paths and physical Apple devices are outside this proof'] }, null, 2));
  console.log(`PASS ${checks} actual receive/publication assertions; retained ${root}`);
} finally { await new Promise(resolve => server.close(resolve)); }

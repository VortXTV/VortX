#!/usr/bin/env node
// Source contract for the first-open add-on recovery path. The episode page dispatches its MetaDetails Load
// once; these checks keep every place that could drop it wired to a bounded recovery:
//   - a refusal for a pending owner transition waits for native settlement and re-dispatches once, unless
//     another path (the identity-change replay) admitted the request meanwhile;
//   - a committed identity change replays the current Load once under the new owner;
//   - the source list names an undispatched Load and re-issues it once instead of settling empty;
//   - late rows keep merging after the settlement deadline.
// The pure policies behind these hooks are unit tested in SourceSettlementPolicyTests and the native
// session suite; this file pins the CoreBridge and SourceListModel wiring that cannot be linked standalone.
'use strict';
const fs = require('node:fs');
const path = require('node:path');

const root = process.argv[2] || path.resolve(__dirname, '..');
const read = (file) => fs.readFileSync(path.join(root, file), 'utf8');
let failures = 0;
function check(condition, message) {
  if (condition) console.log('PASS  ' + message);
  else { failures += 1; console.log('FAIL  ' + message); }
}
function body(source, signature) {
  const start = source.indexOf(signature);
  if (start < 0) return '';
  let depth = 0;
  for (let i = source.indexOf('{', start); i < source.length; i += 1) {
    if (source[i] === '{') depth += 1;
    else if (source[i] === '}') { depth -= 1; if (depth === 0) return source.slice(start, i + 1); }
  }
  return '';
}
const ordered = (text, ...needles) => {
  let at = 0;
  for (const needle of needles) {
    const next = text.indexOf(needle, at);
    if (next < 0) return false;
    at = next + needle.length;
  }
  return true;
};

const bridge = read('app/SourcesShared/CoreBridge.swift');
const dispatch = body(bridge, 'private func dispatchOwnedMetadataIntent(');
check(ordered(dispatch, 'facade.dispatchMetadata(', 'refused \\(name) -> meta_details reason=',
  'if failure == "profile_transition_pending" { retryRefusedOwnedMetadataIntent(intent) }', 'return false'),
  'a refused owned metadata dispatch is logged with its reason and retried for a pending owner transition');
check(ordered(dispatch, 'ownedMetadataSelection = selection', 'admitted \\(name) -> meta_details'),
  'the admitted probe line is written only after native admission accepted the selection');
check(ordered(dispatch, 'ownedMetadataSelection = selection', 'ownedMetadataRedispatch.admitted(request: intent.host.request)'),
  'any admission of the request (first dispatch, replay or retry) settles its owed refusal retry');
check(body(bridge, 'func prepareOwnedMetadataRequest(').includes('"request \\(load ? "Load MetaDetails" : "Unload") -> meta_details"'),
  'the pre-admission probe names a host request, not a dispatch');

const retry = body(bridge, 'private func retryRefusedOwnedMetadataIntent(');
check(ordered(retry, 'ownedMetadataRedispatch.scheduleRefusalRetry(request: intent.host.request)',
  'await facade.settleNativeMutations()', 'ownedMetadataRedispatch.takeRefusalRetry(request: intent.host.request',
  'admitted: self.ownedMetadataLoadIsAdmitted(request: intent.host.request)', 'redispatchOwnedMetadataIntent(intent'),
  'a refusal retries once, after the native mutation FIFO settles, only if nothing admitted the request meanwhile');
check(!bridge.includes('ownedMetadataRetryPending'),
  'the owed refusal retry lives only in the tested redispatch budget (no parallel bridge flag)');
check(body(bridge, 'private func ownedMetadataLoadIsInFlight(').includes(
  'ownedMetadataRedispatch.retryIsPending(request: request) || ownedMetadataLoadIsAdmitted(request: request)'),
  'an owed retry or an admitted current selection keeps the Load in flight');

const replay = body(bridge, 'private func replayOwnedMetadataAfterIdentityChange(');
check(ordered(replay, 'intent.host.action["action"] == .string("Load")', '!nativeMetadataOwnerIsCurrent(intent.owner)',
  'ownedMetadataRedispatch.claim(.identityChanged, request: intent.host.request)', 'redispatchOwnedMetadataIntent(intent'),
  'an identity change replays only a retired Load, once per request');
check(ordered(body(bridge, 'private func admitNativeLegacyChange('), 'if searchLoaded { loadSearchRange() }',
  'replayOwnedMetadataAfterIdentityChange()'),
  'the ctx identity change replays metadata beside the existing search replay');

const redispatch = body(bridge, 'private func redispatchOwnedMetadataIntent(');
check(ordered(redispatch, 'ownedMetadataIntent?.identity == intent.identity', 'ownedMetadataHostRequestIsCurrent(intent.host)',
  'appleCWMetaRefreshRequest?.generation == intent.refresh', 'refindGeneration == intent.refind',
  'let owner = captureNativeMetadataOwner()', 'detachOwnedMetadataWork()',
  'startOwnedMetadataIntent(intent.host, owner: owner, refresh: intent.refresh, refind: intent.refind)'),
  'a redispatch keeps the original host request and phases and only recaptures the owner');

const settlement = body(bridge, 'func streamContributorSettlement(');
check(settlement.includes('SourceSettlementPolicy.rawStreamSettlement(')
  && settlement.includes('loadInFlight: ownedMetadataLoadIsInFlight(request: recorded.1)'),
  'raw stream settlement delegates to the tested policy with admission state');
const reissue = body(bridge, 'func reissueUndispatchedMetaLoad(');
check(ordered(reissue, '== .notDispatched', 'nativeMetaRequestAction', 'loadMeta(type: type, id: metaId, streamType: streamType, streamId: streamId)'),
  'the undispatched re-issue repeats the recorded episode Load through loadMeta');

const list = read('app/SourcesShared/SourceListModel.swift');
const rebuild = body(list, 'private func rebuild()');
check(ordered(list, 'resetSettlementDeadline(for: pageIdentity(for: next))',
  'resetSettlementDeadline(for: pageIdentity(for: context))', 'resetSettlementDeadline(for identity: PageIdentity)',
  'self.pageIdentity(for: self.context) == identity', 'self.settlementDeadlineExpired = true')
  && rebuild.includes('resetSettlementDeadline(for: pageIdentity(for: ctx))')
  && !body(list, 'private func pageIdentity(').includes('torbox')
  && body(list, 'private func outputIdentity(').includes('searchOwner: torbox?.currentOwnerToken'),
  'an initial or rotated search owner invalidates rows without cancelling the page deadline');
check(ordered(rebuild, 'core.streamContributorSettlement(', 'rawSettlement == .notDispatched',
  'undispatchedReissueIdentity != pageIdentity(for: ctx)', 'undispatchedReissueIdentity = pageIdentity(for: ctx)',
  'reissueUndispatchedMetaLoad(metaId: metaId, streamId: streamId)'),
  'the source list re-issues an undispatched Load once per page target');
check(rebuild.includes('.contains(where: \\.isUnsettled)') && !rebuild.includes('.contains(.pending)'),
  'an undispatched contributor keeps the generation open like a pending one');
check(ordered(rebuild, 'publicationOwner.publishedGroups = ranked', 'publicationOwner.publishedSettlement = settlement')
  && !/if[^\n]*settledDeadline[^\n]*\{[^}]*publishedGroups = ranked/.test(rebuild),
  'late rows keep merging after the settlement deadline (publication is not gated on settlement)');

const config = read('app/SourcesShared/RemoteConfig.swift');
check(/static let featureTorBoxSearch = false\b/.test(config), 'TorBox Search is baked OFF; only a remote ON enables it');

const index = read('app/SourcesShared/SourceIndexClient.swift');
check(ordered(body(index, 'static func contributionFailureKind('), 'case .refusedAcknowledgement:', 'return .permanent'),
  'a refused contribution receipt is non-transient (the coordinator backs off for the lifecycle)');
check(index.includes('(.succeeded, 0)] + contributionResultCounts(for: error))')
  && ordered(body(index, 'static func contributionResultCounts('), '(.status, status), (.accepted, accepted), (.rejected, rejected)'),
  'a failed contribute POST RESULT states the HTTP status and worker counts');

if (failures) { console.log(`FAILURES: ${failures}`); process.exit(1); }
console.log('ALL PASS');

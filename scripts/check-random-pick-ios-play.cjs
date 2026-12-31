// Actual iOS/Mac caller contracts. Negative mutations are in memory only.
const fs = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
if (!root || !fs.existsSync(path.join(root, 'app/project.yml'))) throw Error('Exact VortX checkout required');
const file = path.join(root, 'app/SourcesiOS/iOSDetailView.swift');
const source = fs.readFileSync(file, 'utf8');
function need(ok, message) { if (!ok) throw Error(message); }
function method(text, name) {
  const start = text.indexOf('private func ' + name + '(');
  need(start >= 0, 'Missing actual method ' + name);
  const open = text.indexOf('{', start);
  let depth = 1, end = open + 1;
  for (; depth && end < text.length; end++) {
    if (text[end] === '{') depth++;
    if (text[end] === '}') depth--;
  }
  need(depth === 0, 'Unclosed actual method ' + name);
  return text.slice(start, end);
}
function before(text, first, second, label) {
  need(text.includes(first) && text.includes(second) && text.indexOf(first) < text.indexOf(second), label);
}
const movieHandoff = [
  'let launchOrigin = SourceOrigin.current(for: stream, clicked: sourceOrigin, groups: sourceList.groups)',
  'if prime, let movieAttempt { guard movieFiles.admits(movieAttempt), movieCurrent() else { return } }',
  'guard sourceOrigin == nil || launchOrigin != nil,',
  '      admitQueuedSource(pm, ref: ref) else { return }',
  'if stream.mediaServerPlaybackURL != nil { primePlayback(stream, origin: launchOrigin) }',
  'if torBoxWait != nil, let launchOrigin { core.loadEnginePlayer(for: stream, sourceGroupID: launchOrigin.id) }',
  'torBoxWait?.played()',
  'didTransferPlayback = true',
  'presentation = .player',
].join('\n        ');
function contract(text) {
  const split = text.indexOf('struct iOSEpisodeStreams: View');
  need(split > 0, 'Missing actual episode view');
  const movie = text.slice(0, split), episode = text.slice(split);
  for (const [name, view, cancel] of [['movie', movie, 'cancelPendingQuickWatch'], ['episode', episode, 'cancelPendingAutoPick']]) {
    need(view.includes('var randomPickPlayIntent: RandomPickPlayIntent? = nil'), name + ': unchanged default routes');
    const scope = method(view, 'quickWatchScopeIsCurrent');
    before(scope, 'randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false',
      'CinemaQuickWatchScopePolicy.accepts(', name + ': pending full-profile and original scope fences');
    need(scope.includes('!sourceList.playbackReceiptIsCurrent(receipt, pin: sourcePin) { return false }'), name + ': source changes invalidate suspended resolver');
    for (const term of ['accountBoundaryGeneration:', 'routeGeneration:', 'taskCancelled: Task.isCancelled'])
      need(scope.includes(term), name + ': retained scope term ' + term);
    const admission = method(view, 'admitRandomPickPlayback');
    need(/guard let quickWatchScope else \{\s*randomPickPlayIntent\?\.revoke\(\)\s*return admitQueuedSource\(meta, ref: ref\)/.test(admission), name + ': manual handoff retires auto but validates original queue capability');
    const queueAdmission = method(view, 'admitQueuedSource');
    for (const term of ['guard let playbackQueueToken else { return true }', 'playbackQueueToken.admitResolvedSource(contentID: meta.libraryId', 'videoID: meta.videoId, type: meta.type', 'ref?.nativeUsenetLease?.close()']) need(queueAdmission.includes(term), name + ': queue handoff missing ' + term);
    need(!queueAdmission.includes('await '), name + ': queue handoff stays synchronous');
    before(admission, 'quickWatchScopeIsCurrent(quickWatchScope)',
      'randomPickPlayIntent?.consume(core: core, profiles: profiles) != false', name + ': final scope before consume');
    need((admission.match(/ref\?\.nativeUsenetLease\?\.close\(\)\n            return false/g) || []).length === 2,
      name + ': both rejected source and owner leases close and return');
    need(admission.includes('randomPickSourceReceipt.map({ sourceList.playbackReceiptIsCurrent($0, pin: sourcePin) }) != true'), name + ': final complete-set receipt required');
    need(!admission.includes('await '), name + ': atomic synchronous handoff');
    const cancellation = method(view, cancel);
    before(cancellation, 'guard presentation == nil else { return }', 'randomPickPlayIntent?.revoke()', name + ': cancellation preserves admitted player');
    const task = name === 'movie' ? 'quickWatchTask' : 'autoPickTask';
    need(cancellation.includes('quickWatchRouteGeneration &+= 1'), name + ': retire queued generation');
    before(cancellation, task + '?.cancel()', task + ' = nil', name + ': stop queued work before releasing its task');
    need(cancellation.includes('randomPickSourceReceipt = nil'), name + ': cancellation retires old source receipt');
    need(cancellation.includes('if hadTask { preparation.cancel() }'), name + ': cancellation retires preparation ownership');
    need(view.includes('@State private var preparation = PlaybackPreparationState()') &&
      view.includes('private var preparing: Bool { preparation.isActive }'), name + ': shared preparation ownership state');
  }
  const forward = movie.slice(movie.indexOf('if let autoPlayEpisode, let m = meta'));
  need(forward.includes('autoPlayOnAppear: true,\n                            randomPickPlayIntent: randomPickPlayIntent'), 'series forwards same grant, no replacement');
  need(forward.includes('randomPickPlayIntent: randomPickPlayIntent,\n                            playbackQueueToken: playbackQueueToken'), 'series forwards the immutable queue capability separately');
  need(movie.includes('contentID: m.id, videoID: primary.video.id, type: "series"') &&
    method(movie, 'episodeRowNavigation').includes('playbackQueueToken?.routingToken('), 'ordinary episode navigation filters immutable queue selection identity');
  need(movie.includes('cancelPendingQuickWatch(revokingRandomPlay: autoPlayEpisode == nil)'), 'parent disappearance preserves series child grant');
  need(method(movie, 'requestAutoPlayIfReady').includes('randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false'), 'metadata-ready callback cannot rearm revoked grant');
  const ready = method(movie, 'requestAutoPlayIfReady');
  need(ready.includes('!intent.bind(meta: m, video: primary.video, core: core, profiles: profiles)') &&
    ready.includes('!intent.bind(meta: m, video: nil, core: core, profiles: profiles)'), 'Library series/movie bind actual authoritative metadata before autoplay');
  need(movie.includes('randomPickPlayIntent?.invalidateMetadata(details)') &&
    episode.includes('.onReceive(core.metaDetailsPublisher) { randomPickPlayIntent?.invalidateMetadata($0) }'), 'raw metadata A-B-A revokes pending intent on both surfaces');
  need(episode.includes('!intent.bind(meta: meta, video: shownVideo, core: core, profiles: profiles)'), 'episode child conserves bound exact metadata and coordinates');
  need(episode.includes('var suppressPreferenceAutoPlay: Bool = false') &&
    episode.includes('autoPlayOnAppear || (!suppressPreferenceAutoPlay && SourcePreferences.shared.autoPickBest\n            && !WatchPartyLobby.shared.isPartyPage(watchPartyPage))') &&
    episode.includes('if initialTraktNextEpisodeOffer == nil, shouldAutoPickEpisode, !didAutoPick {'),
    'ordinary preferences retained but navigation-only Open and party pages suppress preference auto-pick');
  need(movie.includes('randomPickPlayIntent: route.intent, suppressPreferenceAutoPlay: true') &&
    forward.includes('suppressPreferenceAutoPlay: randomPickPlayIntent != nil'), 'Random episode and Library-series routes suppress unintended preference replay');
  for (const name of ['selectRandomEpisode', 'playTrailer', 'playExtra']) need(method(movie, name).includes('cancelPendingQuickWatch()'), name + ': manual action retires Library autoplay');
  const playMovie = method(movie, 'playMovie');
  before(playMovie, 'if quickWatchScope == nil { cancelPendingQuickWatch() }', 'guard !preparing', 'manual movie action retires auto before work');
  before(playMovie, 'guard let receipt = sourceList.playbackReceipt(pin: sourcePin) else { return }',
    'let preparingAttempt = preparation.begin()', 'movie captures real settled source receipt before resolving');
  before(playMovie, 'randomPickSourceReceipt = receipt', 'let preparingAttempt = preparation.begin()', 'movie retains captured source receipt');
  for (const [view, names] of [[movie, ['playMovie', 'playStream', 'playLiveStream']], [episode, ['play', 'playBest']]]) {
    for (const name of names) {
      const body = method(view, name);
      if (name === 'playStream' || name === 'play') {
        need(body.includes('let preparingAttempt: UUID? = torBoxWait == nil ? preparation.begin() : nil') &&
          body.includes('defer { if let preparingAttempt { preparation.finish(preparingAttempt) } }') &&
          body.includes('defer { torBoxWaits.finished(torBoxWait) }'), name + ': ticket or attempt owns cleanup');
        const route = name === 'playStream' ? 'movieRoute' : 'episodeRoute';
        const retire = name === 'playStream' ? 'cancelPendingQuickWatch()' : 'cancelPendingAutoPick()';
        const resolver = 'let result = await DebridCoordinator.shared.resolveExplicitUsenetPlayback(';
        before(body, 'guard !torBoxWaits.isWaiting(for: stream) else { return }', retire,
          name + ': duplicate tap preserves the original launch');
        before(body, retire, 'let ' + route + ' = quickWatchRouteGeneration', name + ': capture the new route');
        before(body, 'let ' + route + ' = quickWatchRouteGeneration', resolver, name + ': capture before waiting');
        const reply = body.slice(body.indexOf(resolver), body.indexOf('switch result {'));
        before(reply, 'guard torBoxWait == nil || (' + route + ' == quickWatchRouteGeneration && presentation == nil)',
          'if case .ready(let rejected) = result { rejected.nativeUsenetLease?.close() }',
          name + ': superseded reply releases its lease without playing or alerting');
        const resumed = body.slice(body.indexOf('let resumeProposal = await proposedResume'));
        before(resumed, 'guard torBoxWait == nil || ' + route + ' == quickWatchRouteGeneration else { return }',
          name === 'playStream' ? 'initialResumeGate.admit' : 'core.loadEnginePlayer', name + ': recheck launch after resume lookup');
        before(resumed, 'guard torBoxWaits.permitsPlayback(torBoxWait) else { return }',
          name === 'playStream' ? 'initialResumeGate.admit' : 'core.loadEnginePlayer', name + ': check ticket after resume lookup');
        need(body.includes('if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() }'),
          name + ': rejected play closes its own lease and prime');
      } else {
        need(body.includes('let preparingAttempt = preparation.begin()') && body.includes('preparation.finish(preparingAttempt)'), name + ': attempt-owned cleanup');
      }
      need(!body.includes('preparing = false'), name + ': old callback cannot clear new spinner');
    }
  }
  need((playMovie.match(/guard admitRandomPickPlayback\(quickWatchScope: quickWatchScope, ref: /g) || []).length === 3,
    'movie fast resume, race and fallback all admit');
  need(playMovie.includes('if stream.mediaServerPlaybackURL == nil {\n            if prime && movieAttempt == nil { primePlayback(stream, origin: earlyOrigin); attemptPrime = torrentPrime } else { core.loadEnginePlayer(for: stream) }'),
    'a server movie cannot bind the player before position admission');
  need(playMovie.includes('guard let resumeProposal else {') &&
    playMovie.includes('guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: ref, meta: pm) else { return }\n        if stream.mediaServerPlaybackURL != nil { primePlayback(stream) }'),
    'only an accepted server movie may bind the player');
  need((playMovie.match(/guard admitRandomPickPlayback\([^\n]+else \{ return \}\n(?:\s+if stream\.mediaServerPlaybackURL != nil \{ primePlayback\(stream\) \}\n)?(?:\s+didTransferPlayback = true\n)?\s+presentation = \.player/g) || []).length === 3,
    'all three movie admissions immediately precede publication');
  before(method(movie, 'playStream'), 'cancelPendingQuickWatch()', 'if stream.isYouTubeTrailer', 'manual source cancels before content/trailer resolution');
  const manualMovie = method(movie, 'playStream');
  need(manualMovie.includes('if partyLaunch == nil, stream.mediaServerPlaybackURL == nil {') &&
    manualMovie.includes('if stream.mediaServerPlaybackURL == nil { core.loadEnginePlayer(for: stream, sourceGroupID: chosen.id) }'),
    'a server row cannot take progress from a manual or party launch that is still checking');
  const prime = method(movie, 'primePlayback');
  need(prime.includes('guard let current = SourceOrigin.current(for: stream, clicked: origin, groups: sourceList.groups)') &&
    prime.includes('core.loadEnginePlayer(for: stream, sourceGroupID: current.id)'),
    'a server copy never borrows a different ready add-on');
  const early = manualMovie.slice(0, manualMovie.indexOf('let resumeProposal = await proposedResume'));
  need((early.match(/core\.loadEnginePlayer/g) || []).length === 1 &&
    early.includes('if torBoxWait == nil, let currentOrigin { core.loadEnginePlayer(for: stream, sourceGroupID: currentOrigin.id) }'),
    'a waiting movie cannot rebind progress before the resume lookup');
  before(manualMovie, 'guard torBoxWait == nil || presentation == nil else { return }', 'initialResumeGate.admit',
    'a waiting movie must have a free presentation before consuming resume');
  before(manualMovie, 'initialResumeGate.admit', movieHandoff,
    'manual movie validates clicked origin and queue before synchronous binding, transfer and launch');
  need((playMovie.match(/playbackQueueToken: playbackQueueToken/g) || []).length === 3, 'three movie autoplay handoffs retain original queue token');
  need(method(movie, 'playStream').includes('playbackQueueToken: playbackQueueToken'), 'manual movie source retains original queue token');
  before(method(movie, 'playTrailerStream'), 'cancelPendingQuickWatch()', 'await iOSDetailView.resolveTrailerLaunch', 'manual trailer cancels first');
  for (const name of ['play', 'playBest', 'playTrailerStream']) {
    const block = method(episode, name);
    before(block, 'if quickWatchScope == nil { cancelPendingAutoPick() }', 'let target = shownVideo', 'manual episode ' + name + ' retires auto before work');
    if (name === 'play') need(/guard stationRevision == LiveStationPrivacy\.shared\.revision,\n\s+admitRandomPickPlayback\([^\n]+else \{ return \}\n\s+torBoxWait\?\.played\(\)\n\s+didTransferPlayback = true\n\s+presentation = \.player/.test(block), 'episode play: ticket settles only at atomic final handoff');
    if (name === 'playBest') need(/guard admitRandomPickPlayback\([^\n]+else \{ return \}\n\s+didTransferPlayback = true\n\s+presentation = \.player/.test(block), 'episode playBest: atomic final handoff');
    if (name !== 'playTrailerStream') need(block.includes('playbackQueueToken: playbackQueueToken'), 'episode ' + name + ': source/quality selection retains queue token');
  }
  need(playMovie.includes('if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() }') &&
    method(episode, 'play').includes('if !didTransferPlayback { ref?.nativeUsenetLease?.close(); attemptPrime?.cancel() }'), 'rejected attempt closes its own lease and prime');
  need(playMovie.includes('primePlayback(stream, origin: earlyOrigin); attemptPrime = torrentPrime') && method(episode, 'play').includes('attemptPrime = torrentPrime'), 'cleanup captures only its own prime, never a newer manual task');
  need(movie.includes('await playMovie(explicitSourceChoice: true, earlyOrigin: origin, earlyStream: displayedBest)') &&
    playMovie.includes('SourceOrigin.current(for: stream, clicked: earlyOrigin, groups: sourceList.groups)') &&
    playMovie.includes('guard earlyOrigin == nil || (movieOrigin != nil && stream == earlyStream) else') &&
    playMovie.includes('guard earlyOrigin == nil else { return }\n            let (url, refreshed, verifiedTorrentId, verifiedFileId) = await CWResume.resolvedURL(for: entry)'),
    'early Watch retains the displayed origin and cannot renew a different request');
  const fallback = playMovie.slice(playMovie.indexOf('let prime = ref == nil'));
  const revalidate = 'guard await playbackOwner.isCurrent(), !Task.isCancelled, movieCurrent() else { return }';
  before(fallback, revalidate, 'primePlayback(stream, origin: earlyOrigin)', 'early movie revalidates before binding');
  before(fallback.slice(fallback.indexOf('let resumeProposal = await proposedResume(')), revalidate,
    'initialResumeGate.admit(', 'early movie revalidates owner, page and origin after resume');
  const autoEpisode = method(episode, 'autoPickAndPlayEpisode');
  need(autoEpisode.includes('if sourceList.playbackReceipt(pin: sourcePin) != nil { break }') &&
    autoEpisode.includes('let receipt = sourceList.playbackReceipt(pin: sourcePin), let best = sourceList.best,') &&
    autoEpisode.includes('!preparing, shouldAutoPickEpisode,'), 'every episode auto-pick waits for a current receipt and preference');
  before(autoEpisode, 'randomPickSourceReceipt = receipt', 'StreamRanking.rankedCandidates(', 'episode receipt predates candidate capture');
}
contract(source);
const mutations = [
  ['var randomPickPlayIntent: RandomPickPlayIntent? = nil', 'var randomPickPlayIntent: RandomPickPlayIntent?', 'default route API'],
  ['guard randomPickPlayIntent?.isCurrent(core: core, profiles: profiles) != false else { return false }', '', 'pending full-profile fence'],
  ['randomPickPlayIntent?.consume(core: core, profiles: profiles) != false', 'true', 'movie consumes at final handoff'],
  ['ref?.nativeUsenetLease?.close()\n            return false', 'return false', 'rejected lease cleanup'],
  ['guard presentation == nil else { return }\n        if revokingRandomPlay', 'if revokingRandomPlay', 'cancel tears down accepted player'],
  ['quickWatchRouteGeneration &+= 1\n        let hadTask = quickWatchTask', 'let hadTask = quickWatchTask', 'cancel fails to retire generation'],
  ...[['cancelPendingQuickWatch', 'quickWatchTask'], ['cancelPendingAutoPick', 'autoPickTask']].map(([name, task]) => {
    const body = method(source, name);
    return [body, body.replace(task + '?.cancel()', 'manualTrailerTask?.cancel()'), name + ' cancels the wrong task'];
  }),
  ['autoPlayOnAppear: true,\n                            randomPickPlayIntent: randomPickPlayIntent', 'autoPlayOnAppear: true', 'series drops shared grant'],
  ['cancelPendingQuickWatch(revokingRandomPlay: autoPlayEpisode == nil)', 'cancelPendingQuickWatch()', 'parent revokes forwarded series grant'],
  ['guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: nil, meta: pm) else { return }', '', 'fast resume skips admission'],
  ['guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: win.ref, meta: pm) else { return }', '', 'movie race skips admission'],
  ['guard admitRandomPickPlayback(quickWatchScope: quickWatchScope, ref: ref, meta: pm) else { return }', '', 'movie fallback skips admission'],
  ['return admitQueuedSource(meta, ref: ref)', 'return true', 'manual source skips original queue admission'],
  ['admitQueuedSource(pm, ref: ref)', 'true', 'manual movie skips queue admission'],
  [movieHandoff, movieHandoff.replace('movieFiles.admits(movieAttempt), movieCurrent()', 'true'), 'manual movie loses file admission'],
  [movieHandoff, movieHandoff.replace('sourceOrigin == nil || launchOrigin != nil', 'true'), 'manual movie loses final clicked-source admission'],
  [movieHandoff, movieHandoff.replace('didTransferPlayback = true', 'didTransferPlayback = false'), 'manual movie fails lease ownership transfer'],
  [movieHandoff, movieHandoff.replace('didTransferPlayback = true', 'await Task.yield()\n        didTransferPlayback = true'), 'manual movie suspends after final admission'],
  ['torBoxWait == nil ? preparation.begin() : nil', 'preparation.begin()', 'row wait takes the page spinner'],
  ['defer { torBoxWaits.finished(torBoxWait) }', '', 'page keeps a finished ticket'],
  ...[['playStream', 'movieRoute'], ['play', 'episodeRoute']].flatMap(([name, route]) => {
    const body = method(source, name);
    return [
      [body, body.replace('guard !torBoxWaits.isWaiting(for: stream) else { return }', ''), name + ': duplicate tap retires launch'],
      [body, body.replace('(' + route + ' == quickWatchRouteGeneration && presentation == nil)', 'presentation == nil'), name + ': old reply wins during lookup'],
      [body, body.replace('guard torBoxWait == nil || ' + route + ' == quickWatchRouteGeneration else { return }', ''), name + ': old reply wins during resume'],
    ];
  }),
  ['if torBoxWait == nil, let currentOrigin { core.loadEnginePlayer', 'if let currentOrigin { core.loadEnginePlayer', 'pending movie replaces progress owner early'],
  ['if torBoxWait != nil, let launchOrigin { core.loadEnginePlayer', 'if false, let launchOrigin { core.loadEnginePlayer', 'waiting movie never binds progress'],
  ['guard torBoxWait == nil || presentation == nil else { return }', '', 'waiting movie overwrites another presentation'],
  ['guard torBoxWaits.permitsPlayback(torBoxWait) else { return }\n        // A wait', '// A wait', 'movie ignores Back during resume lookup'],
  ['await proposedResume(pm, source: stream)\n        guard torBoxWaits.permitsPlayback(torBoxWait) else { return }', 'await proposedResume(pm, source: stream)', 'episode ignores Back during resume lookup'],
  ['if partyLaunch == nil, stream.mediaServerPlaybackURL == nil {', 'if partyLaunch == nil {', 'unverified explicit server movie takes progress'],
  ['if stream.mediaServerPlaybackURL == nil { core.loadEnginePlayer(for: stream, sourceGroupID: chosen.id) }', 'core.loadEnginePlayer(for: stream, sourceGroupID: chosen.id)', 'unverified party server movie takes progress'],
  ['if stream.mediaServerPlaybackURL == nil {\n            if prime && movieAttempt == nil', 'if true {\n            if prime && movieAttempt == nil', 'autoplay server movie bypasses position admission'],
  ['if stream.mediaServerPlaybackURL != nil { primePlayback(stream) }', '', 'verified server movie never primes'],
  ['core.loadEnginePlayer(for: stream, sourceGroupID: current.id)', 'core.loadEnginePlayer(for: stream)', 'synthetic server movie borrows an add-on'],
  ['torBoxWait?.played()\n        didTransferPlayback = true\n        presentation = .player(iOSDetailView.PlayerLaunch', 'torBoxWait?.played()\n        await Task.yield()\n        didTransferPlayback = true\n        presentation = .player(iOSDetailView.PlayerLaunch', 'episode suspends after final admission'],
  ['playbackQueueToken: playbackQueueToken', 'playbackQueueToken: nil', 'accepted source loses original queue token'],
  ['playbackQueueToken?.routingToken(\n                                    contentID: m.id, videoID: v.id, type: "series")', 'playbackQueueToken', 'unrelated manual episode inherits exact-episode queue capability'],
  ['if quickWatchScope == nil { cancelPendingQuickWatch() }', '', 'manual hero competes with auto'],
  ['cancelPendingQuickWatch()\n        // #95:', '// #95:', 'manual source competes with auto'],
  ['if quickWatchScope == nil { cancelPendingAutoPick() }', '', 'manual episode competes with auto'],
  ['!sourceList.playbackReceiptIsCurrent(receipt, pin: sourcePin) { return false }', 'false { return false }', 'suspended resolver source changed'],
  ['randomPickSourceReceipt.map({ sourceList.playbackReceiptIsCurrent($0, pin: sourcePin) }) != true', 'false', 'missing final source admission'],
  ['randomPickSourceReceipt = nil', '// old receipt retained', 'manual cancellation keeps old source receipt'],
  ['randomPickSourceReceipt = receipt', '// receipt omitted', 'movie receipt not captured'],
  ['attemptPrime?.cancel()', '// rejected prime retained', 'obsolete prime keeps retrying'],
  ['primePlayback(stream, origin: earlyOrigin); attemptPrime = torrentPrime', 'primePlayback(stream, origin: earlyOrigin)', 'cleanup cannot identify its own prime'],
  ['primePlayback(stream, origin: earlyOrigin)', 'primePlayback(stream)', 'early movie drops the displayed provider at engine bind'],
  ['playMovie(explicitSourceChoice: true, earlyOrigin: origin, earlyStream: displayedBest)', 'playMovie(explicitSourceChoice: true)', 'early movie forgets the tapped origin'],
  ['movieOrigin != nil && stream == earlyStream', 'movieOrigin != nil', 'early movie swaps the displayed stream'],
  ['if sourceList.playbackReceipt(pin: sourcePin) != nil { break }', 'if randomPickPlayIntent == nil || sourceList.playbackReceipt(pin: sourcePin) != nil { break }', 'ordinary episode auto-pick accepts stale settlement'],
  ['let receipt = sourceList.playbackReceipt(pin: sourcePin), let best = sourceList.best,', 'sourceList.isSettled, let best = sourceList.best,', 'episode timeout accepts stale settlement'],
  ['guard await playbackOwner.isCurrent(), !Task.isCancelled, movieCurrent() else { return }\n        }\n        guard !Task.isCancelled else', 'guard movieCurrent() else { return }\n        }\n        guard !Task.isCancelled else', 'early movie misses account change during resume'],
  ['preparation.finish(preparingAttempt)', 'preparation.cancel()', 'old automatic callback clears manual spinner'],
  ['!intent.bind(meta: m, video: primary.video, core: core, profiles: profiles)', 'false', 'Library series drops authoritative coordinates'],
  ['!intent.bind(meta: meta, video: shownVideo, core: core, profiles: profiles)', 'false', 'episode child loses metadata admission'],
  ['randomPickPlayIntent?.invalidateMetadata(details)', '// raw changes ignored', 'pending metadata A-B-A retains old authority'],
  ['!suppressPreferenceAutoPlay && SourcePreferences.shared.autoPickBest', 'SourcePreferences.shared.autoPickBest', 'Open accidentally starts playback from preference'],
];
for (const [before, after, label] of mutations) {
  need(source.includes(before), 'Missing mutation anchor: ' + label);
  let rejected = false;
  try { contract(source.replace(before, after)); } catch { rejected = true; }
  need(rejected, 'Negative mutation survived: ' + label);
}
console.log('Random Pick iOS/Mac actual playback contracts PASS; ' + mutations.length + ' negative mutations rejected');

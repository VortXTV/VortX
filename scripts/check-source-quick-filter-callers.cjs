const fs = require('node:fs');
const root = process.argv[2];
const paths = {
  policy: 'app/SourcesShared/SourceQuickFilterPolicy.swift', model: 'app/SourcesShared/SourceListModel.swift',
  controls: 'app/SourcesShared/SourceQuickFilterControls.swift', ios: 'app/SourcesiOS/iOSDetailView.swift',
  tv: 'app/SourcesTV/DetailView.swift', ranking: 'app/SourcesShared/StreamRanking.swift',
  cache: 'app/SourcesShared/DebridResolver.swift', project: 'app/project.yml',
  memory: 'app/SourcesShared/SourceQuickFilterMemory.swift', search: 'app/SourcesShared/SourceSearch.swift',
  sort: 'app/SourcesShared/SourceSortPolicy.swift', tvSearch: 'app/SourcesTV/TVSourceSearchControls.swift',
  tvSettings: 'app/SourcesTV/SettingsView.swift', iosSettings: 'app/SourcesiOS/iOSSettingsView.swift',
  backup: 'app/SourcesShared/SettingsBackup.swift', memoryKeys: 'app/SourcesShared/SourceQuickFilterMemoryKeys.swift',
  playbackMemory: 'app/SourcesShared/DevicePlaybackMemory.swift'
};
const sources = Object.fromEntries(Object.entries(paths).map(([key, path]) => [key, fs.readFileSync(root + '/' + path, 'utf8')]));
function need(ok, message) { if (!ok) throw Error(message); }
function between(text, start, end) {
  const a = text.indexOf(start), b = text.indexOf(end, a + start.length);
  need(a >= 0 && b > a, 'missing source region: ' + start); return text.slice(a, b);
}
function has(text, tokens, message) { for (const token of tokens) need(text.includes(token), message + ': ' + token); }
function contract(s) {
  const rebuild = between(s.model, 'private func rebuild()', 'func sourceIndexLifecycleDidClose(');
  has(rebuild, ['let quickFilterIndex = SourceQuickFilterPolicy.Index(groups: ranked, previous: previousQuickFilterIndex,',
    'let includeReportedTags = retainsQuickFilters && quickFilterSession.selection.requiresReportedTags',
    'includeReportedTags: includeReportedTags, reportedTags: StreamRanking.flavorTags', 'searchLabel: StreamRanking.qualityLabel', 'quickFilterSession.index : .empty',
    'let quickFilterSearchTyped = retainsQuickFilters && quickFilterSession.selection.search.isActive',
    'if quickFilterSearchTyped { quickFilterIndex.prepareSearch() }',
    'publicationOwner.installQuickFilterIndex(quickFilterIndex)', 'publicationOwner.publishedGroups = ranked', 'publicationOwner.publishedBest = rankedBest'], 'real ranked/display split');
  need(rebuild.indexOf('let quickFilterIndex =') < rebuild.indexOf('await MainActor.run'), 'tag parsing stays detached');
  need(rebuild.indexOf('quickFilterIndex.prepareSearch()') > rebuild.indexOf('let quickFilterIndex =')
    && rebuild.indexOf('quickFilterIndex.prepareSearch()') < rebuild.indexOf('await MainActor.run'), 'search words for a typed search are built detached');
  has(rebuild, ['let owner = self', 'let originalCoreIdentity = ObjectIdentifier(core)',
    'Task.detached(priority: .userInitiated) { [weak owner] in',
    'guard let publicationOwner = owner else { return }', 'await MainActor.run { [publicationOwner] in',
    'guard gen == publicationOwner.generation, let core = publicationOwner.core,',
    'ObjectIdentifier(core) == originalCoreIdentity else { return }'], 'actual frozen actor owner and original-core publication admission');
  const publication = rebuild.slice(rebuild.indexOf('await MainActor.run { [publicationOwner] in'));
  need(publication.indexOf('ObjectIdentifier(core) == originalCoreIdentity else { return }') <
    publication.indexOf('publicationOwner.installQuickFilterIndex(quickFilterIndex)'), 'index is installed only after original owner/core admission');
  need(!/\bself\./.test(publication), 'publication writes stay on the frozen checked owner');

  const display = between(s.model, '@Published private var quickFilterSession', '    var groups:');
  const selection = between(display, 'func setQuickFilters(', '    private func projectQuickFilters()');
  const projection = between(display, 'private func projectQuickFilters()', '    private func installQuickFilterIndex(');
  need(!/trigger\.send|rebuild\(|refind|debridCache\??\.refresh|UserDefaults|\.save\(/.test(display), 'facets cannot persist, refetch or rerank');
  for (const path of [selection, projection]) has(path, ['let snapshot = debridCache?.confirmedCacheSnapshot',
    'quickFilterCacheCapture = snapshot?.capture', 'cachedHashes: snapshot?.hashes ?? [], cachedUsenetURLs: snapshot?.usenetURLs ?? []'], 'fresh cache evidence on each projection action');
  has(display, ['quickFilterSession.select(selection,', 'quickFilterSession.refresh(cachedHashes:',
    'quickFilterSession.install(index, resetSelection: reset,',
    'quickFilterIdentity != identity || quickFilterProfileID != profileID',
    'quickFilterSession.displayed(', 'scopeIsCurrent: publishedIdentity == outputIdentity(for: context) && quickFilterIdentity == publishedIdentity',
    'cacheIsCurrent: quickFilterCacheCapture.map { CredentialScopeRegistry.shared.isCurrent($0) } == true'], 'actual shared display lifecycle and cache-only gate');
  has(display, ['guard preparingQuickFilters, !quickFilterSession.awaitingRefresh else {', 'quickFilterWork = Task.detached(priority: .userInitiated)',
    'input.prepared(for: selection, reportedTags: StreamRanking.flavorTags)', 'guard !Task.isCancelled, input.matches(quickFilterSession.index)',
    'quickFilterProfileID == ProfileStore.shared.activeID', 'capture == quickFilterCacheCapture, capture == snapshot?.capture else {',
    'quickFilterSession.install(prepared, resetSelection: false,'], 'first chip/search uses one detached, owner-bound scan with current cache proof');
  need((s.ios.match(/preparingQuickFilters: sourceList.preparingQuickFilters/g) || []).length === 3, 'three phone loading states');
  has(s.ios, ['if preparingQuickFilters {', 'lhs.preparingQuickFilters == rhs.preparingQuickFilters'], 'phone loading visibility');
  has(s.tv, ['if sourceList.preparingQuickFilters {'], 'TV loading visibility');
  // Remember filters: the display region persists only through SourceQuickFilterMemory, writes on a viewer's
  // choice, and restores only when the scope resets (new title, profile or account), never mid-title.
  has(selection, ['SourceQuickFilterMemory.remember(selection, profile: quickFilterProfileID)'], 'remembered chips follow the viewer choice');
  has(display, ['let restoring = reset ? SourceQuickFilterMemory.restored(profile: profileID) : .init()',
    'quickFilterSession.install(index, resetSelection: reset, restoring: restoring,'], 'remembered chips restore on a scope reset only');
  need(!/SourceQuickFilterMemory/.test(projection), 'a cache refresh never reads or writes remembered chips');
  has(s.memoryKeys, ['static let enabled = "vortx.streams.rememberQuickFilters"', 'static let savedPrefix = "vortx.streams.savedQuickFilters."'],
    'the Remember filters keys');
  need(!/SourceQuickFilterPolicy|SourceSearch|CoreStream/.test(s.memoryKeys), 'the account boundary can name the keys without the source list types');
  has(s.memory, ['static let enabledKey = SourceQuickFilterMemoryKeys.enabled', 'static let keyPrefix = SourceQuickFilterMemoryKeys.savedPrefix',
    'static func storageKey(_ profile: UUID?) -> String { keyPrefix + (profile?.uuidString ?? "default") }',
    'guard isEnabled(defaults: defaults), let saved = load(storageKey(profile), defaults)', 'guard isEnabled(defaults: defaults) else { return }',
    'let pills = selection.pills', 'defaults.removeObject(forKey: key)', 'defaults.set(text, forKey: key)',
    'where key.hasPrefix(keyPrefix)', 'try? JSONDecoder().decode(Saved.self, from: data)',
    'defaults.object(forKey: enabledKey) as? Bool ?? true'], 'remembered chips default on, one saved value per profile and chips only');
  need(!/\.search\b|\[String: Saved\]/.test(s.memory), 'the search text is never stored, and no profile shares another profile\'s saved value');
  // Every account has the same owner profile id: the account boundary and a profile deletion forget the chips.
  has(between(s.playbackMemory, 'static let profileKeyPrefixes = [', '    ]'), ['SourceQuickFilterMemoryKeys.savedPrefix'],
    'the account boundary forgets the remembered chips');
  need(!/StreamRanking|UserDefaults|SourcePreferences|SourceQuickFilterMemory/.test(s.search), 'the matcher is pure');
  need(!/StreamRanking|UserDefaults|SourcePreferences/.test(s.sort), 'the sort policy is pure');
  const backupLocal = between(s.backup, 'static let deviceLocalKeys: Set<String> = [', '    ]');
  has(backupLocal, ['"vortx.streams.rememberQuickFilters"'], 'the setting stays on the device');
  has(between(s.backup, 'static let deviceLocalKeyPrefixes: [String] = [', '    ]'), ['"vortx.streams.savedQuickFilters."'],
    'the chips stay on the device');
  for (const settings of [s.tvSettings, s.iosSettings]) {
    has(settings, ['@AppStorage(SourceQuickFilterMemory.enabledKey)', 'SourceQuickFilterMemory.forgetAll()', 'Remember filters'],
      'Remember filters row on every Apple settings screen');
  }
  need(!/NativeAccepted|nativeAccepted|registryGeneration|quickFilterOwner/.test(display + rebuild), 'optional facets cannot add a native registry availability gate');
  has(between(s.model, 'func beginRefresh()', 'private func resetSettlementDeadline('),
    ['quickFilterWork?.cancel()', 'quickFilterSession.beginRefresh()'], 'same-title refresh retires displayed results');
  const retired = s.model.slice(s.model.indexOf('func sourceIndexLifecycleDidClose('));
  has(retired, ['retireQuickFilters(preservingOrder: true)'], 'index closure retires the filter scan without resetting the displayed sort');
  has(display, ['capture == snapshot?.capture else {\n            retireQuickFilters(preservingOrder: true)'], 'cache retirement preserves only the sort request');
  const deadlineOwner = s.model.includes('private func pageIdentity(') ? 'pageIdentity' : 'outputIdentity';
  has(between(s.model, 'if identityChanged {', 'resetSettlementDeadline(for: ' + deadlineOwner + '(for: next))'),
    ['retireQuickFilters()'], 'title change retires the filter scan');
  const cleanup = between(display, 'deinit {', '}');
  has(cleanup, ['quickFilterWork?.cancel()'], 'dismissal cancels the filter scan');
  if (display.includes('private var waitingExpiryTask:'))
    has(cleanup, ['waitingExpiryTask?.cancel()'], 'dismissal cancels the pending expiry');
  has(display, ['quickFilterSession.invalidate(preservingOrder: preservingOrder)', 'quickFilterIdentity = nil', 'quickFilterProfileID = nil',
    'quickFilterCacheCapture = nil'], 'retired source projection cannot be repopulated by a late cache event');
  const cache = between(s.model, 'Publishers.CombineLatest(debridCache.$cachedHashes', '        var events:');
  has(cache, ['debridCache.$cachedUsenetURLs', '.removeDuplicates', '.receive(on: DispatchQueue.main)',
    'self.projectQuickFilters()'], 'current cache snapshot');
  need(!/trigger\.send|\.refresh\(/.test(cache), 'cache facts do not trigger providers');
  const receipt = between(s.cache, 'var confirmedCacheSnapshot:', '    /// Collect the RAW-torrent');
  has(receipt, ['CredentialScopeRegistry.shared.capture()', 'CredentialScopeRegistry.shared.isCurrent(capture)',
    'lastQueriedCapture == capture && lastTorrentAccess.isCurrent ? cachedHashes : []',
    'lastUsenetQueriedCapture == capture && lastUsenetAccess.isCurrent ? cachedUsenetURLs : []'], 'actual cache-owner receipt');
  const producer = between(s.cache, 'final class DebridCacheAwareness:', '// MARK: - Browsable cloud library');
  has(producer, ['self.cacheGeneration == generation', 'self.usenetGeneration == generation',
    'CredentialScopeRegistry.shared.isCurrent(capture)', 'self.lastQueriedCapture = capture',
    'self.lastUsenetQueriedCapture = capture'], 'successful owner-fenced cache producers');
  has(s.policy, ['let visible = wantsBest ? bestGroups ?? groups : groups',
    'guard selection.isActive else { return visible }', 'return visible.compactMap { group in', String.raw`rows.map(\.stream)`,
    'row.cacheHash.map(cachedHashes.contains) == true', 'row.cacheURLs.contains(where: cachedUsenetURLs.contains)',
    'if ranges.isEmpty { ranges.insert(.unknown) }', 'if codecs.isEmpty { codecs.insert(.unknown) }',
    'let occurrence = used[key, default: 0]', 'used[key] = occurrence + 1',
    'lhs.stream == rhs.stream', 'let previous = priorIDs[key] ?? []',
    'occurrence < previous.count ? previous[occurrence] : UUID()',
    'hasher.combine(stream.fileIdx)', 'hasher.combine(hints?.filename)', 'hasher.combine(headers?[key])'], 'actual pure projection and full-record row reuse');
  need(s.policy.indexOf('let occurrence =') < s.policy.indexOf('func project('), 'duplicate identity allocated before filtering');
  const identity = between(s.policy, 'var priorIDs:', '        func project(');
  need(!/firstIndex|removeFirst|remove\(at:|contains\(.*\.id|usedIDs/.test(identity), 'duplicate buckets use O(1) cursor consumption, never repeated scans or shifts');
  need(!/UserDefaults|SourcePreferences|TrackPreferences|StreamRanking\.isCached|playableURL|JSONEncoder|JSONSerialization|SourceQuickFilterMemory/.test(s.policy), 'policy cannot persist/rank/resolve/serialize or treat URL as cache proof');
  has(s.policy, ['codec != nil || search.isActive }', 'if resetSelection { selection = restoring.pills }',
    'let words = selection.search.isActive ? searchWords.documents(for: groups) : [:]',
    '|| words[row.id].map { SourceSearch.matches(selection.search, $0) } == true)',
    'cacheURLs: stream.isUsenet ? stream.usenetURLs : [], tags: reported)',
    'if occurrence < previous.count, let words = priorWords[id] { keptWords[id] = words }',
    'qualityLabel: label(row.stream), tags: row.tags)', 'private final class SearchWords: @unchecked Sendable {',
    'if !complete {', 'complete = true'],
    'search is a list filter over parse-once rows, and a reset never restores it');
  // The rank rebuild runs on every source that arrives: it builds no search words while nobody searches.
  need(!/SourceSearch\.document|searchLabel\(/.test(identity), 'the rank rebuild builds no search words');
  const projected = between(s.policy, 'func project(', '    /// The actual model');
  need(!/\.sort(?:ed)?\(/.test(projected), 'projection preserves admitted source order');
  has(s.policy, ['struct Session: Sendable', 'groups = index.project(selection,', 'mutating func invalidate(preservingOrder: Bool = false)',
    'let requested = preservingOrder && manualBest', 'self = Session()\n            manualBest = requested',
    'guard scopeIsCurrent, !selection.confirmedCacheOnly || cacheIsCurrent else { return [] }'], 'actual tested session preserves All without cache availability');
  has(s.controls, ['Cache: Confirmed', 'Reported range:', 'Reported codec:', 'Reset quick filters',
    'All ranges', 'All codecs', 'provider-reported, not verified', 'Play and Quality are unchanged',
    'let change: @MainActor (SourceQuickFilterPolicy.Selection) -> Void'], 'honest controls, actor isolation and reset');
  need((s.ios.match(/sourceRows: suspended \? \[\] : sourceList.quickFilterGroups/g) || []).length === 3, 'movie/live/episode display binding');
  need((s.ios.match(/onQuickFiltersChange: \{ sourceList.setQuickFilters\(\$0\) \}/g) || []).length === 3, 'three real selection setters');
  has(s.ios, ['bestStream: sourceList.best', 'resolutionTiers: sourceList.tiers',
    'sourceRows.filter { sourceFilter == nil || $0.group.id == sourceFilter }',
    'private typealias SourceRow = SourceQuickFilterPolicy.Row', 'Array(sortedStreams(display).prefix(take))',
    'lhs.sourceRows == rhs.sourceRows', 'lhs.quickFilters == rhs.quickFilters', 'No sources match these list filters.',
    'var onQuickFiltersChange: (@MainActor (SourceQuickFilterPolicy.Selection) -> Void)? = nil'], 'iOS displayed rows and immutable play choice');
  const list = between(s.ios, 'struct iOSSourceList: View', 'extension iOSSourceList:');
  has(list, ['sourceSearchField(change: onQuickFiltersChange)', 'TextField("Search sources", text:',
    'quickFilters.search.text', 'change(quickFilters.searching($0))', 'change(quickFilters.searching(""))',
    'visibleGroups.reduce(0)', 'Every word must match', 'Clear search'], 'iPhone, iPad and Mac list search and count');
  has(s.tv, ['let groups = sourceList.groups', 'let best = sourceList.best',
    'let visible = sourceList.quickFilterGroups.filter', 'let ordered = order?.promoted(sourceRows', 'rows.append(contentsOf: ordered.prefix(count))',
    'private typealias SourceRow = SourceQuickFilterPolicy.Row',
    'SourceQuickFilterControls(selection: sourceList.quickFilters, change: sourceList.setQuickFilters)',
    'filterBarOwnsUpEscape(groupsCount: groups.count, hasQuickFilters: true)',
    'sourceRowOwnsUpEscape(at: index, groupsCount: groups.count, hasQuickFilters: true)',
    'No sources match these list filters.'], 'TV source projection/focus wiring');
  has(s.tv, ['TVSourceSearchControls(selection: sourceList.quickFilters, change: sourceList.setQuickFilters, sort: $sourceSort)',
    'if sourceSort == .addon || sourceSort == .best {', String.raw`SourceSortPolicy.sorted(visible.flatMap(\.rows), by: sourceSort,`,
    '@State private var sourceSort: SourceSortPolicy.Mode = .addon',
    'sourceSort == .addon ? group.addonRows : group.rows'], 'TV search and sort order rows only');
  has(list, ['@State private var sortMode: SourceSort = .addon', 'case .addon:   sorted = group.addonRows'], 'phone and Mac provider display order');
  has(rebuild, ['supplied: assembled, addonOrder: addonOrder'], 'pre-score provider positions');
  need(!s.tv.includes('SourcePreferences.shared.defaultSourceSort') &&
       !list.includes('SourcePreferences.shared.defaultSourceSort'), 'source list sorting is scoped to this visit');
  has(s.tvSearch, ['next.search = SourceSearch.Query(text)', 'next.search = .empty',
    'let change: @MainActor (SourceQuickFilterPolicy.Selection) -> Void', 'Search sources'], 'TV search field is a list filter');
  const tags = between(s.ranking, 'static func flavorTags(', '    /// The parsed file size');
  has(s.ranking, ['static func hdrTag(_ text: String) -> String?', 'let text = positiveRangeEvidence(text)',
    'if boundedMatch(text, #"hdr10(?:\\+|plus|p)"#) { return "HDR10+" }'], 'HDR evidence is bounded');
  has(tags, ['let t = qualityText(s)', 'tags.append("DV")', 'if let hdr = hdrTag(t) { tags.append(hdr) }',
    'tags.append("HEVC")', 'tags.append("H.264")', 'tags.append("AV1")'], 'actual provider-text tag origin');
  for (const target of ['VortXiOSNative', 'VortXMac', 'VortXTV', 'VortXTVLite']) {
    const start = s.project.indexOf('  ' + target + ':\n');
    need(start >= 0, 'missing app target ' + target);
    const next = s.project.slice(start + 3).search(/^  \w[^\n]*:\s*$/m);
    const block = next < 0 ? s.project.slice(start) : s.project.slice(start, start + 3 + next);
    need(block.includes('- path: SourcesShared'), 'shared helper not enrolled: ' + target);
    need(block.includes(target.startsWith('VortXTV') ? '- path: SourcesTV' : '- SourcesiOS'), 'real source surface missing: ' + target);
  }
}
contract(sources);
const mutations = [
  ['policy', 'let visible = wantsBest ? bestGroups ?? groups : groups', 'let visible = groups'],
  ['policy', 'guard selection.isActive else { return visible }', 'guard selection.isActive else { return groups }'],
  ['policy', 'return visible.compactMap { group in', 'return groups.compactMap { group in'],
  ['model', 'reportedTags: StreamRanking.flavorTags', 'reportedTags: { _ in [] }'],
  ['model', 'quickFilterSession.beginRefresh()', ''],
  ['model', 'deinit {', 'func deferredCleanup() {'],
  ['model', 'resetSettlementDeadline(for:', 'ignoreDeadline(for:'],
  ['model', 'includeReportedTags: includeReportedTags,', 'includeReportedTags: true,'],
  ['model', 'retainsQuickFilters && quickFilterSession.selection.requiresReportedTags', 'true'],
  ['model', 'guard !Task.isCancelled, input.matches(quickFilterSession.index)', 'guard true'],
  ['model', 'capture == quickFilterCacheCapture, capture == snapshot?.capture', 'true'],
  ['ios', 'preparingQuickFilters: sourceList.preparingQuickFilters', 'preparingQuickFilters: false'],
  ['tv', 'if sourceList.preparingQuickFilters {', 'if false {'],
  ['model', 'publicationOwner.installQuickFilterIndex(quickFilterIndex)', ''],
  ['model', 'guard let publicationOwner = owner else { return }', 'let publicationOwner = owner!'],
  ['model', 'guard gen == publicationOwner.generation, let core = publicationOwner.core,', 'guard let core = publicationOwner.core,'],
  ['model', 'ObjectIdentifier(core) == originalCoreIdentity else { return }', 'true else { return }'],
  ['model', 'publicationOwner.publishedGroups = ranked', 'self.publishedGroups = ranked'],

  ['model', 'quickFilterSession.select(selection,', 'trigger.send(); quickFilterSession.select(selection,'],
  ['model', 'quickFilterProfileID != profileID', 'false'],
  ['model', 'let snapshot = debridCache?.confirmedCacheSnapshot', 'let snapshot = nil'],
  ['model', 'cacheIsCurrent: quickFilterCacheCapture.map { CredentialScopeRegistry.shared.isCurrent($0) } == true', 'cacheIsCurrent: true'],
  ['model', 'quickFilterSession.invalidate(preservingOrder: preservingOrder)', ''],
  ['model', 'retireQuickFilters(preservingOrder: true)', 'retireQuickFilters()'],
  ['policy', 'let requested = preservingOrder && manualBest', 'let requested = true'],
  ['model', 'quickFilterSession.displayed(', 'quickFilterOwner.map { _ in [] } ?? quickFilterSession.displayed('],
  ['model', 'previous: previousQuickFilterIndex', 'previous: nil'],
  ['cache', 'lastQueriedCapture == capture && lastTorrentAccess.isCurrent ? cachedHashes : []', 'cachedHashes'],
  ['cache', 'lastUsenetQueriedCapture == capture && lastUsenetAccess.isCurrent ? cachedUsenetURLs : []', 'cachedUsenetURLs'],
  ['policy', 'row.cacheHash.map(cachedHashes.contains) == true', 'true'],
  ['policy', 'row.cacheURLs.contains(where: cachedUsenetURLs.contains)', 'false'],
  ['policy', 'if ranges.isEmpty { ranges.insert(.unknown) }', ''],
  ['policy', 'let occurrence = used[key, default: 0]', 'let occurrence = 0'],
  ['policy', 'lhs.stream == rhs.stream', 'lhs.stream.id == rhs.stream.id'],
  ['policy', 'occurrence < previous.count ? previous[occurrence] : UUID()', 'UUID()'],
  ['policy', '!selection.confirmedCacheOnly || cacheIsCurrent', 'cacheIsCurrent'],
  ['controls', 'provider-reported, not verified', 'verified'],
  ['controls', 'let change: @MainActor', 'let change:'],
  ['ios', 'sourceRows: suspended ? [] : sourceList.quickFilterGroups', 'sourceRows: []'],
  ['ios', 'lhs.quickFilters == rhs.quickFilters', 'true'],
  ['ios', 'sourceSearchField(change: onQuickFiltersChange)', ''],
  ['ios', 'change(quickFilters.searching($0))', 'change(.init())'],
  ['ios', 'visibleGroups.reduce(0)', 'groups.reduce(0)'],
  ['ios', 'sourceRows.filter { sourceFilter == nil || $0.group.id == sourceFilter }', 'sourceRows.filter { sourceFilter == nil || $0.group.addon == sourceFilter }'],
  ['tv', 'let visible = sourceList.quickFilterGroups.filter', 'let visible = sourceList.groups.filter'],
  ['tv', 'filterBarOwnsUpEscape(groupsCount: groups.count, hasQuickFilters: true)', 'filterBarOwnsUpEscape(groupsCount: groups.count)'],
  ['model', 'searchLabel: StreamRanking.qualityLabel', 'searchLabel: { _ in "Other" }'],
  ['model', 'SourceQuickFilterMemory.remember(selection, profile: quickFilterProfileID)', ''],
  ['model', 'let restoring = reset ? SourceQuickFilterMemory.restored(profile: profileID) : .init()', 'let restoring = SourceQuickFilterMemory.restored(profile: profileID)'],
  ['policy', 'if resetSelection { selection = restoring.pills }', 'if resetSelection { selection = restoring }'],
  ['policy', '|| words[row.id].map { SourceSearch.matches(selection.search, $0) } == true)', '|| true)'],
  ['policy', 'let words = selection.search.isActive ? searchWords.documents(for: groups) : [:]', 'let words = searchWords.documents(for: groups)'],
  ['model', 'if quickFilterSearchTyped { quickFilterIndex.prepareSearch() }', ''],
  ['policy', 'codec != nil || search.isActive }', 'codec != nil }'],
  ['memory', 'guard isEnabled(defaults: defaults) else { return }', ''],
  ['memory', 'let pills = selection.pills', 'let pills = selection'],
  ['search', 'enum SourceSearch {', 'enum SourceSearch { static let ranking = StreamRanking.self'],
  ['tv', 'if sourceSort == .addon || sourceSort == .best {', 'if true {'],
  ['tv', 'sourceSort == .addon ? group.addonRows : group.rows', 'group.rows'],
  ['ios', 'case .addon:   sorted = group.addonRows', 'case .addon:   sorted = group.rows'],
  ['model', 'supplied: assembled, addonOrder: addonOrder', 'supplied: ranked, addonOrder: []'],
  ['tvSearch', 'next.search = SourceSearch.Query(text)', 'next.search = .empty'],
  ['backup', '"vortx.streams.savedQuickFilters.",', ''],
  ['playbackMemory', 'SourceQuickFilterMemoryKeys.savedPrefix,', ''],
  ['memory', 'static func storageKey(_ profile: UUID?) -> String { keyPrefix + (profile?.uuidString ?? "default") }',
    'static func storageKey(_ profile: UUID?) -> String { keyPrefix }'],
  ['tvSettings', 'SourceQuickFilterMemory.forgetAll()', '']
];
for (const [key, from, to] of mutations) {
  need(sources[key].includes(from), 'missing negative-control site');
  let rejected = false;
  try { contract({ ...sources, [key]: sources[key].replace(from, to) }); } catch { rejected = true; }
  need(rejected, 'source contract missed mutation: ' + from);
}
console.log('Source quick-filter caller contracts PASS; ' + mutations.length + ' negative controls rejected');

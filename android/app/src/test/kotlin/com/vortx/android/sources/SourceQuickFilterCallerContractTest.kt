package com.vortx.android.sources

import java.io.File
import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Real caller/source bindings, not Compose focus/render or live account correctness proof. */
class SourceQuickFilterCallerContractTest {
    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()
    private val main = "src/main/kotlin/com/vortx/android/"
    private fun between(source: String, start: String, end: String): String {
        val from = source.indexOf(start)
        val to = source.indexOf(end, from + start.length)
        require(from >= 0 && to > from) { "Missing reviewed source boundary" }
        return source.substring(from, to)
    }
    /** The whole call starting at [start], through its matching closing parenthesis. */
    private fun call(source: String, start: String): String {
        val from = source.indexOf(start)
        require(from >= 0) { "Missing reviewed call" }
        var depth = 0
        for (index in from until source.length) {
            when (source[index]) {
                '(' -> depth++
                ')' -> if (--depth == 0) return source.substring(from, index + 1)
            }
        }
        error("Unclosed reviewed call")
    }
    private fun sha256(text: String) = MessageDigest.getInstance("SHA-256").digest(text.toByteArray())
        .joinToString("") { "%02x".format(it) }

    @Test fun `actual cache check fold preserves every target owner credential and generation fence`() {
        val vm = read(main + "ui/viewmodel/DetailViewModel.kt")
        val fold = between(vm, "    private fun runCacheCheck(", "    /// Fold a \"cached\" marker")
        assertTrue(fold.contains("val hits = debrid.cacheCheck(hashes, owner)"))
        val mark = fold.indexOf("com.vortx.android.sources.markAccountConfirmedCache(")
        val firstFence = fold.indexOf("return@launch", fold.indexOf("val hits ="))
        val publication = fold.indexOf("sourceModel.setRawGroups(sourcePublicationBridge.recordDecoration(request, rows))")
        assertTrue(firstFence in 0 until mark && publication > mark)
        listOf(
            "episodeId != _selectedEpisodeId.value", "episodeId == _selectedEpisodeId.value",
            "!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())",
            "sourceRequestFence.accepts(request, sourceSticky.currentProfileId())",
            "!cacheCheckGate.isCurrent(cacheGeneration)", "cacheCheckGate.isCurrent(cacheGeneration)",
            "!debridKeys.isCurrent(owner)", "debridKeys.isCurrent(owner)",
            "debridKeys.currentCredentialRevision() != credentialRevision",
            "debridKeys.currentCredentialRevision() == credentialRevision",
            "val cacheDisplayRevision = DebridKeys.credentialRevision.value",
            "DebridKeys.credentialRevision.value != cacheDisplayRevision",
            "decorateCached(raw, torrentServices.keys), torrentServices.keys, cacheDisplayRevision,",
        ).forEach { assertTrue("Missing actual cache fold fence: $it", fold.contains(it)) }
        assertTrue(fold.substring(mark, publication).contains("decorated !== raw"))
        listOf("episodeId == _selectedEpisodeId.value", "sourceRequestFence.accepts(request, sourceSticky.currentProfileId())",
            "cacheCheckGate.isCurrent(cacheGeneration)", "debridKeys.isCurrent(owner)",
            "debridKeys.currentCredentialRevision() == credentialRevision",
            "DebridKeys.credentialRevision.value == cacheDisplayRevision").forEach {
            assertTrue("Missing final publication fence: $it", fold.substring(mark, publication).contains(it))
        }
        // Exact original text/id cache-decoration mechanism stays intact (29494785 / a5e677c2).
        val decoration = between(vm, "    private fun decorateCached(", "    /// The effective per-title")
        assertEquals("229e4fbbca9b5948dece948dbc5a0740ffac35fd487c9f8aeb5f62c33fa5623a", sha256(decoration))
    }

    @Test fun `cache publication source contract rejects bridge bypass and every final fence removal`() {
        val vm = read(main + "ui/viewmodel/DetailViewModel.kt")
        val fold = between(vm, "    private fun runCacheCheck(", "    /// Fold a \"cached\" marker")
        assertTrue(cachePublicationIsFenced(fold))
        val publication = "sourceModel.setRawGroups(sourcePublicationBridge.recordDecoration(request, rows))"
        assertFalse(cachePublicationIsFenced(fold.replace(publication, "sourceModel.setRawGroups(decorated)")))
        finalCachePublicationFences.forEach { fence ->
            assertTrue("Negative control must change production source: $fence", fold.contains(fence))
            assertFalse("Missing final fence was accepted: $fence", cachePublicationIsFenced(fold.replace(fence, "true")))
        }
    }

    private val finalCachePublicationFences = listOf(
        "hashes.current()",
        "val latest = sourcePublicationBridge.currentGroups(request) ?: return@launch",
        "val rows = if (latest === raw) decorated else keepSourceDecorations(latest, decorated)",
        "decorated !== raw", "episodeId == _selectedEpisodeId.value",
        "sourceRequestFence.accepts(request, sourceSticky.currentProfileId())",
        "cacheCheckGate.isCurrent(cacheGeneration)", "debridKeys.isCurrent(owner)",
        "debridKeys.currentCredentialRevision() == credentialRevision",
        "DebridKeys.credentialRevision.value == cacheDisplayRevision",
    )

    private fun cachePublicationIsFenced(fold: String): Boolean {
        val mark = fold.indexOf("com.vortx.android.sources.markAccountConfirmedCache(")
        val publication = fold.indexOf("sourceModel.setRawGroups(sourcePublicationBridge.recordDecoration(request, rows))")
        if (mark < 0 || publication <= mark) return false
        val finalGuard = fold.substring(mark, publication)
        return finalCachePublicationFences.all(finalGuard::contains)
    }

    @Test fun `transient evidence cannot come from provider import saved state or a ranker heuristic`() {
        val model = read(main + "model/Media.kt")
        assertTrue(model.contains("@Transient val accountConfirmedCacheRevision: Long? = null"))
        listOf("engine/EngineState.kt", "profile/LastStreamStore.kt", "communityjs/CommunityJsProviderSource.kt",
            "torbox/TorBoxSearchSource.kt", "singularity/SourceIndexClient.kt", "engine/StreamRanking.kt").forEach { path ->
            assertFalse("Transient evidence must not be decoded/persisted/ranked in $path", read(main + path).contains("accountConfirmedCacheRevision"))
        }
        val policy = read(main + "sources/SourceQuickFilters.kt")
        assertFalse(policy.contains("StreamRanking"))
        assertFalse(policy.contains("SharedPreferences"))
        assertFalse(policy.contains("nativePlaybackToken"))
        assertTrue(policy.contains("source.copy(accountConfirmedCacheRevision = proof)"))
        assertTrue(policy.contains("source.accountConfirmedCacheRevision == currentRevision"))
        assertTrue(policy.contains("currentRevision >= 0"))
        assertTrue(policy.contains("private val entries by lazy"))
        assertTrue(policy.contains("!source.isUsenet && !source.isMediaServer"))
        assertTrue(policy.contains("hash in hashes"))
    }

    @Test fun `closed pickers defer full source scans on both screens`() {
        for ((path, key, groups) in listOf(
            Triple("ui/screens/DetailScreen.kt", "facetIndex", "filteredGroups"),
            Triple("ui/tv/TvSourceList.kt", "groups", "groups"),
        )) {
            val src = read(main + path)
            assertTrue(src.contains("by remember($key) { lazy { detailAudioLanguageOptions($groups) } }"))
            assertTrue(src.contains("by remember($key) { lazy { StreamRanking.tiers($groups) } }"))
            assertTrue(src.contains("remember($key) { StreamRanking.hasQualityOptions($groups) }"))
        }
    }

    @Test fun `phone jumps wait for a mounted section and TV does not announce zero during search`() {
        val phone = read(main + "ui/screens/DetailScreen.kt")
        val jump = between(phone, "val rowsReady by rememberUpdatedState(result != null)", "val availableAudioLanguages by remember(facetIndex)")
        assertTrue(jump.contains("LaunchedEffect(effectiveSourceFilter, sourceJumpRevision)"))
        val awaitRows = jump.indexOf("snapshotFlow { rowsReady }.first { it }")
        assertTrue(awaitRows >= 0 && jump.indexOf("bringIntoView()") > awaitRows)
        val tv = read(main + "ui/tv/TvSourceList.kt")
        val results = call(tv, "TvSourceResultsList(")
        assertTrue(results.contains("total = facetCount.takeIf { result != null }"))
        assertTrue(tv.contains("if (total == null) stringResource(R.string.player_sources)"))
    }

    @Test fun `pending search hides library rows and actions without unmounting an owned verification`() {
        for (caller in listOf("ui/screens/DetailScreen.kt", "ui/tv/TvSourceList.kt")) {
            val src = read(main + caller)
            assertTrue(src.contains("val listed = if (serverOnly) copies else result"))
            assertTrue(src.contains("if (serverOnly) null else key(facetIndex)"))
            assertTrue(src.contains("val displayed = if (listed == null) emptyList() else library?.filter?.displayed(listed) ?: listed"))
            val library = src.indexOf("val displayed = if (listed == null)")
            val best = src.indexOf("rememberManualBest(quickFilterScope, groups,")
            assertTrue("Sort must never replace the filter owner", library >= 0 && best > library)
            assertTrue(src.contains("val facetGroups = remember(sort, displayed, groups, ranked)"))
            assertTrue(src.contains("sort == \"addon\" -> SourceSortPolicy.addonGroups(displayed, groups)"))
            assertTrue(src.contains("ranked !== groups -> SourceSortPolicy.bestGroups(displayed, ranked)"))
            assertTrue(src.contains("visible = listed != null"))
        }
        val filter = read(main + "ui/components/LibrarySourceFilter.kt")
        assertTrue(filter.contains("SideEffect { selection.commit(rows) }"))
        val control = between(filter, "fun Control(", "val label = when")
        assertTrue(control.indexOf("DisposableEffect(owner, check)") in 0 until control.indexOf("if (!visible) return"))
        assertTrue(control.indexOf("currentAction !== action") in 0 until control.indexOf("onManual()"))
        assertTrue(control.contains("if (!check.valid(start, now)) break"))
    }

    @Test fun `coalesced same profile transitions retire the worker with its original viewer token`() {
        val worker = read(main + "ui/components/SourceFilterSession.kt")
        assertTrue(worker.contains("val selection = profiles?.preparedPlaybackChanges?.collectAsState()?.value"))
        assertTrue(worker.contains("val access = profiles?.preparedPlaybackAccess"))
        assertTrue(worker.contains("remember(scope, viewer, selection, access, currentCacheRevision)"))
        assertTrue(worker.contains("profiles?.preparedPlaybackAccess === access"))
    }

    @Test fun `existing account credential and profile lifecycles discard prior confirmed rows`() {
        val vm = read(main + "ui/viewmodel/DetailViewModel.kt")
        val reset = between(vm, "    private fun rebuildForProfile(", "    /// Load + assemble the sources")
        listOf("debridCacheEvidence = null", "sourceModel.setRawGroups(emptyList())", "_streams.value = UiState.Loading").forEach {
            assertTrue(reset.contains(it))
        }
        val phone = read(main + "ui/VortXApp.kt")
        val tv = read(main + "ui/tv/TvApp.kt")
        listOf(phone, tv).forEach { shell ->
            assertTrue(shell.contains("val detailDeliveryRevision = rememberDetailSourceRevision("))
            assertTrue(shell.contains("debridCredentialRevision, playing?.isTrailer == false, detailGeneration, detailViewer,"))
            assertTrue(shell.contains("val detailSourceEpoch = \"\u0024debridOwnerEpoch:\u0024detailDeliveryRevision:\u0024sourceSettingsRevision\""))
            assertTrue(shell.contains("rememberReplacingViewModelStoreOwner("))
            assertTrue(shell.contains("\u0024detailSourceEpoch"))
        }
    }

    @Test fun `phone tablet list filters do not redirect Quality Audio Copy or playback`() {
        val caller = read(main + "ui/screens/DetailScreen.kt")
        val body = between(caller, "private fun SourcesSection(", "/// The render window for the DET-2")
        listOf("quickFilterScope = viewModel to selectedEpisodeId", "remember(quickFilterScope)").forEach { assertTrue(caller.contains(it)) }
        listOf("rememberSourceFilterSession(quickFilterScope, filteredGroups, currentCacheRevision)", "facetIndex.matchingGroups(quickFilters, currentCacheRevision)", "val filtered = facetGroups",
            "StreamRanking.tiers(filteredGroups)", "StreamRanking.variantOptions(filteredGroups, activeTier)",
            "detailAudioLanguageOptions(filteredGroups)", "copyableSourceLinks(filteredGroups)",
            "onAudioLanguageHintChange(code)", "onPlay(source)", "SourceQuickFilterControls(",
            "No sources match these list filters.").forEach { assertTrue(body.contains(it)) }
        assertTrue(caller.contains("val cacheDisplayRevision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()"))
        assertTrue(caller.contains("currentCacheRevision = maxOf(cacheDisplayRevision, DebridKeys.credentialRevision.value)"))
        val change = between(body, "                            onChange = {", "                            button =")
        listOf("onPlay", "onRefresh", "onSortChange", "onAudioLanguageHintChange", "onPin").forEach { assertFalse(change.contains(it)) }
        assertTrue(change.contains("pinMenuFor = null") && change.contains("renderLimit = SOURCE_WINDOW_INITIAL"))
        assertTrue(body.indexOf("copyableSourceLinks(filteredGroups)") < body.indexOf("SourceQuickFilterControls("))
    }

    @Test fun `TV list filters keep original groups for control authority and Best row`() {
        val caller = read(main + "ui/tv/TvSourceList.kt")
        val detail = read(main + "ui/tv/TvDetailScreen.kt")
        assertTrue(detail.contains("quickFilterScope = viewModel to selectedEpisodeId"))
        assertTrue(detail.contains("currentCacheRevision = maxOf(cacheDisplayRevision, com.vortx.android.debrid.DebridKeys.credentialRevision.value)"))
        assertTrue(detail.contains("val cacheDisplayRevision by com.vortx.android.debrid.DebridKeys.credentialRevision.collectAsStateWithLifecycle()"))
        listOf("quickFilterScope = quickFilterScope", "remember(quickFilterScope)", "rememberSourceFilterSession(quickFilterScope, groups, currentCacheRevision)",
            "facetIndex.matchingGroups(quickFilters, currentCacheRevision)",
            "tvSourceWindow(facetGroups, collapsed, renderLimit, jumpGroupKey)", "val expandableTotal = facetGroups.mapIndexed",
            "groups = facetGroups", "total = facetCount", "best = best", "No sources match these list filters.").forEach {
            assertTrue(caller.contains(it))
        }
        val content = between(caller, "private fun TvSourceListContent(", "/// Rendering-only leaf:")
        val controls = between(content, "        TvSourceControlsRow(", "        if (result == null) LinearProgressIndicator(")
        assertTrue(controls.contains("groups = groups") && controls.contains("onPlay = onPlay"))
        val change = between(controls, "            onQuickFiltersChange = {", "        )")
        listOf("jumpLease = null", "jumpGroupKey = null", "jumpRevision++", "pinMenuFor = null").forEach { assertTrue(change.contains(it)) }
        listOf("onPlay(", "onSortChange(", "onAudioLanguageHintChange(").forEach { assertFalse(change.contains(it)) }
        assertTrue(caller.contains("item(key = \"source-quick-filters\")"))
        val chip = between(caller, "item(key = \"source-quick-filters\")", "\n        }")
        assertTrue(chip.contains("TvFilterChip(label = label, selected = selected, onClick = click,"))
        assertTrue(chip.contains("idleAlpha = VortXGlass.sourceFillAlpha)"))
        // Empty-filter result cannot take the original no-sources early-return path and hide its reset.
        assertTrue(content.indexOf("if (total == 0)") < content.indexOf("TvSourceControlsRow("))
        assertFalse(content.contains("if (facetCount == 0) {\n        // Done"))
    }

    @Test fun `shared menu exposes All Unknown and reset without stored settings`() {
        val menu = read(main + "ui/components/SourceQuickFilterControls.kt")
        listOf("Cache:", "Reported range:", "Reported codec:", "SourceCacheFacet.entries", "SourceRangeFacet.entries",
            "SourceCodecFacet.entries", "\"All\" to null", "Reset list filters", "onChange(SourceQuickFilters())").forEach { assertTrue(menu.contains(it)) }
        listOf("rememberSaveable", "SharedPreferences", "SourcePreferencesStore", "onPlay", "onRefresh", "setSourceSort").forEach {
            assertFalse(menu.contains(it))
        }
    }

    @Test fun `All and cache-only bypass format parsing and cheap revision changes reproject visible rows`() {
        val policy = read(main + "sources/SourceQuickFilters.kt")
        val projection = between(policy, "    fun matchingGroups(", "/** Actual cache-check observations")
        val all = projection.indexOf("if (!filters.active) return groups")
        val cacheOnly = projection.indexOf("if (filters.range == null && filters.codec == null)")
        val formats = projection.indexOf("entries[index]")
        assertTrue(all >= 0 && cacheOnly > all && formats > cacheOnly)
        val fast = projection.substring(cacheOnly, formats)
        assertTrue(fast.contains("filters.acceptsCache(sourceConfirmedCacheIsCurrent(it, currentCacheRevision))"))
        assertFalse(fast.contains("sourceQuickFilterFacts("))
        assertTrue(policy.contains("private val entries by lazy"))
        listOf("ui/screens/DetailScreen.kt", "ui/tv/TvSourceList.kt").forEach { caller ->
            val source = read(main + caller)
            assertFalse(source.contains("SourceQuickFilterIndex("))
            assertTrue(source.contains("val result = facetIndex.matchingGroups(quickFilters, currentCacheRevision)"))
            assertTrue(source.contains("val matches = result.orEmpty()"))
            assertTrue(source.contains("if (result == null) LinearProgressIndicator("))
        }
        val worker = read(main + "ui/components/SourceFilterSession.kt")
        assertTrue(worker.contains("SourceQuickFilterIndex(groups, facts)"))
        assertTrue(worker.contains("SourceFilterSession(groups, ::sourceSearchFacts, work = work"))
        assertTrue(worker.contains("remember(scope, viewer, selection, access, currentCacheRevision)"))
        assertTrue(worker.contains("remember(work, SourceFilterRows(groups))"))
        assertTrue(worker.contains("remember(this, filters, revision)"))
        assertTrue(worker.contains("LaunchedEffect(slot)"))
        assertTrue(worker.contains("withContext(Dispatchers.Default)"))
        assertTrue(worker.contains("if (current()) slot.value = next"))
        assertFalse(worker.contains("NativeProviderAccess.read("))
        assertFalse(policy.contains("NativeProviderAccess.read("))
        assertFalse(policy.contains("currentCredentialRevision("))
    }

    @Test fun `search reads cached words and remembered chips stay device-local outside the projection`() {
        val policy = read(main + "sources/SourceQuickFilters.kt")
        assertTrue(policy.contains("val search: SourceSearchQuery = SourceSearchQuery.EMPTY"))
        assertTrue(policy.contains("range != null || codec != null || search.isActive"))
        assertTrue(policy.contains("private val documents by lazy"))
        assertTrue(policy.contains("if (!query.isActive) return { true }"))
        val search = read(main + "sources/SourceSearch.kt")
        listOf("StreamRanking", "SharedPreferences", "Context").forEach { assertFalse(search.contains(it)) }
        val memory = read(main + "sources/SourceQuickFilterMemory.kt")
        assertTrue(memory.contains("if (!enabled) return"))
        assertTrue(memory.contains("val pills = filters.pills"))
        assertFalse(memory.contains(".search"))
        val backup = read(main + "backup/SettingsBackup.kt")
        val deviceLocal = between(backup, "val DEVICE_LOCAL_KEYS: Set<String> = setOf(", "    )")
        assertTrue(deviceLocal.contains("\"vortx.streams.rememberQuickFilters\""))
        val deviceLocalPrefixes = between(backup, "private val DEVICE_LOCAL_KEY_PREFIXES = listOf(", "    )")
        assertTrue(deviceLocalPrefixes.contains("\"vortx.streams.savedQuickFilters.\""))
        val phone = between(read(main + "ui/screens/DetailScreen.kt"), "private fun SourcesSection(", "/// The render window for the DET-2")
        val tv = between(read(main + "ui/tv/TvSourceList.kt"), "private fun TvSourceListContent(", "/// Rendering-only leaf:")
        listOf(phone, tv).forEach { caller ->
            assertTrue(caller.contains("var quickFilters by remember(quickFilterScope) { mutableStateOf(quickFilterMemory.restored()) }"))
            assertTrue(caller.contains("quickFilterMemory.remember(it)"))
            assertTrue(caller.contains("SourceSearchField("))
            val field = call(caller, "SourceSearchField(")
            listOf("onPlay", "onRefresh", "onSortChange", "onAudioLanguageHintChange", "onPin", "quickFilterMemory")
                .forEach { assertFalse("search field must stay display-only: $it", field.contains(it)) }
        }
    }
}

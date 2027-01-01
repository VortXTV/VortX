package com.vortx.android.profile

import java.io.File
import org.junit.Assert.*
import org.junit.Test

/** Source wiring audit complements coordinator tests when a Compose runtime is unavailable. */
class ProfileSelectionWiringTest {
    private fun source(path: String): String = listOf("src/main/kotlin", "app/src/main/kotlin", "android/app/src/main/kotlin")
        .map { File("$it/com/vortx/android/$path") }.first(File::isFile).readText()

    @Test fun `both cold hosts gate content on typed completion and return Back to picker`() {
        val phone = source("ui/VortXApp.kt")
        val tv = source("ui/tv/TvApp.kt")
        assertTrue(phone.contains("WhosWatchingScreen(pickerRoster, onDone = { showWhosWatching = false }, onSelected = {"))
        assertTrue(phone.contains("if (showProfiles) ProfileSelectionOrigin.PROFILE_MANAGEMENT else ProfileSelectionOrigin.PICKER"))
        assertTrue(tv.contains("TvWhosWatching(pickerRoster, onDone = { manualPicker = false },"))
        for (host in listOf(phone, tv)) {
            val selection = host.substringAfter("profileSelection?.let {").substringBefore("// The title currently")
            assertTrue(selection.contains("ProfileSelectionSurface(request, handoff,"))
            assertTrue(selection.contains("return@VortXTheme"))
            assertTrue(selection.contains("onChooseAgain = { profileSelection = null;"))
        }
        for (host in listOf(phone, tv)) {
            assertTrue(host.contains("ProfilePickerAccountHost(syncManager, pickerAccountModel, diagnosticAdmission = ::currentPickerDiagnosticExportAllowed, retirePickerUi = { profileSelection = null }"))
            assertTrue(host.contains("onSignOutRequest = requestSignOut"))
            assertTrue(host.indexOf("ProfilePickerAccountHost(") < (host.indexOf("// The title currently").takeIf { it >= 0 } ?: host.length))
        }
        val accountHost = source("ui/profilepicker/ProfilePickerAccountHost.kt")
        assertTrue(accountHost.contains("model.signOut(original)"))
        assertTrue(accountHost.contains("model.requestClosePickerPresentation()"))
        assertTrue(accountHost.contains("diagnosticAdmission: () -> Boolean"))
        assertTrue(phone.contains("diagnosticAdmission = ::currentPickerDiagnosticExportAllowed"))
        assertTrue(tv.contains("diagnosticAdmission = ::currentPickerDiagnosticExportAllowed"))
        assertFalse(accountHost.contains("UnifiedSignInScreen"))
        assertFalse(accountHost.contains("TvLoginScreen"))
        assertFalse(accountHost.contains("showPicker = false"))
        assertFalse(accountHost.contains("showWhosWatching = false"))
        val surface = source("ui/profilepicker/ProfileSelectionSurface.kt")
        assertTrue(surface.contains("handoff.complete(presentation.request)"))
        assertTrue(surface.contains("BackHandler(onBack = onChooseAgain)"))
        assertTrue(surface.contains("handoff.signIn(request, email, password)"))
    }

    @Test fun `tools wraps only main picker while account and native selection guards remain separate`() {
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val host = source(path)
            assertTrue(host.contains("val pickerToolsModel = rememberPickerToolsModel(syncManager, externalRestore = restoreExclusion)"))
            assertTrue(host.contains("?.pickerAccountFileRestoreExclusion(syncManager)"))
            assertTrue(host.contains("pickerToolsModel.restoreStatusOwner.collectAsStateWithLifecycle()"))
            assertTrue(host.contains("statusOnlyOwner = original, statusOnlyAdmission = statusAdmission"))
            assertTrue(host.contains("(pickerToolsState.open && pickerToolsModel.state.value.open)"))
            assertTrue(host.contains("ProfilePickerToolsHost(pickerToolsModel, isTv ="))
            assertTrue(host.contains("diagnosticAdmission = ::currentPickerDiagnosticExportAllowed"))
            assertTrue(host.contains("pickerToolsState.open"))
        }
        val tools = source("ui/profilepicker/ProfilePickerToolsHost.kt")
        assertTrue(tools.contains("diagnosticAdmission: () -> Boolean"))
        assertTrue(tools.contains("model.destinationReturned(originalRequest, tree)"))
        assertTrue(tools.contains("key(request.routeId, request.operationId)"))
        assertTrue(tools.contains("BackHandler(enabled = state.open"))
        assertTrue(tools.contains("entryFocus.requestFocus()"))
        assertTrue(tools.contains("remember(model, state.routeGeneration) { controller.attachPicker() }"))
        assertTrue(tools.contains("remember(model, attachment, state.presentationId) { controller.renderedActions(attachment) }"))
        assertTrue(tools.contains("if (state.open && presentationCurrent && actionGrant != null)"))
        assertTrue(tools.contains("onDownload = { controller.download(actionGrant) }"))
        val controller = source("ui/profilepicker/ProfilePickerToolsController.kt")
        val download = controller.substringAfter("fun download(expected: PickerToolsActionGrant)").substringBefore("fun claimDestinationLaunch")
        assertFalse(download.contains("accounts.capture()"))
        assertTrue(controller.contains("route.original?.let(accounts::isCurrent)"))

        assertFalse(tools.contains("onSelected"))
        assertFalse(tools.contains("CreateDocument"))
        val model = source("ui/viewmodel/ProfilePickerToolsViewModel.kt")
        assertTrue(model.contains("manager.capturePickerAccountSnapshot()"))
        assertTrue(model.contains("manager.isPickerAccountCurrent(original)"))
        assertTrue(model.contains("manager.downloadAccountBackupFile(original)"))
        assertTrue(model.contains("shareDiagnosticLog(applicationContext, mayShare = admission)"))
        assertFalse(source("ui/screens/WhosWatchingScreen.kt").contains("DiagnosticLogAction("))
        // The existing account form and settings diagnostics retain their independently legitimate uses.
        assertTrue(source("ui/screens/VortXAccountScreen.kt").contains("DiagnosticLogAction("))
        assertTrue(source("ui/screens/DiagnosticsSettingsScreen.kt").contains("shareDiagnosticLog(context)"))
    }

    @Test fun `restore exclusion is one application binding for the exact attached manager`() {
        val app = source("VortXApplication.kt")
        val attachment = app.indexOf("manager.prepareNativeGateway(nativeAccounts, accountForeground, confirmedOwner)")
        val binding = "val pickerRestore = ApplicationAccountFileRestoreExclusion(this@VortXApplication, manager)"
        val construction = app.indexOf(binding)
        val publication = app.indexOf("publishAccountSync(manager, pickerRestore, confirmedOwner)")
        assertTrue(attachment >= 0 && construction > attachment && publication > construction)
        assertEquals(construction, app.lastIndexOf(binding))
        assertTrue(app.contains("_accountSyncStartup.value = ready"))
        assertTrue(app.contains("?.takeIf { it.manager === expected }"))
        assertTrue(app.contains("if (syncManager !== manager) return@bindAccountOwnerSource"))
        val model = source("ui/viewmodel/ProfilePickerToolsViewModel.kt")
        assertTrue(model.contains("if (manager != null && externalRestore != null)"))
        for (path in listOf("MainActivity.kt", "ui/tv/TvActivity.kt")) {
            val activity = source(path)
            assertTrue(activity.contains("app.accountSyncStartup.collectAsStateWithLifecycle()"))
            assertTrue(activity.contains("AccountStartupLoading()"))
            assertTrue(activity.contains("syncManager = (startup as? VortXApplication.AccountSyncStartup.Ready)?.manager"))
            assertFalse(activity.contains("ApplicationAccountFileRestoreExclusion("))
        }
    }

    @Test fun `cold account initialization waits to release foreground and owner-sensitive work`() {
        val app = source("VortXApplication.kt")
        val startup = app.substringAfter("private fun wireAccountSync()").substringBefore("/// The one [CatalogRepository]")
        val lifecycle = startup.indexOf("registerActivityLifecycleCallbacks")
        val worker = startup.indexOf("applicationScope.launch {")
        val constructor = startup.indexOf("VortXSyncManager(this@VortXApplication)")
        val published = startup.indexOf("publishAccountSync(manager, pickerRestore, confirmedOwner)")
        assertTrue(lifecycle >= 0 && worker > lifecycle && constructor > worker)
        assertTrue(published > constructor && startup.indexOf("startNativeWork()") > published)
        assertTrue(startup.contains("accountForeground.value = AccountSyncForeground(active = false)"))
        assertTrue(startup.contains("val confirmedOwner = manager.sessionOwnerSnapshot()"))

        // Download ownership is tri-state. Direct work and unlock replay do not wait for account I/O.
        for (path in listOf("downloads/DownloadWorker.kt", "downloads/DownloadUnlockReceiver.kt")) {
            assertFalse(source(path).contains("awaitAccountSyncStartup()"))
        }
        assertTrue(app.contains("manager.sessionUiState.combine(manager.pickerAccountRevision)"))
        assertTrue(app.contains("if (confirmedOwner != null) applicationScope.launch { retryDownloadRecovery(manager) }"))
        assertTrue(app.contains("if (current is SessionOwnerSnapshot.SignedOutLocal) {\n" +
            "                    retireWatchNextAfterSignOut(manager, current)"))

        for (path in listOf("notifications/NewEpisodeSweepWorker.kt", "notifications/NewEpisodeNotifyWorker.kt")) {
            val workerSource = source(path)
            assertTrue(workerSource.indexOf("app.awaitAccountSyncStartup()") in
                0 until workerSource.indexOf("captureEpisodeNotificationOwner(app)"))
        }
        val watchNext = app.substringAfter("private fun retireWatchNextOtherAccounts").substringBefore("private val xperienceCatalogDelegate")
        assertTrue(watchNext.contains("manager.sessionOwnerSnapshot() == owner && delete()"))
        val completedMount = watchNext.indexOf("nativeAccounts.withCompletedPickerMount(session, account)")
        assertTrue(completedMount >= 0 && watchNext.indexOf("PlaybackOwnerEpoch.isCurrent(epoch) && write()") > completedMount)
        val coordinator = source("engine/NativeAccountCoordinator.kt").substringAfter("internal fun withCompletedPickerMount(")
            .substringBefore("override fun retire()")
        val lifecycleFence = coordinator.indexOf("withMountedSession(session, account)")
        assertTrue(lifecycleFence >= 0 && coordinator.indexOf("isPickerMountCurrent(session, account) && action()") > lifecycleFence)
        assertTrue(watchNext.contains("binding.matches(NativeAccountBinding.read(current.state, native.profileID))"))

        val publisher = source("tv/WatchNextPublisher.kt")
        assertTrue(publisher.contains("cursor.getString(rowPackage) == context.packageName"))
        val tv = source("ui/tv/TvActivity.kt").substringAfter("repeatOnLifecycle(Lifecycle.State.STARTED)")
        val retire = tv.indexOf("WatchNextPublisher.prepareMountedOwner(")
        val read = tv.indexOf("repo.continueWatchingSnapshot(mount.owner)")
        assertTrue(retire >= 0 && read > retire && tv.indexOf("WatchNextPublisher.publish(") > read)
        val wait = tv.indexOf("app.awaitAccountSyncStartup()")
        assertTrue(tv.indexOf("app.clearWatchNextIfDisabled()") in 0 until wait)
        assertTrue(wait in 0 until tv.indexOf("val repo = app.catalogRepository"))
        for (path in listOf("MainActivity.kt", "ui/tv/TvActivity.kt")) {
            val activity = source(path)
            assertTrue(activity.contains("deepLinkEvent = deepLinks.pendingEvent"))
            assertTrue(activity.contains("onDeepLinkHandled = deepLinks::acknowledge"))
        }
    }

    @Test fun `settings selections preserve typed result to the same host`() {
        assertTrue(source("ui/VortXApp.kt").contains("ProfileSelectionPresentation(it, ProfileSelectionOrigin.PROFILE_MANAGEMENT)"))
        assertTrue(source("ui/VortXApp.kt").contains("onReturnToProfiles = { showProfiles = true }"))
        assertTrue(source("ui/tv/TvShell.kt").contains("onProfileSelected = onProfileSelected"))
        assertTrue(source("ui/tv/TvSettingsScreen.kt").contains("onSelected = onProfileSelected"))
        val gateway = source("ui/tv/TvProfilesScreen.kt")
        assertTrue(gateway.contains("Result<ProfileSelectionRequest>"))
        assertTrue(gateway.contains("captureProfileSelection(store, profile, outcome,"))
        assertTrue(gateway.contains("gateway.select(profile, captured).fold(onSuccess = onSelected"))
        assertFalse(gateway.contains("The current account session remains in use"))
    }

    @Test fun `pending selection survives composition recreation without bypassing native authority`() {
        assertTrue(source("profile/ProfileStore.kt").contains("selectionPending || (profiles.size > 1 && !pickedThisLaunch)"))
        val request = source("profile/ProfileSelectionRequest.kt")
        val store = source("profile/ProfileStore.kt")
        assertTrue(store.contains("selectionPending = true"))
        assertTrue(store.contains("selectionPending = false"))
        assertTrue(request.contains("checkNotNull(nativeAdmission)"))
        assertTrue(request.contains("stillSelected() && admit(store::completePickerSelection)"))
    }

    @Test fun `late admitted roster controls launch while absence never substitutes for signed out`() {
        val account = com.vortx.android.sync.SessionOwnerSnapshot.Account("test-account", 7L)
        val adult = UserProfile(id = "owner", name = "Adult", avatar = "emoji:🎬")
        val child = UserProfile(id = "child", name = "Child", avatar = "emoji:🌸")
        val mount = Any()
        fun roster(profiles: List<UserProfile>, pending: Boolean = false, picked: Boolean = false) =
            AdmittedPickerRoster(mount, account, profiles, adult.id, pending, picked)

        assertEquals(ProfilePickerEntry.UNAVAILABLE, profilePickerEntry(true, false, null))
        assertEquals(ProfilePickerEntry.CONTENT, profilePickerEntry(true, true, null))
        assertEquals(ProfilePickerEntry.CONTENT, profilePickerEntry(true, false, roster(listOf(adult))))
        assertEquals(ProfilePickerEntry.CHOOSE, profilePickerEntry(true, false, roster(listOf(adult, child))))
        assertEquals(ProfilePickerEntry.CONTENT, profilePickerEntry(true, false, roster(listOf(adult, child), picked = true)))
        assertEquals(ProfilePickerEntry.CHOOSE, profilePickerEntry(true, false, roster(listOf(adult), pending = true, picked = true)))
    }

    @Test fun aDisplayedViewerSurvivesRosterGrowthWithoutConfirmingAPinOrChangingTheNextLaunch() {
        val owner = com.vortx.android.sync.SessionOwnerSnapshot.Account("account", 7L)
        val mount = Any()
        val viewer = UserProfile("one", "Viewer", "sun", pin = "unchanged")
        val second = UserProfile("two", "Child", "moon", isKids = true)
        val single = AdmittedPickerRoster(mount, owner, listOf(viewer), viewer.id, false, false)
        val expanded = listOf(viewer.copy(name = "Renamed"), second)
        val use = SingleProfileUse()
        fun choose(previous: AdmittedPickerRoster, profiles: List<UserProfile>): AdmittedPickerRoster {
            val retained = use.retain(previous, mount, owner, profiles, viewer.id, false)
            return AdmittedPickerRoster(mount, owner, profiles, viewer.id, false, false, retained)
        }
        assertEquals(ProfilePickerEntry.CHOOSE, profilePickerEntry(true, false, choose(single, expanded)))
        use.presented(single, single)
        val shown = choose(single, expanded)
        assertEquals(ProfilePickerEntry.CONTENT, profilePickerEntry(true, false, shown))
        assertFalse(preparedProfileChanged(viewer, expanded.first(), single.needsSelection, shown.needsSelection))
        assertFalse(shown.launchConfirmed)
        assertTrue(com.vortx.android.ui.tv.TvPinPrompt.requiresChoice("unreadable", shown))
        assertFalse(choose(shown, expanded.reversed()).needsSelection)
        val nextLaunch = AdmittedPickerRoster(mount, owner, expanded, viewer.id, false, false)
        assertEquals(ProfilePickerEntry.CHOOSE, profilePickerEntry(true, false, nextLaunch))
        assertTrue(AdmittedPickerRoster(mount, owner, expanded, viewer.id, true, false, true).needsSelection)
    }

    @Test fun aConfirmedSecondaryViewerRequiresTheSameMountAccountAndUnlock() {
        val account = com.vortx.android.sync.SessionOwnerSnapshot.Account("account", 7L)
        val mount = Any()
        val owner = UserProfile("one", "Owner", "sun", isOwner = true)
        val viewer = UserProfile("two", "Viewer", "moon", pin = "fixture-a")
        val admitted = AdmittedPickerRoster(mount, account, listOf(owner, viewer), viewer.id, false, true)
        val refreshed = listOf(viewer.copy(name = "Renamed"), owner.copy(pin = "other"))
        assertTrue(admitted.sameViewer(mount, account, refreshed, viewer.id))
        assertFalse(admitted.sameViewer(Any(), account, refreshed, viewer.id))
        assertFalse(admitted.sameViewer(mount, account.copy(generation = 8L), refreshed, viewer.id))
        assertFalse(admitted.sameViewer(mount, account.copy(id = "other"), refreshed, viewer.id))
        assertFalse(admitted.sameViewer(mount, account, refreshed, owner.id))
        assertFalse(admitted.sameViewer(mount, account, listOf(owner), viewer.id))
        for (changed in listOf(viewer.copy(pin = "fixture-b"), viewer.copy(pin = null),
            viewer.copy(isKids = true), viewer.copy(usesOwnAccount = true))) {
            assertFalse(admitted.sameViewer(mount, account, listOf(owner, changed), viewer.id))
        }
    }

    @Test fun singleViewerContinuityRequiresTheSameAccountMountPolicyAndCompletedPresentation() {
        val account = com.vortx.android.sync.SessionOwnerSnapshot.Account("account", 7L)
        val mount = Any()
        val viewer = UserProfile("one", "Viewer", "sun")
        val other = UserProfile("two", "Other", "moon")
        val initial = AdmittedPickerRoster(mount, account, listOf(viewer), viewer.id, false, false)
        fun rejected(next: List<UserProfile> = listOf(viewer, other), selected: String = viewer.id,
                     session: Any? = mount, owner: com.vortx.android.sync.SessionOwnerSnapshot.Account? = account,
                     pending: Boolean = false) {
            val use = SingleProfileUse()
            use.presented(initial, initial)
            assertTrue(use.active)
            assertFalse(use.retain(initial, session, owner, next, selected, pending))
            assertFalse(use.retain(initial, mount, account, listOf(viewer, other), viewer.id, false))
        }
        rejected(session = Any())
        rejected(owner = null)
        rejected(owner = account.copy(id = "different"))
        rejected(owner = account.copy(generation = 8L))
        rejected(selected = other.id)
        rejected(next = listOf(other))
        rejected(next = listOf(viewer, viewer))
        rejected(pending = true)
        for (changed in listOf(viewer.copy(isKids = true), viewer.copy(pin = "new"),
            viewer.copy(isOwner = true), viewer.copy(usesOwnAccount = true))) rejected(listOf(changed, other))
        val cold = AdmittedPickerRoster(mount, account, listOf(viewer, other), viewer.id, false, false)
        val waiting = AdmittedPickerRoster(mount, account, listOf(viewer), viewer.id, true, false)
        val use = SingleProfileUse()
        use.presented(initial, cold)
        use.presented(cold, cold)
        use.presented(waiting, waiting)
        assertFalse(use.active)
        use.presented(initial, initial)
        val successor = AdmittedPickerRoster(mount, account.copy(generation = 8L), listOf(viewer), viewer.id, false, false)
        assertFalse(use.retain(successor, mount, successor.account, listOf(viewer, other), viewer.id, false))
    }

    @Test fun episodeBookKeepsCosmeticEditsButRejectsChangedAccessOrSelection() {
        val mount = Any()
        val account = com.vortx.android.sync.SessionOwnerSnapshot.Account("test-account", 7L)
        val viewer = UserProfile("one", "Viewer", "sun")
        val access = Any()
        val first = AdmittedPickerRoster(mount, account, listOf(viewer), viewer.id, false, false)
        val book = EpisodeBookViewer(first, access)
        val renamed = listOf(viewer.copy(name = "Changed"))
        assertTrue(book.current(AdmittedPickerRoster(mount, account, renamed, viewer.id, false, false), access))
        assertFalse(book.current(first, Any()))
        assertFalse(book.current(null, access))
        assertFalse(book.current(AdmittedPickerRoster(Any(), account, renamed, viewer.id, false, false), access))
        assertFalse(book.current(AdmittedPickerRoster(mount, account.copy(generation = 8L), renamed, viewer.id, false, false), access))
        assertFalse(book.current(AdmittedPickerRoster(mount, account, renamed, viewer.id, true, false), access))
        assertFalse(book.current(AdmittedPickerRoster(mount, account, renamed, "other", false, true), access))
    }

    @Test fun bothHostsRecordSingleViewerOnlyAfterContentAndBeforePublishingAnyExpandedRoster() {
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val host = source(path)
            val picker = host.indexOf(if (path == "ui/VortXApp.kt") "if (showAdmittedPicker ||" else "if (showPicker ||")
            val returned = host.indexOf("return@VortXTheme", picker)
            val shown = host.indexOf("profileStore?.profileContentPresented(pickerRoster)")
            assertTrue(path, picker > 0 && returned > picker && shown > returned)
            assertTrue(path, "app?.isPickerRosterCurrent(syncManager, pickerRoster) == true" in host.substring(returned, shown))
        }
        val store = source("profile/ProfileStore.kt")
        for ((account, projection) in listOf("effects.account" to "value", "providerGuard?.owner" to "acknowledged")) {
            val retain = store.indexOf("retainSingleViewer($account, $projection.profiles, $projection.activeID)")
            assertTrue(retain >= 0 && retain < store.indexOf("profiles = $projection.profiles; activeID = $projection.activeID"))
        }
    }

    @Test fun `launch confirmation follows the exact account generation and selected profile`() {
        val account = com.vortx.android.sync.SessionOwnerSnapshot.Account("test-account", 7L)
        val chosen = PickerLaunchSelection(account, "child")
        assertTrue(chosen.matches(account.copy(), "child"))
        assertFalse(chosen.matches(account.copy(generation = 8L), "child"))
        assertFalse(chosen.matches(account.copy(id = "other-account"), "child"))
        assertFalse(chosen.matches(account, "owner"))
    }

    @Test fun `phone and TV hold title delivery until picker return and acknowledge applied detail`() {
        for (path in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val host = source(path)
            val picker = host.indexOf(if (path == "ui/VortXApp.kt") "if (showAdmittedPicker ||" else "if (showPicker ||")
            val route = host.indexOf("LaunchedEffect(deepLinkEvent, pickerRoster")
            assertTrue(picker >= 0 && route > picker)
            val delivery = host.substring(route, host.indexOf("onDeepLinkHandled(event)", route))
            assertTrue(delivery.contains("event.sequence <= handledDeepLinkSequence"))
            assertTrue(delivery.contains("app?.isPickerRosterCurrent(syncManager, pickerRoster)"))
            assertTrue(delivery.contains("handledDeepLinkSequence = event.sequence"))
        }
    }
}

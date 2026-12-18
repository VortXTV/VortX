package com.vortx.android.ui.screens

import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import com.vortx.android.R
import com.vortx.android.debrid.DebridKeyStatus
import com.vortx.android.debrid.DebridService
import com.vortx.android.usenet.UsenetAutomaticUse
import com.vortx.android.usenet.UsenetProviderServer
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class DebridKeysScreenContractTest {
    @Test
    fun savedServerWarningTracksAllRestrictedRolesWithoutChangingTheirPriorityOrState() {
        val primary = UsenetProviderServer("first", "News", "news.example", 563, "login", "hidden", 4, true)
        assertEquals(null, savedServerRestrictionNote(emptyList(), false))
        assertEquals(null, savedServerRestrictionNote(listOf(primary), false))
        assertEquals(null, savedServerRestrictionNote(listOf(primary), true))
        for (role in UsenetAutomaticUse.entries.filterNot { it == UsenetAutomaticUse.UNMETERED }) {
            val second = primary.copy(id = "second", automaticUse = role)
            val off = second.copy(enabled = false)
            for (rows in listOf(listOf(second), listOf(primary, second), listOf(off, second, primary))) {
                assertEquals(R.string.usenet_usage_restricted_active, savedServerRestrictionNote(rows, false))
                assertEquals(R.string.usenet_usage_limits_check, savedServerRestrictionNote(rows, true))
            }
            assertEquals(R.string.usenet_usage_restricted_hint, savedServerRestrictionNote(listOf(primary, off), false))
            assertEquals(R.string.usenet_usage_limits_check, savedServerRestrictionNote(listOf(off), true))
        }
    }

    @Test
    fun savedServerLimitsAreExplainedBeforeSavingAndAboveTheListOnPhoneAndTv() {
        val source = readSource("UsenetServersSettingsScreen.kt")
        val list = source.substringBefore("renderedServers.forEachIndexed")
        val editor = source.substringAfter("UsenetAutomaticUse.entries.forEach").substringBefore("Button(onClick = ::saveEditor")
        assertTrue("An enabled restriction must warn even when a primary is present",
            list.contains("savedServerRestrictionNote(renderedServers, canRequestLimits)"))
        assertTrue(list.contains("VortxServer.protectedTrial") && list.contains("VortxServer.protectedRuntime != null") &&
            list.contains("RemoteConfig.isFeatureOn(\"protectedUsenetControl\", true)"))
        assertTrue(list.contains("(features and limits.requiredFlags) == limits.requiredFlags") &&
            list.contains("RepairOptIn.viewerCurrent(renderedOwner, epoch, viewer)") &&
            list.contains("store.isCurrent(renderedOwner, renderedRead.revision)"))
        assertTrue(editor.contains("automaticUse != UsenetAutomaticUse.UNMETERED") &&
            editor.contains("R.string.usenet_usage_restricted_hint"))
    }

    @Test
    fun launchAndFileRestrictionsAppearBeforeSelectingEitherRepairDocument() {
        val settings = readSource("UsenetServersSettingsScreen.kt")
            .substringAfter("if (showDownloadRepair && renderedOwner != null")
        val beforeSwitch = settings.substringBefore("val label = \"Allow download repair for this session\"")
        assertTrue(beforeSwitch.contains("VortxServer.protectedTrial") &&
            beforeSwitch.contains("RepairOptIn.viewerCurrent(") && beforeSwitch.contains("RepairOptIn.enabled(") &&
            beforeSwitch.contains("Text(RepairOptIn.PROTECTED_NOTE)"))
        assertTrue(settings.contains("RepairOptIn.eligible(") && settings.contains("Text(RecoveryInput.requirements)"))
        val picker = readSource("RecoveryDialog.kt")
        assertTrue(picker.contains("key(offer) { RecoveryForm("))
        assertTrue(picker.substringBefore("choose(true)").contains("Text(RecoveryInput.requirements)"))
        val choose = picker.substringAfter("fun choose(original: Boolean, multiple: Boolean = false)").substringBefore("chooseRaw.launch(")
        assertTrue(choose.contains("offer.current") && choose.contains("Lifecycle.State.RESUMED"))
        val dispatch = choose.substringAfter("withContext(Dispatchers.IO)").substringAfter("getOrDefault(false) }")
        assertTrue(dispatch.contains("RepairOptIn.local.current(permission)") &&
            dispatch.contains("permission.epoch !== offer.authority.epoch") &&
            dispatch.contains("permission.account != offer.authority.account"))
    }

    @Test
    fun multiPartRepairNeedsItsOwnLocalPickerAndTheCurrentGrantOnPhoneAndTv() {
        val screen = readSource("RecoveryDialog.kt")
        assertTrue(screen.contains("putExtra(Intent.EXTRA_LOCAL_ONLY, true)"))
        assertTrue(screen.contains("putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)"))
        assertTrue(screen.contains("if (permission?.allowsVolumes == true)") &&
            screen.contains("Text(RepairOptIn.VOLUME_NOTE)") && screen.contains("chooseSet.launch("))
        assertTrue(screen.contains("RepairOptIn.picked(") && screen.contains("clip?.itemCount"))
        for (surface in listOf("DetailScreen.kt", "../tv/TvDetailScreen.kt")) {
            val source = readSource(surface)
            assertTrue(source.contains("RecoveryDialog(prompt,") &&
                source.contains("viewModel.confirmRecovery(prompt, original, parity, digest)"))
        }
        val offer = readSource("../../downloads/RecoveryOffer.kt")
        assertTrue(offer.contains("permission.allowsVolumes") && offer.contains("parts.all(::local)") &&
            offer.contains("parts.single()"))
    }

    @Test
    fun onlyTheSourceMenuWithADocumentPickerEnablesTheSessionRepairSetting() {
        val phone = readSource("../VortXApp.kt")
        val tv = readSource("../tv/TvSettingsScreen.kt")
        val adapter = readSource("ConfiguredUsenetSettings.kt")
        assertTrue(phone.contains("ConfiguredUsenetServersSettingsScreen(onBack = { showUsenetServers = false }, showDownloadRepair = true)"))
        assertTrue(tv.contains("showDownloadRepair = true"))
        assertTrue(adapter.contains("showDownloadRepair &&"))
        assertTrue(readSource("RecoveryDialog.kt").contains("resolveActivity("))
        val tvList = readSource("../tv/TvSourceList.kt")
        assertTrue(tvList.contains("offerRecovery("))
        assertTrue(tvList.contains("RepairOptIn.local.current("))
        val tvDetail = readSource("../tv/TvDetailScreen.kt")
        assertTrue(tvDetail.contains("viewModel.confirmRecovery(prompt, original, parity, digest)"))
        assertTrue(adapter.contains("showDownloadRepair: Boolean = false"))
        assertTrue(adapter.contains("showDownloadRepair = showDownloadRepair &&"))
        assertTrue(readSource("UsenetServersSettingsScreen.kt").contains("if (showDownloadRepair && renderedOwner != null"))
        val detail = readSource("DetailScreen.kt")
        assertTrue(detail.contains("onRecover = libraryModel::offerRecovery"))
        assertTrue(detail.contains("viewModel.confirmRecovery(prompt, original, parity, digest)"))
        val picker = readSource("RecoveryDialog.kt")
        assertTrue(picker.contains("if (!busy && lifecycle.currentState == Lifecycle.State.RESUMED)"))
        assertTrue(picker.contains("if (busy && (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_STOP)) dismiss()"))
        val offer = readSource("../viewmodel/DetailViewModel.kt")
            .substringAfter("internal fun offerRecovery(").substringBefore("internal suspend fun confirmRecovery(")
        assertTrue(offer.contains("captureNzbAuthority(app, debridKeys)"))
        assertFalse(offer.contains(".saved()") || offer.contains(".ownerToken()") || offer.contains("runtime.await()"))
        val authority = readSource("../../engine/VortxServer.kt").substringAfter("internal fun captureNzbAuthority(")
            .substringBefore("private val worker")
        assertTrue(authority.contains("keys.readDownloadOwner()"))
        assertTrue(authority.contains("UsenetProviderStore.currentRevision(account)"))
        assertFalse(authority.substringBefore("saved = {").contains("providers()"))
        assertTrue(authority.substringAfter("saved = {").contains("providers().snapshot(account)"))
    }

    @Test
    fun phoneAndTvShareTheOwnerBoundServerUsageEditor() {
        val route = "ConfiguredUsenetServersSettingsScreen(onBack = "
        assertTrue(readSource("../VortXApp.kt").contains(route))
        assertTrue(readSource("../tv/TvSettingsScreen.kt").contains(route))
        assertTrue(readSource("ConfiguredUsenetSettings.kt").contains("UsenetServersSettingsScreen(store = store"))
        val source = readSource("UsenetServersSettingsScreen.kt")
        assertTrue(source.contains("UsenetAutomaticUse.entries.forEach"))
        assertTrue(source.contains("UsenetAutomaticUse.BACKUP -> R.string.usenet_usage_backup"))
        assertTrue(source.contains("NativeNzbInputs.needsBackupPrimary(renderedServers)"))
        assertTrue(source.contains("stringResource(R.string.usenet_usage_backup_primary)"))
        assertTrue(source.contains("automaticUse = server.automaticUse"))
        assertTrue(source.contains("if (isRenderedCurrent() && editingId == editing?.id) automaticUse = choice"))
        assertTrue(source.contains("copy(automaticUse = automaticUse)"))
        assertTrue(source.contains("automaticUse = UsenetAutomaticUse.UNMETERED"))
        assertTrue(source.contains("store.saveServers(next, renderedRead.revision, owner)"))
        val row = com.vortx.android.usenet.UsenetProviderServer("saved", "News", "news.example", 563, "login",
            "hidden", 4, true, automaticUse = com.vortx.android.usenet.UsenetAutomaticUse.METERED)
        val owner = com.vortx.android.debrid.DebridOwnerToken(com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 4)
        val status = com.vortx.android.usenet.UsenetProviderRead.Available(owner,
            com.vortx.android.usenet.UsenetProviderServerList(servers = listOf(row)), 1).editorStatus()
        assertTrue(status.startsWith("Configured") && status.contains("Usenet servers"))
        assertFalse(status.contains(row.username) || status.contains(row.password))
    }

    @Test
    fun blockedServerStatusExplainsRepairWithoutExposingLogins() {
        val owner = com.vortx.android.debrid.DebridOwnerToken(com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 3)
        val row = com.vortx.android.usenet.UsenetProviderServer("legacy", "Old", "old.example", 119,
            "private-login", "private-value", 4, false)
        val data = com.vortx.android.usenet.UsenetProviderServerList(servers = listOf(row))
        val available = com.vortx.android.usenet.UsenetProviderRead.Available(owner, data, 1)
        val status = available.editorStatus()
        assertTrue(status.startsWith("Configured"))
        assertTrue(status.contains("TLS"))
        assertFalse(status.contains(row.username) || status.contains(row.password))
        assertEquals("Not configured", available.copy(servers = data.copy(servers = listOf(row.copy(enabled = false)))).editorStatus())
        assertEquals("Configured (credentials redacted)", available.copy(servers = data.copy(servers = listOf(row.copy(useSSL = true)))).editorStatus())
    }

    @Test
    fun repairRequiresAnExplicitTlsSaveAndDoesNotPreloadStoredSecrets() {
        val source = readSource("UsenetServersSettingsScreen.kt")
        val edit = source.substringAfter("fun edit(server: UsenetProviderServer)").substringBefore("fun saveEditor()")
        assertTrue(edit.contains("port = server.port.toString()"))
        assertFalse(edit.contains("server.password") || edit.contains("server.username"))
        assertTrue(source.contains("R.string.usenet_tls_blocked"))
        assertTrue(source.contains("R.string.usenet_tls_save"))
        assertTrue(source.contains("enabled = server.useSSL || server.enabled"))
        assertTrue(source.contains("existing.editedForTls("))
        assertFalse(source.contains("password.ifBlank { existing?.password.orEmpty() }"))
    }


    @Test
    fun `Usenet transient credentials and actions use the rendered owner`() {
        val source = readSource()
        assertTrue(source.contains("owner = renderedOwner"))
        assertTrue(source.contains("var password by remember(owner)"))
        assertTrue(source.contains("store.snapshot(owner).editorStatus()"))
        assertTrue(source.contains("store.save(credentials, owner)"))
        assertTrue(source.contains("store.clear(owner)"))
        assertTrue(source.contains("keys::mutateCurrentUsenetOwner"))
    }

    @Test
    fun `debrid actions and status retain the rendered owner generation`() {
        val source = readSource()
        assertTrue(source.contains("debridEditorStateKey(service, renderedIdentity)"))
        assertTrue(source.contains("\${it.identity}:\${it.generation}"))
        assertTrue(source.contains("keys.setKey(service, value, renderedOwner)"))
        assertTrue(source.contains("keys.setKey(service, \"\", renderedOwner)"))
        assertTrue(source.contains("keys.status(service, renderedOwner)"))
    }

    @Test
    fun `server list callbacks keep the owner revision and rows they rendered`() {
        val source = readSource("UsenetServersSettingsScreen.kt")
        assertTrue(source.contains("read === renderedRead"))
        assertTrue(source.contains("store.saveServers(next, renderedRead.revision, owner)"))
        assertTrue(source.contains("renderedServers.forEachIndexed"))
        assertTrue(source.contains("persist(renderedServers.toMutableList()"))
        assertTrue(source.contains("if (isRenderedCurrent()) password = it"))
    }

    @Test
    fun storageFailureUsesTheExactSecurityCopy() {
        val state = DebridKeyEditorState.from(
            DebridKeyStatus(
                hasValue = false,
                durablyConfigured = false,
                storageUnavailable = true,
            ),
        )

        assertEquals("Secure storage unavailable", state.statusText)
    }

    @Test
    fun storedCredentialIsStatusOnlyAndNeverBecomesEditorText() {
        val state = DebridKeyEditorState.from(
            DebridKeyStatus(
                hasValue = true,
                durablyConfigured = true,
                storageUnavailable = false,
            ),
        )

        assertEquals("Set", state.statusText)
        assertEquals("", state.pendingKey)
    }

    @Test
    fun failedClearRereadKeepsTheConfirmedValueTruth() {
        val afterFailedClear = DebridKeyEditorState.from(
            DebridKeyStatus(
                hasValue = true,
                durablyConfigured = true,
                storageUnavailable = false,
            ),
        ).copy(pendingKey = "keep-for-retry").afterClear(
            DebridKeyStatus(
                hasValue = true,
                durablyConfigured = false,
                storageUnavailable = true,
            ),
        )

        assertTrue(afterFailedClear.hasValue)
        assertEquals("Secure storage unavailable", afterFailedClear.statusText)
        assertEquals("keep-for-retry", afterFailedClear.pendingKey)
    }

    @Test
    fun failedSaveKeepsRetryTextAndSuccessfulRetryClearsIt() {
        val failed = DebridKeyEditorState.from(
            DebridKeyStatus(
                hasValue = false,
                durablyConfigured = false,
                storageUnavailable = false,
            ),
        ).afterSave(
            attemptedKey = "retry-me",
            status = DebridKeyStatus(
                hasValue = false,
                durablyConfigured = false,
                storageUnavailable = true,
            ),
        )
        assertEquals("retry-me", failed.pendingKey)
        assertEquals("Secure storage unavailable", failed.statusText)

        val recovered = failed.afterSave(
            attemptedKey = failed.pendingKey,
            status = DebridKeyStatus(
                hasValue = true,
                durablyConfigured = true,
                storageUnavailable = false,
            ),
        )
        assertEquals("", recovered.pendingKey)
        assertTrue(recovered.hasValue)
        assertEquals("Set", recovered.statusText)
    }

    @Test
    fun editorIdentityIsAccountKeyed() {
        val accountA = debridEditorStateKey(DebridService.TOR_BOX, "account-a")
        val local = debridEditorStateKey(DebridService.TOR_BOX, "local")
        val accountB = debridEditorStateKey(DebridService.TOR_BOX, "account-b")

        assertNotEquals(accountA, local)
        assertNotEquals(local, accountB)
        assertNotEquals(accountA, accountB)
        assertEquals(accountA, debridEditorStateKey(DebridService.TOR_BOX, "account-a"))
    }

    @Test
    fun editorUsesPasswordTransformationAndPasswordKeyboardSemantics() {
        assertTrue(debridKeyVisualTransformation() is PasswordVisualTransformation)
        assertEquals(KeyboardType.Password, debridKeyKeyboardOptions.keyboardType)
    }

    @Test
    fun rejectedMutationCannotBeRenderedAsSavedOrNotSet() {
        val reread = DebridKeyStatus(
            hasValue = true,
            durablyConfigured = true,
            storageUnavailable = false,
        )

        val status = debridMutationStatus(saved = false, reread = reread)

        assertTrue(status.storageUnavailable)
        assertEquals(false, status.durablyConfigured)
    }

    @Test
    fun mutationStatusIsAPoliteServiceSpecificLiveRegionWithErrorSemantics() {
        val source = readSource()

        assertTrue(phoneStatusAccessibilityContract(source))
        listOf(
            "liveRegion = LiveRegionMode.Polite" to "liveRegion = LiveRegionMode.None",
            "stateDescription = statusAccessibilityText" to "stateDescription = \"\"",
            "if (editor.storageUnavailable)" to "if (false)",
            "error(statusAccessibilityText)" to "stateDescription = statusAccessibilityText",
            "isError = editor.storageUnavailable" to "isError = false",
        ).forEachIndexed { index, (before, after) ->
            assertFalse(
                "phone status accessibility mutation $index survived",
                phoneStatusAccessibilityContract(source.replace(before, after)),
            )
        }
    }

    @Test
    fun failedMutationsKeepFocusWhileSuccessfulMutationsMayDismissTheKeyboard() {
        val failed = DebridKeyEditorState(
            pendingKey = "retry-me",
            hasValue = false,
            durablyConfigured = false,
            storageUnavailable = true,
        )
        val saved = failed.copy(
            pendingKey = "",
            hasValue = true,
            durablyConfigured = true,
            storageUnavailable = false,
        )

        assertFalse(failed.shouldClearMutationFocus())
        assertTrue(saved.shouldClearMutationFocus())
        assertTrue(phoneFocusRetentionContract(readSource()))
    }

    @Test
    fun repeatedProviderControlsHaveUniqueNamesAndTraversalGroups() {
        val labels = DebridService.entries.map {
            debridControlAccessibilityLabel(it, "Save API key")
        }

        assertEquals(DebridService.entries.size, labels.toSet().size)
        assertTrue(labels.contains("Real-Debrid: Save API key"))
        assertTrue(phoneProviderAccessibilityContract(readSource()))
    }

    @Test
    fun secureStorageFailureUsesTheHighContrastThemeTextToken() {
        val source = readSource()

        assertTrue(phoneDangerStatusContrastContract(source))
        assertFalse(
            phoneDangerStatusContrastContract(
                source.replace(
                    "editor.storageUnavailable -> colors.textPrimary",
                    "editor.storageUnavailable -> colors.danger",
                ),
            ),
        )
    }

    private fun phoneStatusAccessibilityContract(source: String): Boolean =
        source.contains("liveRegion = LiveRegionMode.Polite") &&
            source.contains("stateDescription = statusAccessibilityText") &&
            source.contains("if (editor.storageUnavailable)") &&
            source.contains("error(statusAccessibilityText)") &&
            source.contains("supportingText = if (editor.storageUnavailable)") &&
            source.contains("Text(statusAccessibilityText, color = colors.textPrimary)") &&
            source.contains("isError = editor.storageUnavailable")

    private fun phoneFocusRetentionContract(source: String): Boolean =
        source.windowed(
            "if (updated.shouldClearMutationFocus()) focusManager.clearFocus()".length,
        ).count {
            it == "if (updated.shouldClearMutationFocus()) focusManager.clearFocus()"
        } == 2 &&
            source.contains("pendingKey = pendingKey.takeIf { status.storageUnavailable }.orEmpty()")

    private fun phoneProviderAccessibilityContract(source: String): Boolean =
        source.contains("isTraversalGroup = true") &&
            source.contains("debridControlAccessibilityLabel(service, fieldLabel)") &&
            source.contains("\"${'$'}saveLabel API key\"") &&
            source.contains("debridControlAccessibilityLabel(service, \"Clear API key\")")

    private fun phoneDangerStatusContrastContract(source: String): Boolean =
        source.contains("editor.storageUnavailable -> colors.textPrimary")

    private fun readSource(name: String = "DebridKeysScreen.kt"): String {
        val candidates = listOf(
            File("src/main/kotlin/com/vortx/android/ui/screens/$name"),
            File("app/src/main/kotlin/com/vortx/android/ui/screens/$name"),
            File("android/app/src/main/kotlin/com/vortx/android/ui/screens/$name"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $name from ${File(".").absolutePath}")
    }
}

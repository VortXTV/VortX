package com.vortx.android.sync

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VortXSessionOwnerTransitionContractTest {

    @Test
    fun everyPersistentOwnerMutationUsesDurableSessionAdmissionAndRetainsRecoveryWork() {
        val source = readSource()
        val setup = source
            .substringAfter("private val sessionState = DurableSessionState(")
            .substringBefore("private val operations")
        val signOut = source
            .substringAfter("fun signOut(): Boolean {")
            .substringBefore("/**\n     * The current session snapshot")
        val resume = source
            .substringAfter("private fun resumeRetainedSessionWork(retained: RetainedSessionWork?)")
            .substringBefore("private fun captureSyncLease()")
        val adopt = adoptionSource(source)

        assertTrue(setup.contains("initialOwnerEpoch = initialSessionLoad.ownerEpochOrInitial()"))
        // Native provider credentials own their account admission; durable session mutation remains
        // inside DurableSessionState rather than the retired comparison stores' owner locks.
        assertTrue(setup.contains("ownerTransition = { mutation -> mutation() }"))
        assertTrue(signOut.contains("operations.invalidate {"))
        assertFalse(signOut.contains("hadPendingPush"))
        assertTrue(signOut.contains("hadActiveRealtime = realtime.isActive()"))
        assertTrue(signOut.contains("cancelSessionWork()"))
        assertTrue(signOut.contains("sessionState.clear {"))
        assertTrue(signOut.contains("resumeRetainedSessionWork(retained)"))
        assertTrue(signOut.indexOf("sessionState.serialized") < signOut.indexOf("cancelSessionWork()"))
        assertTrue(signOut.indexOf("cancelSessionWork()") < signOut.indexOf("sessionState.clear {"))
        assertTrue(resume.contains("armPendingSync(it, recordEdit = false)"))
        assertTrue(resume.contains("operations.mutateIfCurrent(retained.operationGeneration)"))
        assertTrue(resume.contains("sessionState.matches(retained.ownerEpoch)"))
        assertTrue(
            resume.contains(
                "shouldResumeRetainedRealtime(retained.hadActiveRealtime, retainedSessionIsCurrent)",
            ),
        )
        assertTrue(resume.contains("startRealtime()"))
        assertTrue(
            resume.indexOf("armPendingSync(it, recordEdit = false)") <
                resume.indexOf("startRealtime()"),
        )
        assertAdoptionContract(adopt)
    }

    @Test
    fun unavailableRetryCanRestoreDurableSignedOutTruthWithoutMutatingPersistence() {
        val source = readSource()
        val restore = source
            .substringAfter("internal fun sessionOwnerSnapshot(): SessionOwnerSnapshot")
            .substringBefore("/** Retry an unavailable/corrupt secure-session read")

        assertTrue(restore.contains("val loaded = sessionRestoreTestSeam ?: store.load()"))
        assertTrue(restore.contains("sessionState.restore(persisted, persistedOwnerEpoch)"))
        assertTrue(restore.contains("AddonTombstones.activateAccount(persisted?.account?.id)"))
        assertTrue(restore.contains("_account.value = persisted?.account"))
        assertTrue(restore.contains("publishSessionUiState(SessionUiState.SignedOut)"))
        assertTrue(source.contains("SessionUiState.SignedOut -> SessionOwnerSnapshot.SignedOutLocal(sessionState.ownerEpoch)"))
        assertTrue(
            restore.indexOf("if (_sessionUiState.value == SessionUiState.UnknownOrUnavailable)") <
                restore.indexOf("sessionState.restore(persisted, persistedOwnerEpoch)"),
        )
        assertTrue(
            restore.indexOf("sessionState.restore(persisted, persistedOwnerEpoch)") <
                restore.indexOf("AddonTombstones.activateAccount(persisted?.account?.id)"),
        )
        assertTrue(
            restore.indexOf("AddonTombstones.activateAccount(persisted?.account?.id)") <
                restore.indexOf("_account.value = persisted?.account"),
        )
        assertTrue(
            restore.indexOf("sessionState.restore(persisted, persistedOwnerEpoch)") <
                restore.indexOf("publishSessionUiState(SessionUiState.SignedOut)"),
        )
        assertFalse(restore.contains("sessionState.replace"))
        assertFalse(restore.contains("sessionState.clear"))
        assertFalse(restore.contains("store.persist"))
        assertFalse(restore.contains("store.clear"))
    }

    @Test
    fun secureSessionStoreCommitsOwnerEpochWithSessionAndSignedOutTombstone() {
        val source = readSource()
        val sessionStore = source
            .substringAfter("private class SessionStore(appContext: Context)")
            .substringBefore("private sealed interface SessionLoad")
        val persist = sessionStore
            .substringAfter("fun persist(s: Session, ownerEpoch: Long): Boolean")
            .substringBefore("fun load(): SessionLoad")
        val load = sessionStore
            .substringAfter("fun load(): SessionLoad")
            .substringBefore("fun clear(ownerEpoch: Long): Boolean")
        val clear = sessionStore
            .substringAfter("fun clear(ownerEpoch: Long): Boolean")
            .substringBefore("private companion object")

        assertTrue(persist.contains("KEY_TOKEN to s.currentBearer"))
        assertTrue(persist.contains("KEY_ACCOUNT to acct.toString()"))
        assertTrue(persist.contains("KEY_DATA_KEY to VortXCrypto.b64(s.dataKey)"))
        assertTrue(persist.contains("KEY_OWNER_EPOCH to ownerEpoch.toString()"))
        assertTrue(load.contains("confirmedSnapshot(KEY_TOKEN, KEY_ACCOUNT, KEY_DATA_KEY, KEY_OWNER_EPOCH)"))
        assertTrue(load.contains("SessionLoad.Available(null, ownerEpoch, ownerEpochRaw == ownerEpoch.toString())"))
        assertTrue(load.contains("SessionLoad.Available(Session(token, account, dataKey), ownerEpoch, ownerEpochRaw == ownerEpoch.toString())"))
        assertTrue(clear.contains("KEY_TOKEN to null"))
        assertTrue(clear.contains("KEY_ACCOUNT to null"))
        assertTrue(clear.contains("KEY_DATA_KEY to null"))
        assertTrue(clear.contains("KEY_OWNER_EPOCH to ownerEpoch.toString()"))
        assertTrue(clear.contains("store.setAndPurgeLegacy("))
    }

    @Test
    fun everyAuthFlowAcquiresAndRechecksItsOperationBeforeAdoption() {
        val source = readSource()
        val beginAuth = source
            .substringAfter("private fun beginAuthOperation()")
            .substringBefore("private fun cancelSessionWork()")
        val register = source
            .substringAfter("suspend fun register(email: String, username: String, password: String, completion: PickerAuthCompletion? = null)")
            .substringBefore("/**\n     * Sign in with email-or-username")
        val ordinarySignIn = source
            .substringAfter("suspend fun signIn(login: String, password: String, totp: String? = null, completion: PickerAuthCompletion? = null)")
            .substringBefore("internal suspend fun signInForPickerFileRecovery(")
        val recoverySignIn = source
            .substringAfter("internal suspend fun signInForPickerFileRecovery(")
            .substringBefore("private suspend fun signIn(operation:")
        val signIn = source
            .substringAfter("private suspend fun signIn(operation:")
            .substringBefore("/** Start the joiner side")
        val recover = source
            .substringAfter("suspend fun recover(email: String, recoveryCode: String, newPassword: String, completion: PickerAuthCompletion? = null)")
            .substringBefore("/** Sign out only after")
        val transport = source
            .substringAfter("private suspend fun request(")
            .substringBefore("/**\n     * Keystore-encrypted persistence")

        assertTrue(beginAuth.contains("operations.beginAuthIf { pickerFileRecoveryIntent = null; true }"))
        assertFalse(beginAuth.contains("cancelSessionWork"))
        assertTrue(ordinarySignIn.contains("signIn(beginAuthOperation(), login, password, totp, completion)"))
        assertTrue(recoverySignIn.contains("operations.beginAuthIf { attemptCurrent() && pickerFileRecoveryIntentCurrent(intent) }"))
        assertTrue(recoverySignIn.contains("return signIn(operation, login, password, totp, completion, intent, caller, attemptCurrent)"))
        listOf(register, recover).forEach { flow ->
            assertTrue(flow.indexOf("val operation = beginAuthOperation()") in 0 until flow.indexOf("request("))
            assertResponseFenceAfterEveryRequest(flow, "if (!operation.isCurrent())")
            assertTrue(flow.contains("adopt(operation, token, acct, dataKey, completion)"))
        }
        assertTrue(signIn.contains("fun current(): Boolean = operation.isCurrent() && (recoveryIntent == null ||"))
        assertTrue(signIn.contains("recoveryCaller?.isActive != false && recoveryAttemptCurrent?.invoke() == true"))
        assertTrue(signIn.contains("operations.snapshot { pickerFileRecoveryIntentCurrent(recoveryIntent) }"))
        assertTrue(signIn.contains("adopt(operation, token, acct, dataKey, completion, recoveryIntent, recoveryCaller, recoveryAttemptCurrent)"))
        assertEquals(2, signIn.windowed("candidateCurrent = transportCurrent".length).count { it == "candidateCurrent = transportCurrent" })
        assertResponseFenceAfterEveryRequest(signIn, "if (!current())")
        assertMutatingAuthFence(
            register,
            endpoint = "\"/v1/auth/register\"",
            guard = "if (!operation.isCurrent())",
            permit = "val callPermit = operation.acquireCallPermit()",
            permitArgument = "callPermit = callPermit",
        )
        assertMutatingAuthFence(
            signIn,
            endpoint = "\"/v1/auth/login\"",
            guard = "if (!current()) return AuthResult.Failed(AUTH_SUPERSEDED)",
            permit = "val loginPermit = operation.acquireCallPermit()",
            permitArgument = "callPermit = loginPermit",
        )
        assertMutatingAuthFence(
            recover,
            endpoint = "\"/v1/auth/recover-complete\"",
            guard = "if (!operation.isCurrent()) return AuthResult.Failed(AUTH_SUPERSEDED)",
            permit = "val completePermit = operation.acquireCallPermit()",
            permitArgument = "callPermit = completePermit",
        )
        assertTrue(
            signIn.indexOf("val preloginPermit = operation.acquireCallPermit()") <
                signIn.indexOf("\"/v1/auth/prelogin\""),
        )
        assertTrue(signIn.contains("callPermit = preloginPermit"))
        assertTrue(
            recover.indexOf("val startPermit = operation.acquireCallPermit()") <
                recover.indexOf("\"/v1/auth/recover-start\""),
        )
        assertTrue(recover.contains("callPermit = startPermit"))
        val openConnection = transport.indexOf("URL(BASE + path).openConnection()")
        val attach = transport.indexOf("callPermit.attachCancellation(opened::disconnect)")
        val outputStream = transport.indexOf("outputStream.use")
        // The permit check may also require the witnessed backup candidate (`|| !candidateCurrent()`).
        assertTrue(transport.lastIndexOf("if (!callPermit.isCurrent()", openConnection) >= 0)
        assertTrue(attach > openConnection)
        assertTrue(transport.lastIndexOf("if (!callPermit.isCurrent()", outputStream) > attach)
        assertTrue(transport.contains("callPermit.close()"))
        assertTrue(transport.contains("Once the request body is accepted"))
    }

    @Test
    fun outboundPermitRegistryAtomicallyFencesAuthAndSessionCalls() {
        val source = readSource()
        val coordinator = source
            .substringAfter("internal class SessionOperationCoordinator")
            .substringBefore("internal class SyncSessionLease")
        val sessionAcquire = coordinator
            .substringAfter("fun acquireSessionCallPermit(")
            .substringBefore("internal inner class AuthOperation")
        val authAcquire = coordinator
            .substringAfter("fun acquireCallPermit(): OutboundCallPermit?")
            .substringBefore("fun commitSessionMutation(")

        assertTrue(coordinator.contains("Collections.newSetFromMap(IdentityHashMap())"))
        assertTrue(coordinator.contains("retireCallsLocked { it.owner == OutboundCallOwner.AUTH }"))
        assertTrue(coordinator.contains("cancellations = retireCallsLocked { true }"))
        assertTrue(coordinator.contains("it.owner == OutboundCallOwner.SESSION"))
        assertTrue(sessionAcquire.contains("synchronized(lock)"))
        assertTrue(sessionAcquire.contains("sessionGeneration != expectedGeneration || !validate()"))
        assertTrue(sessionAcquire.contains("registerCallLocked(OutboundCallOwner.SESSION"))
        assertTrue(authAcquire.contains("synchronized(lock)"))
        assertTrue(authAcquire.contains("authGeneration != expectedAuthGeneration"))
        assertTrue(authAcquire.contains("registerCallLocked(OutboundCallOwner.AUTH"))
        assertTrue(coordinator.contains("cancelCalls(cancellations)"))
    }

    @Test
    fun debouncedPushClearsItsPendingSlotOnlyAfterASuccessfulRetry() {
        val source = readSource()
        val requestSync = source
            .substringAfter("fun requestSyncSoon()")
            .substringBefore("/** Catch-up PULL entry point")

        val mark = requestSync.indexOf("pendingState.recordEdit(owner, proposedAttempt, progressOnly, uploadClockMs())")
        val createJob = requestSync.indexOf("scope.launch(start = CoroutineStart.LAZY)")
        val retry = requestSync.indexOf("runPendingSyncRetryLoop(")
        val push = requestSync.indexOf("val synced = syncUp(lease)")
        val complete = requestSync.indexOf("pendingState.completeAccepted(")

        assertTrue(requestSync.contains("armPendingSync(lease, recordEdit = true)"))
        assertTrue(mark >= 0)
        assertTrue(mark < createJob)
        assertTrue(createJob < retry)
        assertTrue(retry < push)
        assertTrue(push < complete)
        assertTrue(requestSync.contains("pendingState.owns(attempt, runningJob)"))
        assertTrue(requestSync.contains("maxDelayMs = SYNC_RETRY_MAX_MS"))
        // Waits go through the upload window, and an accepted upload acknowledges it before completion.
        assertTrue(requestSync.contains("waitForUploadWindow(attempt, runningJob, retryDelayMs.takeIf { it > SYNC_DEBOUNCE_MS })"))
        val acknowledge = requestSync.indexOf("if (synced) pendingState.acknowledgeUpload(attempt, runningJob, editGeneration)")
        assertTrue(push < acknowledge && acknowledge < complete)
        // The worker and Settings Sync now send these edits only while holding the attempt's upload slot.
        assertTrue(requestSync.contains("attempt.uploadSlot.withLock { uploadPendingEdits(lease, attempt, runningJob) }"))
    }

    @Test
    fun durableDirtyMarkerIsPerAccountAndRestoredBeforeRealtimeOrForegroundPull() {
        val source = readSource()
        val pendingState = source
            .substringAfter("internal class DurablePendingSyncState(")
            .substringBefore("/**\n * The VortX end-to-end-encrypted account")
        val stateStore = source
            .substringAfter("private class SyncStateStore(appContext: Context)")
            .substringBefore("private companion object {")
        val startRealtime = source
            .substringAfter("fun startRealtime()")
            .substringBefore("/** Close the real-time channel")
        val nativeReceive = source
            .substringAfter("private suspend fun nativeSyncDown(")
            .substringBefore("private fun mergeNativeProviders(")

        assertTrue(pendingState.contains("writeMarker(nextOwner.accountId, true)"))
        assertTrue(pendingState.contains("attempt !== expectedAttempt"))
        assertTrue(pendingState.contains("expectedAttempt.job !== job"))
        assertTrue(pendingState.contains("!isCurrentSnapshot()"))
        assertTrue(pendingState.contains("writeMarker(accountId, false)"))
        assertTrue(pendingState.contains("PendingMarkerTruth.DIRTY_UNCONFIRMED"))
        assertTrue(pendingState.contains("PendingMarkerTruth.READ_UNKNOWN"))
        assertTrue(pendingState.contains("PendingSyncClaim(blockPull = true)"))
        assertTrue(stateStore.contains("KEY_PENDING_PUSH + accountId"))
        assertTrue(stateStore.contains("return edit.commit()"))
        assertTrue(source.contains("const val KEY_PENDING_PUSH = \"pendingPush.\""))
        assertTrue(startRealtime.indexOf("retryPendingPushBeforePull") < startRealtime.indexOf("realtime.start()"))
        assertTrue(nativeReceive.contains("if (retryPendingPushBeforePull(lease)) return false"))
    }

    @Test
    fun syncLeaseCarriesOneImmutableOwnerIdentityThroughTransportAndCrypto() {
        val source = readSource()
        val leaseType = source
            .substringAfter("internal class SyncSessionLease(")
            .substringBefore("/**\n * The VortX end-to-end-encrypted account")
        val capture = source
            .substringAfter("private fun captureSyncLease(): SyncSessionLease?")
            .substringBefore("private fun isSyncLeaseCurrent")
        val pull = source
            .substringAfter("private suspend fun pullSyncDocResult(lease: SyncSessionLease)")
            .substringBefore("// ---- Push with optimistic concurrency ----")
        val push = source
            .substringAfter("private suspend fun pushSyncDocAt(")
            .substringBefore("/**\n     * Push a doc DERIVED")
        val matching = source
            .substringAfter("private fun sessionMatchesLease(lease: SyncSessionLease)")
            .substringBefore("// MARK: - Flows")
        val nativeReceive = source
            .substringAfter("private suspend fun nativeSyncDown(")
            .substringBefore("private fun mergeNativeProviders(")
        val providerMerge = source
            .substringAfter("private fun mergeNativeProviders(")
            .substringBefore("private suspend fun applyNativeHostSettings(")
        val hostSettings = source
            .substringAfter("private suspend fun applyNativeHostSettings(")
            .substringBefore("private suspend fun nativeSyncUp(")

        assertFalse(source.contains("internal data class SyncSessionLease"))
        assertTrue(leaseType.contains("private val immutableDataKey = dataKey.copyOf()"))
        assertTrue(leaseType.contains("fun dataKeyCopy(): ByteArray = immutableDataKey.copyOf()"))
        assertTrue(capture.contains("operationGeneration = operationGeneration"))
        assertTrue(capture.contains("ownerEpoch = sessionState.ownerEpoch"))
        assertTrue(capture.contains("accountId = current.account.id"))
        assertTrue(capture.contains("token = current.token"))
        assertTrue(pull.contains("val callPermit = acquireSyncCallPermit(lease)"))
        assertTrue(pull.contains("bearerToken = lease.token"))
        assertTrue(pull.contains("callPermit = callPermit"))
        assertTrue(push.contains("lease.dataKeyCopy()"))
        assertTrue(push.contains("lease.accountId"))
        assertTrue(push.contains("val callPermit = acquireSyncCallPermit(lease)"))
        assertTrue(push.contains("bearerToken = lease.token"))
        assertTrue(push.contains("callPermit = callPermit"))
        assertTrue(push.contains("publishIfSyncLeaseCurrent(lease)"))
        assertTrue(matching.contains("sessionState.ownerEpoch == lease.ownerEpoch"))
        assertTrue(matching.contains("current.account.id == lease.accountId"))
        assertTrue(matching.contains("current.token == lease.token"))
        assertTrue(matching.contains("lease.matchesDataKey(current.dataKey)"))
        assertTrue(hostSettings.contains("publishIfSyncLeaseCurrent(lease)"))
        assertTrue(nativeReceive.contains("mergeNativeProviders(lease, account, pull.doc, publicationCurrent)"))
        assertTrue(providerMerge.contains("publishIfSyncLeaseCurrent(lease)"))
        assertTrue(nativeReceive.contains("advanceVersion(lease, pull.version, publicationCurrent)"))
    }

    @Test
    fun mergeBothAndSignInReconciliationReuseOneCapturedLease() {
        val source = readSource()
        val reconcile = source
            .substringAfter("suspend fun reconcileAfterSignIn(): SignInReconcile")
            .substringBefore("/** Conflict resolution: adopt the account's roster")
        val mergeBoth = source
            .substringAfter("suspend fun mergeBoth(): Boolean")
            .substringBefore("// MARK: - Session adoption + persistence")

        assertTrue(source.contains("suspend fun reconcileAfterSignIn(): SignInReconcile = reconcileAfterSignIn(captureSyncLease())"))
        assertTrue(reconcile.contains("val lease = captureCompletionLease(owner) ?: return@withLock SignInReconcile.UNREACHABLE"))
        assertTrue(reconcile.contains("reconcileAfterSignIn(lease, owner)"))
        assertTrue(reconcile.contains("val lease = captured ?: return SignInReconcile.UNREACHABLE"))
        val completionCapture = reconcile.substringAfter("private fun captureCompletionLease(").substringBefore("private suspend fun reconcileAfterSignIn(")
        assertTrue(completionCapture.contains("operations.snapshot"))
        assertTrue(completionCapture.contains("if (!isPickerCompletionOwnerCurrent(owner)) null else captureSyncLease()"))
        assertTrue(reconcile.contains("accountHasSyncData(lease)"))
        assertTrue(reconcile.contains("syncUp(lease)"))
        assertTrue(source.contains("suspend fun mergeBoth(): Boolean = mergeBoth(captureSyncLease()?.takeUnless(::interactiveDecisionPending))"))
        assertTrue(mergeBoth.contains("resolveInteractiveReconcile(owner, retryAfterQueuedUpload = true) { mergeBoth(it, allowQueuedUpload = true) }"))
        assertTrue(mergeBoth.contains("val lease = captured ?: return false"))
        assertTrue(mergeBoth.contains("syncDown(lease, force = true)"))
        assertTrue(mergeBoth.contains("syncUp(lease)"))
        assertEquals(1, mergeBoth.windowed("captureSyncLease".length).count { it == "captureSyncLease" })
    }

    @Test
    fun adoptionContractIgnoresSeparateRenewalHelpersAndRejectsUnsafeAdoptionMutations() {
        val source = readSource()
        val adopt = adoptionSource(source)
        assertAdoptionContract(adopt)
        val renewal = source.substringAfter("\n    private class SessionRenewalCapture(")
            .substringBefore("// MARK: - HTTP")
        assertTrue(renewal.contains("sessionState.serialized"))
        assertFalse(adopt.contains("private class SessionRenewalCapture("))
        val mutations = listOf(
            adopt.replace("operation.commitSessionMutation(", "operation.retiredMutation("),
            adopt.replace("onCommitted = ::cancelSessionWork", "onCommitted = {}"),
            adopt.replace("sessionState.replace(s) {", "sessionState.retiredReplace(s) {"),
            adopt.replace("completion?.record(capturePickerCompletionOwner())", "completion?.retiredRecord(capturePickerCompletionOwner())"),
            adopt.replace("sessionState.replace(s) {", "completion?.record(capturePickerCompletionOwner())\n                sessionState.replace(s) {"),
            adopt.replace("armPendingSync(lease, recordEdit = false)", "retiredArm(lease)"),
            adopt.replace("completion == null && recoveryIntent == null", "recoveryIntent == null"),
            adopt.replace("interactiveSetupSession = s.takeIf { completion != null && recoveryIntent == null }", "interactiveSetupSession = null"),
            adopt.replace("publishPickerFileRecoverySession(s.takeIf { recoveryIntent != null })", "publishPickerFileRecoverySession(null)"),
            adopt.replace("val account = Account(", "sessionState.serialized {}\n        val account = Account("),
        )
        mutations.forEachIndexed { index, mutation ->
            assertFalse("Mutation $index must change the actual adoption body", mutation == adopt)
            var rejected = false
            try { assertAdoptionContract(mutation) } catch (_: AssertionError) { rejected = true }
            assertTrue("Unsafe adoption mutation $index was accepted", rejected)
        }
        listOf(
            source.replace("\n    private fun adopt(", "\n    private fun renamedAdopt("),
            source.replace("\n    private class SessionRenewalCapture(", "\n    private class RenamedRenewalCapture("),
            source + "\n    private fun adopt(",
            source + "\n    private class SessionRenewalCapture(",
        ).forEach { malformed ->
            var rejected = false
            try { adoptionSource(malformed) } catch (_: IllegalArgumentException) { rejected = true }
            assertTrue("Missing or ambiguous adoption boundary was accepted", rejected)
        }
    }

    /** Fail closed on ambiguous declarations; renewal's tuple lock is not an adoption mutation. */
    private fun adoptionSource(source: String): String {
        val start = "\n    private fun adopt("
        val end = "\n    private class SessionRenewalCapture("
        val begin = source.indexOf(start)
        val finish = source.indexOf(end)
        require(begin >= 0 && source.indexOf(start, begin + start.length) < 0)
        require(finish > begin && source.indexOf(end, finish + end.length) < 0)
        return source.substring(begin, finish)
    }

    private fun assertAdoptionContract(adopt: String) {
        assertTrue(adopt.contains("val result = operation.commitSessionMutation("))
        assertTrue(adopt.contains("onCommitted = ::cancelSessionWork"))
        assertTrue(adopt.contains("sessionState.replace(s) {"))
        assertTrue(adopt.contains("completion?.record(capturePickerCompletionOwner())"))
        assertTrue(adopt.indexOf("sessionState.replace(s) {") < adopt.indexOf("completion?.record("))
        val pause = adopt.indexOf("publishPickerFileRecoverySession(s.takeIf { recoveryIntent != null })")
        assertTrue(pause in adopt.indexOf("sessionState.replace(s) {") until adopt.indexOf("completion?.record("))
        val interactive = adopt.indexOf("interactiveSetupSession = s.takeIf { completion != null && recoveryIntent == null }")
        assertTrue(interactive in adopt.indexOf("sessionState.replace(s) {") until adopt.indexOf("publishSessionUiState("))
        val ordinary = adopt.indexOf("if (adoption == SessionAdoption.ADOPTED && completion == null && recoveryIntent == null)")
        val lease = adopt.indexOf("captureSyncLease()?.takeIf { it.accountId == account.id && it.token == token }")
        val arm = adopt.indexOf("armPendingSync(lease, recordEdit = false)")
        assertTrue(ordinary > adopt.indexOf("completion?.record(") && lease > ordinary && arm > lease)
        assertFalse(adopt.contains("sessionState.serialized"))
    }

    private fun assertResponseFenceAfterEveryRequest(flow: String, guard: String) {
        var request = flow.indexOf("request(")
        assertTrue(request >= 0)
        while (request >= 0) {
            val nextRequest = flow.indexOf("request(", request + 1)
            val flowEnd = if (nextRequest < 0) flow.length else nextRequest
            val responseFence = flow.indexOf(guard, request)
            assertTrue(responseFence > request && responseFence < flowEnd)
            request = nextRequest
        }
    }

    private fun assertMutatingAuthFence(
        flow: String,
        endpoint: String,
        guard: String,
        permit: String,
        permitArgument: String,
    ) {
        val endpointIndex = flow.indexOf(endpoint)
        val guardIndex = flow.lastIndexOf(guard, endpointIndex)
        val permitIndex = flow.lastIndexOf(permit, endpointIndex)
        val permitArgumentIndex = flow.indexOf(permitArgument, endpointIndex)
        assertTrue(endpointIndex >= 0)
        assertTrue(guardIndex >= 0)
        assertTrue(guardIndex < permitIndex)
        assertTrue(permitIndex < endpointIndex)
        assertTrue(permitArgumentIndex > endpointIndex)
    }

    private fun readSource(): String {
        val candidates = listOf(
            File("src/main/kotlin/com/vortx/android/sync/VortXSyncManager.kt"),
            File("app/src/main/kotlin/com/vortx/android/sync/VortXSyncManager.kt"),
            File("android/app/src/main/kotlin/com/vortx/android/sync/VortXSyncManager.kt"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate VortXSyncManager.kt from ${File(".").absolutePath}")
    }
}

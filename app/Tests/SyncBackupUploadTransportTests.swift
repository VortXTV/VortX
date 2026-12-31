import Foundation
import CoreFoundation
import CryptoKit

@MainActor private final class UserDefaults {
    static let standard = UserDefaults()
    var values: [String: Data] = [:]
    func data(forKey key: String) -> Data? { values[key] }
    func double(forKey key: String) -> Double { 0 }
    func set(_ data: Data, forKey key: String) { values[key] = data }
    func removeObject(forKey key: String) { values[key] = nil }
}


private enum CredentialScopeRegistry {
    struct Capture: Equatable { let generation: Int }
}
@MainActor private final class Authority {
    var generation = 1
    func capture() -> CredentialScopeRegistry.Capture { .init(generation: generation) }
}
@MainActor private enum DiagnosticsLog {
    static var messages: [String] = []
    static func log(_ category: String, _ message: String) { messages.append(message) }
}
private enum VortxNativeSyncExportPolicy {
    static func permitsStateOnlyExport(hasDirtySettings: Bool, hasLegacyAddonOrderIntent: Bool,
                                       overridingLegacySource: Bool) -> Bool { true }
}
@MainActor private final class UploadHarness {
    var isSignedIn = true
    var mergeCount = 0
    var acceptedSyncUp: (id: UUID, generation: UInt64)?
    var nativePushQueue = NativeForegroundSyncPolicy.PushQueue()
    var lastSyncAt: Date?
    func lastSyncKey(for accountID: String?) -> String { "fixture.lastSync" }
    func reload() { reloadLastSyncStamp() }
    func eligibleForRenewal(now: UInt64) -> Bool {
        Self.renewalClaims(token!, expectedAccountID: account!.id, nowMilliseconds: now) != nil
    }
    func withRemoteApplySuppressed(_ body: () -> Void) { body() }
    var hasAppliedAccountDoc = true
    var activeSyncUp: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    var activeSyncDown: (id: UUID, capture: CredentialScopeRegistry.Capture)?
    var nativeUnsupportedSettings: [String] = []
    var dirtySettings: [String: Double] = [:]
    let nativePreferenceIntentStatus = "idle"
    var pendingAddonOrderIntent: Int?
    func requestSyncSoon() {}
    func nativeMutationDidCommit(credentialCapture: CredentialScopeRegistry.Capture) {}
    func ensureNativeCheckpoint(credentialCapture: CredentialScopeRegistry.Capture) async -> Bool { true }
    func settleNativeProviderJournal(capture: CredentialScopeRegistry.Capture) async -> Bool { true }
    func restoreAccountDocIfNeeded(credentialCapture: CredentialScopeRegistry.Capture) async -> Bool { false }
    func finishSyncUp(_ id: UUID) { activeSyncUp = nil }
    func nativeGlobalEdits() throws -> [Int] { [] }

    func syntheticToken(expires: Int64, id: String? = nil, malformed: Bool = false) -> String {
        func segment(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let accountID = id ?? account!.id
        let claims = #"{"a":"\#(accountID)","v":1,"exp":\#(expires)}"#
        return segment(Data(claims.utf8)) + "." + segment(Data(repeating: 7, count: malformed ? 31 : 32))
    }

    // These existing fixtures do not run a concurrent account-file restore.
    var accountFileRestoreBusy = false
    struct Account { let id: String }
    let credentialAuthority = Authority()
    var account: Account? = Account(id: "synthetic-account-" + UUID().uuidString)
    var dataKey: Data? = Data(repeating: 1, count: 32)
    static let writeSyncDocV2 = false
    var pendingApply = false
    func checkReminderWindow() {
        let owner = UploadRejection(accountID: account!.id, token: token!)
        let issued: UInt64 = 1_800_000_000_000
        let week: UInt64 = 7 * 24 * 60 * 60 * 1_000
        owner.deferReminder(at: issued)
        precondition(owner.reminderDeferred(at: issued) && owner.reminderDeferred(at: issued + week - 1))
        precondition(!owner.reminderDeferred(at: issued + week) && !owner.reminderDeferred(at: issued - 1))
        let stored = UserDefaults.standard.data(forKey: "vortx.sync.signInReminder")!
        precondition(stored.range(of: Data(token!.utf8)) == nil && stored.range(of: Data(account!.id.utf8)) == nil)
        let unrelated = UserDefaults.standard.data(forKey: "vortx.sync.rejectedUpload")
        UploadRejection.clearReminder()
        precondition(!owner.reminderDeferred(at: issued))
        precondition(unrelated == UserDefaults.standard.data(forKey: "vortx.sync.rejectedUpload"))
        UserDefaults.standard.set(Data([1]), forKey: "vortx.sync.signInReminder")
        precondition(!owner.reminderDeferred(at: issued))
        UploadRejection.clearReminder()
    }

    var token: String? = "fixture-bearer"
    var accountReconnectFailureCapture: CredentialScopeRegistry.Capture?
    var backupUploadReconnectFailureCapture: CredentialScopeRegistry.Capture?
    var backupUploadFailure: SyncBackupUploadFailure?
    var lastSyncedVersion = 9
    var backupCount = 0
    var providerReceiptCount = 0
    var successCount = 0
    var persistenceCount = 0
    var receiptFails = false
    var backupFails = false
    var sourceCurrent = true
    var sentBodies: [[String: Any]] = []
    var reply: (Int, [String: Any]?) = (400, ["error": "bad_request"])
    var readReply: (Int, [String: Any]?) = (404, nil)
    var whileReading: (() -> Void)?
    var whileSending: (() -> Void)?
    func isCurrent(_ capture: CredentialScopeRegistry.Capture) -> Bool { capture == credentialAuthority.capture() }
    func hasPendingAccountDocApply(for capture: CredentialScopeRegistry.Capture) -> Bool { pendingApply }
    func request(_ method: String, _ path: String, body: [String: Any]? = nil, auth: Bool,
                 credentialCapture: CredentialScopeRegistry.Capture, ifNoneMatch: Int? = nil,
                 receiveETag: ((String?) -> Void)? = nil) async -> (Int, [String: Any]?) {
        if method == "GET" { whileReading?(); return readReply }
        precondition(method == "PUT" && path == "/v1/backup" && auth)
        let body = body!
        precondition(body["document"] is String)
        sentBodies.append(body)
        whileSending?()
        return reply
    }
    func rememberNativeBackup(capture: CredentialScopeRegistry.Capture) -> Bool { backupCount += 1; return !backupFails }
    func acknowledgeNativeProviders(_ document: [String: Any], capture: CredentialScopeRegistry.Capture) throws {
        providerReceiptCount += 1
        if receiptFails { throw NSError(domain: "fixture", code: 1) }
    }
    func persistLastSyncedVersion() { persistenceCount += 1 }
    func stampSyncSuccess() { successCount += 1 }
    static var versionBoundAccounts: Set<String> = []
    static func sawDocV2(_ accountID: String) -> Bool { versionBoundAccounts.contains(accountID) }
    static func markSawDocV2(_ accountID: String) { versionBoundAccounts.insert(accountID) }
    func accountReconnectRequired(for capture: CredentialScopeRegistry.Capture) -> Bool { accountReconnectFailureCapture == capture }
    func clearAccountReconnectFailure(for capture: CredentialScopeRegistry.Capture) {
        if accountReconnectFailureCapture == capture { accountReconnectFailureCapture = nil }
    }
    func pullDocument() async -> [String: Any]? {
        guard case .doc(let doc, _, _, _, _) = await pullDocVersionedResult() else { return nil }
        return doc
    }
    func supplyBackup(_ bytes: Data, version: Int = 9, writeV2: Bool = true) {
        let sealed = VortXSyncCrypto.sealDocument(dataKey: dataKey!, plaintext: bytes,
            accountId: account!.id, version: version, writeV2: writeV2)!
        readReply = (200, ["version": version, "document": sealed])
    }
    func seedAfterRead() async -> String {
        guard case .empty = await pullDocVersionedResult() else { return "no-seed" }
        return await send(base: nil, version: 0)
    }
    static func documentVersion(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue >= 0, n.doubleValue <= Double(SyncDocumentRevisionPolicy.maximumSafeRevision),
              n.doubleValue.rounded(.towardZero) == n.doubleValue else { return nil }
        return n.intValue
    }
    func send(base: Int? = 9, version: Int = 10) async -> String {
        switch await pushSyncDocAt(["synthetic": String(repeating: "x", count: 1_267_400)], version: version,
                                  baseRevision: base, sourceIsCurrent: { self.sourceCurrent }) {
        case .accepted: return "accepted"
        case .rejected: return "rejected"
        case .error: return "error"
        case .upgradeRequired: return "upgrade"
        }
    }
    func sendDetached() async -> Bool {
        if case .accepted = await pushSyncDocAt(["synthetic": true], version: 10, baseRevision: 9,
                                               prepareWebsiteSubmission: { _, _ in true }) { return true }
        return false
    }
    /* PRODUCTION_UPLOAD */
}

@main @MainActor private enum UploadTests {
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
        precondition(condition(), label); checks += 1
    }
    static func main() async {
        for (status, body) in [(200, ["document": NSNull(), "version": 0] as [String: Any]),
                               (401, [:]), (403, [:]), (503, [:]), (200, ["document": "bad", "version": 0])] {
            let h = UploadHarness(); h.readReply = (status, body); h.reply = (200, ["accepted": true])
            let outcome = await h.seedAfterRead()
            expect(outcome == "no-seed" && h.sentBodies.isEmpty, "only authenticated404 may produce create witness;200null/failure/existing-zero cannot seed")
        }
        let existingZero = UploadHarness()
        existingZero.supplyBackup(Data("{}".utf8), version: 0, writeV2: false)
        let existingZeroOutcome = await existingZero.seedAfterRead()
        expect(existingZeroOutcome == "no-seed" && existingZero.sentBodies.isEmpty && existingZero.backupCount == 1,
               "an authenticated existing revision zero is not an absent account")
        let absent = UploadHarness(); absent.reply = (200, ["accepted": true])
        let absentOutcome = await absent.seedAfterRead()
        expect(absentOutcome == "accepted" && absent.sentBodies[0]["baseRevision"] is NSNull && absent.sentBodies[0]["version"] as? Int == 0,
               "actual authenticated404 creates explicit null base and versionzero")
        let retiredRead = UploadHarness(); retiredRead.whileReading = { retiredRead.credentialAuthority.generation += 1 }
        let retiredReadOutcome = await retiredRead.seedAfterRead()
        expect(retiredReadOutcome == "no-seed" && retiredRead.sentBodies.isEmpty, "retired authenticated read cannot seed another credential scope")
        for (status, code, expected) in [(413, nil, SyncBackupUploadFailure.tooLarge),
                                       (400, "document_too_large", .tooLarge),
                                       (400, "request_too_large", .tooLarge),
                                       (400, "bad_version", .invalidRevision),
                                       (400, "bad_request", .serverRejected),
                                       (400, "secret-token@example.com", .serverRejected),
                                       (401, nil, .authorization), (403, nil, .authorization),
                                       (0, nil, .unavailable), (500, nil, .unavailable)] {
            let harness = UploadHarness()
            harness.reply = (status, code.map { ["error": $0] })
            let outcome = await harness.send()
            expect(outcome == "error" && harness.backupUploadFailure == expected, "classified transport failure")
            expect(harness.lastSyncedVersion == 9 && harness.successCount == 0 && harness.persistenceCount == 0,
                   "failed upload cannot advance revision or last-sync time")
            expect(harness.backupCount == 0 && harness.providerReceiptCount == 0, "failed upload cannot ACK native evidence")
            expect(!DiagnosticsLog.messages.last!.contains("secret-token"), "server text cannot leak through logs")
            expect(DiagnosticsLog.messages.last!.contains("ciphertextBytes="), "transport diagnostic includes only safe size/category")
        }
        let accepted = UploadHarness()
        accepted.backupUploadFailure = .tooLarge
        accepted.reply = (200, ["accepted": true])
        let acceptedOutcome = await accepted.send()
        expect(acceptedOutcome == "accepted" && accepted.backupUploadFailure == nil, "durably accepted retry clears error")
        expect(accepted.lastSyncedVersion == 10 && accepted.successCount == 1 && accepted.persistenceCount == 1,
               "only durable acceptance records sync success")
#if VORTX_NATIVE_DATA_ENGINE
        expect(accepted.backupCount == 1 && accepted.providerReceiptCount == 1, "accepted payload persists both receipts")
#endif
        expect(accepted.sentBodies[0]["baseRevision"] as? Int == 9, "wire witness is exact candidate base")
        expect(!(accepted.sentBodies[0]["document"] as! String).hasPrefix(VortXSyncCrypto.docV2Prefix),
               "existing legacy rollout remains off for an unrelated account")

        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let refusedSession = UploadHarness()
        refusedSession.account = .init(id: UUID().uuidString.lowercased())
        refusedSession.token = refusedSession.syntheticToken(expires: now - 86_400_000)
        refusedSession.reply = (401, nil)
        expect(!refusedSession.eligibleForRenewal(now: UInt64(now)), "the expiry check does not admit expired renewals")
        let refused = await refusedSession.syncUp()
        expect(!refused && refusedSession.mergeCount == 1 && refusedSession.sentBodies.count == 1,
               "even an apparently expired token reaches the service before rejection")
        let pausedUpload = await refusedSession.syncUp()
        expect(!pausedUpload && refusedSession.mergeCount == 1 && refusedSession.sentBodies.count == 1,
               "the rejected session stops before preparing the next upload")
        let reopened = UploadHarness()
        reopened.account = refusedSession.account
        reopened.token = refusedSession.token
        reopened.reload()
        let retried = await reopened.syncUp()
        _ = await reopened.send()
        expect(!retried && reopened.mergeCount == 0 && reopened.sentBodies.isEmpty && reopened.backupUploadReconnectRequired,
               "restoring the exact rejected session skips both the expensive merge and a direct write")
        expect(reopened.accountSignInAgainRequired && reopened.backupUploadFailure == .authorization
               && reopened.accountReconnectFailureCapture == nil, "the reopened rejection still allows a receive")
        expect(UserDefaults.standard.values.count == 1 && UserDefaults.standard.values.values.allSatisfy { $0.count == 32 && $0 != Data(refusedSession.token!.utf8) },
               "only a digest can be stored in the device-local upload receipt")
        do {
            let saved = UserDefaults.standard.values
            defer { UserDefaults.standard.values = saved }
            reopened.dismissSyncSignInNotice()
            let nextLaunch = UploadHarness()
            nextLaunch.account = reopened.account
            nextLaunch.token = reopened.token
            nextLaunch.reload()
            expect(!nextLaunch.shouldPresentSyncSignInNotice && nextLaunch.accountSignInAgainRequired,
                   "Not now survives reloading the rejected session and Settings still offers sign-in")
        }
        let anotherAccount = UploadHarness()
        anotherAccount.token = refusedSession.token
        anotherAccount.reload()
        expect(!anotherAccount.accountSignInAgainRequired, "a receipt cannot cross account scopes")
        let receipt = UserDefaults.standard.values
        let valid = UploadHarness()
        valid.account = refusedSession.account
        valid.token = valid.syntheticToken(expires: now + 122 * 86_400_000)
        expect(!valid.eligibleForRenewal(now: UInt64(now)), "renewal still enforces the maximum lifetime")
        valid.token = valid.syntheticToken(expires: now + 86_400_000)
        expect(valid.eligibleForRenewal(now: UInt64(now)), "an unexpired exact session remains eligible for renewal")
        let legacy = Data(SHA256.hash(data: Data((valid.account!.id + "\0" + valid.token!).utf8)))
        UserDefaults.standard.set(legacy, forKey: "vortx.sync.rejectedUpload")
        valid.reload()
        expect(!valid.accountSignInAgainRequired && UserDefaults.standard.values.isEmpty,
               "a pre-upgrade digest with no proof of expiry cannot suppress the relaunch retry")
        UserDefaults.standard.values = receipt
        let temporary = UploadHarness()
        temporary.account = refusedSession.account
        for candidate in [temporary.syntheticToken(expires: now + 86_400_000),
                          temporary.syntheticToken(expires: now - 86_400_000, malformed: true),
                          temporary.syntheticToken(expires: now - 86_400_000, id: UUID().uuidString.lowercased()),
                          temporary.syntheticToken(expires: 0), "opaque-compatibility-session"] {
            temporary.token = candidate
            temporary.reload()
            temporary.reply = (401, nil)
            let sentBefore = temporary.sentBodies.count
            let mergeBefore = temporary.mergeCount
            _ = await temporary.syncUp()
            _ = await temporary.syncUp()
            expect(temporary.backupUploadReconnectRequired && temporary.sentBodies.count == sentBefore + 1
                   && temporary.mergeCount == mergeBefore + 1, "a transient 401 stops repeated work in the current session")
            expect(UserDefaults.standard.values == receipt, "a transient or unproven 401 cannot persist a pause")
            let relaunched = UploadHarness()
            relaunched.account = temporary.account
            relaunched.token = candidate
            relaunched.reload()
            relaunched.reply = (200, ["accepted": true])
            let recovered = await relaunched.syncUp()
            expect(recovered && relaunched.mergeCount == 1 && relaunched.sentBodies.count == 1
                   && !relaunched.accountSignInAgainRequired, "a new launch retries a transient 401 and accepts pending changes")
        }
        let overlapping = UploadHarness()
        overlapping.account = refusedSession.account
        overlapping.token = refusedSession.token
        overlapping.reply = (200, ["accepted": false])
        _ = await overlapping.send()
        expect(UserDefaults.standard.values == receipt, "a lost write cannot clear the matching persisted pause")
        overlapping.reply = (200, ["accepted": true, "version": 11])
        let badEcho = await overlapping.sendDetached()
        expect(!badEcho && UserDefaults.standard.values == receipt, "a mismatched detached echo is not a valid acceptance")
        overlapping.reply = (200, ["accepted": true, "version": 10])
        let detached = await overlapping.sendDetached()
        expect(detached && UserDefaults.standard.values.isEmpty && overlapping.successCount == 0,
               "accepted detached upload resolves the pause without acknowledging local state")
        UserDefaults.standard.values = receipt
        overlapping.backupFails = true
        _ = await overlapping.send()
        expect(UserDefaults.standard.values.isEmpty && overlapping.successCount == 0,
               "accepted upload resolves the pause even when a local receipt still needs repair")
        overlapping.backupFails = false
        UserDefaults.standard.values = receipt
        overlapping.whileSending = {
            overlapping.backupUploadReconnectFailureCapture = overlapping.credentialAuthority.capture()
            overlapping.backupUploadFailure = .authorization
        }
        overlapping.reply = (200, ["accepted": true])
        _ = await overlapping.send()
        expect(UserDefaults.standard.values.isEmpty && !overlapping.accountSignInAgainRequired,
               "an accepted upload retires the same-session pause in memory and on disk")
        reopened.reload()
        expect(!reopened.accountSignInAgainRequired, "an accepted upload remains recovered across restarts")
        let forbidden = UploadHarness()
        forbidden.reply = (403, nil)
        _ = await forbidden.syncUp()
        forbidden.reload()
        expect(!forbidden.accountSignInAgainRequired, "a 403 does not create a rejected-session receipt")
        let pending = UploadHarness()
        for key in ["stremiox.library.removedAt", "stremiox.library.addedAt", "stremiox.library.deleted",
                    "stremiox.autoAddedLibrary.native.account.synthetic.profile"] {
            pending.dirtySettings[key] = 1
            pending.nativeUnsupportedSettings.append(key)
            expect(pending.pendingSettingsMessage == nil, "library bookkeeping is not a pending viewer preference")
        }
        pending.dirtySettings["stremiox.seekStep"] = 2
        expect(pending.pendingSettingsMessage != nil, "unsent viewer choices stay visible")
        pending.dirtySettings.removeValue(forKey: "stremiox.seekStep")
        pending.nativeUnsupportedSettings.append("stremiox.library.deleted.other")
        expect(pending.pendingSettingsMessage != nil, "an unrelated pending record is not a library stamp")
        let healthy = UploadHarness()
        expect(!healthy.shouldPresentSyncSignInNotice, "a healthy session cannot consume the launch notice")
        healthy.account = refusedSession.account
        healthy.reply = (200, ["accepted": true])
        for token in [healthy.syntheticToken(expires: now + 86_400_000),
                      healthy.syntheticToken(expires: now - 86_400_000, malformed: true),
                      healthy.syntheticToken(expires: now - 86_400_000, id: UUID().uuidString.lowercased()),
                      "opaque-compatibility-session"] {
            healthy.token = token
            healthy.reload()
            let result = await healthy.syncUp()
            expect(result && !healthy.accountSignInAgainRequired, "the service decides on a valid or unrecognized session")
        }
        healthy.hasAppliedAccountDoc = false
        let beforeRestore = await healthy.syncUp()
        expect(!beforeRestore && healthy.mergeCount == 4, "upload still requires a completed initial restore")
        let grace = UploadHarness()
        grace.reply = (401, nil)
        let deniedByGrace = await grace.send()
        expect(deniedByGrace == "error" && grace.backupUploadReconnectFailureCapture == grace.credentialAuthority.capture()
               && grace.accountReconnectFailureCapture == nil, "write-only authorization loss keeps the account readable")
        expect(grace.accountSignInAgainRequired && grace.pendingSettingsMessage?.contains("Sign in again") == true,
               "a rejected writer publishes the reconnect action in Settings")
        expect(grace.shouldPresentSyncSignInNotice && grace.shouldPresentSyncSignInNotice,
               "a temporarily hidden reminder remains available on returning to Home")
        grace.dismissSyncSignInNotice()
        expect(!grace.shouldPresentSyncSignInNotice && grace.accountSignInAgainRequired,
               "explicit dismissal keeps the warning available in Settings")
        let restarted = UploadHarness()
        restarted.account = grace.account
        restarted.token = grace.token
        restarted.backupUploadReconnectFailureCapture = restarted.credentialAuthority.capture()
        expect(!restarted.shouldPresentSyncSignInNotice && restarted.accountSignInAgainRequired,
               "dismissing the notice applies to the same account and credential")
        restarted.token = "new-sign-in"
        expect(restarted.shouldPresentSyncSignInNotice, "a new sign-in must not inherit another session's dismissal")
        restarted.account = .init(id: "another-owner")
        restarted.token = grace.token
        expect(restarted.shouldPresentSyncSignInNotice, "a different owner must not inherit a dismissal")
        grace.checkReminderWindow()
        let paused = await grace.send()
        expect(paused == "error" && grace.sentBodies.count == 1, "paused uploads do not contact the server again")
        grace.supplyBackup(Data("{}".utf8))
        let stillReadable = await grace.pullDocument()
        expect(stillReadable != nil && grace.backupUploadReconnectFailureCapture != nil,
               "an authenticated grace read stays available and does not clear the write restriction")
        grace.credentialAuthority.generation += 1
        grace.token = "replacement-bearer"
        grace.reload()
        grace.reply = (200, ["accepted": true])
        let resumed = await grace.syncUp()
        expect(resumed && grace.mergeCount == 1 && grace.sentBodies.count == 2 && !grace.accountSignInAgainRequired,
               "same-account sign-in admits the next queued upload under the replacement capture")
        let rotated = UploadHarness()
        rotated.reply = (401, nil)
        rotated.token = "fixture-\u{00e9}"
        rotated.whileSending = { rotated.token = "fixture-e\u{0301}" }
        _ = await rotated.send()
        expect(!rotated.accountSignInAgainRequired, "a 401 matches bearer bytes, not equivalent Unicode text")
        let renewed = UploadHarness()
        renewed.reply = (401, nil)
        renewed.whileSending = { renewed.token = "replacement-bearer" }
        _ = await renewed.send()
        expect(renewed.backupUploadReconnectFailureCapture == nil && renewed.backupUploadFailure == nil,
               "the old bearer cannot pause a renewed session")
        renewed.readReply = (401, nil)
        renewed.whileReading = { renewed.token = "new-reader-bearer" }
        _ = await renewed.pullDocument()
        expect(renewed.accountReconnectFailureCapture == nil, "late read rejection cannot lock a renewed session")
        renewed.whileReading = nil
        _ = await renewed.pullDocument()
        expect(renewed.accountReconnectFailureCapture == renewed.credentialAuthority.capture(),
               "current read rejection still requires full same-account reconnect")

        let bound = UploadHarness()
        let largeBackup = Data(("{\"foreign\":[null" + String(repeating: ",null", count: 109_999) + "]}").utf8)
        bound.supplyBackup(largeBackup)
        let wrongKey = UploadHarness(); wrongKey.readReply = bound.readReply
        let foreign = await wrongKey.pullDocument()
        expect(foreign == nil && wrongKey.backupCount == 0, "v2 backup cannot open in another account")
        let originalKey = bound.dataKey
        bound.dataKey = Data(repeating: 2, count: 32)
        let corrupt = await bound.pullDocument()
        expect(corrupt == nil && bound.backupCount == 0, "wrong key cannot acknowledge a backup")
        bound.dataKey = originalKey
        let restored = await bound.pullDocument()
        expect((restored?["foreign"] as? [Any])?.count == 110_000, "authenticated large backup reaches the Apple document path")
        bound.reply = (200, ["accepted": true])
        let boundOutcome = await bound.send()
        expect(boundOutcome == "accepted", "ordinary upload after reading a version-bound backup succeeds")
        let ciphertext = bound.sentBodies[0]["document"] as! String
        let id = bound.account!.id, key = bound.dataKey!
        expect(ciphertext.hasPrefix(VortXSyncCrypto.docV2Prefix)
               && VortXSyncCrypto.openDocument(dataKey: key, stored: ciphertext, accountId: id, version: 10) != nil
               && VortXSyncCrypto.openDocument(dataKey: key, stored: ciphertext, accountId: id, version: 11) == nil,
               "replacement preserves the v2 binding to the exact accepted revision")
        bound.supplyBackup(Data("{}".utf8), version: 10, writeV2: false)
        let downgrade = await bound.pullDocument()
        expect(downgrade == nil, "real read path continues refusing downgraded ciphertext")
        bound.readReply = (404, nil)
        let missingBoundHead = await bound.seedAfterRead()
        expect(missingBoundHead == "error" && bound.sentBodies.count == 1,
               "an absent head cannot reseed an account that authenticated v2")
        let create = UploadHarness(); create.reply = (200, ["accepted": true])
        _ = await create.send(base: nil, version: 0)
        expect(create.sentBodies[0]["baseRevision"] is NSNull, "absence is explicit null, never omitted")
        for (base, version) in [(nil, 1), (9, 100), (-1, 0)] as [(Int?, Int)] {
            let invalid = UploadHarness()
            let outcome = await invalid.send(base: base, version: version)
            expect(outcome == "error" && invalid.sentBodies.isEmpty, "invalid proposal refused before transport")
        }
        let upgrade = UploadHarness(); upgrade.reply = (426, ["error": "upgrade_required", "accepted": false])
        let upgradeOutcome = await upgrade.send()
        expect(upgradeOutcome == "upgrade" && upgrade.backupUploadFailure == .upgradeRequired,
               "protected account returns update-needed, not retryable conflict")
        expect(upgrade.lastSyncedVersion == 9 && upgrade.successCount == 0 && upgrade.providerReceiptCount == 0,
               "upgrade-needed cannot stamp success or acknowledge intent")
        expect(upgrade.backupUploadFailure!.message.contains("Update VortX"), "simple actionable update message")

        let conflict = UploadHarness(); conflict.backupUploadFailure = .tooLarge
        conflict.reply = (200, ["accepted": false, "version": 11])
        let rejected = await conflict.send()
        expect(rejected == "rejected" && conflict.lastSyncedVersion == 9 && conflict.backupCount == 0,
               "CAS rejection is not an acknowledgement")
        expect(conflict.backupUploadFailure == .tooLarge, "rejection cannot claim failed backup saved")

        var stages = ["verdict", "missing-verdict", "retired-owner", "pending-restore", "replaced-key", "retired-mount"]
#if VORTX_NATIVE_DATA_ENGINE
        stages += ["backup", "receipt"]
#endif
        for stage in stages {
            let h = UploadHarness(); h.backupUploadFailure = .tooLarge
            h.reply = (200, stage == "verdict" ? ["accepted": 1] : ["accepted": true])
            if stage == "missing-verdict" { h.reply = (200, [:]) }
            h.backupFails = stage == "backup"; h.receiptFails = stage == "receipt"
            if stage == "retired-owner" { h.whileSending = { h.credentialAuthority.generation += 1 } }
            if stage == "pending-restore" { h.whileSending = { h.pendingApply = true } }
            if stage == "replaced-key" { h.whileSending = { h.dataKey = Data([2]) } }
            if stage == "retired-mount" { h.whileSending = { h.sourceCurrent = false } }
            let outcome = await h.send()
            expect(outcome == "error" && h.lastSyncedVersion == 9 && h.successCount == 0,
                   "unproven local or remote completion retains revision")
            expect(h.backupUploadFailure == .tooLarge, "incomplete acceptance retains failed-save status")
        }
        expect(!DiagnosticsLog.messages.joined().contains("synthetic-account"), "diagnostics contain no account identifiers")
        print("Sync backup production upload checks passed: \(checks)")
    }
}

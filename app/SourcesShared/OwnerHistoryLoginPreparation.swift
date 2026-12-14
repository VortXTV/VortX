import Foundation

/// One original login/import gesture. Only this real producer pairs the outcome with
/// the Session-created raw bundle and real complete-account preparation. No UUID-only
/// pairing, late source recapture, native action translation, receipt or persistence.
struct OwnerHistoryLoginPreparation: Sendable {
    struct Incomplete: Error {
        enum Reason: Sendable { case pendingMetadata, backupUnconfirmed, importUnavailable }
        let reason: Reason
    }
    let acknowledged: VortxNativeSession.OwnerHistoryAcknowledgedRead
    let account: OwnerHistoryAccountPreparation
    let outcome: VortxNativeOwnerHistoryPreparation.Outcome

    private init(acknowledged: VortxNativeSession.OwnerHistoryAcknowledgedRead,
        account: OwnerHistoryAccountPreparation, outcome: VortxNativeOwnerHistoryPreparation.Outcome) {
        self.acknowledged = acknowledged; self.account = account; self.outcome = outcome
    }

    static func prepare(acknowledged: VortxNativeSession.OwnerHistoryAcknowledgedRead,
        account: OwnerHistoryAccountPreparation, authKey: String) async throws -> Self {
        let read = acknowledged.originalRead
        guard account.originalAcknowledgedRead.originalRead === read else { throw VortxNativeError.superseded }
        try read.withActive {}
        let frame = try await VortxNativeOwnerHistoryPreparation.fetch(capture: acknowledged.source,
            authKey: authKey, authority: read)
        try read.withActive {}
        let outcome = try await VortxNativeOwnerHistoryPreparation.prepare(frame: frame, authority: read)
        try read.withActive {}
        return Self(acknowledged: acknowledged, account: account, outcome: outcome)
    }

    /// Bounded, value-free reason for the always-on diagnostics log: error domain and case only,
    /// never URLs, identifiers, tokens or response bytes. A failed history import used to collapse
    /// to "import unavailable" with no trace of which gate refused the source (#304).
    static func diagnosticReason(_ error: Error) -> String {
        switch error {
        case let failure as VortxNativeOwnerHistorySource.Failure: return "source.\(failure)"
        case let failure as VortxNativeOwnerHistoryPreparation.Failure: return "preparation.\(failure)"
        case let failure as OwnerHistoryRawAccountPreparation.Failure:
            switch failure {
            case .invalidEnvelope: return "account.invalidEnvelope"
            case .incompatiblePeerBase: return "account.incompatiblePeerBase"
            case .providerPending: return "account.providerPending"
            case .providerReconciliationRequired: return "account.providerReconciliationRequired"
            }
        case let failure as OwnerHistoryExactJSON.Failure:
            switch failure {
            case .malformed: return "json.malformed"
            case .excessive: return "json.excessive"
            case .missing: return "json.missing"
            case .contradictory: return "json.contradictory"
            }
        case OwnerHistoryRawAccountPreparationWorker.Failure.mainThreadExecution: return "worker.mainThreadExecution"
        case let failure as XperiencePersistenceFailure: return "export.\(failure)"
        case let failure as VortxNativeError: return "native.\(VortxNativeError.diagnosticCode(failure))"
        case let failure as LegacyWatchedBitfieldMigrationEvidence.Failure:
            if case .admissionRevoked = failure { return "evidence.admissionRevoked" }
            return "evidence.malformed"
        case let failure as VortxLegacyWatchedMigration.Failure: return "migration.\(failure)"
        case is CancellationError: return "cancelled"
        case let failure as URLError: return "network.\(failure.code.rawValue)"
        default: return "other.\(String(describing: type(of: error)))"
        }
    }

    /// Counts only: what the source gate left out and what is still waiting.
    static func diagnosticSummary(_ outcome: VortxNativeOwnerHistoryPreparation.Outcome) -> String {
        let admission = outcome.admission
        let state: String
        switch outcome {
        case .prepared: state = "prepared"
        case .pending(let pending):
            state = "pending unresolvedMetadata=\(pending.unresolvedMetadataCount) held=\(pending.heldProjectionCount)"
        }
        return "history=\(state) skippedAddons=\(admission.skippedAddons) strippedValues=\(admission.strippedValues)"
    }
}

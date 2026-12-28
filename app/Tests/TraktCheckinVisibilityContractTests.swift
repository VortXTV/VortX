import Foundation

@main
enum TraktCheckinVisibilityContractTests {
    static func main() throws {
        let chip = try String(contentsOfFile: "app/SourcesShared/TraktCheckinChip.swift", encoding: .utf8)
        let model = try String(contentsOfFile: "app/SourcesShared/TraktCheckinModel.swift", encoding: .utf8)
        precondition(chip.contains("if enabled, TraktAuth.storedSessionID != nil, let meta = core.metaDetails?.advisoryMetadata"))
        let mobile = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        let binding = "TraktCheckinChip(expectedID: metaRequestID, expectedType: effectiveType"
        guard mobile.components(separatedBy: binding).count == 3, tv.contains(binding),
              chip.contains("meta.id == expectedID, meta.type == expectedType"),
              chip.components(separatedBy: "guard !Task.isCancelled, stillDisplayed").count == 3
        else { throw NSError(domain: "Unbound check-in detail", code: 1) }
        // A task inside a hidden disconnected branch cannot establish the connection that mounts it.
        precondition(!chip.contains("@State private var connected = false"))
        precondition(!chip.contains("connected = await TraktAuth.shared.isSignedIn"))
        precondition(chip.contains("@ObservedObject private var model = TraktCheckinModel.shared"))
        precondition(model.contains("TraktAuthBoundary.observe(key: \"trakt-checkin-model\")"))
        precondition(model.contains("self?.active = nil"))
        precondition(chip.contains("TraktCheckinModel.canOffer(isSeries: isSeries, season: season, episode: episode)"))
        precondition(chip.contains("private var enabled = false"))
        guard model.contains("@Published private(set) var active: Active?"),
              model.contains("self?.active?.receipt == receipt"),
              model.contains("try await receipt.waitForExpiry()"),
              chip.contains("if !(await model.cancelActive("),
              chip.contains("explainExpiry(active, displayed: displayed)"),
              chip.contains("explainExpiry(shown.receipt, displayed: displayed)"),
              chip.contains("TraktCheckinModel.confirmation(key: displayed.item) == displayed"),
              chip.contains("Check Trakt before trying again.")
        else { throw NSError(domain: "Missing check-in expiry refresh or stale tap guidance", code: 2) }
        print("PASS Trakt check-in initial connection visibility and retained opt-in/session eligibility")
    }
}

import Foundation

/// Exercise the production boundary between shared policy and the platform navigation stacks.
@main private enum ContinueWatchingDisplayWiringTests {
    static func main() throws {
        func read(_ file: String) throws -> String {
            try String(contentsOfFile: "app/" + file + ".swift", encoding: .utf8)
        }
        let ios = try read("SourcesiOS/iOSRootView")
        let tv = try read("SourcesTV/HomeView")
        let iDetail = try read("SourcesiOS/iOSDetailView")
        let tDetail = try read("SourcesTV/DetailView")
        let settings = try read("SourcesShared/ContinueWatchingSettingsView")
        let calendar = try read("SourcesShared/ReleaseCalendarModel")
        let shared = try read("SourcesShared/ContinueWatchingDisplayView")
        let sources = try read("SourcesShared/ContinueWatchingSourcePage")
        let tvPoster = try read("SourcesTV/SharedUI")
        for ui in [ios, tv] {
            precondition(ui.contains("CWDisplayBar(") && ui.contains("CWDisplayProjection("))
            precondition(ui.contains("CWManualSourcePage(") && ui.contains("case .sources:"))
            precondition(ui.contains("case .details:") && ui.contains("case .play:"))
            precondition(ui.contains("CWStatusBadge(") && ui.contains(".accessibilityValue(") || ui == tv)
            precondition(ui.contains("isCurrent(") && ui.contains("isLocalHistoryCurrent("))
        }
        precondition(ios.contains("rendered.items.contains(where: { $0.resumeCard == item.resumeCard })"))
        precondition(ios.components(separatedBy: "permitsDisplayedCard(item, provenance: provenance)").count == 3)
        precondition(tv.contains("current.intent == intent") && tv.contains("AppleCWCard($0) == card"))
        precondition(ios.components(separatedBy: "CWDisplayBar(").count == 3)
        precondition(ios.components(separatedBy: "CWManualSourcePage(").count == 3)
        precondition(ios.contains("restoreWatchingFocus()") && ios.contains("renderedContinueWatching.unknownSections"))
        precondition(ios.contains("progress: item.progress") && tv.contains("displayProgress[item.id] ?? item.progress"))
        precondition(tv.contains("directResume(item)") && ios.contains("await iOSDirectResume("))
        precondition(tvPoster.contains("CWStatusBadge(") && tvPoster.contains("ProgressStripe(value: progress)"))
        let rail = tv.components(separatedBy: "struct CoreContinueWatchingRow: View")
        guard rail.count == 2,
              let start = rail[0].range(of: ".background(TVTabStackAnchor(tab: 0))"),
              let end = rail[0].range(of: ".onChange(of: TopShelfSnapshotWriter"),
              start.upperBound < end.lowerBound else { fatalError("Home navigation shell") }
        let shell = rail[0][start.upperBound..<end.lowerBound]
        let row = rail[1].components(separatedBy: "struct CoreCatalogRowView: View")[0]
        guard shell.contains(".navigationDestination(item: $manualSource)"),
              let route = shell.range(of: ".navigationDestination(item: detailTargetBinding) { target in"),
              let layer = shell[route.upperBound...].range(of: "TVDetailLayer {"),
              let check = shell[layer.upperBound...].range(of: "target.intent?.permitsDetails(id: target.id"),
              let session = shell[check.upperBound...].range(of: "TraktAuth.storedSessionID == target.traktSessionID"),
              shell[session.upperBound...].contains("DetailView("),
              !row.contains(".navigationDestination("),
              rail[1].contains("@Binding var detailTarget: CWDetailTarget?"),
              rail[1].contains("@Binding var manualSource: CWManualSourceRequest?") else {
            print("FAIL Continue Watching destinations must outlive recycled cards and rows")
            exit(1)
        }
        precondition(tDetail.contains("TVDetailLayer { detailContent }"))
        precondition(tDetail.contains("TVDetailLayer { detailInteractions }"))
        precondition(shell.contains(".onChange(of: profiles.activeID) { clearWatchingRoutes() }"))
        precondition(shell.contains(".onChange(of: account.credentialBoundaryGeneration) { clearWatchingRoutes() }"))
        guard let reset = tv.components(separatedBy: "private func clearWatchingRoutes() {").dropFirst().first?
                .components(separatedBy: "\n    }").first else { fatalError("owner change must retire pending work") }
        for change in ["resumeHoardTask?.cancel()", "continueWatchingRequestID = nil", "manualSource = nil", "detailTarget = nil"] {
            precondition(reset.contains(change))
        }
        guard let badge = shared.components(separatedBy: "struct CWStatusBadge: View").dropFirst().first?
                .components(separatedBy: "#if os(tvOS)").dropFirst().first?.components(separatedBy: "#else").first
        else { fatalError("tvOS-specific status badge") }
        precondition(badge.contains(".system(size: 15, weight: .semibold)") && badge.contains(".lineLimit(1)"))
        precondition(badge.contains("fillAlpha: VortXGlass.badgeFillAlpha") && !badge.contains(".caption"))
        precondition(iDetail.contains("proxy.scrollTo(Self.sourcesAnchor") && iDetail.contains("manualMovieSources"))
        precondition(tDetail.contains("manualMovieSources") && tDetail.contains("showAllSources = true"))
        precondition(settings.contains("CWDisplaySettings("))
        precondition(calendar.contains("continueWatchingInventories") && calendar.contains("owner.library"))
        precondition(shared.contains("owner == original") && shared.contains("source == .local"))
        precondition(!shared.contains("loadMeta(") && !shared.contains("URLSession") && !shared.contains("saveNative"))
        precondition(sources.contains("card.target(in:") && sources.contains("request.isCurrent"))
        precondition(sources.components(separatedBy: "suppressPreferenceAutoPlay: true").count >= 3)
        precondition(sources.contains("initialStartAtSeconds:") && sources.contains("initialContinueWatchingIntent:"))
        precondition(!sources.contains("autoPlayOnAppear: true") && !sources.contains(".resolve("))
        print("PASS Apple Home, Library, Settings, accessibility, original playback and explicit manual routing")
    }
}

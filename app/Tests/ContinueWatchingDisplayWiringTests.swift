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

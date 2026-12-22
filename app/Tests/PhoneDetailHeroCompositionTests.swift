import Foundation

@main
enum PhoneDetailHeroCompositionTests {
    static func main() throws {
        let source = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        let model = try String(contentsOfFile: "app/SourcesShared/SourceListModel.swift", encoding: .utf8)
        precondition(model.contains("LastStreamStore.entry(for: libraryID, profileID: ProfileStore.shared.activeID)"))
        precondition(model.contains("SourceSettlementPolicy.savedSourceMayOverrideWatch("))
        precondition(source.contains("earlyWatchGeneration(checkingRenewalFor: moviePlaybackMeta.libraryId)"))
        precondition(tv.contains("earlyWatchGeneration(checkingRenewalFor: meta.libraryId, episodeID: episodeStreamId)"))
        // Re-read the store at tap time too. A saved source may have appeared since the row was drawn.
        precondition(source.contains("guard earlyMovieWatchGeneration == earlyWatch, let displayedBest,"))
        precondition(tv.contains("guard earlyWatchGeneration == earlyWatch,"))
        precondition(tv.contains("let origin = sourceList.admittedEarlyWatchOrigin(best, generation: earlyWatch, pin: sourcePin)"))
        precondition(tv.contains("sourceOrigin: earlyOrigin, randomAttempt: randomAttempt,"))
        precondition(tv.contains("guard await earlyOwner.isCurrent(), !Task.isCancelled, presenter.request == nil"))
        precondition(source.contains("heroBelow(width: width, scrollToSources: scrollToSources)\n                .padding(.top, -overlap)"))
        precondition(source.contains("Theme.Space.lg + heroActionOverlap(width: width, viewport: height)"))
        precondition(source.contains("episodePrimaryAction\n                .padding(.horizontal, Theme.Space.md)\n                .padding(.top, -overlap)"))
        precondition(source.contains("watchEpisode(groups.flatMap(\\.streams), best: best, earlyWatch: earlyWatch)"))
        let watch = source.components(separatedBy: "private func watchEpisode(").dropFirst().first?
            .components(separatedBy: "\n    }").first ?? ""
        precondition(watch.contains("Task {") && watch.contains("guard earlyEpisodeWatchGeneration == earlyWatch,"))
        precondition(watch.contains("let origin = sourceList.admittedEarlyWatchOrigin(best, generation: earlyWatch, pin: sourcePin) else { return }"))
        precondition(watch.contains("await playBest(candidates, labeledBest: best, explicitSourceChoice: true, earlyOrigin: origin)"))
        precondition(source.contains("sourceOrigin: earlyOrigin, quickWatchScope: quickWatchScope)"))
        precondition(watch.contains("await playBest(candidates, labeledBest: best, explicitSourceChoice: true)"))
        precondition(source.contains("lhs.earlyWatchGeneration == rhs.earlyWatchGeneration"))
        precondition(source.contains(".disabled(loading || preparing || best.map { !canAttemptEpisodePlayback($0) } != false)"))
        precondition(source.contains("private func canAttemptEpisodePlayback(_ stream: CoreStream) -> Bool"))
        precondition(source.contains("unresolvedEpisodeResolutionAvailable: hasOwnEpisodeResolver"))
        precondition(source.contains("showsPrimaryPlayButton: !heroOwnsPrimaryPlay"))
        precondition(source.contains("heroOwnsPrimaryPlay: SourcePresentationPolicy.mobileHeroActionOverlap("))
        precondition(source.contains("lhs.showsPrimaryPlayButton == rhs.showsPrimaryPlayButton"))
        precondition(source.contains("if showsPrimaryPlayButton {"))
        // Dynamic Type can grow the primary button: no fixed button-height or offset removes its hit area.
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 390, viewport: 844) == 26)
        precondition(SourcePresentationPolicy.mobileHeroActionOverlap(width: 600, viewport: 844) == 0)
        print("PASS phone hero seam, existing episode resolution, disabled loading, selector ownership and tablet isolation")
    }
}

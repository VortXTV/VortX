import Foundation

@main
enum PhoneDetailHeroCompositionTests {
    static func main() throws {
        let source = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        let model = try String(contentsOfFile: "app/SourcesShared/SourceListModel.swift", encoding: .utf8)
        precondition(model.contains("LastStreamStore.entry(for: libraryID, profileID: ProfileStore.shared.activeID)"))
        precondition(model.contains("SourceSettlementPolicy.savedSourceMayOverrideWatch("))
        precondition(source.contains("sourceList.watchCanSkipRenewal(for: moviePlaybackMeta.libraryId)"))
        precondition(tv.contains("sourceList.watchCanSkipRenewal(for: meta.libraryId, episodeID: episodeStreamId)"))
        // Re-read saved requests and the displayed release after the bounded rank wait.
        precondition(source.contains("sourceList.earlyWatchOffer.flatMap { canWatchMovieEarly ? $0 : nil }"))
        precondition(tv.contains("sourceList.earlyWatchOffer.flatMap { canWatchEarly ? $0 : nil }"))
        let movie = source.components(separatedBy: "private func watchEarlyMovie(").dropFirst().first?
            .components(separatedBy: "\n    }").first ?? ""
        precondition(movie.contains("await sourceList.awaitEarlyWatchRank(offer, pin: sourcePin)"))
        precondition(movie.contains("guard quickWatchScopeIsCurrent(scope), !preparing else { return }"))
        precondition(movie.contains("guard canWatchMovieEarly,"))
        precondition(movie.contains("let origin = sourceList.admittedEarlyWatchOrigin(displayedBest, offer: offer, pin: sourcePin)"))
        precondition(tv.contains("guard !Task.isCancelled, stillCurrent() else { return }\n                guard canWatchEarly,"))
        precondition(tv.contains("let origin = sourceList.admittedEarlyWatchOrigin(best, offer: earlyWatch, pin: sourcePin)"))
        precondition(tv.contains("guard earlyOrigin == nil || automatic.stream == best else"))
        precondition(tv.contains("sourceOrigin: earlyOrigin, randomAttempt: randomAttempt,"))
        precondition(tv.contains("guard await earlyOwner.isCurrent(), !Task.isCancelled, presenter.request == nil"))
        precondition(source.contains("heroBelow(width: width, scrollToSources: scrollToSources)\n                .padding(.top, -overlap)"))
        precondition(source.contains("Theme.Space.lg + heroActionOverlap(width: width, viewport: height)"))
        precondition(source.contains("episodePrimaryAction\n                .padding(.horizontal, Theme.Space.md)\n                .padding(.top, -overlap)"))
        precondition(source.contains("watchEpisode(groups.flatMap(\\.streams), best: best, earlyWatch: earlyWatch)"))
        let watch = source.components(separatedBy: "private func watchEpisode(").dropFirst().first?
            .components(separatedBy: "\n    }").first ?? ""
        precondition(watch.contains("autoPickTask = Task {"))
        precondition(watch.contains("await sourceList.awaitEarlyWatchRank(earlyWatch, pin: sourcePin)"))
        precondition(watch.contains("episodeTargetIsCurrent(target, generation: generation, quickWatchScope: scope)"))
        precondition(watch.contains("guard canWatchEpisodeEarly, canAttemptEpisodePlayback(best),"))
        precondition(watch.contains("let origin = sourceList.admittedEarlyWatchOrigin(best, offer: earlyWatch, pin: sourcePin)"))
        precondition(source.contains("guard earlyOrigin == nil || automatic.stream == labeledBest else"))
        precondition(watch.contains("await playBest(sourceList.groups.flatMap(\\.streams), labeledBest: best,"))
        precondition(watch.contains("explicitSourceChoice: true, earlyOrigin: origin)"))
        precondition(source.contains("earlyWatchGeneration: earlyWatch?.generation,"))
        precondition(model.contains("SourceOrigin.current(for: stream, clicked: nil, groups: ranked)"))
        precondition(model.contains("SourceOrigin.current(for: stream, clicked: origin, groups: ranked) == origin"))
        precondition(model.contains("guard playbackReceipt(pin: pin) != nil else { return nil }"))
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

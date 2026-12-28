import SwiftUI
import Combine

/// Opening this panel cancels pending automatic intent. Only a confirmed Play
/// can leave it with a selection, rechecked after the sheet has gone away.
@MainActor struct SourceShortlistControl: View {
    @ObservedObject var model: SourceListModel
    let meta: PlaybackMeta
    let filter: String?
    let onManual: @MainActor () -> Void
    let current: @MainActor () -> Bool
    let play: @MainActor (CoreStream, URL, SourceOrigin) -> Void

    struct Opening: Identifiable {
        let id = UUID()
        let owner: SourcePlaybackNotes.Viewer
        let meta: PlaybackMeta
        let filter: String?
        let selection: SourceQuickFilterPolicy.Selection
    }
    struct Approval {
        let opening: Opening
        let publication: SourceExplanations
        let offer: SourceShortlist.Offer
        let settings: SourceShortlist.Preferences
    }

    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var keys = DebridKeys.shared
    @Environment(\.scenePhase) private var phase
    @FocusState private var focused: Bool
    @State private var opening: Opening?
    @State private var pending: Approval?
    @State private var stale = false

    var body: some View {
        if meta.type == "movie" || meta.type == "series", profiles.editableBadgeVisit != nil {
            Button {
                guard current(), phase == .active, let owner = SourcePlaybackNotes.Viewer.current else { return }
                pending = nil
                onManual()
                opening = Opening(owner: owner, meta: meta, filter: filter, selection: model.quickFilters)
            } label: {
                Label("Source shortlist", systemImage: "list.number").fixedSize()
            }
            .buttonStyle(ChipButtonStyle(profileTinted: true))
            .focused($focused)
            .sheet(item: $opening, onDismiss: finish, content: panel)
            .onReceive(VortXSyncManager.shared.$account.map { $0?.id }.removeDuplicates().dropFirst()) { _ in cancel() }
            .onValueChange(of: profiles.editableBadgeVisit) { _ in cancel() }
            .onValueChange(of: keys.revision) { _ in cancel() }
            .onValueChange(of: meta) { _ in cancel() }
            .onValueChange(of: filter) { _ in cancel() }
            .onValueChange(of: model.quickFilters) { _ in cancel() }
            .onValueChange(of: phase) { if $0 != .active { cancel() } }
            .alert("Sources changed", isPresented: $stale) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Review the current sources and choose again.")
            }
        }
    }

    @ViewBuilder private func panel(_ visit: Opening) -> some View {
        if valid(visit) {
            SourceShortlistSheet(model: model, opening: visit) { approval in
                guard valid(visit), opening?.id == visit.id else { return }
                pending = approval
                opening = nil
            }
        } else {
            Button("Close") { cancel() }.buttonStyle(ChipButtonStyle())
        }
    }

    private func valid(_ visit: Opening) -> Bool {
        phase == .active && visit.owner == .current && visit.meta == meta && visit.filter == filter &&
            visit.selection == model.quickFilters
    }

    private func cancel() {
        pending = nil
        opening = nil
    }

    private func finish() {
        focused = true
        guard let approval = pending else { return }
        pending = nil
        let visit = approval.opening
        guard valid(visit), current(), SourceShortlist.Preferences.read(visit.owner.visit) == approval.settings,
              let (stream, url, origin) = model.acceptShortlist(approval.offer,
                  publication: ObjectIdentifier(approval.publication), meta: meta, owner: visit.owner, filter: filter)
        else { stale = true; return }
        play(stream, url, origin)
    }
}

private extension SourceShortlist.Requirement {
    var title: String {
        switch self {
        case .any: String(localized: "Any format")
        case .cached: String(localized: "Confirmed cache")
        case .hdr: "HDR"
        case .dolbyVision: "Dolby Vision"
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .av1: "AV1"
        case .remux: "Remux"
        case .atmos: "Dolby Atmos"
        case .captions: String(localized: "Embedded subtitles")
        }
    }
}

private extension SourceShortlist.Tier {
    var label: String {
        [SourceShortlist.labels[height], requirement == .any ? nil : requirement.title].compactMap { $0 }.joined(separator: " · ")
    }
}

private extension SourceShortlist.Format {
    var title: LocalizedStringKey {
        switch self {
        case .full: "Full details"
        case .compact: "Compact"
        case .audioFirst: "Audio first"
        }
    }
}

@MainActor private struct SourceShortlistSheet: View {
    typealias List = SourceShortlist
    typealias Tier = List.Tier
    typealias Control = SourceShortlistControl
    @ObservedObject var model: SourceListModel
    let opening: Control.Opening
    @State private var settings: List.Preferences
    let accept: @MainActor (Control.Approval) -> Void

    init(model: SourceListModel, opening: Control.Opening, accept: @escaping @MainActor (Control.Approval) -> Void) {
        self.model = model
        self.opening = opening
        self.accept = accept
        _settings = State(initialValue: List.Preferences.read(opening.owner.visit))
    }

    /// Shared arrays compare by storage identity between real publications.
    private struct Feed: Equatable {
        let source: SourceExplanations?
        let groups: [List.Group]
        let preparing: Bool
        static func == (a: Self, b: Self) -> Bool {
            a.source === b.source && a.preparing == b.preparing && a.groups == b.groups
        }
    }
    private struct Result {
        let feed: Feed
        let projection: List.Projection
    }
    @State private var result: Result?
    @State private var selectedHeight: Int?
    @State private var expired = false
    @State private var fallback: Tier?
    @State private var review: Control.Approval?
    @State private var showReview = false
    @State private var error = false
    @State private var pageSize = 12
    @State private var matches = [List.Offer]()
    @State private var matching: Tier?
    @State private var matchedFeed: Feed?
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @FocusState private var closeFocused: Bool

    private var feed: Feed {
        .init(source: model.sourceReasons, groups: model.quickFilterGroups, preparing: model.preparingQuickFilters)
    }

    var body: some View {
        let batch = feed
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text("Source shortlist").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    .focused($closeFocused)
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text("Choose up to three priorities for this profile on this device. Watch and the full list stay unchanged.")
                        .font(.callout)
                    priorities
                    if let result, result.feed == batch {
                        content(result)
                    } else if expired || model.isSettled && batch.groups.isEmpty {
                        manual
                    } else {
                        ProgressView("Checking source details…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
        }
        .padding()
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 430, idealHeight: 680)
        #elseif os(tvOS)
        .frame(maxWidth: 1200)
        .onExitCommand { dismiss() }
        #endif
        .onAppear { closeFocused = true }
        .task {
            try? await Task.sleep(for: List.wait)
            if !Task.isCancelled { expired = true }
        }
        .task(id: batch) { await load(batch) }
        .confirmationDialog("Play this source?", isPresented: $showReview, titleVisibility: .visible) {
            if let review {
                Button("Play") {
                    guard review.settings == settings, review.publication === model.sourceReasons,
                          review.opening.owner == .current, phase == .active else { error = true; return }
                    accept(review)
                }
            }
            Button("Cancel", role: .cancel) { review = nil }
        } message: {
            if let offer = review?.offer {
                Text(verbatim: [offer.addon.addonDisplayText, offer.quality, offer.detail(settings.format)].filter { !$0.isEmpty }.joined(separator: " · "))
            }
        }
        .alert("Sources changed", isPresented: $error) {
            Button("Close", role: .cancel) { dismiss() }
        } message: { Text("Review the current sources and choose again.") }
    }

    private func load(_ batch: Feed) async {
        guard !Task.isCancelled, opening.owner == .current,
              let basis = model.shortlistBasis(meta: opening.meta, owner: opening.owner, filter: opening.filter) else {
            result = nil
            return
        }
        let (updates, continuation) = AsyncStream.makeStream(of: List.Projection.self, bufferingPolicy: .bufferingNewest(1))
        let job = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            let final = TrackPreferences.$audioLanguagesOverride.withValue(basis.audio) {
                List.project(batch.groups, basis: basis) { continuation.yield($0) }
            }
            if let final { continuation.yield(final) }
        }
        defer { job.cancel() }
        for await projection in updates {
            guard !Task.isCancelled, opening.owner == .current, batch == feed else { return }
            result = .init(feed: batch, projection: projection)
            if projection.complete, let selectedHeight, !projection.heights.contains(selectedHeight) { self.selectedHeight = nil }
        }
    }

    private func edit(_ mutate: (inout List.Preferences) -> Void) {
        var next = settings
        mutate(&next)
        let visit = opening.owner.visit
        guard opening.owner == .current, phase == .active, settings == List.Preferences.read(visit),
              next.save(for: visit, current: ProfileStore.shared.editableBadgeVisit) else { error = true; return }
        if settings.tiers != next.tiers {
            fallback = nil
            selectedHeight = nil
        }
        settings = next
        pageSize = 12
    }

    @ViewBuilder private var priorities: some View {
        if settings.tiers.isEmpty {
            Text("Off · Add a priority to start.").font(.headline)
        } else {
            ForEach(Array(settings.tiers.enumerated()), id: \.element) { index, tier in
                HStack(spacing: Theme.Space.sm) {
                    Text(verbatim: "\(index + 1). \(tier.label)").font(.headline)
                    Spacer()
                    if index > 0 {
                        Button { edit { $0.moveUp(index) } } label: {
                            Image(systemName: "arrow.up").frame(minWidth: 32, minHeight: 32)
                        }
                        .accessibilityLabel("Move \(tier.label) up")
                    }
                    Button { edit { $0.remove(index) } } label: {
                        Image(systemName: "minus.circle").frame(minWidth: 32, minHeight: 32)
                    }
                    .accessibilityLabel("Remove \(tier.label)")
                }
                .buttonStyle(ChipButtonStyle())
            }
            Button("Turn off shortlist") { edit { $0 = .init() } }.buttonStyle(ChipButtonStyle())
        }
    }

    @ViewBuilder private func content(_ result: Result) -> some View {
        let projection = result.projection
        let stage = List.stage(settings, available: projection.choices, settled: model.isSettled && projection.complete, expired: expired)
        if settings.tiers.count < 3 && !projection.choices.isEmpty {
            Text("Add a priority").font(.headline).accessibilityAddTraits(.isHeader)
            FlowLayout(spacing: 10, constrainOversizedItems: true) {
                ForEach(projection.heights, id: \.self) { height in
                    Button(List.labels[height] ?? "") { selectedHeight = selectedHeight == height ? nil : height }
                        .buttonStyle(ChipButtonStyle(selected: height == selectedHeight))
                }
            }
            if let height = selectedHeight {
                FlowLayout(spacing: 10, constrainOversizedItems: true) {
                    ForEach(List.Requirement.allCases, id: \.self) { requirement in
                        let tier = Tier(height: height, requirement: requirement)
                        if projection.choices.contains(tier) {
                            Button(requirement.title) { edit { $0.append(tier) } }
                                .buttonStyle(ChipButtonStyle(selected: settings.tiers.contains(tier)))
                                .disabled(settings.tiers.contains(tier))
                        }
                    }
                }
            }
        }
        if let example = projection.offers.first {
            formatPreview(example)
        }
        switch stage {
        case .off:
            if projection.offers.isEmpty { manual }
        case .waiting:
            Text("Waiting up to five seconds for your first priority.").font(.callout)
        case .missing:
            manual
        case .offerFallback(let tier):
            if fallback == tier { results(tier, result) }
            else {
                Text("Your first priority is unavailable.").font(.headline)
                Button("Show \(tier.label) instead") { fallback = tier }.buttonStyle(ChipButtonStyle())
                manualAction
            }
        case .matches(let tier): results(tier, result)
        }
    }

    private func formatPreview(_ example: List.Offer) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Shortlist preview").font(.headline).accessibilityAddTraits(.isHeader)
            FlowLayout(spacing: 10, constrainOversizedItems: true) {
                ForEach(List.Format.allCases, id: \.self) { format in
                    Button(format.title) { edit { $0.format = format } }
                        .buttonStyle(ChipButtonStyle(selected: format == settings.format))
                }
            }
            summary(example)
            Button { edit { $0.leastData.toggle() } } label: {
                Label("Prefer lower data use for ties", systemImage: settings.leastData ? "checkmark.circle.fill" : "circle")
            }
            .buttonStyle(ChipButtonStyle(selected: settings.leastData))
            .accessibilityValue(settings.leastData ? Text("On") : Text("Off"))
            Text("Estimates use a single video’s size and duration. Streaming overhead can vary.")
                .font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }

    private struct Sort: Equatable {
        let feed: Feed
        let tier: Tier
        let least: Bool
        let count: Int
    }

    @ViewBuilder private func results(_ tier: Tier, _ result: Result) -> some View {
        let sort = Sort(feed: result.feed, tier: tier, least: settings.leastData, count: result.projection.offers.count)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Matches · \(tier.label)").font(.headline).accessibilityAddTraits(.isHeader)
            if matching == tier, matchedFeed == result.feed, let publication = result.feed.source {
                ForEach(matches.prefix(pageSize)) { offer in
                    Button {
                        review = .init(opening: opening, publication: publication, offer: offer, settings: settings)
                        showReview = true
                    } label: {
                        HStack {
                            summary(offer)
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }
                        .padding()
                        .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                    }
                    .vortxCardButton()
                    .accessibilityHint("Review before playing")
                }
                if pageSize < matches.count {
                    Button("Show more") { pageSize += 12 }.buttonStyle(ChipButtonStyle())
                }
            } else {
                ProgressView("Checking source details…")
            }
            manualAction
        }
        .task(id: sort) {
            let rows = await Task.detached(priority: .userInitiated) {
                result.projection.rows(tier, leastData: sort.least)
            }.value
            guard !Task.isCancelled, feed == result.feed else { return }
            matching = tier
            matchedFeed = result.feed
            matches = rows
        }
    }

    private func summary(_ offer: List.Offer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "\(offer.quality) · \(offer.addon.addonDisplayText)").font(.headline)
            let detail = offer.detail(settings.format)
            if !detail.isEmpty { Text(verbatim: detail) }
            if let release = offer.release { Text(verbatim: release) }
            if !offer.audio.isEmpty { Text("Embedded audio · \(codes(offer.audio))") }
            if !offer.captions.isEmpty { Text("Embedded subtitles · \(codes(offer.captions))") }
            if let rate = offer.hourlyGB {
                let value = rate < 0.01 ? "<0.01" : rate.formatted(.number.precision(.fractionLength(0...2)))
                Text("Estimated \(value) GB/hour").monospacedDigit()
            }
        }
        .font(.callout)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func codes(_ codes: [String]) -> String {
        codes.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0.uppercased() }.joined(separator: ", ")
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("No eligible match. Check your filters or choose a source manually.").font(.callout)
            manualAction
        }
    }
    private var manualAction: some View {
        Button("Choose manually") { dismiss() }.buttonStyle(ChipButtonStyle())
    }
}

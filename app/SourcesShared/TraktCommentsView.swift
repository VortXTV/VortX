import SwiftUI

/// The detail action performs no lookup. The presented reader owns the entire request lifetime.
struct TraktCommentsButton: View {
    let expectedID: String
    let expectedType: String
    var videoID: String?
    var season: Int?
    var episode: Int?
    let onOpen: () -> Void

    private struct Opening: Identifiable {
        let id = UUID()
        let target: TraktCommentTarget
        let title: String
        let expectedID: String
        let videoID: String?
        let accountGeneration: UInt64
        let viewer: EpisodeWatchViewer
    }

    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @State private var opening: Opening?
    @FocusState private var focused: Bool

    private var target: TraktCommentTarget? {
        guard TraktCommentTarget.configured(TraktAuth.clientID), !profiles.needsPicker,
              profiles.active?.isKids == false, profiles.pickerPresentation().pinChallenge == nil,
              !playback.playerActive, !core.playerActive,
              let details = core.metaDetails, let selection = details.selected, selection.liveProvider == nil,
              selection.metaPath.resource == "meta", selection.metaPath.id == expectedID, selection.metaPath.type == expectedType,
              let meta = details.meta, meta.id == expectedID, meta.type == expectedType,
              meta.behaviorHints?.hasScheduledVideos != true else { return nil }
        if let videoID, let stream = selection.streamPath {
            guard stream.resource == "stream", stream.type == expectedType, stream.id == videoID else { return nil }
        }
        return TraktCommentTarget(catalogID: meta.id, type: meta.type, defaultVideoID: meta.behaviorHints?.defaultVideoId,
                                  videoID: videoID, season: season, episode: episode, videos: meta.videos)
    }

    private func current(_ item: Opening) -> Bool {
        opening?.id == item.id && item.expectedID == expectedID && item.videoID == videoID && item.target == target &&
            account.credentialBoundaryGeneration == item.accountGeneration &&
            item.viewer.isCurrent(core: core) && phase != .background
    }

    var body: some View {
        if let displayed = target, let viewer = EpisodeWatchViewer.current(core: core) {
            Button {
                guard phase == .active, opening == nil, displayed == target, viewer.isCurrent(core: core),
                      let meta = core.metaDetails?.meta else { return }
                onOpen()
                opening = Opening(target: displayed, title: String(meta.name.prefix(160)), expectedID: expectedID,
                                  videoID: videoID,
                                  accountGeneration: account.credentialBoundaryGeneration, viewer: viewer)
            } label: {
                Label("Trakt reviews", systemImage: "text.bubble")
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityHint("Read public reviews and comments. Opening sends this title’s ID to Trakt.")
            .focused($focused)
            .sheet(item: $opening, onDismiss: { focused = true }) { item in
                if current(item) {
                    TraktCommentsSheet(title: item.title, target: item.target, current: { current(item) })
                        .id(item.id)
                        .vortxDialogSurface()
                }
            }
            .onValueChange(of: opening.map(current) ?? true) { if !$0 { opening = nil } }
            // The action itself can vanish before onChange runs. A full-screen sheet may also
            // hide a valid presenter, so only retire an opening that lost its original owner.
            .onDisappear { if let item = opening, !current(item) { opening = nil } }
            .onReceive(account.$credentialBoundaryGeneration) { generation in
                if let opening, opening.accountGeneration != generation { self.opening = nil }
            }
            .onReceive(profiles.$activeID) { id in
                if let opening, opening.viewer.lock.profileID != id { self.opening = nil }
            }
            .onReceive(profiles.$profiles) { roster in
                guard let opening else { return }
                let profile = roster.first { $0.id == opening.viewer.lock.profileID }
                if profile?.isKids != false { self.opening = nil }
            }
            .onReceive(profiles.$pickedThisLaunch.dropFirst()) { if !$0 { opening = nil } }
            .onReceive(playback.$activePlayers) { if $0 > 0 { opening = nil } }
            .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)) { _ in
                opening = nil
            }
        }
    }
}

private struct TraktCommentsSheet: View {
    let title: String
    let target: TraktCommentTarget
    let current: @MainActor @Sendable () -> Bool

    private enum Focus: Hashable {
        case sort(TraktCommentReader.Sort)
        case paragraph(Int64, Int)
    }

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Focus?
    @AccessibilityFocusState private var statusFocus: Bool
    @State private var reader = TraktCommentReader()

    var body: some View {
        let query = reader.request
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("Trakt reviews and comments")
                    .font(Theme.Typography.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done", action: close)
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .padding(.horizontal, Theme.Space.screenInset)
            if current() {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        HStack {
                            Text(verbatim: title).lineLimit(2)
                            if let season = target.season, let episode = target.episode {
                                Text("S\(season) E\(episode)").fixedSize()
                            }
                        }
                        .font(Theme.Typography.cardTitle)
                        .accessibilityElement(children: .combine)
                        sorts(query)
                        if let page = reader.page {
                            pageStatus(page, query)
                            ForEach(page.rows) { row in card(row, query) }
                            if query.page > 1 || page.hasNext { pageButtons(page, query) }
                        } else if let failure = reader.failure {
                            problem(failure)
                        } else {
                            ProgressView("Loading Trakt comments…")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.bottom, Theme.Space.lg)
                }
                .id(query.id)
            }
        }
        .padding(.top, Theme.Space.md)
        .privacySensitive()
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 760, minHeight: 360, idealHeight: 620)
        #elseif os(tvOS)
        .onExitCommand(perform: close)
        #endif
        .task(id: query) { await load(query) }
        .onDisappear { reader.retire() }
    }

    private func close() {
        reader.retire()
        dismiss()
    }

    private func load(_ query: TraktCommentReader.Request) async {
        guard current(), reader.request == query, reader.pending else { return }
        focus = .sort(query.sort)
        let result: Result<TraktCommentPage, TraktCommentClient.Failure>
        do {
            result = .success(try await TraktCommentClient.shared.page(
                target: target, clientID: TraktAuth.clientID, query: query, current: current
            ))
        } catch is CancellationError { return }
        catch { result = .failure(error as? TraktCommentClient.Failure ?? .unavailable) }
        guard !Task.isCancelled, current(), reader.request == query else { return }
        reader.complete(result, for: query)
        statusFocus = true
    }

    private func sorts(_ query: TraktCommentReader.Request) -> some View {
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(TraktCommentReader.Sort.allCases, id: \.self) { order in
                let selected = order == query.sort
                Button {
                    guard current(), reader.request == query else { return }
                    reader.choose(order)
                } label: {
                    switch order {
                    case .likes: Text("Most liked")
                    case .newest: Text("Newest")
                    case .oldest: Text("Oldest")
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: selected))
                .focused($focus, equals: .sort(order))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sort comments")
    }

    private func pageStatus(_ page: TraktCommentPage, _ query: TraktCommentReader.Request) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if let count = page.pageCount {
                Text("Page \(query.page) of \(count)")
            } else {
                Text("Page \(query.page)")
            }
            if page.rows.isEmpty {
                Text("No public comments on this page.")
            } else {
                Text("Comments may contain unmarked spoilers. Open one to read it.")
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityFocused($statusFocus)
    }

    private func pageButtons(_ page: TraktCommentPage, _ query: TraktCommentReader.Request) -> some View {
        FlowLayout(spacing: Theme.Space.md, constrainOversizedItems: true) {
            if query.page > 1 {
                Button("Previous page") { if current(), reader.request == query { reader.move(-1) } }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.leftArrow, modifiers: .option)
                    #endif
            }
            if page.hasNext {
                Button("Next page") { if current(), reader.request == query { reader.move(1) } }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.rightArrow, modifiers: .option)
                    #endif
            }
        }
    }

    private func card(_ row: TraktCommentPage.Row, _ query: TraktCommentReader.Request) -> some View {
        let body = reader.text(for: row.id)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                if let author = row.author { Text(verbatim: author).font(Theme.Typography.cardTitle).lineLimit(2) }
                if row.review { Text("Review") } else { Text("Comment") }
                if let date = row.createdAt { Text(date, style: .date) }
                if let likes = row.likes {
                    Label { Text(verbatim: likes.formatted()) } icon: { Image(systemName: "heart") }
                        .accessibilityLabel("Likes, \(likes)")
                }
                if row.spoiler { Label("Spoiler", systemImage: "eye.slash") }
            }
            .font(Theme.Typography.label)
            .accessibilityElement(children: .combine)
            Button {
                guard current() else { return }
                reader.toggle(row.id, for: query)
            } label: {
                if body != nil { Text("Hide text") }
                else if row.spoiler { Text("Reveal spoiler") }
                else if row.review { Text("Read review") }
                else { Text("Read comment") }
            }
            .buttonStyle(ChipButtonStyle(selected: body != nil))
            if let body {
                #if os(tvOS)
                ForEach(Array(TraktCommentReader.passages(body).enumerated()), id: \.offset) { offset, passage in
                    Text(verbatim: passage)
                        .font(Theme.Typography.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(Theme.Space.xs)
                        .overlay {
                            if focus == .paragraph(row.id, offset) {
                                RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(Theme.Palette.accent, lineWidth: 3)
                            }
                        }
                        .focusable()
                        .focusEffectDisabled()
                        .focused($focus, equals: .paragraph(row.id, offset))
                }
                #else
                Text(verbatim: body)
                    .font(Theme.Typography.body)
                    .fixedSize(horizontal: false, vertical: true)
                #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.md)
        .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .accessibilityElement(children: .contain)
    }

    private func problem(_ failure: TraktCommentClient.Failure) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Group {
                switch failure {
                case .limited: Text("Trakt is limiting requests. Wait before trying again.")
                case .notFound: Text("Trakt has no discussion for this title.")
                case .invalid: Text("Trakt returned an unreadable page.")
                case .unavailable: Text("Couldn’t load Trakt comments. Check your connection and try again.")
                }
            }
            .accessibilityFocused($statusFocus)
            if case .limited(let until) = failure {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if context.date < until {
                        Text(until, style: .timer).monospacedDigit()
                    } else { retry }
                }
            } else if failure != .notFound { retry }
        }
        .font(Theme.Typography.body)
    }

    private var retry: some View {
        Button("Try again") { if current() { reader.retry() } }
            .buttonStyle(ChipButtonStyle())
    }
}

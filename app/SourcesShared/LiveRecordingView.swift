#if !CINEMA_UI_SMOKE_RENDERER
import AVFoundation
import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
import os
#endif

/// Bind local files to the same acknowledged, adult-only viewer slot as the sports
/// agenda. The stamp distinguishes a new account even when it reuses the profile UUID.
@MainActor private final class LiveRecordingVisit {
    private let id = UUID()
    private var active = false

    func session() -> LiveRecordingSession? {
        let access = LiveStationAccess()
        guard VortXSyncManager.shared.isSignedIn, let viewer = RecommendationFeedback.shared.viewer, access.allowsAlternatives,
              let catalogue = access.catalogue else { return nil }
        guard let root = LiveRecordingStorage.root, let profileID = ProfileStore.shared.activeID else { return nil }
        let folder = root.appendingPathComponent(profileID.uuidString, isDirectory: true)
        let owner = LiveGuideChannel.digest(viewer.stamp)
        let hidden = CatalogPrefsStore.hidden(), disabled = ProfileStore.activeDisabledAddons()
        let directory = catalogue.alternatives.directory(for: catalogue.visible, hidden: hidden, disabled: disabled)
        let region = LiveViewerLease.region
        let rows = CoreBridge.shared.liveBoardRows
        var denied = LiveViewerLease.refusedChannels(in: rows, recording: true, region: region)
        let limits = LiveViewerLease.allowances(in: rows, installed: CoreBridge.shared.addons, recording: true)
        for (station, allowance) in limits where allowance.remaining == 0 { denied.insert(station) }
        let channels = directory.entries.map(\.channel).filter {
            !denied.contains($0.stationKey) && LiveRecordingSource.endpoint($0, resource: "stream") != nil
        }
        let gate = FullscreenPlaybackGate.shared
        let current: () -> Bool = { [self] in
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            let cast = GoogleCastManager.shared.state
            guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
            #endif
            return VortXSyncManager.shared.isSignedIn && LiveViewerLease.region == region &&
                RecommendationFeedback.shared.viewer == viewer && access.allowsAlternatives &&
                access.catalogue?.id == catalogue.id && CatalogPrefsStore.hidden() == hidden &&
                ProfileStore.activeDisabledAddons() == disabled && !WatchPartyLobby.shared.connected &&
                gate.activePlayers == (active ? 1 : 0)
        }
        let grant = LiveRecordingAuthority(owner: owner, channels: channels,
            current: current, visible: { channel in
                current() && access.accepts(channel) && access.permitsAlternative(channel)
            }, schedules: { channel in current() && access.allowsSchedule(channel) }, claim: { [self] in
                guard !active, current(), LiveViewerLease.shared.claim(id) else { return false }
                LiveRecordingStorage.retireReplacedBindings(in: folder, retaining: owner)
                active = true
                gate.playerDidAppear(id)
                return true
            }, release: { [self] in
                guard active else { return }
                active = false
                gate.playerDidDisappear(id)
                LiveViewerLease.shared.release(id)
            })
        var client = LiveRecordingClient()
        client.quota = { station, headers in
            try LiveMultiviewDirect.headerLimit(headers, supplied: limits[station] ?? .init()) != 0
        }
        return LiveRecordingSession(authority: grant, root: folder, client: client)
    }
}

struct LiveRecordingsButton: View {
    @State private var visit: LiveRecordingSession?
    @State private var unavailable = false
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if VortXSyncManager.shared.isSignedIn, feedback.viewer != nil, LiveStationAccess().allowsAlternatives {
            Button {
                guard let session = LiveRecordingVisit().session() else { unavailable = true; return }
                visit = session
            } label: {
                Label("Recordings", systemImage: "record.circle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.recordings")
            .sheet(item: $visit) { session in LiveRecordingsScreen(session: session) }
            .alert("Recordings are unavailable for this profile.", isPresented: $unavailable) {
                Button("Done", role: .cancel) {}
            }
        }
    }
}

private struct LiveRecordingsScreen: View {
    @ObservedObject var session: LiveRecordingSession
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @FocusState private var backFocused: Bool
    @State private var channels = false
    @State private var query = ""
    @State private var show: LiveRecordingShow?
    @State private var approved = false
    @State private var guideRequested = false
    @State private var deleting: LiveRecordingVault.Clip?
    #if !os(tvOS)
    @State private var document: LiveRecordingDocument?
    @State private var exporting = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.sm) {
                Button(action: back) {
                    if session.page == .closed || (session.page == .library && !channels) { Text("Done") }
                    else { Label("Back", systemImage: "chevron.backward") }
                }
                .buttonStyle(ChipButtonStyle(selected: false)).focused($backFocused)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
                Text("Recordings").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if let failure = session.failure {
                        Label { message(failure) } icon: { Image(systemName: "exclamationmark.circle") }
                            .font(Theme.Typography.body).accessibilityElement(children: .combine)
                    }
                    if session.page == .opening || session.page == .stopping {
                        ProgressView()
                    } else if session.current {
                        switch session.page {
                        case .library:
                            if channels { stationList } else { library }
                        case .sources:
                            if let selected = session.selected { sources(selected) }
                        case .live, .saved: player
                        default: EmptyView()
                        }
                    } else if session.failure == nil {
                        note("This recording session has ended.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Space.xs)
            }
            .id(session.page)
        }
        .padding(Theme.Space.md)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 800, minHeight: 460, idealHeight: 700)
        #endif
        .task {
            await session.open()
            while !Task.isCancelled && session.page != .closed {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                session.validate()
            }
        }
        .onValueChange(of: session.page) { page in
            backFocused = true
            approved = false
            if page == .closed { retire() }
        }
        .onValueChange(of: scenePhase) { phase in
            if phase == .background || (phase != .active && (session.page == .live || session.page == .saved)) { retire() }
        }
        .onValueChange(of: profiles.activeID) { _ in retire() }
        .onValueChange(of: feedback.revision) { _ in session.validate() }
        .onValueChange(of: live.layoutRevision) { _ in session.validate() }
        .onReceive(WatchPartyLobby.shared.$connected) { if $0 { retire() } }
        .onDisappear { retire() }
        .alert("Delete this recording?", isPresented: Binding(get: { deleting != nil },
            set: { if !$0 { deleting = nil } }), presenting: deleting) { clip in
            Button("Delete", role: .destructive) { perform { try await session.delete(clip) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("The local copy will be removed from this device.") }
        #if os(tvOS)
        .onExitCommand(perform: back)
        .onPlayPauseCommand { session.togglePlayback() }
        #else
        .fileExporter(isPresented: $exporting, document: document, contentType: LiveRecordingDocument.type,
                      defaultFilename: "Recording.ts") { result in
            if case .failure = result { session.failure = .unavailable }
            document?.revoke()
            document = nil
        }
        #endif
    }

    private func retire() {
        #if !os(tvOS)
        document?.revoke()
        document = nil
        exporting = false
        #endif
        session.close()
    }

    private func back() {
        if session.page == .saved && session.breaks.open {
            Task { await session.editBreak(.toggle) }
            return
        }
        if show != nil { show = nil; return }
        if session.page == .library && channels { channels = false; query = ""; return }
        if session.page == .sources || session.page == .live || session.page == .saved {
            session.stop(keep: true)
            channels = false
            guideRequested = false
            return
        }
        retire()
        dismiss()
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() }
            catch { session.failure = error as? LiveRecordingFailure ?? .unavailable }
        }
    }

    private func message(_ failure: LiveRecordingFailure) -> Text {
        switch failure {
        case .restricted: return Text("No eligible stream. Only clear, direct HTTPS channels with plain MPEG-TS segments can be recorded.")
        case .changed: return Text("This channel, programme or viewer has changed. Choose it again.")
        case .full: return Text("Recording limit reached. Delete recordings or free up space on this device.")
        case .missing: return Text("The media is no longer available. Choose the channel again.")
        case .conflict: return Text("Close the other player or multiview before opening Recordings.")
        case .unavailable: return Text("Couldn’t complete this action. Check the channel and available storage.")
        }
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
    }

    private var library: some View {
        Group {
            Button { channels = true; query = ""; session.failure = nil } label: {
                Label("Choose a channel", systemImage: "tv")
            }
            .buttonStyle(ChipButtonStyle(selected: true))
            .disabled(session.loading)
            note("Time shift keeps up to 30 minutes or 512 MiB. Saved recordings stay on this device for up to 7 days, with a 2 GiB limit per profile.")
            #if os(tvOS)
            note("Apple TV may clear recordings sooner if it needs space.")
            #endif
            let clips = session.library.clips.filter { $0.retained(Date()) && session.authority.channel($0.station) != nil }
            if clips.isEmpty { note("No recordings yet. Choose a channel to watch, pause or record.") }
            ForEach(clips) { clip in
                if let channel = session.authority.channel(clip.station) {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Text(verbatim: channel.guideName).font(Theme.Typography.cardTitle)
                        Text(verbatim: clip.created.formatted(date: .abbreviated, time: .shortened) + " · " +
                            Duration.seconds(clip.duration).formatted(.time(pattern: .hourMinuteSecond)) + " · " +
                            ByteCountFormatter.string(fromByteCount: Int64(clip.bytes), countStyle: .file))
                            .font(Theme.Typography.label)
                        strip {
                            Button { session.play(clip) } label: { Label("Play", systemImage: "play.fill") }
                            #if !os(tvOS)
                            Button {
                                perform {
                                    let url = try await session.export(clip)
                                    document = LiveRecordingDocument(url: url, clip: clip)
                                    exporting = true
                                }
                            } label: { Label("Export", systemImage: "square.and.arrow.up") }
                            #endif
                            Button { deleting = clip } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                    .padding(Theme.Space.sm)
                    .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
            }
            rules(session.library.rules)
        }
    }

    private var stationList: some View {
        Group {
            TextField("Find a channel", text: $query)
                .accessibilityLabel("Find a channel")
                .onSubmit { backFocused = false }
            let matches = session.authority.channels.filter {
                query.isEmpty || $0.guideName.localizedStandardContains(query)
            }
            if matches.isEmpty {
                note("No eligible channels found. Choose a visible channel from a public HTTPS add-on without login details.")
            }
            ForEach(matches, id: \.stationKey) { channel in
                Button {
                    approved = false
                    guideRequested = false
                    show = nil
                    Task { await session.select(channel) }
                } label: {
                    VStack(alignment: .leading) {
                        Text(verbatim: channel.guideName).font(Theme.Typography.cardTitle)
                        Text(verbatim: URL(string: channel.addonBase)?.host ?? "").font(Theme.Typography.label)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
        }
    }

    @ViewBuilder private func sources(_ channel: LiveGuideChannel) -> some View {
        Text(verbatim: channel.guideName).font(Theme.Typography.sectionTitle)
        if session.loading { ProgressView() }
        else if let show, session.shows.contains(where: { $0.event == show.event }) {
            LiveRecordingRuleEditor(show: show, channel: channel) { rule in
                perform {
                    try await session.add(rule, show: show)
                    self.show = nil
                }
            }
        } else if !session.sources.isEmpty {
            note("Keep this channel open. Leaving playback or putting the app in the background stops recording. Rules run only while you watch this channel.")
            Toggle("I have permission to record this channel on this device.", isOn: $approved)
            ForEach(session.sources) { source in
                Button {
                    session.start(source, permission: approved)
                    approved = false
                } label: {
                    Label("Play with time shift · Source \(source.ordinal) · \(source.url.host ?? "")", systemImage: "play.fill")
                }
                .buttonStyle(ChipButtonStyle(selected: approved))
                .disabled(!approved)
            }
            rules(session.selectedRules)
            if session.authority.schedules(channel) {
                Button {
                    guideRequested = true
                    Task { await session.loadGuide() }
                } label: { Label("Schedule from TV guide", systemImage: "calendar.badge.plus") }
                .buttonStyle(ChipButtonStyle(selected: false))
                let upcoming = session.shows.filter { $0.programme.end > Date() }
                if guideRequested && upcoming.isEmpty {
                    note("No confirmed programme times are available. You can still record manually.")
                }
                ForEach(upcoming) { entry in
                    Button { self.show = entry } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: entry.programme.guideTitle(on: channel, category: nil)).font(Theme.Typography.cardTitle)
                            Text(verbatim: entry.programme.start.formatted(date: .abbreviated, time: .shortened) + " – " +
                                entry.programme.end.formatted(date: .omitted, time: .shortened)).font(Theme.Typography.label)
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                }
            }
        }
    }

    @ViewBuilder private func rules(_ values: [LiveRecordingRule]) -> some View {
        let visible = values.filter { session.authority.channel($0.station) != nil }
        if !visible.isEmpty {
            Text("Recording rules").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
            note("One recording at a time. Overlapping programmes may start late or be skipped.")
            ForEach(visible) { rule in
                if let channel = session.authority.channel(rule.station) {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Text(verbatim: channel.guideName + " · " + rule.kind.label)
                            .font(Theme.Typography.cardTitle)
                        Text(rule.anchor, format: .dateTime.weekday().day().month().hour().minute())
                        Text("Start \(rule.before) min early · Finish \(rule.after) min late").font(Theme.Typography.label)
                        if rule.skipReruns { Text("Skip reruns").font(Theme.Typography.label) }
                        Button { perform { try await session.remove(rule) } } label: {
                            Label("Remove rule", systemImage: "minus.circle")
                        }.buttonStyle(ChipButtonStyle(selected: false))
                    }
                    .padding(Theme.Space.sm)
                    .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                }
            }
        }
    }

    private var player: some View {
        Group {
            if let selected = session.selected { Text(verbatim: selected.guideName).font(Theme.Typography.cardTitle) }
            LiveRecordingPicture(player: session.player)
                .aspectRatio(16 / 9, contentMode: .fit).background(.black)
                .accessibilityHidden(true)
                .overlay { if !session.ready { ProgressView().tint(.white) } }
            if session.page == .live {
                if !session.ready { note("Building the local buffer…") }
                Text("Buffered \(Duration.seconds(session.buffer).formatted(.time(pattern: .minuteSecond)))")
                    .font(Theme.Typography.label)
                if session.recording {
                    Label("Recording · \(ByteCountFormatter.string(fromByteCount: Int64(session.savedBytes), countStyle: .file))",
                          systemImage: "record.circle.fill").font(Theme.Typography.cardTitle)
                }
                if session.conflict { note("Another programme is due. The current recording has priority.") }
            }
            strip {
                Button { session.seek(.back) } label: { Label("Back 15 seconds", systemImage: "gobackward.15") }
                    .disabled(!session.ready)
                    #if os(macOS)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    #endif
                Button { session.togglePlayback() } label: {
                    if session.playing { Label("Pause", systemImage: "pause.fill") }
                    else { Label("Play", systemImage: "play.fill") }
                }
                .disabled(!session.ready)
                #if os(macOS)
                .keyboardShortcut(.space, modifiers: [])
                #endif
                Button { session.seek(.forward) } label: { Label("Forward 15 seconds", systemImage: "goforward.15") }
                    .disabled(!session.ready)
                    #if os(macOS)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    #endif
                if session.page == .live {
                    Button { session.seek(.live) } label: { Label("Return to live", systemImage: "dot.radiowaves.left.and.right") }
                        .disabled(!session.ready)
                }
            }
            if session.page == .saved { breakControls }
            strip {
                if session.page == .live {
                    Button { session.toggleRecording() } label: {
                        if session.recording { Label("Stop recording", systemImage: "stop.circle") }
                        else { Label("Record", systemImage: "record.circle") }
                    }
                }
                Button {
                    if session.page == .saved { session.stop(keep: true) } else { back() }
                } label: { Label("End playback", systemImage: "xmark.circle") }
            }
        }
    }

    @ViewBuilder private var breakControls: some View {
        let state = session.breaks
        strip {
            Button { Task { await session.editBreak(.toggle) } } label: {
                if state.open { Label("Hide breaks", systemImage: "chevron.up") }
                else { Label("Breaks", systemImage: "bookmark") }
            }
            if let range = state.active {
                Button { Task { await session.editBreak(.skip(range)) } } label: {
                    Label("Skip break", systemImage: "forward.end")
                }.id(range)
            }
            if state.back != nil {
                Button("Undo skip") { Task { await session.editBreak(.back) } }
            }
        }.disabled(state.busy || !session.ready)
        if state.open {
            note("Mark the start and end as you watch. Skip a break to resume at its end. Saved on this device.")
            strip {
                Button { Task { await session.editBreak(.mark) } } label: {
                    if state.start == nil { Text("Mark break start") } else { Text("Mark break end") }
                }
                if let start = state.start {
                    Button("Cancel start · \(LiveRecordingBreak.stamp(start))") { Task { await session.editBreak(.cancel) } }
                }
                if state.undo != nil {
                    Button("Undo edit") { Task { await session.editBreak(.undo) } }
                }
                if !state.ranges.isEmpty {
                    Button("Clear breaks") { Task { await session.editBreak(.clear) } }
                }
            }.disabled(state.busy)
            ForEach(state.ranges, id: \.start) { range in
                Button("Remove \(LiveRecordingBreak.stamp(range.start)) – \(LiveRecordingBreak.stamp(range.end))") {
                    Task { await session.editBreak(.remove(range)) }
                }.buttonStyle(ChipButtonStyle(selected: false)).disabled(state.busy)
            }
        }
        if let notice = state.notice {
            switch notice {
            case .unavailable: note("Choose a seekable position in the recording.")
            case .invalid: note("Choose a later end without overlapping another break. Up to 64 breaks per recording.")
            case .storage: note("Couldn’t complete the break action. Check playback and device storage.")
            }
        }
    }

    private func strip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) { content() }.buttonStyle(ChipButtonStyle(selected: false))
                .padding(.vertical, Theme.Space.xs)
        }
    }
}

private extension LiveRecordingRule.Kind {
    var label: String {
        switch self {
        case .once: return String(localized: "This programme")
        case .series: return String(localized: "Series")
        case .daily: return String(localized: "Daily at this time")
        case .weekly: return String(localized: "Weekly on this day")
        case .keyword: return String(localized: "Title keyword")
        }
    }
}

private struct LiveRecordingRuleEditor: View {
    let show: LiveRecordingShow
    let channel: LiveGuideChannel
    let save: (LiveRecordingRule) -> Void
    @State private var kind = LiveRecordingRule.Kind.once
    @State private var keyword = ""
    @State private var before = 0
    @State private var after = 0
    @State private var skip = true

    var body: some View {
        Text(verbatim: show.programme.guideTitle(on: channel, category: nil)).font(Theme.Typography.cardTitle)
        Text(show.programme.start, format: .dateTime.weekday().day().month().hour().minute())
        ForEach(LiveRecordingRule.Kind.allCases, id: \.self) { option in
            if option != .keyword || !show.keywords.isEmpty {
                Button { kind = option } label: {
                    Label { Text(verbatim: option.label) } icon: { Image(systemName: kind == option ? "checkmark.circle.fill" : "circle") }
                }
                .buttonStyle(ChipButtonStyle(selected: kind == option))
                .accessibilityAddTraits(kind == option ? .isSelected : [])
            }
        }
        if kind == .series && !show.hasSeriesID {
            Text("No series ID was supplied. This rule matches the same programme title on this channel.")
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        if kind == .keyword {
            Text("Choose a word from the title").font(Theme.Typography.cardTitle)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(show.keywords, id: \.self) { word in
                        Button { keyword = word } label: { Text(verbatim: word) }
                            .buttonStyle(ChipButtonStyle(selected: keyword == word))
                            .accessibilityAddTraits(keyword == word ? .isSelected : [])
                    }
                }.padding(.vertical, Theme.Space.xs)
            }
        }
        padding("Start early", $before)
        padding("Finish late", $after)
        Toggle("Skip reruns", isOn: $skip)
        if skip {
            Text("Uses repeat flags and episode IDs supplied by the guide. Unmarked reruns may still record.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
        Button {
            save(.init(show: show, kind: kind, keyword: keyword, before: before, after: after, skipReruns: skip))
        } label: {
            Label("Save rule", systemImage: "calendar.badge.checkmark")
        }.buttonStyle(ChipButtonStyle(selected: true))
            .disabled(kind == .keyword && keyword.isEmpty)
    }

    @ViewBuilder private func padding(_ label: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        Text(label).font(Theme.Typography.cardTitle)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(LiveRecordingRule.padding, id: \.self) { minutes in
                    Button { value.wrappedValue = minutes } label: { Text("\(minutes) min") }
                        .buttonStyle(ChipButtonStyle(selected: value.wrappedValue == minutes))
                        .accessibilityAddTraits(value.wrappedValue == minutes ? .isSelected : [])
                }
            }.padding(.vertical, Theme.Space.xs)
        }
    }
}

#if os(macOS)
private struct LiveRecordingPicture: NSViewRepresentable {
    let player: AVPlayer
    final class Picture: NSView {
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
    }
    func makeNSView(context: Context) -> Picture {
        let view = Picture(frame: .zero)
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: Picture, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}
#else
private struct LiveRecordingPicture: UIViewRepresentable {
    let player: AVPlayer
    final class Picture: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Picture { Picture(frame: .zero) }
    func updateUIView(_ view: Picture, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}
#endif

#if !os(tvOS)
private struct LiveRecordingDocument: FileDocument {
    static var type: UTType { .mpeg2TransportStream }
    static var readableContentTypes: [UTType] { [type] }
    let url: URL
    let clip: LiveRecordingVault.Clip
    private let permitted = OSAllocatedUnfairLock(initialState: true)
    init(url: URL, clip: LiveRecordingVault.Clip) { self.url = url; self.clip = clip }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func revoke() { permitted.withLock { $0 = false } }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard permitted.withLock({ $0 }), clip.retained(Date()),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.size] as? Int == clip.bytes, attributes[.referenceCount] as? Int == 1 else {
            throw CocoaError(.userCancelled)
        }
        return try FileWrapper(url: url, options: [])
    }
}
#endif
#endif

import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

/// Keep the exact admitted board, profile and installation from the tap. Never
/// recover a missing mapping by station name, channel number or provider-free ID.
@MainActor struct LiveGuideSettingsRequest: Identifiable {
    let id = UUID()
    let access: LiveStationAccess
    let viewer: RecommendationFeedback.Viewer
    let scope: LiveTVPreferences.GuideScope
    let catalogue: UUID
    let revision: UUID
    let hidden: Set<String>
    let disabled: Set<String>
    let excluded: Set<String>
    let entries: [LiveAlternativeDirectory.Entry]
    let admitted: [String: LiveGuideChannel]
    let groups: [LiveStationBoard.Rail]
    let initial: LiveGuideEdits

    init?() {
        let access = LiveStationAccess()
        let live = LiveTVPreferences.shared
        guard access.allowsAlternatives, let board = access.catalogue, let viewer = RecommendationFeedback.shared.viewer,
              let layout = access.layoutScope(for: LiveGuideEdits.partition, viewerStamp: viewer.stamp) else { return nil }
        let scope = LiveTVPreferences.GuideScope(layout: layout, stamp: viewer.stamp)
        self.access = access
        self.viewer = viewer
        self.scope = scope
        catalogue = board.id
        revision = live.guideRevision
        let hidden = CatalogPrefsStore.hidden(), disabled = ProfileStore.activeDisabledAddons()
        self.hidden = hidden
        self.disabled = disabled
        let core = CoreBridge.shared
        let excluded = LiveGuideChannel.disabledSchedules(in: core.liveBoardRows)
            .union(live.declinedSchedules(registry: core.nativeRegistryBinding?.generation))
        self.excluded = excluded
        let directory = board.alternatives.directory(for: board.visible, hidden: hidden, disabled: disabled)
        entries = directory.entries.filter { !excluded.contains($0.id) }
        let admitted = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.channel) })
        self.admitted = admitted
        groups = board.visible.rows.filter { row in
            (directory.groups.contains(row.id) || row.id.hasPrefix("custom.")) &&
                row.items.contains { admitted[$0.id] == $0.channel }
        }
        guard let saved = live.guide(for: scope, current: {
            access.allowsAlternatives && RecommendationFeedback.shared.viewer == viewer && access.catalogue?.id == board.id
        }) else { return nil }
        initial = saved
        guard current else { return nil }
    }

    var current: Bool {
        let core = CoreBridge.shared
        return access.allowsAlternatives && RecommendationFeedback.shared.viewer == viewer &&
            LiveTVPreferences.shared.guideRevision == revision && access.catalogue?.id == catalogue &&
            hidden == CatalogPrefsStore.hidden() && disabled == ProfileStore.activeDisabledAddons() &&
            LiveTVPreferences.shared.declinedSchedules(registry: core.nativeRegistryBinding?.generation).isSubset(of: excluded)
    }

    var openingMembers: Set<String>? {
        guard let id = initial.openingGroup, let group = groups.first(where: { $0.id == id }) else { return nil }
        return Set(group.items.map(\.id))
    }

    func projection(_ edits: LiveGuideEdits) -> LiveGuideProjection {
        .init(edits: edits, admitted: admitted, disabled: excluded)
    }
}

struct LiveGuideSettingsButton: View {
    var model: LiveGuideModel?
    var approval: LivePINRequest?
    var begin: () -> Void = {}
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @State private var editing: LiveGuideSettingsRequest?
    @State private var failed = false
    @FocusState private var focused: Bool

    var body: some View {
        if !hidden, feedback.viewer != nil, LiveStationAccess().allowsAlternatives,
           approval?.permits(.settings) ?? !LiveStationPrivacy.settingsLocked {
            Button {
                guard approval?.permits(.settings) ?? !LiveStationPrivacy.settingsLocked else { return }
                begin()
                guard let request = LiveGuideSettingsRequest() else { failed = true; return }
                editing = request
            } label: {
                Label("Guide settings", systemImage: "calendar.badge.clock")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .focused($focused)
            .sheet(item: $editing, onDismiss: { focused = true }) { request in
                LiveGuideSettings(request: request, model: model, approval: approval)
            }
            .alert("Couldn’t open guide settings. Open Live TV and try again.", isPresented: $failed) {
                Button("Done", role: .cancel) {}
            }
        }
    }
}

private struct LiveGuideSettings: View {
    let request: LiveGuideSettingsRequest
    let model: LiveGuideModel?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var draft: LiveGuideEdits
    @State private var page: Page = .main
    @State private var station: LiveGuideChannel?
    @State private var query = ""
    @State private var problem: LocalizedStringKey?
    @State private var resetAll = false
    @State private var presented = false
    @State private var operation: UUID?
    @State private var loading: Task<Void, Never>?
    @State private var picking = false
    @State private var xmlText = ""
    @FocusState private var focus: Focus?
    private enum Page: Hashable { case main, groups, languages, stations, station, listings, artwork, importText }
    private enum Focus: Hashable { case back, search, item(String) }

    let approval: LivePINRequest?

    init(request: LiveGuideSettingsRequest, model: LiveGuideModel?, approval: LivePINRequest?) {
        self.approval = approval
        self.request = request
        self.model = model
        _draft = State(initialValue: request.initial)
    }

    private var allowed: Bool {
        !hidden && request.current && model?.current() != false &&
            (approval?.permits(.settings) ?? !LiveStationPrivacy.settingsLocked)
    }
    private var current: Bool { presented && allowed && phase == .active }
    private var projection: LiveGuideProjection { request.projection(draft) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if allowed {
                HStack(spacing: Theme.Space.sm) {
                    Button(action: back) {
                        if page == .main { Text("Cancel") } else { Label("Back", systemImage: "chevron.backward") }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false)).focused($focus, equals: .back)
                    Spacer()
                    if operation != nil {
                        ProgressView().accessibilityLabel(Text("Reading guide"))
                        Button("Stop", action: cancelRead)
                    } else {
                        Button("Save", action: save).buttonStyle(ChipButtonStyle(selected: true))
                            .disabled(draft == request.initial || page == .importText)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                        pageContent
                    }
                    .padding(Theme.Space.sm)
                }
                .id(page)
                .disabled(operation != nil)
            } else {
                Text("The guide is unavailable for this profile.")
                Button("Done") { dismiss() }
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 640, minHeight: 460, idealHeight: 640)
        #endif
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.Palette.textPrimary)
        .onAppear { presented = true; focus = .back }
        .onDisappear { presented = false; cancelRead() }
        .onValueChange(of: allowed) { valid in if !valid { retire() } }
        .onValueChange(of: phase) { value in if value == .background { retire() } }
        #if os(tvOS) || os(macOS)
        .onExitCommand(perform: back)
        #endif
        #if !os(tvOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.xml, UTType(filenameExtension: "xmltv") ?? .data]) { result in
            guard current else { return }
            if case .success(let url) = result { read { try LiveXMLGuide.read(url) } }
            else { problem = "Couldn’t open this file. Choose a local XMLTV file." }
        }
        #endif
        .alert(Text(problem ?? "Guide settings"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("Done", role: .cancel) {}
        }
        .confirmationDialog("Reset all guide settings?", isPresented: $resetAll, titleVisibility: .visible) {
            Button("Reset guide", role: .destructive) { draft = .init() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saving removes the imported guide, links, artwork choices, shifts and filters for this viewer.")
        }
    }

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .main: main
        case .groups: groups
        case .languages: languages
        case .stations, .listings, .artwork: choices
        case .station:
            if let station, request.admitted[station.key] == station { adjustments(station) }
        case .importText:
            #if os(tvOS)
            heading("Add XMLTV")
            note("Use your remote keyboard to enter a UTF-8 XMLTV document up to 64 KB. Include channel names, titles and start and stop times with UTC offsets.")
            TextField("XMLTV text", text: Binding(get: { xmlText }, set: {
                if $0.utf8.count <= 65_536 { xmlText = $0 }
                else { xmlText = ""; problem = "This guide is too large. Choose a smaller guide." }
            }))
            .focused($focus, equals: .search)
            .onSubmit { focus = .item("read") }
            choice("read", String(localized: "Read guide")) {
                let data = Data(xmlText.utf8)
                xmlText = ""
                read { try LiveXMLGuide.parse(data) }
            }.disabled(xmlText.isEmpty)
            #endif
        }
    }

    @ViewBuilder private var main: some View {
        heading("Guide settings")
        note("Changes stay on this device for this viewer. Listings and time shifts affect the guide only. Replay and reminders use original provider times.")
        if request.entries.isEmpty {
            note("Open Live TV to load visible channels with guide support.")
        } else {
            choice("stations", String(localized: "Correct a channel"), String(localized: "Listing, source and channel times, artwork")) {
                go(.stations)
            }
        }
        let group = request.groups.first { $0.id == draft.openingGroup }
        choice("groups", String(localized: "Opening group"), group?.title ?? String(localized: "All channels")) { go(.groups) }
        choice("populated", String(localized: "Only channels with listings"),
               draft.populatedOnly ? String(localized: "On") : String(localized: "Off"), selected: draft.populatedOnly) {
            draft.populatedOnly.toggle()
        }
        note("This filter uses schedules already loaded. Show all channels in the guide to load more.")
        heading("Additional guide")
        note("Choose another visible channel’s listings in Correct a channel, or import XMLTV and link its listings yourself. Imported artwork is ignored.")
        if let guide = draft.supplement {
            Text("Imported listings: \(String(guide.channels.count))").font(Theme.Typography.body)
            let language = draft.language.isEmpty ? String(localized: "Publisher order") : languageName(draft.language)
            choice("languages", String(localized: "Preferred guide language"), language) { go(.languages) }
            choice("remove", String(localized: "Remove imported guide")) {
                draft.replaceSupplement(nil)
            }
            note("Replacing or removing this guide also clears its channel links and source shift when you save.")
        }
        #if os(tvOS)
        choice("import", String(localized: "Add XMLTV")) { go(.importText) }
        #else
        choice("import", String(localized: "Choose XMLTV file")) { picking = true }
        note("Choose a local UTF-8 XMLTV file up to 2 MB with channel names, titles and start and stop times including UTC offsets. Up to 512 channels and 4,096 programmes. Saved text must fit in 750 KB.")
        #endif
        choice("reset", String(localized: "Reset guide")) { resetAll = true }
    }

    @ViewBuilder private var groups: some View {
        heading("Opening group")
        note("The guide remembers this group. Only channels still visible to this viewer appear.")
        choice("all", String(localized: "All channels"), selected: draft.openingGroup == nil) {
            draft.openingGroup = nil
            go(.main, returning: "groups")
        }
        ForEach(Array(request.groups.enumerated()), id: \.element.id) { index, group in
            choice(group.id, "\(index + 1) · \(group.title)", selected: draft.openingGroup == group.id) {
                draft.openingGroup = group.id
                go(.main, returning: "groups")
            }
        }
    }

    private func languageName(_ code: String) -> String {
        locale.localizedString(forIdentifier: code) ?? code
    }

    @ViewBuilder private var languages: some View {
        heading("Preferred guide language")
        note("When a translation is missing, the guide tries another variant of the same language, then the first available text.")
        choice("default", String(localized: "Publisher order"), selected: draft.language.isEmpty) {
            draft.language = ""
            go(.main, returning: "languages")
        }
        ForEach(draft.supplement?.languages ?? [], id: \.self) { language in
            choice(language, languageName(language), language, selected: draft.language == language) {
                draft.language = language
                go(.main, returning: "languages")
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if page == .stations { heading("Correct a channel") }
        else if page == .listings { heading("Programme listing") }
        else { heading("Channel artwork") }
        HStack {
            TextField("Find a channel or listing", text: $query)
                .focused($focus, equals: .search).submitLabel(.search).onSubmit { focus = nil }
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel(Text("Clear search"))
            }
        }
        if page != .stations, let station {
            let key = page == .listings ? draft.listings[station.key] : draft.artwork[station.key]
            choice("original", String(localized: "Use channel default"), selected: key == nil) { select(nil) }
            if page == .listings, let guide = draft.supplement {
                heading("Imported listings")
                ForEach(Array(guide.channels.enumerated()), id: \.element.id) { index, listing in
                    if matches(listing.name) {
                        choice(listing.id, "\(index + 1) · \(listing.name)", selected: listing.id == key) { select(listing.id) }
                    }
                }
            }
            heading("Visible channels")
        }
        let entries = request.entries.filter { item in
            (page == .stations || station?.key != item.id) &&
            (page != .artwork || LiveGuideProjection.admitsLogo(item.channel.logo)) &&
            (matches(item.channel.guideName) || matches(item.detail))
        }
        if entries.isEmpty { note("No matching channels.") }
        ForEach(entries) { item in
            let chosen = station.flatMap { page == .listings ? draft.listings[$0.key] : draft.artwork[$0.key] }
            choice(item.id, item.channel.guideName, item.detail, selected: page != .stations && chosen == item.id) {
                if page == .stations { station = item.channel; go(.station) }
                else { select(item.id) }
            }
        }
    }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.localizedStandardContains(query)
    }

    private func select(_ id: String?) {
        guard let station, current else { return }
        if page == .listings { draft.listings[station.key] = id }
        else if page == .artwork { draft.artwork[station.key] = id }
        go(.station, returning: page == .listings ? "listing" : "art")
    }

    @ViewBuilder private func adjustments(_ channel: LiveGuideChannel) -> some View {
        Text(verbatim: channel.guideName).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
        choice("listing", String(localized: "Programme listing"), label(draft.listings[channel.key])) { go(.listings) }
        choice("art", String(localized: "Channel artwork"), label(draft.artwork[channel.key])) { go(.artwork) }
        if let source = projection.source(for: channel) {
            let total = projection.minutes(for: channel)
            let sample = sampleStart(for: channel)
            let from = sample ?? Date()
            heading("Time preview")
            if sample == nil { note("Example using the current time. Open this channel in the guide to preview a loaded programme.") }
            Text(verbatim: "\(time(from)) → \(time(from.addingTimeInterval(TimeInterval(total) * 60))) · \(shift(total))")
                .font(Theme.Typography.body.monospacedDigit())
            note("Source and channel minutes add together. Each can move up to 12 hours earlier or later.")
            minuteControls("Source shift", value: draft.sourceMinutes[source] ?? 0) { amount in
                draft.sourceMinutes[source] = amount == 0 ? nil : amount
            }
            note("Source shift changes every channel using the selected listing source.")
            minuteControls("Channel shift", value: draft.stationMinutes[channel.key] ?? 0) { amount in
                draft.stationMinutes[channel.key] = amount == 0 ? nil : amount
            }
        } else {
            note("The linked listing is unavailable. Choose another listing or use the channel default.")
        }
        choice("reset-station", String(localized: "Reset channel corrections")) { draft.reset(channel) }
        note("Reset channel corrections keeps the shared source shift.")
    }

    private func sampleStart(for channel: LiveGuideChannel) -> Date? {
        let rows: [Date]
        if let provider = projection.provider(for: channel), case .loaded(let values) = model?.schedules[provider] {
            rows = values.filter(\.validRange).map(\.start)
        } else if let id = draft.listings[channel.key], let guide = draft.supplement,
                  let entry = guide.channels.first(where: { $0.id == id }) {
            rows = entry.rows.map(\.start)
        } else { return nil }
        let now = Date()
        return rows.last(where: { $0 <= now }) ?? rows.first
    }

    private func label(_ key: String?) -> String {
        guard let key else { return String(localized: "Use channel default") }
        if let item = request.entries.first(where: { $0.id == key }) { return item.channel.guideName + " · " + item.detail }
        if let guide = draft.supplement, let index = guide.channels.firstIndex(where: { $0.id == key }) {
            return "\(index + 1) · \(guide.channels[index].name)"
        }
        return String(localized: "Unavailable")
    }

    private func time(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened) + " " + (TimeZone.current.abbreviation(for: date) ?? "")
    }

    private func shift(_ minutes: Int) -> String {
        let value = (minutes > 0 ? "+" : "") + String(minutes)
        return String(localized: "\(value) min")
    }

    @ViewBuilder private func minuteControls(_ title: LocalizedStringKey, value: Int, change: @escaping (Int) -> Void) -> some View {
        HStack {
            Text(title).font(Theme.Typography.cardTitle)
            Spacer()
            Text(verbatim: shift(value)).font(Theme.Typography.body.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                ForEach([-60, -15, -1, 1, 15, 60], id: \.self) { step in
                    Button { change(value + step) } label: {
                        Text(verbatim: (step > 0 ? "+" : "") + String(step)).monospacedDigit()
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .disabled(!LiveGuideEdits.range.contains(value + step))
                    .accessibilityLabel(Text(title) + Text(verbatim: ", " + shift(step)))
                    .accessibilityValue(Text(verbatim: shift(value)))
                }
                Button("Reset") { change(0) }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .accessibilityLabel(Text("Reset") + Text(verbatim: " ") + Text(title))
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
    }

    private func note(_ message: LocalizedStringKey) -> some View {
        Text(message).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func choice(_ id: String, _ name: String, _ detail: String? = nil, selected: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.sm) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name).font(Theme.Typography.body).lineLimit(3)
                    if let detail {
                        Text(verbatim: detail).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(3)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .focused($focus, equals: .item(id))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func go(_ next: Page, returning id: String? = nil) {
        query = ""
        xmlText = ""
        page = next
        focus = id.map(Focus.item) ?? .back
    }

    private func back() {
        if operation != nil { cancelRead(); return }
        if focus == .search { focus = .back; return }
        switch page {
        case .main: dismiss()
        case .station: go(.stations, returning: station?.key)
        case .listings: go(.station, returning: "listing")
        case .artwork: go(.station, returning: "art")
        case .groups: go(.main, returning: "groups")
        case .languages: go(.main, returning: "languages")
        case .stations: go(.main, returning: "stations")
        case .importText: go(.main, returning: "import")
        }
    }

    private func retire() {
        presented = false
        cancelRead()
        draft = .init()
        station = nil
        query = ""
        xmlText = ""
        dismiss()
    }

    private func cancelRead() {
        operation = nil
        loading?.cancel()
        loading = nil
    }

    private func read(_ load: @escaping @Sendable () throws -> LiveXMLGuide) {
        guard current, operation == nil else { return }
        let id = UUID()
        operation = id
        loading = Task {
            let task = Task.detached(priority: .userInitiated) { try load() }
            let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            guard operation == id, !Task.isCancelled else { return }
            operation = nil
            loading = nil
            guard current else { return }
            switch result {
            case .success(let guide):
                draft.replaceSupplement(guide)
                go(.main, returning: "stations")
            case .failure(LiveXMLGuide.ImportError.size):
                problem = "This guide is too large. Choose a smaller guide."
            case .failure:
                problem = "Couldn’t read XMLTV. Check channel names, titles and time offsets. The previous guide is unchanged."
            }
        }
    }

    private func save() {
        guard current, operation == nil, page != .importText,
              live.saveGuide(draft, replacing: request.initial, scope: request.scope, current: { current }) else {
            problem = "Couldn’t save guide settings. Reopen the guide or try a smaller file."
            return
        }
        dismiss()
    }
}

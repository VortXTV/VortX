import SwiftUI

extension ContentAdvisory.Subject {
    init?(playback: PlaybackMeta) {
        self.init(type: playback.type, id: playback.libraryId, videoID: playback.videoId,
                  season: playback.season, episode: playback.episode)
    }
}

private extension ContentAdvisory.Category {
    var label: String {
        switch self {
        case .violence: String(localized: "Violence")
        case .sex: String(localized: "Sex and nudity")
        case .language: String(localized: "Language")
        case .substances: String(localized: "Substances")
        case .frightening: String(localized: "Frightening scenes")
        }
    }
}

private extension ContentAdvisory.Severity {
    var label: String {
        switch self {
        case .mild: String(localized: "Mild")
        case .moderate: String(localized: "Moderate")
        case .severe: String(localized: "Severe")
        }
    }
}

private extension ContentAdvisory.Duration {
    var label: String {
        switch self {
        case .detailOnly: String(localized: "Detail only")
        case .five: String(localized: "5 seconds")
        case .ten: String(localized: "10 seconds")
        case .fifteen: String(localized: "15 seconds")
        }
    }
}

private extension ContentAdvisory.Source {
    var label: String {
        switch self {
        case .personal: String(localized: "Personal guide")
        case .metadata: String(localized: "Selected metadata")
        }
    }
}

private extension ContentAdvisory.Report {
    var summary: String {
        var parts = [String]()
        for source in [ContentAdvisory.Source.personal, .metadata] {
            let items = rows.filter { $0.source == source }.map { $0.category.label + " · " + $0.severity.label }
            if !items.isEmpty { parts.append(source.label + " — " + items.joined(separator: ", ")) }
        }
        if hidden { parts.append(String(localized: "Spoilers hidden")) }
        if parts.isEmpty { return String(localized: "Advisories unavailable for the selected categories.") }
        return parts.joined(separator: "\n")
    }
}

/// Reconcile only an acknowledged roster for the same signed-in device owner.
/// Explicit tombstones can also arrive independently of a roster replacement.
@MainActor enum ContentAdvisoryMemory {
    private static var lastRoster: (account: UUID, live: Set<UUID>)?

    private static var account: UUID? {
        let sync = VortXSyncManager.shared
        guard case .account(let id) = CredentialScopeRegistry.shared.ownerMark().scope,
              sync.isSignedIn, !sync.accountSignInAgainRequired, sync.account?.id == id.uuidString.lowercased(),
              UserDefaults.standard.string(forKey: DevicePlaybackMemory.ownerKey) == id.uuidString.lowercased() else { return nil }
        return id
    }

    static func reconcile(retaining live: Set<UUID>, target: PlaybackMutationTarget) {
        guard let account, case .native(let binding?) = target, case .account(account) = binding.credential.scope,
              target.stillOwnsCurrentContext(core: .shared),
              lastRoster?.account != account || lastRoster?.live != live else { return }
        let storage = ContentAdvisory.Storage(account: account)
        let stale = storage.omitted(in: UserDefaults.standard.dictionaryRepresentation().keys, retaining: live,
                                    owner: UserProfile.ownerID, active: binding.profileID)
        lastRoster = (account, live)
        remove(stale)
    }

    static func removeDeleted(_ deleted: Set<String>) {
        guard !deleted.isEmpty, let account else { return }
        let stale = ContentAdvisory.Storage(account: account).tombstoned(deleted, owner: UserProfile.ownerID)
        remove(stale.filter { UserDefaults.standard.object(forKey: $0) != nil })
    }

    private static func remove(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        VortXSyncManager.suppressHousekeeping {
            for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        }
    }
}

/// Keep the original native viewer through a sheet, a save and a player presentation.
/// The device owner and the acknowledged parental record must both still match.
@MainActor private struct AdvisoryViewer: Equatable {
    let grant: RecommendationFeedback.Viewer
    var target: PlaybackMutationTarget { grant.target }
    let epoch: UInt64
    let key: String

    static var current: Self? {
        let profiles = ProfileStore.shared
        let sync = VortXSyncManager.shared
        let core = CoreBridge.shared
        let target = core.captureNativePlaybackTarget()
        guard case .native(let binding?) = target, case .account(let account) = binding.credential.scope,
              let grant = RecommendationFeedback.shared.viewer, grant.target == target,
              sync.accountRestoreState == .ready, !sync.accountSignInAgainRequired,
              profiles.nativeProfileError == nil, profiles.pickerPresentation().pinChallenge == nil,
              core.isUnrestrictedActiveAdult(target),
              let profile = PlayerAutomaticCaptionChoice.preferenceProfile(target, core: core) else { return nil }
        return Self(grant: grant, epoch: ContinueWatchingPreferences.selectionEpoch,
                    key: ContentAdvisory.Storage(account: account).key(profile))
    }

    func read() -> ContentAdvisory? {
        guard self == Self.current else { return nil }
        guard let saved = UserDefaults.standard.object(forKey: key) else { return ContentAdvisory() }
        return (saved as? Data).flatMap(ContentAdvisory.read)
    }

    func save(_ value: ContentAdvisory, replacing previous: ContentAdvisory?) -> Bool {
        guard self == Self.current, read() == previous, let data = try? value.encoded() else { return false }
        VortXSyncManager.suppressHousekeeping { UserDefaults.standard.set(data, forKey: self.key) }
        return self == Self.current && UserDefaults.standard.data(forKey: key) == data
    }
}

struct ContentAdvisoryButton: View {
    let subject: ContentAdvisory.Subject?
    let onInteraction: () -> Void
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @FocusState private var focused: Bool
    @State private var session: Session?
    @State private var unavailable = false
    @Environment(\.scenePhase) private var phase

    private struct Session: Identifiable {
        let id = UUID()
        let viewer: AdvisoryViewer
        let subject: ContentAdvisory.Subject
    }

    var body: some View {
        if let subject, let viewer = AdvisoryViewer.current {
            Button {
                guard phase == .active, !CoreBridge.shared.playerActive, viewer == AdvisoryViewer.current else { return }
                onInteraction()
                guard subject.matches(CoreBridge.shared.metaDetails?.meta) else { unavailable = true; return }
                session = Session(viewer: viewer, subject: subject)
            } label: {
                Label("Content advisories", systemImage: "text.bubble")
            }
            .buttonStyle(ChipButtonStyle())
            .focused($focused)
            .accessibilityHint("Review content categories or edit your guide on this device.")
            .alert("Content advisories unavailable.", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            }
            .sheet(item: $session, onDismiss: { focused = true }) { item in
                ContentAdvisoryPanel(subject: item.subject, viewer: item.viewer) {
                    session?.id == item.id && item.subject == self.subject
                }
                .vortxDialogSurface()
            }
            .onValueChange(of: subject) { _ in session = nil }
            .onValueChange(of: viewer) { _ in session = nil }
            .onValueChange(of: phase) { if $0 != .active { session = nil } }
        }
    }
}

private struct ContentAdvisoryPanel: View {
    typealias Category = ContentAdvisory.Category
    let subject: ContentAdvisory.Subject
    let viewer: AdvisoryViewer
    let presented: () -> Bool
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @VisibleCore private var core
    @State private var guide: ContentAdvisory?
    @State private var revealed = false
    @State private var editing = false
    @State private var failed = false
    @State private var reset = false
    @State private var chooseTime = false
    @State private var choosing: Category?

    private var current: Bool {
        phase == .active && presented() && !core.playerActive && viewer == AdvisoryViewer.current
            && subject.matches(core.metaDetails?.meta)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text("Content advisories").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    if current, let guide {
                        controls(guide)
                    } else {
                        Text("Content advisories unavailable.")
                    }
                    if failed {
                        Text("Couldn’t save your changes. Check the active profile or clear older entries.")
                            .foregroundStyle(Theme.Palette.textPrimary)
                    }
                    if current {
                        Button("Reset local advisories") { reset = true }
                            .buttonStyle(ChipButtonStyle())
                            .confirmationDialog("Remove this profile’s personal guide and advisory settings from this device?",
                                                isPresented: $reset, titleVisibility: .visible) {
                                Button("Reset local advisories", role: .destructive) { save(ContentAdvisory()) }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.sm)
                .padding(.horizontal, Theme.Space.md)
            }
        }
        .padding(Theme.Space.md)
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 580, minHeight: 400, idealHeight: 600)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        .onAppear { if current { guide = viewer.read() } }
        .onValueChange(of: current) { valid in if !valid { guide = nil; dismiss() } }
    }

    @ViewBuilder private func controls(_ guide: ContentAdvisory) -> some View {
        Toggle("Enable content advisories", isOn: setting(\.enabled))
            .toggleStyle(.switch)
        Text("Only for this profile on this device. Advisories may be incomplete and are separate from age ratings.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        if guide.enabled {
            Text(subject.isEpisode ? String(localized: "This episode") : String(localized: "This title"))
                .font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            if !subject.isEpisode, core.metaDetails?.meta?.type == "series" {
                Text("Series advisories stay on this page. Open an episode to review its own guide.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if let report = guide.report(subject, metadata: core.metaDetails?.advisoryMetadata, reveal: revealed) {
                Text(report.summary).fixedSize(horizontal: false, vertical: true)
                if !report.hidden, !report.rows.isEmpty, !report.unavailable.isEmpty {
                    Text(String(localized: "Unavailable") + " · " + report.unavailable.map(\.label).joined(separator: ", "))
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                if revealed || report.hidden {
                    Button(revealed ? String(localized: "Hide spoilers") : String(localized: "Reveal spoilers")) {
                        revealed.toggle()
                        editing = false
                    }
                    .buttonStyle(ChipButtonStyle())
                }
            } else {
                Text("Choose at least one category to see advisories.")
            }
            editor(guide)
            Text("Categories and playback").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            ForEach(Category.allCases, id: \.self) { category in
                Toggle(category.label, isOn: Binding(get: { guide.categories.contains(category) }, set: { value in
                    var next = guide
                    if value { next.categories.insert(category) } else { next.categories.remove(category) }
                    save(next)
                }))
                .toggleStyle(.switch)
            }
            Button {
                chooseTime = true
            } label: {
                Label(String(localized: "At playback start") + " · " + guide.duration.label, systemImage: "timer")
            }
            .buttonStyle(ChipButtonStyle())
            .confirmationDialog("Time on screen", isPresented: $chooseTime, titleVisibility: .visible) {
                ForEach(ContentAdvisory.Duration.allCases, id: \.self) { time in
                    Button(time.label) { var next = guide; next.duration = time; save(next) }
                }
                Button("Cancel", role: .cancel) {}
            }
            if guide.duration != .detailOnly {
                Toggle("Reveal spoilers at playback start", isOn: setting(\.revealAtStart))
                    .toggleStyle(.switch)
            }
        }
    }

    @ViewBuilder private func editor(_ guide: ContentAdvisory) -> some View {
        Button(editing ? String(localized: "Close personal guide") : String(localized: "Edit and reveal personal guide")) {
            editing.toggle()
        }
        .buttonStyle(ChipButtonStyle())
        if editing {
            Text("Your choices replace matching metadata for this item only. Mark a spoiler to hide it until revealed.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            ForEach(Category.allCases, id: \.self) { category in
                let entry = guide.personal(category, on: subject)
                Button {
                    choosing = category
                } label: {
                    HStack {
                        Text(category.label)
                        Spacer()
                        Text(entry?.severity.label ?? String(localized: "Not set"))
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .padding(Theme.Space.sm)
                }
                .vortxCardButton()
                .confirmationDialog(category.label, isPresented: Binding(
                    get: { choosing == category },
                    set: { if !$0 && choosing == category { choosing = nil } }
                ), titleVisibility: .visible) {
                    ForEach(ContentAdvisory.Severity.allCases, id: \.self) { severity in
                        Button(severity.label) { set(category, severity: severity, spoiler: entry?.spoiler ?? false) }
                    }
                    if entry != nil {
                        Button("Remove my entry", role: .destructive) { set(category, severity: nil, spoiler: false) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
                if let entry {
                    Toggle("Spoiler", isOn: Binding(get: { entry.spoiler }, set: { value in
                        set(category, severity: entry.severity, spoiler: value)
                    }))
                    .toggleStyle(.switch)
                    .accessibilityLabel(category.label + " · " + String(localized: "Spoiler"))
                }
            }
        }
    }

    private func setting(_ key: WritableKeyPath<ContentAdvisory, Bool>) -> Binding<Bool> {
        Binding(get: { guide?[keyPath: key] ?? false }, set: { value in
            guard var next = guide else { return }
            next[keyPath: key] = value
            save(next)
        })
    }

    private func set(_ category: Category, severity: ContentAdvisory.Severity?, spoiler: Bool) {
        guard var next = guide else { return }
        next.set(severity.map { .init(severity: $0, spoiler: spoiler) }, for: category, on: subject)
        save(next)
    }

    private func save(_ next: ContentAdvisory) {
        guard current else { dismiss(); return }
        guard viewer.save(next, replacing: guide) else { guide = viewer.read(); failed = true; return }
        if !next.enabled { revealed = false; editing = false }
        guide = next
        failed = false
    }
}

@MainActor struct ContentAdvisoryPresentation {
    struct Notice: Identifiable {
        let id = UUID()
        fileprivate let viewer: AdvisoryViewer
        let subjectKey: String
        let summary: String
        let deadline: ContinuousClock.Instant

        @MainActor var current: Bool { deadline > .now && viewer == AdvisoryViewer.current }
    }

    private var starts = ContentAdvisory.Starts()
    private(set) var notice: Notice?

    mutating func start(_ meta: PlaybackMeta?, target: PlaybackMutationTarget) {
        guard let meta, let subject = ContentAdvisory.Subject(playback: meta) else { notice = nil; return }
        if notice?.subjectKey != subject.key { notice = nil }
        guard starts.accept(subject) else { return }
        guard let viewer = AdvisoryViewer.current, target == viewer.target,
              let guide = viewer.read(), guide.enabled, guide.duration != .detailOnly,
              let report = guide.report(subject, metadata: CoreBridge.shared.metaDetails?.advisoryMetadata,
                                        reveal: guide.revealAtStart) else { return }
        notice = Notice(viewer: viewer, subjectKey: subject.key, summary: report.summary,
                        deadline: .now.advanced(by: .seconds(guide.duration.rawValue)))
    }

    mutating func dismiss(_ id: UUID) {
        if notice?.id == id { notice = nil }
    }
}

struct ContentAdvisoryBanner: View {
    let notice: ContentAdvisoryPresentation.Notice
    let close: () -> Void
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if phase == .active, notice.current {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Content advisories").font(.headline)
                    ViewThatFits(in: .vertical) {
                        Text(notice.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Text("Open details to review the full advisory list.").font(.caption)
                            .accessibilityLabel(notice.summary)
                    }
                    #if os(tvOS)
                    Text("Back to dismiss").font(.caption)
                    #endif
                }
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
                #if !os(tvOS)
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss content advisories")
                #endif
            }
            .foregroundStyle(.white)
            .padding(Theme.Space.sm)
            .background(Color.black.opacity(0.92), in: RoundedRectangle(cornerRadius: Theme.Radius.card))
            .frame(maxWidth: 900, alignment: .leading)
            .padding(.horizontal, Theme.Space.md)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            #if os(tvOS)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #else
            .accessibilityAction(.escape) { close() }
            #endif
            .task(id: notice.id) {
                try? await Task.sleep(until: notice.deadline, clock: .continuous)
                if !Task.isCancelled { close() }
            }
            .onDisappear(perform: close)
        }
    }
}

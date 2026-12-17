import Foundation
import SwiftUI

/// Browse-your-debrid-cloud: lists what is ALREADY sitting in the user's configured debrid accounts
/// (finished torrents / stored files on Real-Debrid, AllDebrid, Premiumize, TorBox) and plays a chosen
/// item straight through the normal player, with no add-on and no re-download.
///
/// Self-contained by design: it reads the existing `DebridKeys` for configured providers, lists + resolves
/// through `DebridCoordinator`, and hands the resolved direct URL to each platform's established player
/// presentation. The only thing it needs from the app shell is the environment object that shell already
/// injects app-wide. Search reaches it with a plain
/// `NavigationLink { DebridLibraryView() }`, with no duplicate provider or credential plumbing.
///
/// An interrupted page leaves the provider's last confirmed files available. The same browser
/// serves iOS, macOS and tvOS while each keeps its own player presentation.
struct DebridLibraryView: View {
    private typealias Anchor = DebridLibraryItem.Page.Anchor
    #if os(tvOS)
    @EnvironmentObject private var presenter: PlayerPresenter
    @FocusState private var focused: Anchor?
    @State private var pendingFocus: (section: DebridLibrarySection, trigger: Anchor, anchor: Anchor)?
    #else
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var core: CoreBridge
    #endif
    @ObservedObject private var debrid = DebridKeys.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @StateObject private var model = DebridLibraryModel()
    @State private var playTask: Task<Void, Never>?
    #if !os(tvOS)
    @State private var launch: iOSPlayerLaunch?
    #endif

    var body: some View {
        #if os(tvOS)
        ScrollViewReader { proxy in
            library
                .task(id: pendingFocus?.section.version) {
                    guard let target = pendingFocus else { return }
                    defer {
                        if pendingFocus?.section.version == target.section.version { pendingFocus = nil }
                    }
                    guard !Task.isCancelled, model.isVisible(target.section),
                          focused == nil || focused == target.trigger else { return }
                    proxy.scrollTo(target.anchor, anchor: .center)
                    await Task.yield()
                    guard !Task.isCancelled, model.isVisible(target.section),
                          pendingFocus?.section.version == target.section.version,
                          focused == nil || focused == target.trigger else { return }
                    focused = target.anchor
                }
                .onDisappear { pendingFocus = nil }
        }
        #else
        library
        #endif
    }

    private var library: some View {
        let listing = DebridLibraryItem.Listing.capture()
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                header
                content(for: model.phase, listing: listing)
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task(id: listing) {
            guard listing.profile == profiles.activeID else { return }
            await model.loadIfNeeded(hasKey: debrid.hasAnyKey)
        }
        .onDisappear {
            model.cancelBrowsing()
            playTask?.cancel()
            playTask = nil
        }
        .refreshable { if model.resolvingID == nil { await model.reload(hasKey: debrid.hasAnyKey) } }
        #if !os(tvOS)
        .iOSPlayerCover($launch, account: account, core: core)
        #endif
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Debrid").eyebrowStyle(Theme.Palette.accent)
                    Text("Your cloud").screenTitleStyle()
                }
                Spacer()
                refreshButton
            }
            Text("Play what is already in your debrid account. Finished torrents and stored files stream instantly, straight from the cloud, no add-on needed.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    private var refreshButton: some View {
        // The shared circular chrome disc (CircleIconDisc on the disc glass primitive, with the standard
        // press/hover feedback) instead of a hand-rolled surface2 circle, so this matches the hero back /
        // overflow discs everywhere else.
        CircleIconButton(systemName: "arrow.clockwise", diameter: Theme.Control.circleChrome) {
            Task { await model.reload(hasKey: debrid.hasAnyKey) }
        }
        .disabled(model.phase == .loading || model.resolvingID != nil || !debrid.hasAnyKey)
        .opacity(model.phase == .loading ? 0.5 : 1)
        .accessibilityLabel("Refresh library")
        #if os(tvOS)
        .focused($focused, equals: .reload)
        .id(Anchor.reload)
        #endif
    }

    // MARK: State-driven body

    @ViewBuilder private func content(for phase: DebridLibraryModel.Phase, listing: DebridLibraryItem.Listing) -> some View {
        if !debrid.hasAnyKey {
            noKeyState
        } else {
            switch phase {
            case .idle, .loading:
                loadingState
            case .loaded:
                if model.loadedFor == listing && listing.isCurrent {
                    if model.sections.isEmpty { emptyState } else { sections }
                } else {
                    loadingState
                }
            }
        }
    }

    @ViewBuilder private var sections: some View {
        Group {
            if let error = model.resolveError {
                inlineNotice(error)
            }
            ForEach(model.sections) { section in
                providerSection(section)
            }
        }
    }

    @ViewBuilder private func providerSection(_ section: DebridLibrarySection) -> some View {
        let page = section.page
        let loading = model.browsing[page.service] != nil
        Section {
            if let current = page.path.last {
                browseButton(current.name, icon: "chevron.backward", section: section, step: .parent, anchor: .parent)
                    .accessibilityLabel("Back from \(current.name)")
            }
            ForEach(page.folders) { folder in
                browseButton(folder.name, icon: "folder", section: section, step: .enter(folder), anchor: .folder(folder.id))
            }
            ForEach(page.items) { item in
                row(item, in: section)
            }
            if let problem = page.problem {
                switch problem {
                case .interrupted: inlineNotice("Couldn't load this page. Your other files are still available.")
                case .incomplete: inlineNotice("Only part of this library could be shown.")
                case .signIn: inlineNotice("Check this provider's key in Settings to load more files.")
                }
                if let step = page.retry {
                    browseButton("Try again", icon: "arrow.clockwise", section: section, step: step, anchor: .footer(page.service))
                }
            } else if page.more {
                browseButton("Load more", icon: "chevron.down", section: section, step: .next, anchor: .footer(page.service))
            } else if page.items.isEmpty && page.folders.isEmpty {
                Text("No playable files here.").foregroundStyle(Theme.Palette.textSecondary)
            }
            if loading { ProgressView() }
        } header: {
            HStack(spacing: Theme.Space.sm) {
                Text(page.service.displayName).sectionTitleStyle()
                Text("\(page.items.count)")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
    }

    private func browseButton(_ title: String, icon: String, section: DebridLibrarySection,
                              step: DebridLibraryItem.Step, anchor: Anchor) -> some View {
        Button {
            model.browse(section, step) { next in
                #if os(tvOS)
                guard focused == anchor else { return }
                pendingFocus = (next, anchor, next.page.landing(from: section.page, after: step))
                #endif
            }
        } label: {
            Label(title, systemImage: icon)
                .lineLimit(2)
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .vortxSettingsCard()
        }
        #if os(tvOS)
        .vortxCardButton()
        .focused($focused, equals: anchor)
        .id(anchor)
        .disabled(model.resolvingID != nil)
        #else
        .buttonStyle(.plain)
        .disabled(model.browsing[section.page.service] != nil || model.resolvingID != nil)
        #endif
    }

    // MARK: Row

    private func row(_ item: DebridLibraryItem, in section: DebridLibrarySection) -> some View {
        Button { play(item, in: section) } label: {
            HStack(spacing: Theme.Space.md) {
                leadingGlyph(for: item)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let meta = metaLine(item) {
                        Text(meta)
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                }
                Spacer(minLength: Theme.Space.sm)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .vortxSettingsCard()
        }
        #if os(tvOS)
        .vortxCardButton()
        .focused($focused, equals: Anchor.file(item.id))
        .id(Anchor.file(item.id))
        .disabled(model.resolvingID != nil)
        #else
        .buttonStyle(.plain)
        .disabled(model.resolvingID != nil || model.browsing[item.service] != nil)
        #endif
        .opacity(model.resolvingID != nil && model.resolvingID != item.id ? 0.5 : 1)
    }

    @ViewBuilder private func leadingGlyph(for item: DebridLibraryItem) -> some View {
        ZStack {
            Circle().fill(Theme.Palette.accentSoft).frame(width: 40, height: 40)
            if model.resolvingID == item.id {
                ProgressView().tint(Theme.Palette.accent)
            } else {
                Image(systemName: "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.Palette.accent)
            }
        }
    }

    // MARK: Empty / loading / no-key / error surfaces

    private var loadingState: some View {
        HStack(spacing: Theme.Space.sm) {
            ProgressView()
            Text("Reading your debrid cloud...")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(.vertical, Theme.Space.xl)
    }

    private var emptyState: some View {
        placeholder(icon: "internaldrive",
                    title: "Nothing here yet",
                    message: "When you add torrents or files to your debrid account, they show up here to play.")
    }

    private var noKeyState: some View {
        placeholder(icon: "key",
                    title: "No debrid service connected",
                    message: "Add a Real-Debrid, AllDebrid, Premiumize, or TorBox API key in Settings to browse and play your cloud.")
    }

    private func placeholder(icon: String, title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Theme.Palette.textTertiary)
            Text(title)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(message)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private func inlineNotice(_ text: String) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.Palette.accent)
            Text(text)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    // MARK: Actions + formatting

    private func play(_ item: DebridLibraryItem, in section: DebridLibrarySection) {
        // Hop to the main actor for the whole flow: the resolve awaits the DebridCoordinator actor, then the
        // published state (`resolvingID`, `resolveError`) and the view's `launch` binding are mutated back on
        // main. One resolve at a time; ignore taps while another is in flight.
        guard model.resolvingID == nil, model.isVisible(section) else { return }
        playTask?.cancel()
        playTask = Task { @MainActor in
            guard item.listing?.isCurrent == true, model.isVisible(section) else { return }
            model.resolvingID = item.id
            model.resolveError = nil
            defer { model.resolvingID = nil }
            do {
                let url = try await DebridCoordinator.shared.resolveLibraryItem(item)
                guard item.listing?.isCurrent == true, model.isVisible(section) else { return }
                // Paste-a-link style launch: a direct URL with no library item to record progress against.
                #if os(tvOS)
                presenter.request = PlaybackRequest(url: url, title: item.name)
                #else
                launch = iOSPlayerLaunch(url: url, title: item.name, isTorrent: false)
                #endif
            } catch {
                guard item.listing?.isCurrent == true, model.isVisible(section) else { return }
                model.resolveError = "Could not start \"\(item.name)\". The file may have expired from your cloud."
            }
        }
    }

    private func metaLine(_ item: DebridLibraryItem) -> String? {
        var parts: [String] = []
        if let size = Self.sizeText(item.size) { parts.append(size) }
        if let when = Self.dateText(item.added) { parts.append(when) }
        return parts.isEmpty ? nil : parts.joined(separator: "  \u{00B7}  ")
    }

    private static func sizeText(_ bytes: Int64) -> String? {
        guard bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func dateText(_ date: Date?) -> String? {
        guard let date else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Section value

/// One provider's slice of the browsable library, grouped for the sectioned list.
private struct DebridLibrarySection: Identifiable {
    let page: DebridLibraryItem.Page
    let version = UUID()
    var id: String { page.id }
}

// MARK: - View model

/// Loads the cloud library once (and on manual refresh) and tracks the in-flight resolve. `@MainActor` so
/// every published mutation lands on the UI thread; the actual list/resolve work is awaited on the
/// `DebridCoordinator` actor. No key -> instantly `.loaded` with no sections (no network).
@MainActor
final class DebridLibraryModel: ObservableObject {
    enum Phase: Equatable { case idle, loading, loaded }

    @Published private(set) var phase: Phase = .idle
    @Published fileprivate private(set) var sections: [DebridLibrarySection] = []
    /// The id of the item currently being resolved, so its row shows a spinner and the rest disable.
    @Published var resolvingID: String?
    /// A user-facing resolve failure, shown inline above the sections. Cleared on the next play attempt.
    @Published var resolveError: String?

    private(set) var loadedFor: DebridLibraryItem.Listing?
    private var request = UUID()
    @Published private(set) var browsing: [DebridService: Task<Void, Never>] = [:]

    func cancelBrowsing() {
        request = UUID()
        for task in browsing.values { task.cancel() }
        browsing = [:]
    }

    fileprivate func isVisible(_ section: DebridLibrarySection) -> Bool {
        loadedFor == section.page.listing && section.page.listing.isCurrent &&
            browsing[section.page.service] == nil && sections.contains { $0.version == section.version }
    }

    fileprivate func browse(_ section: DebridLibrarySection, _ step: DebridLibraryItem.Step,
                            didLoad: @escaping @MainActor (DebridLibrarySection) -> Void) {
        let page = section.page, generation = request
        guard resolvingID == nil, isVisible(section) else { return }
        browsing[page.service] = Task { [weak self] in
            let result = await DebridCoordinator.shared.browseCloud(page, step)
            guard let self, generation == self.request else { return }
            self.browsing[page.service] = nil
            guard let result, page.listing.isCurrent,
                  let index = self.sections.firstIndex(where: { $0.version == section.version }) else { return }
            let replacement = DebridLibrarySection(page: result)
            didLoad(replacement)
            self.sections[index] = replacement
        }
    }

    /// Tab re-entry may reuse rows for the same viewer and credential revision only.
    func loadIfNeeded(hasKey: Bool) async {
        guard sections.isEmpty || loadedFor?.isCurrent != true else { return }
        await reload(hasKey: hasKey)
    }

    /// (Re)read every configured provider's cloud library and group it in a deterministic provider order.
    func reload(hasKey: Bool) async {
        cancelBrowsing()
        let generation = request
        let listing = DebridLibraryItem.Listing.capture()
        loadedFor = nil
        sections = []
        resolveError = nil
        guard hasKey else {
            phase = .loaded
            return
        }
        phase = .loading
        let library = await DebridCoordinator.shared.cloudLibrary()
        guard generation == request else { return }
        guard listing.isCurrent else {
            phase = .loaded
            return
        }
        loadedFor = listing
        // DebridService.allCases order keeps the sections stable (Real-Debrid first, TorBox last).
        sections = DebridService.allCases.compactMap { service -> DebridLibrarySection? in
            guard let page = library[service], page.listing == listing else { return nil }
            return DebridLibrarySection(page: page)
        }
        phase = .loaded
    }
}

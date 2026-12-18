import SwiftUI
import Combine

/// Capture the selected listener at Play, before any provider or source lookup. A reused port is not a lease.
@MainActor
struct MovieFileServer {
    let base = StremioServer.base
    private let custom = StremioServer.isCustom
    private let selection = StremioServer.movieSelectionID
    private let publication = Self.currentPublication
    private let owner = PlaybackMutationTarget.capture(core: CoreBridge.shared)

    private static var currentPublication: UUID? {
        #if VORTX_NO_EMBEDDED_SERVER
        return nil
        #elseif os(macOS)
        return NodeServer.nativeDownloadPublication
        #else
        return VortxNativeServer.nativeDownloadPublication
        #endif
    }

    var current: Bool {
        !Task.isCancelled && !PlaybackSettings.torrentsDisabled && !ProfileStore.shared.needsPicker &&
        owner.stillOwnsCurrentContext(core: CoreBridge.shared) && selection == StremioServer.movieSelectionID &&
        custom == StremioServer.isCustom && base == StremioServer.base &&
        (custom || publication == Self.currentPublication)
    }

    func files(hash: String, sources: [String], filename: String? = nil, hint: String = "",
               magnet: Bool = false, transport: TorrentCreateTransport) async throws -> [MovieTorrentFile] {
        guard current else { throw CancellationError() }
        guard custom || publication != nil else { throw URLError(.cannotConnectToHost) }
        guard hash.utf8.count == 40, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let endpoint = URLComponents(string: base), endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil, endpoint.host?.isEmpty == false,
              ["http", "https"].contains(endpoint.scheme?.lowercased() ?? ""), endpoint.port != 0,
              let url = URL(string: "\(base)/\(hash)/create") else { throw URLError(.unsupportedURL) }
        let data = try JSONSerialization.data(withJSONObject: [
            "torrent": ["infoHash": hash],
            "peerSearch": ["sources": sources, "min": 40, "max": 150],
        ])
        guard current else { throw CancellationError() }
        let bytes = try await transport.movieFiles(url: url, jsonBody: data, timeout: magnet ? 75 : 15,
                                                   isolation: MainActor.shared)
        guard current else { throw CancellationError() }
        let files = await Task.detached(priority: .userInitiated) {
            MovieTorrentFile.checked(bytes, hash: hash, filename: filename, hint: hint, allowEpisodes: magnet)
        }.value
        guard current else { throw CancellationError() }
        return files
    }
}

@MainActor
final class MovieFileChooser: ObservableObject {
    struct Attempt {
        let id: UUID
        let source: CoreStream
        let server: MovieFileServer
        let keyRevision: UInt64
        let sourceCurrent: @MainActor () -> Bool
    }
    struct Question {
        let id: UUID
        let files: [MovieTorrentFile]
    }
    struct MagnetRequest {
        let id: UUID
        let server: MovieFileServer
    }
    struct MagnetFile: Identifiable {
        let request: MagnetRequest
        let file: MovieTorrentFile
        let url: URL
        var id: Int { file.id }
        var name: String { file.name }
        var qualityHint: String { file.quality.isEmpty ? "" : " · " + file.quality }
        var sizeBytes: Int64 { file.length }
    }
    @Published private(set) var linkFiles: [MagnetFile]?
    @Published private(set) var question: Question?
    @Published var message: String?
    private var revision = UUID()
    private var visibility = UUID()
    private var continuation: CheckedContinuation<MovieTorrentFile?, Never>?
    private var loading: Task<[MovieTorrentFile], Error>?
    private var observations = Set<AnyCancellable>()

    init(profiles: ProfileStore = .shared) {
        profiles.$activeID.removeDuplicates().dropFirst().sink { [weak self] _ in self?.cancel() }.store(in: &observations)
        profiles.$pickedThisLaunch.dropFirst().sink { [weak self] picked in
            if !picked { self?.cancel() }
        }.store(in: &observations)
        profiles.$profiles.dropFirst().sink { [weak self, weak profiles] roster in
            guard let profiles, let active = profiles.active else { self?.cancel(); return }
            let next = roster.first { $0.id == active.id }
            if next?.isKids != active.isKids || next?.pin != active.pin { self?.cancel(); return }
            // The shared account owner's settings can be inherited. Even an off/on edit between
            // renders must retire the old choice, without closing a separately entered magnet.
            let old = profiles.profiles.filter { $0.id == active.id || $0.isOwner }
            let new = roster.filter { $0.id == active.id || $0.isOwner }
            if old.map(\.disabledAddons) != new.map(\.disabledAddons) ||
                old.map({ $0.addonPreferences?.disabledAddonURLsOverride }) != new.map({ $0.addonPreferences?.disabledAddonURLsOverride }) {
                self?.visibility = UUID()
            }
        }.store(in: &observations)
    }

    /// A rendered group can lag the inventory. Capture the live installation epoch without
    /// requiring all the title's other providers to finish before the viewer may pick a row.
    private func captureSource(_ base: String?) -> @MainActor () -> Bool {
        let core = CoreBridge.shared
        let epoch = core.streamsEpoch, visible = visibility
        guard let registry = core.captureNativeEpisodeSourceRegistry() else { return { false } }
        let visibilityKeys: [String]
        if let base {
            guard let installed = MovieFileInstallation.transport(for: base, in: registry.data) else { return { false } }
            visibilityKeys = base == installed ? [base] : [base, installed]
        } else {
            visibilityKeys = [] // Synthetic group. The caller rechecks its exact row in the live list.
        }
        let registryCurrent = registry.isCurrent
        return { [weak self] in
            self?.visibility == visible && core.streamsEpoch == epoch && registryCurrent() &&
                visibilityKeys.allSatisfy { !ProfileStore.shared.isAddonDisabledForActive(base: $0) }
        }
    }

    func begin(_ source: CoreStream, movie: Bool, providerBase: String?) -> Attempt? {
        cancel()
        guard movie, source.needsMovieFile else { return nil }
        return Attempt(id: revision, source: source, server: MovieFileServer(), keyRevision: DebridKeys.shared.revision,
                       sourceCurrent: captureSource(providerBase))
    }

    func cancel() {
        revision = UUID()
        loading?.cancel()
        loading = nil
        if let open = question { answer(open.id, nil) }
        if linkFiles != nil { linkFiles = nil }
        if message != nil { message = nil }
    }

    func beginMagnet() -> MagnetRequest {
        cancel()
        return MagnetRequest(id: revision, server: MovieFileServer())
    }

    func owns(_ request: MagnetRequest) -> Bool { revision == request.id }
    func permits(_ request: MagnetRequest) -> Bool { owns(request) && request.server.current }

    func consume(_ request: MagnetRequest) -> Bool {
        guard permits(request) else { return false }
        cancel()
        return true
    }

    /// Keep the Open Link picker, including season packs, but never play a sample or arbitrary largest asset.
    func magnet(_ request: MagnetRequest, hash: String, name: String?, trackers: [String],
                transport: TorrentCreateTransport = .magnetListing) async -> MagnetFile? {
        guard permits(request) else { return nil }
        do {
            let rows = try await request.server.files(hash: hash,
                sources: TorrentTrackers.sources(forHash: hash, streamSources: nil, addonTrackers: trackers),
                hint: name ?? "", magnet: true, transport: transport)
            guard permits(request) else { return nil }
            let options = rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.compactMap { file -> MagnetFile? in
                guard let url = URL(string: "\(request.server.base)/\(hash)/\(file.id)") else { return nil }
                return MagnetFile(request: request, file: file, url: url)
            }
            guard options.count == rows.count, !options.isEmpty else {
                message = String(localized: "No verified video file. Choose another link.")
                return nil
            }
            if MovieTorrentFile.automatic(rows) != nil { return options.first }
            linkFiles = options
        } catch {
            if permits(request) {
                if let failure = error as? TorrentCreateTransport.ListingFailure {
                    message = failure.errorDescription
                } else {
                    message = (error as? URLError)?.code == .unsupportedURL
                        ? String(localized: "This server cannot list video files. Choose an indexed source.")
                        : String(localized: "Could not load the video files. Select the link to retry.")
                }
            }
        }
        return nil
    }

    func answer(_ id: UUID, _ index: Int?) {
        guard let open = question, open.id == id, let continuation else { return }
        let file = index.flatMap { selected in open.files.first { $0.id == selected } }
        self.continuation = nil
        question = nil
        continuation.resume(returning: file)
    }

    func admits(_ attempt: Attempt) -> Bool {
        revision == attempt.id && attempt.keyRevision == DebridKeys.shared.revision &&
            attempt.server.current && attempt.source.needsMovieFile && attempt.sourceCurrent()
    }

    /// A prepared response replaces priming. Use its slot only for this request, never for a different row.
    func resolve(_ attempt: Attempt, transport: TorrentCreateTransport = .movieListing,
                 current: @escaping @MainActor () -> Bool) async -> CoreStream? {
        func live() -> Bool { admits(attempt) && current() }
        guard loading == nil, question == nil, let hash = attempt.source.infoHash?.lowercased() else { return nil }
        defer {
            if revision == attempt.id, attempt.server.current, !attempt.sourceCurrent(), current() {
                message = String(localized: "The source list changed. Select the movie again from Sources.")
            }
        }
        guard live() else { return nil }
        let source = attempt.source
        let request = Task {
            guard live() else { throw CancellationError() }
            return try await attempt.server.files(hash: hash,
                sources: TorrentTrackers.sources(forHash: hash, streamSources: source.sources),
                filename: source.behaviorHints?.filename,
                hint: [source.name, source.description].compactMap { $0 }.joined(separator: "\n"), transport: transport)
        }
        loading = request
        defer { if revision == attempt.id { loading = nil } }
        let files: [MovieTorrentFile]
        do {
            files = try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
        } catch {
            if live() && !(error is CancellationError) {
                if let failure = error as? TorrentCreateTransport.ListingFailure {
                    message = failure.errorDescription
                } else {
                    message = (error as? URLError)?.code == .unsupportedURL
                        ? String(localized: "This server cannot list movie files. Choose an indexed source.")
                        : String(localized: "Could not load the movie files. Select the source to retry.")
                }
            }
            return nil
        }
        guard live() else { return nil }
        guard !files.isEmpty else {
            message = String(localized: "No verified movie file. Choose another source.")
            return nil
        }
        let chosen: MovieTorrentFile
        let automatic = MovieTorrentFile.automatic(files)
        if let automatic { chosen = automatic }
        else {
            let id = UUID()
            let watcher = Task { [weak self] in
                while !Task.isCancelled && live() {
                    do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                }
                self?.answer(id, nil)
            }
            defer { watcher.cancel() }
            let selection: MovieTorrentFile? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    question = Question(id: id, files: files)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.answer(id, nil) }
            }
            guard let selection else { return nil }
            chosen = selection
        }
        guard live() else { return nil }
        return source.selectingMovieFile(chosen.id, filename: chosen.name, length: chosen.length, alternative: automatic == nil)
    }
}

private struct MovieFileDialog: ViewModifier {
    @ObservedObject var chooser: MovieFileChooser

    func body(content: Content) -> some View {
        let open = chooser.question
        content.confirmationDialog("Choose the movie file", isPresented: Binding(
            get: { open != nil },
            set: { shown in if !shown, let open { chooser.answer(open.id, nil) } }
        ), titleVisibility: .visible, presenting: open) { question in
            ForEach(question.files) { file in
                let size = ByteCountFormatter.string(fromByteCount: file.length, countStyle: .binary)
                let quality = file.quality.isEmpty ? "" : " · \(file.quality)"
                Button("File \(file.id + 1) · \(file.name) · \(size)\(quality)") { chooser.answer(question.id, file.id) }
            }
            Button("Cancel", role: .cancel) { chooser.answer(question.id, nil) }
        }
        .alert("Playback", isPresented: Binding(get: { chooser.message != nil }, set: { if !$0 { chooser.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(chooser.message ?? "") }
        .onDisappear { chooser.cancel() }
    }
}

extension View {
    func movieFileDialog(_ chooser: MovieFileChooser) -> some View {
        modifier(MovieFileDialog(chooser: chooser))
    }
}

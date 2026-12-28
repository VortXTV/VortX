import Combine
import SwiftUI
import UniformTypeIdentifiers

/// File playback itself has a broader manual route. A private companion requires
/// positive account ownership, a settled viewer and the same physical download.
@MainActor
struct DownloadSubtitleOwner: Identifiable {
    let id = UUID()
    let capability: CoreBridge.NativePlaybackReadCapability
    let slot: DownloadSubtitleFile
    private let record: DownloadRecord

    static func canOffer(_ record: DownloadRecord, profiles: ProfileStore) -> Bool {
        guard record.state == .completed, record.ownerUnknown != true, record.queuedSignedOut != true,
              !profiles.needsPicker, profiles.active?.isKids == false,
              case .account(let account) = CredentialScopeRegistry.shared.ownerMark().scope else { return false }
        return record.ownerAccountID == account.uuidString.lowercased()
    }

    static func capture(_ record: DownloadRecord) -> Self? {
        let core = CoreBridge.shared
        guard let capability = core.captureNativePlaybackReadCapability(.capture(core: core)),
              let slot = currentSlot(record, capability: capability) else { return nil }
        return Self(capability: capability, slot: slot, record: record)
    }

    func isCurrent() -> Bool {
        Self.currentSlot(record, capability: capability) == slot
    }

    private static func currentSlot(_ record: DownloadRecord,
                                    capability: CoreBridge.NativePlaybackReadCapability) -> DownloadSubtitleFile? {
        let profiles = ProfileStore.shared
        let binding = capability.binding
        guard capability.isCurrent(), profiles.activeID == binding.profileID,
              canOffer(record, profiles: profiles),
              case .account(let account) = binding.credential.scope,
              record.ownerAccountID == account.uuidString.lowercased(),
              let playback = DownloadStore.shared.playableDownload(id: record.id, expected: record.playbackMeta),
              canOffer(playback.record, profiles: profiles),
              playback.record.localFilename == record.localFilename,
              playback.record.hlsRelativePath == record.hlsRelativePath,
              playback.record.macDownloadLocationID == record.macDownloadLocationID,
              playback.record.macDownloadAttemptID == record.macDownloadAttemptID,
              playback.record.macDownloadStagedFileID == record.macDownloadStagedFileID,
              let info = try? FileManager.default.attributesOfItem(atPath: playback.url.path),
              let fileID = info[.systemFileNumber] as? NSNumber,
              let size = info[.size] as? NSNumber, let modified = info[.modificationDate] as? Date,
              capability.isCurrent() else { return nil }
        // AVFoundation may touch package contents independently of the completed download.
        var media = [record.type, record.contentId, record.videoId, fileID.stringValue]
        if !record.isHLSOffline { media += [size.stringValue, String(modified.timeIntervalSince1970)] }
        return DownloadSubtitleFile(root: DownloadSubtitleFile.applicationSupport, namespace: binding.credential.namespace,
                                    profile: binding.profileID, download: record.id, media: media)
    }
}

/// Observe the original viewer even while playback is paused. Withdrawal is
/// load-scoped and only the renderer still holding expired bytes is cleared.
@MainActor
final class DownloadSubtitleSession {
    let lifetime: DownloadSubtitleLifetime
    let seasonCopy: Bool
    let load: PlayerLoadToken
    private weak var player: (any PlayerEngine)?
    var file: ViewerSubtitleFile.Loaded?
    var onRetire: (@MainActor (DownloadSubtitleSession) -> Void)?
    private var subscriptions: Set<AnyCancellable> = []

    convenience init(owner: DownloadSubtitleOwner, revision: UInt64, player: any PlayerEngine, load: PlayerLoadToken) {
        self.init(capability: owner.capability, slot: owner.slot, revision: revision, player: player, load: load,
                  lifetime: DownloadSubtitleLifetime(), seasonCopy: false, current: { owner.isCurrent() })
    }

    convenience init(season: SeasonSubtitleAccess, revision: UInt64, player: any PlayerEngine) {
        self.init(capability: season.capability, slot: season.slot, revision: revision, player: player,
                  load: season.lifetime.token, lifetime: season.retirement, seasonCopy: true, current: { season.viewerCurrent })
    }

    private init(capability: CoreBridge.NativePlaybackReadCapability, slot: DownloadSubtitleFile, revision: UInt64,
                 player: any PlayerEngine, load: PlayerLoadToken, lifetime: DownloadSubtitleLifetime,
                 seasonCopy: Bool, current: @escaping @MainActor () -> Bool) {
        self.lifetime = lifetime
        self.seasonCopy = seasonCopy
        self.player = player
        self.load = load
        let profiles = ProfileStore.shared, viewer = capability.binding.profileID
        profiles.$activeID.receive(on: DispatchQueue.main)
            .sink { [weak self] id in if id != viewer { self?.retire() } }.store(in: &subscriptions)
        profiles.$profiles.receive(on: DispatchQueue.main).sink { [weak self] rows in
            if rows.first(where: { $0.id == viewer })?.isKids != false || !capability.isCurrent() {
                self?.retire()
            }
        }.store(in: &subscriptions)
        profiles.$pickedThisLaunch.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] picked in if !picked { self?.retire() } }.store(in: &subscriptions)
        // A native facade reinstall can retire the read without changing the account or viewer ID.
        CoreBridge.shared.$nativePlaylistChangeRevision.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if !capability.isCurrent() { self?.retire() }
            }.store(in: &subscriptions)
        for note in [DownloadSubtitleFile.changed, VortXSyncManager.credentialScopeDidChangeNote] {
            NotificationCenter.default.publisher(for: note).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    if !current() || slot.revision != revision { self?.retire() }
                }.store(in: &subscriptions)
        }
    }

    func retainedFile(track: Int, on current: any PlayerEngine) -> ViewerSubtitleFile.Loaded? {
        guard track >= 0, current === player, current.activeLoadToken == load, lifetime.isCurrent,
              let file, file.source.permitsUse() else { return nil }
        if let mpv = current as? MPVMetalViewController, mpv.isDownloadSubtitle(track: track, load: load) { return file }
        if let av = current as? AVPlayerEngineController, track == AVPlayerEngineController.externalSubtitleTrackID,
           av.externalLocalSubtitleID == file.source.identityURL { return file }
        #if VORTX_AETHER_ENGINE
        if let aether = current as? AetherEngineController,
           aether.isDownloadSubtitle(track: track, file: file.source.identityURL) { return file }
        #endif
        return nil
    }

    func retire() {
        guard lifetime.isCurrent || (seasonCopy && file != nil) else { return }
        lifetime.retire()
        let identity = file?.source.identityURL
        file = nil
        subscriptions.removeAll()
        let notify = onRetire
        onRetire = nil
        notify?(self)
        guard let player, player.activeLoadToken == load else { return }
        (player as? MPVMetalViewController)?.withdrawExpiredDownloadSubtitle(load: load)
        guard let identity else { return }
        (player as? AVPlayerEngineController)?.withdrawExpiredDownloadSubtitle(load: load, file: identity)
        #if VORTX_AETHER_ENGINE
        (player as? AetherEngineController)?.withdrawExpiredDownloadSubtitle(load: load, file: identity)
        #endif
    }
}

@MainActor
struct DownloadSubtitleButton: View {
    let record: DownloadRecord
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var editor: DownloadSubtitleOwner?
    @State private var unavailable = false

    var body: some View {
        if DownloadSubtitleOwner.canOffer(record, profiles: profiles) {
            let viewer = profiles.activeID
            Button {
                guard profiles.activeID == viewer, let owner = DownloadSubtitleOwner.capture(record) else {
                    unavailable = true
                    return
                }
                editor = owner
            } label: {
                Label("Offline subtitles", systemImage: "captions.bubble")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.Palette.accent)
            .sheet(item: $editor) { DownloadSubtitleEditor(owner: $0).vortxDialogSurface() }
            .alert("Reopen Downloads to check this copy.", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            }
        }
    }
}

@MainActor
private struct DownloadSubtitleEditor: View {
    let owner: DownloadSubtitleOwner
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var language = "und"
    @State private var revision: UInt64?
    @State private var status = "Checking subtitles…"
    @State private var busy = true
    @State private var picking = false
    @State private var failed = false
    @State private var work: Task<Void, Never>?
    @State private var retired = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Offline subtitles").font(.headline)
            Text(status)
            Text("Choose your own SRT, WebVTT, ASS or SSA file. Only plain captions are saved for this profile and copy.")
                .font(.caption)
            Picker("Language", selection: $language) {
                Text("Unspecified").tag("und")
                ForEach(AppLanguage.supported.indices, id: \.self) { index in
                    let choice = AppLanguage.supported[index]
                    Text(choice.name).tag(choice.code)
                }
            }
            .disabled(busy)
            Button(failed ? "Retry with a file" : (revision == nil ? "Choose file" : "Replace file")) {
                guard active else { retire(); return }
                picking = true
            }
            .disabled(busy)
            if revision != nil {
                Button("Remove offline subtitles", role: .destructive, action: remove)
                    .disabled(busy)
            }
            Button("Done", action: retire)
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440)
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard active else { retire(); return }
            switch result {
            case .success(let input): replace(input)
            case .failure: reportFailure()
            }
        }
        .task { await refresh() }
        .onDisappear { retired = true; work?.cancel() }
        .onReceive(profiles.$activeID) { if $0 != owner.capability.binding.profileID { retire() } }
        .onReceive(profiles.$profiles) { incoming in
            if incoming.first(where: { $0.id == owner.capability.binding.profileID })?.isKids != false { retire() }
        }
        .onReceive(profiles.$pickedThisLaunch.dropFirst()) { if !$0 { retire() } }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in
            if !owner.capability.isCurrent() { retire() }
        }
    }

    private var active: Bool { !retired && !Task.isCancelled && owner.isCurrent() }

    private func retire() {
        retired = true
        work?.cancel()
        dismiss()
    }

    private func refresh() async {
        guard active else { retire(); return }
        let slot = owner.slot, capability = owner.capability
        let original = slot.revision
        let saved = await Task.detached(priority: .userInitiated) {
            try? slot.load(permitsUse: { capability.isCurrent() })
        }.value
        guard active, original == slot.revision else { retire(); return }
        revision = original
        busy = false
        if let saved {
            language = saved.language
            ready()
        } else if original != nil {
            status = "Couldn’t read the saved subtitles. Choose a replacement or remove them."
            failed = true
        } else {
            status = "No subtitles saved for this copy."
        }
    }

    private func ready() {
        let name = AppLanguage.supported.first(where: { $0.code == language })?.name ?? "Unspecified"
        status = "Available offline · \(name)"
        failed = false
        busy = false
    }

    private func reportFailure() {
        status = "Couldn’t save subtitles. Your download and any previous subtitles are unchanged."
        failed = true
        busy = false
    }

    private func replace(_ input: URL) {
        guard !busy, active else { return }
        busy = true
        status = "Saving subtitles…"
        let slot = owner.slot, previous = revision, choice = language
        work = Task { @MainActor in
            do {
                let draft = try await Task.detached(priority: .userInitiated) {
                    try slot.stage(input, language: choice)
                }.value
                defer { draft.discard() }
                guard active, previous == slot.revision else { retire(); return }
                try slot.commit(draft, replacing: previous, isCurrent: { active })
                revision = slot.revision
                ready()
            } catch {
                guard active else { retire(); return }
                reportFailure()
            }
        }
    }

    private func remove() {
        guard active, !busy, revision == owner.slot.revision else { retire(); return }
        do {
            try owner.slot.remove(replacing: revision)
            revision = nil
            failed = false
            status = "Subtitles removed. Your download is unchanged."
        } catch {
            status = "Couldn’t remove subtitles. Try again."
        }
    }
}

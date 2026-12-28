import SwiftUI

/// An explicit viewer entry, never filled from a provider, the clipboard or a mounted file.
/// The first action supplies plain local cues. Sharing requires another action in Play in.
struct InfuseCaptionPicker: View {
    struct Request: Identifiable {
        let id = UUID()
        let current: @MainActor () -> Bool
        let permit: @Sendable () -> Bool
        let select: @MainActor (PublicCaptionProof, ViewerSubtitleFile.Loaded) -> Void
    }

    @MainActor
    static func request(scope: InfuseSelectedCaption.Scope, player: any PlayerEngine,
                        timing: SubtitleTimingCoordinator, owner: PlayerSubtitleAlignmentOwner,
                        current: @escaping @MainActor (UUID?) -> Bool,
                        begin: @escaping @MainActor (SubtitleAlignmentPresentationRequest) -> Void,
                        register: @escaping @MainActor (UUID, UInt64?) -> Void,
                        finish: @escaping @MainActor (UUID, InfuseSelectedCaption?) -> Void) -> Request? {
        guard let revision = player.subtitleAlignmentRevision,
              let lifetime = player.captureSubtitleContributionLoad(for: scope.load) else { return nil }
        let permit: @Sendable () -> Bool = {
            lifetime.isCurrent && CredentialScopeRegistry.shared.isCurrent(owner.account)
                && LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch)
        }
        let ready: @MainActor () -> Bool = {
            permit() && current(nil) && player.subtitleAlignmentRevision == revision
        }
        return Request(current: ready, permit: permit) { proof, file in
            guard ready() else { return }
            let presentation = SubtitleAlignmentPresentationRequest(player: player, url: file.source.identityURL.absoluteString,
                                                                    selectsRequestedFile: true)
            let id = presentation.id, cancellation = presentation.preparationCancellation
            guard let source = PlayerLocalSubtitleSource(data: file.source.data, format: file.source.format,
                identityURL: file.source.identityURL, permitsUse: { !cancellation.isCancelled && permit() }) else { return }
            begin(presentation)
            InfuseSelectedCaption.mount(.init(source: source, title: file.title, subtitleKey: file.subtitleKey),
                proof: proof, scope: scope, presentation: id, player: player, timing: timing, owner: owner,
                current: { source.permitsUse() && current(id) }, register: { generation in register(id, generation) },
                finish: { selected in finish(id, selected) })
        }
    }

    let request: Request
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var checking = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Preview public subtitles").font(.title2.bold())
            Text("Enter a direct HTTPS address for plain WebVTT or SRT, such as https://subs.example.org/en.vtt. Only use a file you can share. Do not enter private links or access keys.")
            TextField("Public .vtt or .srt address", text: $address)
                .autocorrectionDisabled()
                #if !os(macOS)
                .textInputAutocapitalization(.never)
                #endif
                .disabled(checking)
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            Text("Preview selects the file locally. Within 10 minutes, use Play in for Infuse or VidHub, or choose Cast for supported public WebVTT. You’ll be asked before sharing both addresses.")
            #elseif os(tvOS)
            Text("Preview selects the file locally. To share the video and subtitle addresses with Infuse, VidHub or Native Player, choose the separate send option in Play in within 10 minutes.")
            #else
            Text("Preview downloads the file and selects it in VortX. To send the video and subtitle addresses to Infuse or VidHub, choose the separate send option in Play in within 10 minutes.")
            #endif
            if failed {
                Text("Could not verify that public subtitle file. Check the address or keep playing here.")
            }
            Button(checking ? "Checking…" : "Preview in VortX") {
                failed = false
                checking = true
            }
            .disabled(checking || address.isEmpty)
            Button("Cancel", role: .cancel) { checking = false; dismiss() }
        }
        .padding(32)
        .task(id: checking) {
            guard checking, request.current(), let url = PublicCaptionProof.address(address),
                  let (proof, data) = await InfuseSelectedCaption.read(url),
                  !Task.isCancelled, request.current() else {
                if checking && !Task.isCancelled { checking = false; failed = true }
                return
            }
            let permit = request.permit
            let loaded = await Task.detached(priority: .userInitiated) {
                ViewerSubtitleFile.load(data, fileName: url.lastPathComponent, permitsUse: permit)
            }.value
            guard !Task.isCancelled, checking, request.current(), permit() else { return }
            guard case .success(let file) = loaded else { checking = false; failed = true; return }
            request.select(proof, file)
            dismiss()
        }
    }
}

@MainActor
struct InfuseSelectedCaption: Identifiable {
    /// The stream never leaves this in-memory comparison. A profile, episode, source or
    /// logical-load replacement invalidates the offer even if its public address is identical.
    struct Scope: Equatable {
        let viewer: PlaybackMutationTarget
        let session: String
        let source: Int
        let episode: Int
        let video: String?
        let stream: URL
        let load: PlayerLoadToken
    }

    let id = UUID()
    let scope: Scope
    let proof: PublicCaptionProof
    let presentation: UUID
    private let revision: UInt64
    fileprivate let track: Int
    fileprivate let marker: URL
    fileprivate let subtitleKey: String
    private let permit: @Sendable () -> Bool

    nonisolated static func read(_ url: URL) async -> (PublicCaptionProof, Data)? {
        guard PublicCaptionProof.address(url.absoluteString) == url, !Task.isCancelled else { return nil }
        var limits = PinnedHTTPClient.Limits()
        limits.maximumBodyBytes = PublicCaptionProof.byteLimit
        limits.maximumStreamBytes = limits.maximumBodyBytes
        limits.maximumWireBytes = limits.maximumBodyBytes + limits.maximumHeaderBytes
        limits.timeout = 8
        guard let reply = try? await PinnedHTTPClient.execute(.init(url: url), limits: limits),
              !Task.isCancelled, let proof = PublicCaptionProof(url: url, status: reply.statusCode,
                  headers: reply.headers, data: reply.body, received: Date().timeIntervalSinceReferenceDate)
        else { return nil }
        return (proof, reply.body)
    }

    /// The shared timing coordinator calls this only for the viewer's own file. The
    /// engine receives only normalized local SRT.
    static func mount(_ file: ViewerSubtitleFile.Loaded, proof: PublicCaptionProof, scope: Scope,
                      presentation: UUID, player: any PlayerEngine, timing: SubtitleTimingCoordinator,
                      owner: PlayerSubtitleAlignmentOwner, current: @escaping @MainActor () -> Bool,
                      register: @escaping @MainActor (UInt64?) -> Void,
                      finish: @escaping @MainActor (Self?) -> Void) {
        let source = file.source
        let mount: SubtitleTimingMountAction = { attempt, done in
            guard attempt == nil, current(), source.permitsUse(), let revision = player.subtitleAlignmentRevision
            else { done(false); finish(nil); return }
            let mounted: @MainActor @Sendable (Int?) -> Void = { track in
                guard let track, current(), source.permitsUse(), let revision = player.subtitleAlignmentRevision else {
                    done(false); finish(nil); return
                }
                let result = Self(scope: scope, proof: proof, presentation: presentation, revision: revision,
                                  track: track, marker: source.identityURL, subtitleKey: file.subtitleKey,
                                  permit: source.permitsUse)
                let accepted = result.selected(in: player)
                done(accepted)
                finish(accepted ? result : nil)
            }
            if player is MPVMetalViewController {
                guard let local = timing.makeLocalFile(source.data, format: source.format) else {
                    mounted(nil); return
                }
                let generation = player.mountPreparedLocalSubtitle(local, mount: .init(subtitleKey: file.subtitleKey, base: .original),
                    title: proof.title, lang: "", sourcePermit: source.permitsUse, completion: mounted)
                register(generation)
            } else {
                let generation = player.selectLocalExternalSubtitleAutomatically(source, title: proof.title, lang: "",
                    owner: player is AVPlayerEngineController ? nil : owner,
                    expectedLoad: scope.load, expectedRevision: revision) { result in
                        mounted(result.succeeded ? player.tracks(ofType: "sub").first(where: { $0.selected })?.id : nil)
                    }
                register(generation)
            }
        }
        timing.didMount(subtitleKey: file.subtitleKey, kind: .file, url: source.identityURL.absoluteString,
                        eligible: false, mount: mount)
    }

    func selected(in player: any PlayerEngine) -> Bool {
        proof.usable(at: Date().timeIntervalSinceReferenceDate) && matchesSelection(in: player)
    }

    func matchesSelection(in player: any PlayerEngine) -> Bool {
        permit() && player.subtitleAlignmentRevision == revision && player.secondarySubtitleID < 0
            && isMountedTrack(in: player)
    }

    /// A public file stays an external track even after its release approval expires.
    /// Off and a later embedded choice on the same video must keep their own Cast behaviour.
    func isMountedTrack(in player: any PlayerEngine) -> Bool {
        guard player.activeLoadToken == scope.load else { return false }
        if player is MPVMetalViewController { return player.primarySubtitleID == track && track > 0 }
        let selected = player.tracks(ofType: "sub").filter { $0.selected && $0.isSelectable }
        guard selected.count == 1, selected.first?.id == track else { return false }
        if let av = player as? AVPlayerEngineController {
            return track == AVPlayerEngineController.externalSubtitleTrackID && av.externalLocalSubtitleID == marker
        }
        #if VORTX_AETHER_ENGINE
        if let engine = player as? AetherEngineController {
            return engine.currentExternalSubtitle?.url == marker.absoluteString
        }
        #endif
        return false
    }

    func release(consent: Bool, current: @MainActor () -> Bool, forCast: Bool = false) async -> ExternalSubtitle? {
        guard consent, current(), let (fresh, _) = await Self.read(proof.url), !Task.isCancelled else { return nil }
        return proof.release(verified: fresh, consent: consent, current: current(),
                             now: Date().timeIntervalSinceReferenceDate, forCast: forCast)
    }
}

/// The engine can retain earlier files for re-selection after Off. Keep their local
/// identities for the physical mount only. This index confers no permission to send.
@MainActor
struct InfusePreviewTracks {
    struct File {
        let marker: URL
        let subtitleKey: String
    }
    private var lifetime: SubtitlePoolClient.ContributionLoad?
    private var engine: ObjectIdentifier?
    private var files: [Int: File] = [:]

    mutating func remember(_ choice: InfuseSelectedCaption, on player: any PlayerEngine) {
        guard let active = player.captureSubtitleContributionLoad(for: choice.scope.load) else { return }
        if engine != ObjectIdentifier(player) || lifetime?.token != active.token || lifetime?.isCurrent != true {
            files.removeAll()
        }
        engine = ObjectIdentifier(player)
        lifetime = active
        files[choice.track] = File(marker: choice.marker, subtitleKey: choice.subtitleKey)
    }

    func file(_ track: Int, on player: any PlayerEngine) -> File? {
        guard let file = files[track], engine == ObjectIdentifier(player), let lifetime, lifetime.isCurrent,
              lifetime.token == player.activeLoadToken else { return nil }
        if player is MPVMetalViewController { return file }
        if let av = player as? AVPlayerEngineController {
            return av.externalLocalSubtitleID == file.marker ? file : nil
        }
        #if VORTX_AETHER_ENGINE
        if let engine = player as? AetherEngineController,
           engine.isDownloadSubtitle(track: track, file: file.marker) { return file }
        #endif
        return nil
    }

    func selected(in player: (any PlayerEngine)?) -> Bool {
        guard let player, !files.isEmpty else { return false }
        if player is AVPlayerEngineController {
            return player.tracks(ofType: "sub").contains { $0.selected && file($0.id, on: player) != nil }
        }
        return file(player.primarySubtitleID, on: player) != nil
    }
}

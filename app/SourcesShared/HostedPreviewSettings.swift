import SwiftUI
import Combine

/// This is a separate per-viewer permission. It never enters defaults, backups or community policy.
@MainActor
final class HostedPreviewConsent: ObservableObject {
    static let shared = HostedPreviewConsent()

    struct Viewer: Equatable {
        let target: PlaybackMutationTarget
        let profileID: UUID
        let epoch: UUID

        @MainActor static func current() -> Self? {
            let profiles = ProfileStore.shared
            guard let profile = profiles.active, !profile.isKids, !profiles.needsPicker,
                  let epoch = LegacyWatchOwnership.captureApplicationEpoch() else { return nil }
            let target = PlaybackMutationTarget.capture(core: CoreBridge.shared)
            guard case .native(let binding?) = target, binding.profileID == profile.id,
                  target.stillOwnsCurrentContext(core: CoreBridge.shared) else { return nil }
            return Self(target: target, profileID: profile.id, epoch: epoch)
        }
    }

    struct Grant {
        let id = UUID()
        let origin: URL
        let viewer: Viewer
    }

    @Published private(set) var grant: Grant?
    private var observers: Set<AnyCancellable> = []

    private init() {
        ProfileStore.shared.$profiles.combineLatest(ProfileStore.shared.$activeID).sink { [weak self] profiles, id in
            guard let self, let owner = grant?.viewer.profileID else { return }
            if owner != id || profiles.first(where: { $0.id == owner })?.isKids != false { grant = nil }
        }.store(in: &observers)
        NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .merge(with: NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, let original = grant, original.viewer != Viewer.current() else { return }
                grant = nil
            }.store(in: &observers)
    }

    func allow(_ address: String, viewer: Viewer) {
        guard Viewer.current() == viewer, let origin = HostedScrubPreview.origin(address) else { return }
        grant = Grant(origin: origin, viewer: viewer)
    }

    func stop(_ original: Grant) {
        if grant?.id == original.id { grant = nil }
    }
}

struct HostedPreviewSettings: View {
    @ObservedObject private var consent = HostedPreviewConsent.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var viewer: HostedPreviewConsent.Viewer?
    @State private var address = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Your preview server").screenTitleStyle()
                if let viewer, viewer.profileID == profiles.activeID, viewer == HostedPreviewConsent.Viewer.current() {
                    Text("When you scrub or hover over the seek bar, this server can see your IP address, the IMDb ID and any season and episode numbers. It receives no account details or video links. Community previews have a separate setting.")
                    Text("Use a server you trust. Permission ends when you switch profiles, sign out or quit the app. On expensive networks and in Low Data Mode, the player uses its usual previews.")
                    Text("Older indexes need the VORTX-EDITION-V1 note below. If the stream has no matching file information, VortX uses its usual previews.")
                    if let grant = consent.grant, grant.viewer == viewer {
                        Text(verbatim: grant.origin.absoluteString).privacySensitive()
                        Button("Turn off for this session") { consent.stop(grant) }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    } else {
                        TextField("https://previews.example", text: $address)
                            .privacySensitive()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            #endif
                        Text("Enter an HTTPS domain and optional port only. No paths, passwords or access keys.")
                        Button("Allow previews for this session") {
                            consent.allow(address, viewer: viewer)
                            address = ""
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .disabled(HostedScrubPreview.origin(address) == nil)
                    }
                    Text("Server setup").font(Theme.Typography.cardTitle)
                        #if os(tvOS)
                        .focusable()
                        #endif
                    Text("Serve WebVTT and JPEG files at these paths, replacing the example ID and numbers with your own. If older apps also need previews, keep their plain indexes on a separate domain or port.")
                    Text(verbatim: "/movie/tt1234567.vtt\n/movie/tt1234567.jpg\n/series/tt1234567/1/2.vtt\n/series/tt1234567/1/2.jpg")
                        .font(.body.monospaced())
                    Text("Serve text/vtt and image/jpeg without login, redirects or compression. Keep the index within 256 KiB and the JPEG within 3 MiB, 8,192 pixels per side and 23 million pixels in total.")
                    Text("VortX compares the first note after WEBVTT with the file information supplied by the stream and checks the JPEG bytes. These checks run on your device. File hashes stay here.")
                    Text("Replace EDITION and JPEG below with lowercase SHA-256 digests. For JPEG, hash the exact image bytes. For EDITION, hash one of these UTF-8 strings with lowercase hashes, decimal numbers without leading zeros and no trailing newline.")
                    Text(verbatim: "video:<16-hex OpenSubtitles hash>:<size in bytes>\ntorrent:<40-hex info hash>:<zero-based file index>")
                        .font(.body.monospaced())
                        #if os(tvOS)
                        .focusable()
                        #endif
                    Text("Use the video format for direct files or the torrent format for an explicitly selected file in a torrent. Unidentified files and provider-selected links use the usual previews.")
                        #if os(tvOS)
                        .focusable()
                        #endif
                    Text("Use consecutive cues from zero to the video duration, with two to 400 equal tiles up to 640 × 360 in row order. Each cue names the matching JPEG.")
                        #if os(tvOS)
                        .focusable()
                        #endif
                    Text(verbatim: "WEBVTT\n\nNOTE VORTX-EDITION-V1 EDITION JPEG\n\n00:00:00.000 --> 00:00:10.000\n2.jpg#xywh=0,0,160,90\n\n00:00:10.000 --> 00:00:20.000\n2.jpg#xywh=160,0,160,90")
                        .font(.body.monospaced())
                        #if os(tvOS)
                        .focusable()
                        #endif
                } else {
                    Text("Open these settings with an active adult profile to choose a server.")
                }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { address = ""; viewer = HostedPreviewConsent.Viewer.current() }
        .onDisappear { address = ""; viewer = nil }
    }
}

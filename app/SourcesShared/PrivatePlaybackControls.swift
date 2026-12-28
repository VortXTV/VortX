import SwiftUI

/// Owns the confirmation, before any provider resolution or player/account binding. The source
/// lifetime ends when the detail disappears. Only the viewer lifetime follows the full-screen player.
@MainActor
struct PrivatePlaybackOffer {
    let session: PrivatePlaybackSession?
    private let sourceCurrent: SourcePlayerChoicePolicy.Handoff.Check?
    private let present: @MainActor (PrivatePlaybackSession) -> Bool

    init(stream: CoreStream, url: URL, sourceCurrent: SourcePlayerChoicePolicy.Handoff.Check?,
         present: @escaping @MainActor (PrivatePlaybackSession) -> Bool) {
        self.sourceCurrent = sourceCurrent
        self.present = present
        let target = PlaybackMutationTarget.capture(core: CoreBridge.shared)
        session = PrivatePlaybackSession(stream: stream, url: url) {
            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
            let cast = GoogleCastManager.shared.state
            guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
            #endif
            let profiles = ProfileStore.shared
            return profiles.active?.isKids == false && !profiles.needsPicker
                && profiles.pickerPresentation().pinChallenge == nil
                && target.stillOwnsCurrentContext(core: CoreBridge.shared)
                && !WatchPartyLobby.shared.connected
        }
    }

    var available: Bool { session != nil && sourceCurrent != nil }

    func start() -> Bool {
        guard let session, session.claim(routeCurrent: sourceCurrent?() == true) else { return false }
        guard !FullscreenPlaybackGate.shared.playerActive, present(session) else { session.end(); return false }
        return true
    }
}

private struct PrivatePlaybackPrompt: ViewModifier {
    @Binding var offer: PrivatePlaybackOffer?
    @State private var changed = false

    func body(content: Content) -> some View {
        content.alert("Private playback", isPresented: Binding(
            get: { offer != nil }, set: { if !$0 { offer = nil } }
        ), presenting: offer) { choice in
            if choice.available {
                Button("Play privately") { changed = !choice.start() }
                Button("Cancel", role: .cancel) { choice.session?.end() }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { choice in
            if choice.available {
                Text("Play from the beginning. VortX won’t save progress, history or source choices. Close the player to end the session. Next, in-app casting, external players and Watch Party are off. Providers can still see requests. System audio and screen mirroring are unchanged.")
            } else {
                Text("Use a direct video link with an unlocked adult profile. Leave Watch Party and stop casting first. This picker can’t use servers, transfers, downloads, queues or tracker offers. For eligible local files, open Offline and choose Match local videos.")
            }
        }
        .alert("Private playback unavailable", isPresented: $changed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The source or viewer changed, or another play is in progress. Choose the source again.")
        }
    }
}

/// An end or viewer change invalidates the whole presentation. Nothing here can turn the
/// current playback into an ordinary tracked session. No session state is stored on disk.
private struct PrivatePlaybackLifetime: ViewModifier {
    let session: PrivatePlaybackSession
    let controlsVisible: Bool
    let close: @MainActor () -> Void
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        Group {
            if session.isCurrent {
                content
                    .overlay(alignment: .topTrailing) {
                        if !controlsVisible {
                            Label("Private playback", systemImage: "eye.slash.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.85), in: Capsule())
                                .padding()
                                .allowsHitTesting(false)
                                .accessibilityHint("Close the player to end private playback.")
                        }
                    }
            } else {
                Color.black.ignoresSafeArea().onAppear(perform: close)
            }
        }
        .onReceive(ProfileStore.shared.$activeID.removeDuplicates().dropFirst()) { _ in close() }
        .onReceive(WatchPartyLobby.shared.$connected) { joined in if joined { close() } }
        .task(id: phase) {
            // A same-profile sign-in or credential replacement need not publish a profile ID.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard session.isCurrent else { close(); return }
            }
        }
    }
}

extension View {
    func privatePlaybackPrompt(_ offer: Binding<PrivatePlaybackOffer?>) -> some View {
        modifier(PrivatePlaybackPrompt(offer: offer))
    }

    @ViewBuilder func privatePlaybackLifetime(_ session: PrivatePlaybackSession?, controlsVisible: Bool,
                                              close: @escaping @MainActor () -> Void) -> some View {
        if let session {
            modifier(PrivatePlaybackLifetime(session: session, controlsVisible: controlsVisible, close: close))
        } else {
            self
        }
    }
}

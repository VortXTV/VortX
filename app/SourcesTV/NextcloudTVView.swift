import Combine
import SwiftUI

/// Captured by the actual remote tap, before presenting the sheet. Reacquiring
/// a viewer by profile ID would allow a stale approval after a switch back.
@MainActor
struct NextcloudTVViewer: Identifiable {
    let id = UUID()
    let viewer: NetworkShareViewer
    let capability: CoreBridge.NativePlaybackReadCapability

    static func capture() -> Self? {
        let viewer = NetworkShareViewer.current()
        guard let capability = CoreBridge.shared.captureNativePlaybackReadCapability(viewer.target) else { return nil }
        let owner = Self(viewer: viewer, capability: capability)
        return owner.isCurrent ? owner : nil
    }

    func matches(_ roster: [UserProfile]) -> Bool {
        let active = roster.filter { $0.id == viewer.profile?.profileID }
        guard active.count == 1, let user = active.first, !user.isKids,
              roster.count <= 1 || ProfileStore.shared.pickedThisLaunch else { return false }
        return PreparedEpisodePickPolicy.ProfileLock(profileID: user.id, pin: user.pin, isKids: user.isKids) == viewer.profile
    }

    var isCurrent: Bool {
        let sync = VortXSyncManager.shared
        let credential = capability.binding.credential
        guard matches(ProfileStore.shared.profiles), viewer.permitsCaptions,
              capability.owns(viewer.target), capability.isCurrent(),
              viewer.profile?.profileID == capability.binding.profileID,
              case .account(let account) = credential.scope, sync.isSignedIn,
              sync.account?.id == account.uuidString.lowercased(), !sync.accountReconnectRequired,
              sync.accountRestoreState != .restoring, sync.accountRestoreState != .failed else { return false }
        return CredentialScopeRegistry.shared.isMigrationEligible(credential)
    }
}

struct NextcloudTVView: View {
    let viewer: NextcloudTVViewer
    @StateObject private var session: NextcloudTVSession
    @State private var address = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    init(viewer: NextcloudTVViewer) {
        self.viewer = viewer
        _session = StateObject(wrappedValue: NextcloudTVSession(admitted: { viewer.isCurrent }))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Nextcloud").screenTitleStyle()
                Text("Browse only. No playback or saved connection. Closing this screen forgets access on this TV.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if viewer.isCurrent && scene == .active {
                    content
                }
                Button("Disconnect and close") { close() }
                    .buttonStyle(ChipButtonStyle(selected: false))
                Text("To revoke the app password on the server, remove VortX for Apple TV in Nextcloud’s security settings.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
            .frame(width: 1140, alignment: .leading)
            .padding(Theme.Space.xl)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task {
            while !Task.isCancelled {
                session.checkLifetime()
                if case .retired = session.phase { close(); return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .onReceive(ProfileStore.shared.$activeID.dropFirst()) { if $0 != viewer.viewer.profile?.profileID { close() } }
        .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst()) { if !$0 { close() } }
        .onReceive(ProfileStore.shared.$profiles.dropFirst()) { roster in
            if !viewer.matches(roster) { close() }
        }
        .onReceive(CoreBridge.shared.$nativePlaylistChangeRevision.dropFirst()) { _ in session.checkLifetime() }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in session.checkLifetime() }
        .onReceive(VortXSyncManager.shared.$isSignedIn.dropFirst()) { if !$0 { close() } }
        .onReceive(VortXSyncManager.shared.$account.dropFirst()) {
            if $0?.id != viewer.capability.binding.credential.scope.keychainOwnerID { close() }
        }
        .onReceive(VortXSyncManager.shared.$accountRestoreState.dropFirst()) {
            if $0 == .restoring || $0 == .failed { close() }
        }
        .onChange(of: scene) { _, phase in if phase != .active { close() } }
        .onDisappear { session.retire(); address = "" }
        .onExitCommand {
            if case .listing(let listing) = session.phase, listing.canGoUp {
                session.browse(.up, listing: listing.id)
            } else { close() }
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .entry, .failed, .expired:
            if case .failed = session.phase {
                Text("Access denied or unavailable. Check the server address and approve a new connection.")
                    .foregroundStyle(Theme.Palette.danger)
            } else if case .expired = session.phase {
                Text("This session expired. Approve again to reconnect.")
            }
            Text("Enter the HTTPS address of a server you trust, including its installation folder. Sign in only on your phone.")
            TextField("https://cloud.example.org/nextcloud", text: $address)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(Theme.Space.sm)
                .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            Button("Get approval code") { session.connect(address) }
                .buttonStyle(PrimaryActionStyle())
                .disabled(NextcloudTVSession.instance(address) == nil)
        case .working:
            ProgressView()
        case .scan(let login):
            if let image = QRCodeImage.make(login) {
                Text("Scan with your phone, confirm the server and grant access within five minutes.")
                Text(verbatim: address).font(Theme.Typography.label).lineLimit(2)
                Image(decorative: image, scale: 1).resizable().interpolation(.none)
                    .frame(width: 360, height: 360).padding(24).background(.white)
                    .accessibilityLabel("Nextcloud sign-in QR code")
            } else {
                Text("Couldn’t display the code. Close this screen and try again.").onAppear { session.retire() }
            }
        case .approved:
            Text("Connected for 15 minutes. No folder selected yet.")
            Button("Choose a folder") { session.chooseFolder() }.buttonStyle(PrimaryActionStyle())
        case .listing(let listing):
            Text(verbatim: listing.title).font(Theme.Typography.sectionTitle)
            HStack {
                if listing.canGoUp {
                    Button("Up one folder") { session.browse(.up, listing: listing.id) }
                }
                if listing.choosing {
                    Button("Use this folder") { session.browse(.choose, listing: listing.id) }
                }
                Button("Refresh") { session.browse(.refresh, listing: listing.id) }
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            if listing.entries.isEmpty { Text("No folders or videos in this folder.") }
            LazyVStack(alignment: .leading) {
                ForEach(listing.entries) { entry in
                    if entry.isFolder {
                        Button { session.browse(.open(entry), listing: listing.id) } label: {
                            Label(entry.name, systemImage: "folder.fill").lineLimit(1)
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    } else {
                        Label(entry.name, systemImage: "film").lineLimit(1).focusable()
                    }
                }
            }
        case .retired:
            EmptyView()
        }
    }

    private func close() {
        session.retire()
        address = ""
        dismiss()
    }
}

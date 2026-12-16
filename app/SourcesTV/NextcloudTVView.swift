import Combine
import SwiftUI

/// Captured by the actual remote tap, before presenting the sheet. Reacquiring
/// a viewer by profile ID would allow a stale approval after a switch back.
@MainActor
struct NextcloudTVViewer: Identifiable {
    let id = UUID()
    let viewer: NetworkShareViewer
    let capability: CoreBridge.NativePlaybackReadCapability
    private let openedAsOwner: Bool

    static func capture() -> Self? {
        let viewer = NetworkShareViewer.current()
        guard let capability = CoreBridge.shared.captureNativePlaybackReadCapability(viewer.target) else { return nil }
        let owner = Self(viewer: viewer, capability: capability,
                         openedAsOwner: ProfileStore.shared.active?.isOwner == true)
        return owner.isCurrent ? owner : nil
    }

    func matches(_ roster: [UserProfile]) -> Bool {
        let active = roster.filter { $0.id == viewer.profile?.profileID }
        let owners = roster.filter(\.isOwner)
        let profileID = capability.binding.profileID
        guard active.count == 1, let user = active.first, !user.isKids, user.isOwner == openedAsOwner,
              openedAsOwner == (capability.facadeBinding.scope.ownerProfileID == profileID.uuidString),
              !openedAsOwner || (owners.count == 1 && owners.first?.id == profileID),
              roster.count <= 1 || ProfileStore.shared.pickedThisLaunch else { return false }
        return PreparedEpisodePickPolicy.ProfileLock(profileID: user.id, pin: user.pin, isKids: user.isKids) == viewer.profile
    }

    private var isLinkedOwner: Bool { openedAsOwner && isCurrent }

    func makeSession() -> NextcloudTVSession {
        // Keep the temporary adult browser separate. Only an explicitly linked owner can
        // inspect an existing grant or ask the TV to retain a new one.
        guard isLinkedOwner, case .account(let account) = capability.binding.credential.scope else {
            return NextcloudTVSession(admitted: { isCurrent })
        }
        let access = NextcloudTVAccess(account: account, profile: capability.binding.profileID,
                                       owns: { isLinkedOwner })
        return NextcloudTVSession(admitted: { isLinkedOwner }, access: access)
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
    @State private var confirmingRevocation = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    init(viewer: NextcloudTVViewer) {
        self.viewer = viewer
        _session = StateObject(wrappedValue: viewer.makeSession())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Nextcloud").screenTitleStyle()
                Text(session.remembered
                     ? "Saved for your owner profile on this Apple TV. Each browsing session lasts 15 minutes."
                     : "Browse only. Closing this screen ends the session. Nothing is saved unless you choose to remember it.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if viewer.isCurrent && scene == .active {
                    if let notice = session.notice {
                        switch notice {
                        case .storage:
                            Text("Can’t verify the saved connection. Reopen this screen and try again.").foregroundStyle(Theme.Palette.danger)
                        case .saved:
                            Text("Connection saved on this Apple TV.")
                        case .forgotten:
                            Text("Connection removed from this Apple TV.")
                        case .revoked:
                            Text("Nextcloud confirmed that this app password was revoked.")
                        case .unconfirmed:
                            Text("Access removed locally. If Nextcloud does not confirm revocation, remove the app password in its security settings.")
                        }
                    }
                    content
                    if session.canRemember {
                        Text("Save the app password for this owner profile on this Apple TV only. Other devices won’t receive it.")
                            .font(Theme.Typography.label)
                        Button("Remember on this Apple TV") { session.remember() }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                    if session.remembered {
                        Button("Forget on this Apple TV") { session.forget() }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                    if session.canRevoke {
                        Button("Revoke app password…") { confirmingRevocation = true }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
                Button("Close") { close() }
                    .buttonStyle(ChipButtonStyle(selected: false))
                Text("To revoke the app password on the server, remove VortX for Apple TV in Nextcloud’s security settings.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
            .frame(width: 1140, alignment: .leading)
            .padding(Theme.Space.xl)
        }
        .vortxDialogSurface()
        .confirmationDialog("Revoke this Nextcloud app password?", isPresented: $confirmingRevocation,
                            titleVisibility: .visible) {
            Button("Revoke app password", role: .destructive) { session.revoke() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes access from this TV and asks Nextcloud to revoke this app password. Sign in again with your phone to reconnect.")
        }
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
                Text("Access denied or unavailable. Check the server and try again.")
                    .foregroundStyle(Theme.Palette.danger)
            } else if case .expired = session.phase {
                Text("This browsing session has expired.")
            }
            if session.remembered {
                Button("Reconnect to Nextcloud") { session.reconnect() }
                    .buttonStyle(PrimaryActionStyle())
            } else {
                Text("Enter the HTTPS address of a server you trust, including its installation folder. Sign in only on your phone.")
                TextField("https://cloud.example.org/nextcloud", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(Theme.Space.sm)
                    .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                Button("Get approval code") { session.connect(address) }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(NextcloudTVSession.instance(address) == nil)
            }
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

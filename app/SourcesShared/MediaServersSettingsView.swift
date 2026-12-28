import SwiftUI

/// Shared Settings screen to connect and manage personal media servers (Plex, Jellyfin, Emby). ONE file
/// mounted by BOTH the tvOS and iOS/iPad/Mac settings screens, so the feature reaches every Apple surface by
/// construction (settings parity). Mirrors `DebridKeysView` (ScrollView + card list) and reuses the Trakt
/// card's code+QR pairing shape, kept LOCAL here (a small `MSPairingPanel`) rather than de-privatizing the
/// laneCD component, so this lane touches no merged file.
///
/// DORMANT: with no server connected the app makes zero media-server network calls anywhere; this screen is
/// the only surface that mentions the feature. The add flows are the only place a network call originates
/// until a server exists.
struct MediaServersSettingsView: View {
    var addFirst = false
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared

    var body: some View {
        MSAccountSettings(store: MediaServerStore.shared, addFirst: addFirst).id(MediaServerOwner.current)
    }
}

private struct MSAccountSettings: View {
    @ObservedObject var store: MediaServerStore
    let addFirst: Bool
    @State private var adding: MediaServerKind?
    @State private var syncLogins = MediaServerStore.shared.syncLogins
    @State private var rememberEditions = false
    @State private var editionSaveFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Media servers").screenTitleStyle()
                Text("Connect your own Plex, Jellyfin, or Emby server to play what you already own straight from your box. This device keeps server logins in the Keychain for your signed-in VortX account. Your servers rank against your other sources in Source Order.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                Text("A VortX profile PIN only unlocks this profile. It does not switch Plex Home users or change server permissions.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if let owner = MediaServerOwner.current, store.isCurrent {
                    if addFirst { addControls(owner) }
                    if store.servers.isEmpty {
                        Text("If you connected a server before this update, sign in again to confirm its owner.")
                            .font(Theme.Typography.label)
                    }
                    Toggle("Sync server logins to my VortX account", isOn: $syncLogins)
                        .tint(Theme.Palette.accent)
                        .onValueChange(of: syncLogins) { if owner == MediaServerOwner.current { store.syncLogins = $0 } }

                    Toggle("Look up server posters on Home", isOn: Binding(
                        get: { store.showHomePosters },
                        set: { if owner == MediaServerOwner.current { store.showHomePosters = $0 } }))
                        .tint(Theme.Palette.accent)
                    Text("Send IMDb IDs and title types to Cinemeta for Recently Added posters. Turn this off to show server titles only for this account on this device.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

                    if ServerEditionPlayback.shared.enabled(owner) ||
                        (ServerEditionPlayback.shared.available && store.servers.contains(where: { !$0.needsReauth })) {
                        Toggle("Remember server versions on this device", isOn: Binding(
                            get: { rememberEditions },
                            set: { next in
                                guard owner == MediaServerOwner.current else { return }
                                editionSaveFailed = !ServerEditionPlayback.shared.setEnabled(next, for: owner)
                                rememberEditions = ServerEditionPlayback.shared.enabled(owner)
                            }))
                            .tint(Theme.Palette.accent)
                            .onAppear { rememberEditions = ServerEditionPlayback.shared.enabled(owner) }
                        Text("Resume the exact file after restarting VortX. If it changes, choose a version again. Turning this off clears saved versions for this profile.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        if editionSaveFailed {
                            Text("Couldn’t save the version preference. Try again.")
                                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                        }
                    }

                    ServerLibraryLinks()

                    ForEach(store.servers) { record in
                        MSServerCard(record: record, owner: owner) { if owner == MediaServerOwner.current { store.remove(id: record.id) } }
                    }

                    if !addFirst { addControls(owner) }
                } else {
                    Text("Media servers require an unlocked adult profile on the main account.")
                        .font(Theme.Typography.label)
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onValueChange(of: MediaServerOwner.current) { _ in adding = nil }
    }

    @ViewBuilder private func addControls(_ owner: MediaServerOwner) -> some View {
        if let kind = adding {
            MSAddServerFlow(owner: owner, kind: kind, onDone: { adding = nil }, onCancel: { adding = nil }).id(owner)
        } else {
            addSection
        }
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(store.servers.isEmpty ? "Add a server" : "Add another server")
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            HStack(spacing: Theme.Space.sm) {
                kindButton(.plex, "Plex")
                kindButton(.jellyfin, "Jellyfin")
                kindButton(.emby, "Emby")
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private func kindButton(_ kind: MediaServerKind, _ label: String) -> some View {
        Button(label) { adding = kind }
            .buttonStyle(ChipButtonStyle(selected: false))
    }
}

// MARK: - Server card

private struct MSServerCard: View {
    let record: MediaServerRecord
    let owner: MediaServerOwner
    let onRemove: () -> Void
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text(MediaServerAuth.safeLabel(record.name, token: MediaServerStore.shared.token(for: record.id) ?? "") ?? kindLabel).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                Spacer()
                Text(kindLabel).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
                Circle()
                    .fill(record.needsReauth ? Theme.Palette.danger : Theme.Palette.accent)
                    .frame(width: 9, height: 9)
            }
            if let url = record.urls.first.flatMap(MediaServerResolve.normalizedBase), let host = URL(string: url)?.host {
                Text(host).font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1).minimumScaleFactor(0.7)
            }
            if record.needsReauth {
                Text("Sign in again to use this server.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
            }
            if owner == MediaServerOwner.watchOwner, case .native(let binding?) = owner.target,
               let key = MediaServerStore.shared.watchKey(record, profile: binding.profileID) {
                MSWatchedSetting(key: key, record: record, owner: owner).id(key)
            }
            if confirmRemove {
                HStack(spacing: Theme.Space.sm) {
                    Button("Remove server") { onRemove() }.buttonStyle(ChipButtonStyle(selected: false))
                    Button("Keep") { confirmRemove = false }.buttonStyle(ChipButtonStyle(selected: false))
                }
            } else {
                Button("Remove") { confirmRemove = true }.buttonStyle(ChipButtonStyle(selected: false))
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private var kindLabel: String {
        switch record.kind {
        case .plex: return "Plex"
        case .jellyfin: return "Jellyfin"
        case .emby: return "Emby"
        }
    }
}

private struct MSWatchedSetting: View {
    let key: String
    let record: MediaServerRecord
    let owner: MediaServerOwner
    @AppStorage private var grant: String?

    init(key: String, record: MediaServerRecord, owner: MediaServerOwner) {
        self.key = key
        self.record = record
        self.owner = owner
        _grant = AppStorage(key)
    }

    var body: some View {
        Toggle("Sync watched status", isOn: Binding(get: { grant != nil }, set: { enabled in
            guard owner == MediaServerOwner.watchOwner, owner.allows(record.id),
                  case .native(let binding?) = owner.target,
                  MediaServerStore.shared.watchKey(record, profile: binding.profileID) == key else { return }
            if enabled != (grant != nil) {
                UserDefaults.standard.removeObject(forKey: key + ".marks")
                grant = enabled ? UUID().uuidString : nil
            }
        }))
        .tint(Theme.Palette.accent)
        Text("While you play a matching Jellyfin file, sync watched and unwatched changes both ways for this profile on this device. Resume positions stay separate.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
    }
}

// MARK: - Local pairing panel (code + QR), kept local so this lane touches no merged file

private struct MSPairingPanel: View {
    let code: String
    let url: String
    let instruction: String
    let qr: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let qr {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white).frame(width: 180, height: 180)
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable().scaledToFit().frame(width: 156, height: 156)
                }
            }
            Text(code)
                .font(.system(size: 34, weight: .heavy, design: .monospaced))
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(instruction).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Text(url).font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

// MARK: - Add-server flow (per kind)

private struct MSAddServerFlow: View {
    let owner: MediaServerOwner
    let kind: MediaServerKind
    let onDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            switch kind {
            case .plex:     MSPlexAddFlow(owner: owner, onDone: onDone)
            case .jellyfin: MSJellyfinAddFlow(owner: owner, onDone: onDone)
            case .emby:     MSEmbyAddFlow(owner: owner, onDone: onDone)
            }
            Button("Cancel") { onCancel() }.buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }
}

// MARK: Plex add flow

private struct MSPlexAddFlow: View {
    let owner: MediaServerOwner
    let onDone: () -> Void
    @State private var pin: MediaServerAuth.PlexPin?
    @State private var qr: CGImage?
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var candidates: [PlexServerCandidate] = []
    @State private var accountToken: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Plex").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            if !candidates.isEmpty {
                Text("Choose a server to connect.").font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                ForEach(candidates) { c in
                    Button(c.name) { pick(c) }.buttonStyle(ChipButtonStyle(selected: false))
                }
            } else if let pin {
                MSPairingPanel(code: pin.code, url: pin.linkURL,
                               instruction: "On plex.tv/link, enter this code to connect your Plex account.", qr: qr)
                if !status.isEmpty { Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary) }
            } else {
                Text("Link your Plex account, then pick a server. Your VortX device shows up as a signed-in device on plex.tv.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                Button("Connect Plex") { start() }.buttonStyle(PrimaryActionStyle())
            }
            if let errorMessage { Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger) }
        }
        .onDisappear { task?.cancel() }
    }

    private func start() {
        guard owner == MediaServerOwner.current else { return }
        task?.cancel(); errorMessage = nil; status = "Requesting a code…"
        task = Task { @MainActor in
            do {
                let p = try await MediaServerAuth.plexRequestPin()
                guard !Task.isCancelled, owner == MediaServerOwner.current else { return }
                pin = p; qr = QRCodeImage.make(p.linkURL); status = "Waiting for you to authorize…"
                let token = try await MediaServerAuth.plexPollForToken(pin: p)
                guard !Task.isCancelled, owner == MediaServerOwner.current else { return }
                accountToken = token; status = "Finding your servers…"
                let found = try await MediaServerAuth.plexDiscoverServers(accountToken: token)
                guard !Task.isCancelled, owner == MediaServerOwner.current else { return }
                if found.count == 1 { pick(found[0]); return }
                candidates = found; pin = nil; qr = nil; status = ""
                if found.isEmpty { errorMessage = "Could not verify a Plex Media Server. Check that it is online and try again." }
            } catch {
                guard !Task.isCancelled, owner == MediaServerOwner.current else { return }
                errorMessage = (error as? MediaServerAuthError)?.errorDescription
                pin = nil; qr = nil; status = ""
            }
        }
    }

    private func pick(_ c: PlexServerCandidate) {
        guard task?.isCancelled == false, owner == MediaServerOwner.current else { return }
        let record = MediaServerRecord(name: c.name, kind: .plex, urls: c.urls, userId: "", machineId: c.machineId)
        guard MediaServerStore.shared.add(record, token: c.accessToken, plexAccountToken: accountToken) else {
            errorMessage = "Could not securely save this server. Please sign in again."
            return
        }
        onDone()
    }
}

// MARK: Jellyfin add flow

private struct MSJellyfinAddFlow: View {
    let owner: MediaServerOwner
    let onDone: () -> Void
    @State private var base = ""
    @State private var phase: Phase = .url
    @State private var qc: MediaServerAuth.QuickConnectInit?
    @State private var username = ""
    @State private var password = ""
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    private enum Phase { case url, quickConnect, password }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Jellyfin").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            switch phase {
            case .url:
                serverField
                Button("Continue") { beginQuickConnect() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(MediaServerResolve.normalizedBase(base) == nil)
            case .quickConnect:
                if let qc {
                    MSPairingPanel(code: qc.code, url: base,
                                   instruction: "In your Jellyfin app or web, open Quick Connect and enter this code.", qr: nil)
                }
                if !status.isEmpty { Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary) }
                Button("Use username & password instead") { phase = .password; task?.cancel() }
                    .buttonStyle(ChipButtonStyle(selected: false))
            case .password:
                credentialFields
                Button("Sign in") { signInPassword() }.buttonStyle(PrimaryActionStyle())
                    .disabled(username.isEmpty || password.isEmpty)
            }
            if let errorMessage { Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger) }
        }
        .onDisappear { task?.cancel() }
        .onValueChange(of: base) { _ in task?.cancel() }
    }

    private var serverField: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            TextField("http://192.168.1.10:8096", text: $base)
                .font(.system(size: 15, design: .monospaced))
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                #endif
            Text("Your Jellyfin server address.").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
        }
    }

    private var credentialFields: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            TextField("Username", text: $username)
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            SecureField("Password", text: $password)
                #if os(iOS)
                .textContentType(.password)
                #endif
        }
    }

    private func beginQuickConnect() {
        guard owner == MediaServerOwner.current, let root = MediaServerResolve.normalizedBase(base) else { return }
        task?.cancel(); errorMessage = nil; status = "Checking Quick Connect…"
        task = Task { @MainActor in
            let enabled = await MediaServerAuth.jellyfinQuickConnectEnabled(base: root)
            guard current(root) else { return }
            guard enabled else { phase = .password; status = ""; return }
            do {
                let pair = try await MediaServerAuth.jellyfinInitiateQuickConnect(base: root)
                guard current(root) else { return }
                qc = pair; phase = .quickConnect; status = "Checking approval…"
                let result = try await MediaServerAuth.jellyfinAwaitQuickConnect(base: root, secret: pair.secret) {
                    if current(root) { status = "Quick Connect approval pending." }
                }
                finish(result, root: root)
            } catch {
                guard current(root) else { return }
                phase = .password; status = ""; errorMessage = (error as? MediaServerAuthError)?.errorDescription
            }
        }
    }

    private func current(_ root: String) -> Bool {
        !Task.isCancelled && owner == MediaServerOwner.current && root == MediaServerResolve.normalizedBase(base)
    }

    private func signInPassword() {
        guard owner == MediaServerOwner.current, let root = MediaServerResolve.normalizedBase(base) else { return }
        task?.cancel(); errorMessage = nil; status = "Signing in…"
        task = Task { @MainActor [username, password] in
            do {
                let result = try await MediaServerAuth.jellyfinAuthByPassword(base: root, username: username, password: password)
                finish(result, root: root)
            } catch {
                guard current(root) else { return }
                status = ""; errorMessage = (error as? MediaServerAuthError)?.errorDescription
            }
        }
    }

    private func finish(_ result: MediaServerAuthResult, root: String) {
        guard current(root) else { return }
        guard MediaServerResolve.validID(result.userId) else { errorMessage = "The server did not identify the signed-in user."; return }
        let name = result.serverName ?? URL(string: root)?.host ?? "Jellyfin"
        let prior = MediaServerStore.shared.servers.first {
            $0.needsReauth && $0.kind == .jellyfin && $0.urls.first == root &&
                $0.userId == result.userId && $0.machineId == result.serverId
        }
        let record = MediaServerRecord(id: prior?.id ?? UUID(), name: name, kind: .jellyfin, urls: [root],
                                       userId: result.userId, machineId: result.serverId)
        guard MediaServerStore.shared.add(record, token: result.accessToken) else {
            errorMessage = "Could not securely save this server. Please sign in again."
            return
        }
        onDone()
    }
}

// MARK: Emby add flow

private struct MSEmbyAddFlow: View {
    let owner: MediaServerOwner
    let onDone: () -> Void
    @State private var base = ""
    @State private var username = ""
    @State private var password = ""
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Emby").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                TextField("http://192.168.1.10:8096", text: $base)
                    .font(.system(size: 15, design: .monospaced))
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    #endif
                TextField("Username", text: $username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                SecureField("Password", text: $password)
                    #if os(iOS)
                    .textContentType(.password)
                    #endif
            }
            Button("Sign in") { signIn() }.buttonStyle(PrimaryActionStyle())
                .disabled(MediaServerResolve.normalizedBase(base) == nil || username.isEmpty)
            if !status.isEmpty { Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary) }
            if let errorMessage { Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger) }
        }
        .onDisappear { task?.cancel() }
        .onValueChange(of: base) { _ in task?.cancel() }
    }

    private func signIn() {
        guard owner == MediaServerOwner.current, let root = MediaServerResolve.normalizedBase(base) else { return }
        task?.cancel(); errorMessage = nil; status = "Signing in…"
        task = Task { @MainActor [username, password] in
            do {
                let result = try await MediaServerAuth.embyAuthByPassword(base: root, username: username, password: password)
                guard !Task.isCancelled, owner == MediaServerOwner.current,
                      MediaServerResolve.normalizedBase(base) == root else { return }
                let name = result.serverName ?? URL(string: root)?.host ?? "Emby"
                let record = MediaServerRecord(name: name, kind: .emby, urls: [root], userId: result.userId, machineId: result.serverId)
                guard MediaServerStore.shared.add(record, token: result.accessToken) else {
                    errorMessage = "Could not securely save this server. Please sign in again."
                    return
                }
                onDone()
            } catch {
                guard !Task.isCancelled, owner == MediaServerOwner.current else { return }
                status = ""; errorMessage = (error as? MediaServerAuthError)?.errorDescription
            }
        }
    }
}

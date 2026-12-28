import SwiftUI

/// Manage IPTV playlists: add an M3U URL or an Xtream Codes login (with an optional XMLTV EPG URL), list the
/// installed playlists, and remove them. Adding registers the source with the hosted converter worker, which
/// returns a slug; the app then installs `https://iptv.vortx.tv/c/<slug>/manifest.json` as a normal Stremio
/// add-on, so its channels appear in the existing Live tab with NO new playback code. Removing uninstalls the
/// add-on and asks the converter to revoke the link. Signing out does not revoke it.
struct IPTVSettingsView: View {
    @ObservedObject private var store = IPTVPlaylistStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var challenge: LivePINRequest?
    @State private var unavailable = false

    var body: some View {
        Group {
            if LiveStationPrivacy.settingsLocked, profiles.active?.isOwner == true, !profiles.needsPicker {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text("Live TV (IPTV)").screenTitleStyle()
                        Text("The Main PIN is required to view or change playlist settings on this device.")
                        Button("Unlock playlist settings") { begin() }.buttonStyle(PrimaryActionStyle())
                    }.padding(Theme.Space.lg)
                }
            } else {
                IPTVPlaylistPanel(approval: nil, begin: begin)
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .sheet(item: $challenge) { request in
            LiveOwnerGate(request: request) {
                if request.previous?.settingsLocked == true {
                    IPTVPlaylistPanel(approval: request, begin: begin)
                } else {
                    LiveSettingsConfirmation(request: request)
                }
            }
        }
        .alert("Set a PIN for Main in Profiles, then reopen Live TV settings after sign-in finishes.", isPresented: $unavailable) {
            Button("Done", role: .cancel) {}
        }
    }

    private func begin() {
        let opened = store.playlists
        challenge = LivePINRequest(.settings, inventoryCurrent: { store.playlists == opened })
        unavailable = challenge == nil
    }
}

private struct LiveSettingsConfirmation: View {
    let request: LivePINRequest
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            if request.previous == nil {
                Text("Live TV locks could not be read. Resetting removes all channel and settings locks for this account on this device.")
                Button("Reset damaged Live TV locks", role: .destructive) {
                    if request.resetDamagedPolicy() { dismiss() } else { failed = true }
                }
            } else {
                Text("Require the Main PIN for IPTV settings on this device. Live add-on changes, channel layout and backup editing will be unavailable until you turn off this setting.")
                Button("Lock playlist settings") {
                    if request.setSettingsLock(true) { dismiss() } else { failed = true }
                }.buttonStyle(PrimaryActionStyle())
            }
            Button("Cancel") { dismiss() }.buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(Theme.Space.lg)
        .alert("Couldn’t save Live TV locks. Open the controls again.", isPresented: $failed) {
            Button("Done") { dismiss() }
        }
    }
}

private struct IPTVPlaylistPanel: View {
    let approval: LivePINRequest?
    let begin: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDisable = false
    @State private var failed = false
    @ObservedObject private var store = IPTVPlaylistStore.shared
    @VisibleCore private var core
    @ObservedObject private var profiles = ProfileStore.shared

    private enum Kind: String, CaseIterable, Identifiable {
        case m3u
        case xtream
        var id: String { rawValue }
        var label: String {
            switch self {
            case .m3u: return String(localized: "M3U URL")
            case .xtream: return String(localized: "Xtream login")
            }
        }
    }

    @State private var kind: Kind = .m3u
    @State private var name = ""
    @State private var m3uURL = ""
    @State private var xtreamHost = ""
    @State private var xtreamUser = ""
    @State private var xtreamPass = ""
    @State private var xmltvURL = ""

    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var removingSlug: String?
    @State private var pendingRemovalIDs = Set<String>()
    @State private var pendingRegistrations: [IPTVPlaylist.Registration]? = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Live TV (IPTV)").screenTitleStyle()
                Text("VortX’s converter keeps your M3U link or Xtream login and optional XMLTV guide link to provide channels. This device also saves a copy.\n\nProfiles and devices that share your add-ons can use the playlist link. An encrypted account restore may include login details. Signing out does not revoke the link. Remove the playlist here in Main to request revocation.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                if profiles.active?.isOwner == true, profiles.active?.isKids == false, !profiles.needsPicker,
                   approved {
                    LiveGuideSettingsButton(approval: approval)
                        .disabled(isWorking || removingSlug != nil)
                    if let approval {
                        Button("Done") { dismiss() }
                        Text("This screen locks again after two minutes or when you leave.")
                            .font(Theme.Typography.label)
                        Button("Turn off playlist protection") { confirmDisable = true }
                            .disabled(isWorking || removingSlug != nil)
                            .confirmationDialog("Turn off playlist protection on this device?", isPresented: $confirmDisable,
                                                titleVisibility: .visible) {
                                Button("Turn off playlist protection", role: .destructive) {
                                    if approval.setSettingsLock(false) { dismiss() } else { failed = true }
                                }
                                Button("Cancel", role: .cancel) {}
                            }
                    } else {
                        Button("Lock playlist settings", action: begin)
                            .buttonStyle(ChipButtonStyle(selected: false))
                            .disabled(isWorking || removingSlug != nil)
                    }
                    if !store.playlists.isEmpty { installedSection }
                    registrationRecovery
                    addSection.disabled(isWorking)
                } else {
                    Text("Switch to Main to manage IPTV playlists.").font(Theme.Typography.body)
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .liveTVProfileBinding()
        .task(id: core.captureNativeAddonEditTarget()?.generation) {
            refreshRemovals(currentTarget())
        }
        .alert("Couldn’t save Live TV locks. Open the controls again.", isPresented: $failed) {
            Button("Done") { dismiss() }
        }
    }

    private var approved: Bool { approval?.permits(.settings) ?? !LiveStationPrivacy.settingsLocked }

    private func currentTarget() -> CoreBridge.NativeAddonEditTarget? {
        guard approved, var target = core.captureNativeAddonEditTarget() else { return nil }
        if let approval {
            target.liveSettingsApproval = { approval.permits(.settings) }
            target.liveRemovalCompletion = { approval.permitsConfirmedRemoval }
        }
        return target
    }

    @ViewBuilder private var registrationRecovery: some View {
        if let target = currentTarget(), let owner = core.nativePlaylistRemovalOwner(target) {
            if let pendingRegistrations {
                let mine = pendingRegistrations.filter { $0.belongs(to: owner) }
                if !mine.isEmpty {
                    Text("A playlist did not finish installing. Retry cleanup to revoke unused hosted links. Installed add-ons will be kept.")
                        .font(Theme.Typography.body)
                    Button("Retry cleanup", role: .destructive) {
                        retryRegistrations(mine, target: target)
                    }
                    .disabled(isWorking || removingSlug != nil)
                }
            } else {
                Text("Couldn’t check pending playlist cleanup. Unlock this device and reopen Main.")
                    .font(Theme.Typography.body)
            }
        }
    }

    private func retryRegistrations(_ pending: [IPTVPlaylist.Registration], target: CoreBridge.NativeAddonEditTarget) {
        guard !isWorking, removingSlug == nil, let first = pending.first else { return }
        removingSlug = first.slug
        errorMessage = nil
        Task { @MainActor in
            defer {
                removingSlug = nil
                refreshRemovals(currentTarget())
            }
            let complete = await IPTVPlaylistAdmission.retryRegistrations(pending, target: target, core: core, store: store)
            if !complete, !Task.isCancelled, core.nativeAddonEditTargetIsCurrent(target) {
                errorMessage = "Some links still need review. Check your connection and installed add-ons before retrying."
            }
        }
    }

    // MARK: Installed playlists

    @ViewBuilder private var installedSection: some View {
        let target = currentTarget()
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Your playlists").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ForEach(store.playlists, id: \.presentationID) { playlist in
                let pending = pendingRemovalIDs.contains(playlist.id)
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name).foregroundStyle(Theme.Palette.textPrimary)
                        Text(pending ? "Removal pending" : playlist.kind.label)
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
                    }
                    Spacer()
                    if removingSlug == playlist.id {
                        ProgressView()
                    } else {
                        Button(role: .destructive) {
                            remove(playlist, target: target)
                        } label: {
                            Image(systemName: pending ? "arrow.clockwise" : "trash")
                                .foregroundStyle(Theme.Palette.accent)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(pending ? "Retry removal" : "Remove playlist")
                        .disabled(isWorking || removingSlug != nil || target == nil)
                    }
                }
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .vortxSettingsCard()
            }
        }
    }

    private func refreshRemovals(_ target: CoreBridge.NativeAddonEditTarget?) {
        guard let target, let owner = core.nativePlaylistRemovalOwner(target),
              core.nativeAddonEditTargetIsCurrent(target) else {
            pendingRemovalIDs = []
            pendingRegistrations = []
            return
        }
        pendingRegistrations = store.pendingRegistrations(owner: owner)
        pendingRemovalIDs = Set(store.playlists.compactMap { item in
            guard IPTVPlaylistAdmission.isAbsent(item, core: core) else { return nil }
            switch store.removalPhase(item, owner: owner) {
            case .uninstalled, .revoked: return item.id
            default: return nil
            }
        })
    }

    // MARK: Add form

    @ViewBuilder private var addSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Add a playlist").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)

            #if os(tvOS)
            Picker("Type", selection: $kind) {
                ForEach(Kind.allCases) { k in Text(k.label).tag(k) }
            }
            .tint(Theme.Palette.accent)
            #else
            // Chips instead of the system segmented control, whose grey selection ignores the accent.
            VortXSegmented(options: Kind.allCases.map { .init(value: $0, title: LocalizedStringKey($0.label)) },
                           selection: $kind)
                .accessibilityLabel("Type")
            #endif

            field("Name (optional)", text: $name, placeholder: "My IPTV", secure: false, isURL: false)

            if kind == .m3u {
                field("M3U URL", text: $m3uURL, placeholder: "https://provider.example/playlist.m3u", secure: false, isURL: true)
            } else {
                field("Server URL", text: $xtreamHost, placeholder: "http://panel.example.com:8080", secure: false, isURL: true)
                field("Username", text: $xtreamUser, placeholder: "username", secure: false, isURL: false)
                field("Password", text: $xtreamPass, placeholder: "password", secure: true, isURL: false)
            }
            field("XMLTV EPG URL (optional)", text: $xmltvURL, placeholder: "https://provider.example/xmltv.php", secure: false, isURL: true)

            if let errorMessage {
                Text(errorMessage).font(Theme.Typography.label).foregroundStyle(.red)
            }

            Button {
                submit()
            } label: {
                HStack(spacing: Theme.Space.sm) {
                    if isWorking { ProgressView() }
                    Text(isWorking ? "Adding…" : "Add playlist")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.sm)
            }
            .buttonStyle(PrimaryActionStyle())
            .tint(Theme.Palette.accent)
            .disabled(isWorking || removingSlug != nil || !canSubmit)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private var canSubmit: Bool {
        switch kind {
        case .m3u: return !m3uURL.trimmingCharacters(in: .whitespaces).isEmpty
        case .xtream:
            return !xtreamHost.trimmingCharacters(in: .whitespaces).isEmpty
                && !xtreamUser.trimmingCharacters(in: .whitespaces).isEmpty
                && !xtreamPass.isEmpty
        }
    }

    @ViewBuilder private func field(_ title: String, text: Binding<String>, placeholder: String, secure: Bool, isURL: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .font(.system(size: 15, design: .monospaced))
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .keyboardType(isURL ? .URL : .default)
            #endif
        }
    }

    // MARK: Actions

    private func submit() {
        guard !isWorking, removingSlug == nil, profiles.active?.isOwner == true,
              let target = currentTarget(),
              let context = IPTVPlaylistAdmission.captureRegistration(core: core, store: store, presented: target) else {
            errorMessage = "Open Main and wait for your add-ons to load."
            return
        }
        errorMessage = nil
        isWorking = true
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedEPG = xmltvURL.trimmingCharacters(in: .whitespaces)
        let chosen = kind

        Task { @MainActor [m3uURL, xtreamHost, xtreamUser, xtreamPass] in
            defer {
                isWorking = false
                refreshRemovals(currentTarget())
            }
            guard context.target.permitsLiveSettings, core.nativePlaylistRemovalOwner(context.target) == context.owner,
                  core.nativeAddonEditTargetIsCurrent(context.target) else { return }
            let result: Result<IPTVConverterClient.Registration, IPTVConverterClient.ClientError>
            let credentials: IPTVCredentials
            switch chosen {
            case .m3u:
                let url = m3uURL.trimmingCharacters(in: .whitespaces)
                result = await IPTVConverterClient.registerM3U(url: url, xmltvURL: trimmedEPG.isEmpty ? nil : trimmedEPG, name: trimmedName.isEmpty ? nil : trimmedName)
                credentials = IPTVCredentials(m3uURL: url, xmltvURL: trimmedEPG.isEmpty ? nil : trimmedEPG)
            case .xtream:
                let host = xtreamHost.trimmingCharacters(in: .whitespaces)
                let user = xtreamUser.trimmingCharacters(in: .whitespaces)
                let password = xtreamPass
                result = await IPTVConverterClient.registerXtream(host: host, user: user, pass: password, xmltvURL: trimmedEPG.isEmpty ? nil : trimmedEPG, name: trimmedName.isEmpty ? nil : trimmedName)
                credentials = IPTVCredentials(xtreamHost: host, xtreamUser: user, xtreamPass: password, xmltvURL: trimmedEPG.isEmpty ? nil : trimmedEPG)
            }

            switch result {
            case .failure(let err):
                guard core.nativePlaylistRemovalOwner(context.target) == context.owner else { clearForm(); return }
                errorMessage = err.errorDescription
            case .success(let reg):
                let message = await IPTVPlaylistAdmission.install(slug: reg.slug, url: reg.manifestURL,
                                                                    context: context, core: core, store: store) { receipt in
                    let displayName = trimmedName.isEmpty ? defaultName(for: chosen) : trimmedName
                    let playlist = IPTVPlaylist(id: reg.slug, name: displayName, kind: chosen == .m3u ? .m3u : .xtream,
                                                transportUrl: reg.manifestURL, createdAt: Date())
                    return store.saveRegistration(receipt, playlist: playlist, credentials: credentials,
                                                  owner: context.owner) {
                        !Task.isCancelled && core.nativePlaylistRemovalOwner(context.target) == context.owner
                    }
                }
                guard core.nativePlaylistRemovalOwner(context.target) == context.owner else { clearForm(); return }
                if let message { errorMessage = message; return }
                VortXSyncManager.shared.requestSyncSoon()
                clearForm()
            }
        }
    }

    private func remove(_ playlist: IPTVPlaylist, target: CoreBridge.NativeAddonEditTarget?) {
        guard let target, !isWorking, removingSlug == nil else { return }
        errorMessage = nil
        removingSlug = playlist.id
        Task { @MainActor in
            defer { removingSlug = nil }
            if !(await IPTVPlaylistAdmission.remove(playlist, target: target, core: core, store: store)) {
                guard core.nativeAddonEditorIsCurrent(target) else { return }
                refreshRemovals(currentTarget())
                errorMessage = "Couldn’t confirm removal. Check your connection and retry from Main."
            } else {
                VortXSyncManager.shared.requestSyncSoon()
            }
        }
    }

    private func defaultName(for kind: Kind) -> String {
        kind == .m3u ? String(localized: "M3U playlist") : String(localized: "Xtream playlist")
    }

    private func clearForm() {
        name = ""; m3uURL = ""; xtreamHost = ""; xtreamUser = ""; xtreamPass = ""; xmltvURL = ""
        errorMessage = nil
    }
}

/// The playlist store is shared across profiles. A local row cannot authorise a worker
/// revocation by itself. Require the installed descriptor and Main's committed removal.
@MainActor private enum IPTVPlaylistAdmission {
    struct RegistrationContext {
        let target: CoreBridge.NativeAddonEditTarget
        let owner: Data
        fileprivate let occupied: Set<String>
    }

    private static var removalsInFlight = Set<String>()

    static func matches(slug: String, url: String) -> Bool {
        IPTVPlaylist.Registration.validSlug(slug) && url == "https://iptv.vortx.tv/c/\(slug)/manifest.json"
    }

    /// Nil means ambiguous. A different add-on identity can still share a converter capability.
    private static func converterSlug(_ raw: String) -> String? {
        guard let key = VortxNativeWebsiteAddonEdits.memberKey(raw),
              let url = URL(string: key), let host = url.host else { return nil }
        guard host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "iptv.vortx.tv"
        else { return "" }
        let parts = url.standardized.path(percentEncoded: false).split(separator: "/")
        guard !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\\") }) else { return nil }
        guard parts.count >= 2, parts[0] == "c" else { return "" }
        return String(parts[1])
    }

    static func isAbsent(_ playlist: IPTVPlaylist, core: CoreBridge, exceptExact: Bool = false) -> Bool {
        var skipped = false
        for row in core.addonsForManagement {
            if exceptExact && !skipped && row.transportUrl == playlist.transportUrl {
                skipped = true
                continue
            }
            guard let used = converterSlug(row.transportUrl), used != playlist.id else { return false }
        }
        return !exceptExact || skipped
    }

    /// Check both the pre-registration inventory and the current one. A response cannot turn
    /// a known slug into fresh rollback authority just because the old viewer disappeared.
    static func captureRegistration(core: CoreBridge, store: IPTVPlaylistStore,
                                    presented: CoreBridge.NativeAddonEditTarget? = nil) -> RegistrationContext? {
        guard let target = presented ?? core.captureNativeAddonEditTarget(), target.permitsLiveSettings,
              let owner = core.nativePlaylistRemovalOwner(target),
              store.pendingRegistrations(owner: owner) != nil else { return nil }
        var occupied = Set(store.playlists.map(\.id))
        func observe(_ url: String) -> Bool {
            guard let slug = converterSlug(url) else { return false }
            if !slug.isEmpty { occupied.insert(slug) }
            return true
        }
        guard store.playlists.allSatisfy({ observe($0.transportUrl) }),
              core.nativePlaylistInventoriesMatch(target, observe) else { return nil }
        return RegistrationContext(target: target, owner: owner, occupied: occupied)
    }

    private static func unused(_ receipt: IPTVPlaylist.Registration, owner: Data,
                               target: CoreBridge.NativeAddonEditTarget, core: CoreBridge, store: IPTVPlaylistStore) -> Bool {
        guard !Task.isCancelled, target.permitsLiveSettings, receipt.valid, receipt.belongs(to: owner),
              core.nativePlaylistRemovalOwner(target) == owner, core.nativeAddonEditTargetIsCurrent(target),
              store.pendingRegistrations(owner: owner)?.contains(receipt) == true,
              store.registrationSlotAvailable(receipt.slug) else { return false }
        func safe(_ url: String) -> Bool {
            guard let slug = converterSlug(url) else { return false }
            return slug != receipt.slug
        }
        return store.playlists.allSatisfy { safe($0.transportUrl) } && core.nativePlaylistInventoriesMatch(target, safe)
    }

    static func install(slug: String, url: String, context: RegistrationContext, core: CoreBridge,
                        store: IPTVPlaylistStore, save: (IPTVPlaylist.Registration) -> Bool) async -> String? {
        guard matches(slug: slug, url: url), !context.occupied.contains(slug),
              let receipt = IPTVPlaylist.Registration(slug: slug, owner: context.owner),
              removalsInFlight.insert(slug).inserted else {
            return "This playlist could not be matched to a new registration."
        }
        defer { removalsInFlight.remove(slug) }
        guard store.stageRegistration(receipt) else {
            return "Couldn’t safely record this registration. Nothing was installed or revoked."
        }
        let pending = "Review pending playlist cleanup in Main."
        guard unused(receipt, owner: context.owner, target: context.target, core: core, store: store) else { return pending }
        let outcome = await core.installAddonConfirmed(urlString: url, presented: context.target, requireExactIdentity: true)
        func stillOwned() -> Bool {
            !Task.isCancelled && core.nativePlaylistRemovalOwner(context.target) == context.owner
        }
        guard stillOwned(), store.pendingRegistrations(owner: context.owner)?.contains(receipt) == true else { return pending }
        switch outcome {
        case .installed:
            guard store.registrationSlotAvailable(slug), save(receipt) else { return pending }
            return nil
        case .alreadyInstalled:
            // This capability was in use. Discard only our local intent, never the installed add-on.
            _ = store.finishRegistration(receipt, owner: context.owner, isCurrent: stillOwned)
            return "This add-on is already installed. Its existing settings were kept."
        case .failed:
            return "Could not install this playlist. " + pending
        }
    }

    /// Explicit retry only. A late install, replacement, unknown inventory or other owner
    /// blocks rollback. Never infer permission to uninstall an add-on from a pending receipt.
    static func retryRegistrations(_ pending: [IPTVPlaylist.Registration], target: CoreBridge.NativeAddonEditTarget,
                                   core: CoreBridge, store: IPTVPlaylistStore) async -> Bool {
        guard let owner = core.nativePlaylistRemovalOwner(target) else { return false }
        var complete = true
        for receipt in pending {
            guard !Task.isCancelled, core.nativeAddonEditTargetIsCurrent(target),
                  core.nativePlaylistRemovalOwner(target) == owner else { return false }
            // A protected link must remain intact without blocking cleanup of later, unrelated links.
            if !(await retryRegistration(receipt, target: target, core: core, store: store)) {
                complete = false
            }
        }
        return complete
    }

    static func retryRegistration(_ receipt: IPTVPlaylist.Registration, target: CoreBridge.NativeAddonEditTarget,
                                  core: CoreBridge, store: IPTVPlaylistStore) async -> Bool {
        guard let owner = core.nativePlaylistRemovalOwner(target), receipt.belongs(to: owner),
              removalsInFlight.insert(receipt.slug).inserted else { return false }
        defer { removalsInFlight.remove(receipt.slug) }
        guard await core.nativePlaylistCleanupIsReady(target),
              unused(receipt, owner: owner, target: target, core: core, store: store),
              await IPTVConverterClient.revoke(slug: receipt.slug),
              unused(receipt, owner: owner, target: target, core: core, store: store) else { return false }
        return store.finishRegistration(receipt, owner: owner) {
            !Task.isCancelled && core.nativePlaylistRemovalOwner(target) == owner && core.nativeAddonEditTargetIsCurrent(target)
        }
    }

    static func remove(_ playlist: IPTVPlaylist, target: CoreBridge.NativeAddonEditTarget,
                       core: CoreBridge, store: IPTVPlaylistStore) async -> Bool {
        guard target.permitsLiveSettings, matches(slug: playlist.id, url: playlist.transportUrl),
              let owner = core.nativePlaylistRemovalOwner(target), core.nativeAddonEditTargetIsCurrent(target),
              store.playlists.filter({ $0.id == playlist.id }) == [playlist],
              removalsInFlight.insert(playlist.id).inserted else { return false }
        defer { removalsInFlight.remove(playlist.id) }
        func sameOwner() -> Bool {
            !Task.isCancelled && core.nativePlaylistRemovalOwner(target) == owner
        }
        let row = core.addonsForManagement.first { $0.transportUrl == playlist.transportUrl }
        func acknowledged() -> Bool {
            guard sameOwner() else { return false }
            if row != nil { return core.nativeAddonRemovalIsCurrent(playlist.transportUrl, target: target) }
            return core.nativeAddonEditTargetIsCurrent(target) && isAbsent(playlist, core: core)
        }
        if let row {
            guard isAbsent(playlist, core: core, exceptExact: true),
                  store.markRemoval(.requested, for: playlist, owner: owner, isCurrent: {
                sameOwner() && core.nativeAddonEditTargetIsCurrent(target)
            }), await core.uninstallAddonConfirmed(row, target: target),
                  store.markRemoval(.uninstalled, for: playlist, owner: owner, isCurrent: acknowledged)
            else { return false }
        }
        // A missing descriptor alone never authorises an operation against a converter slug.
        guard acknowledged(), let phase = store.removalPhase(playlist, owner: owner), phase != .requested else { return false }
        if phase == .uninstalled {
            // Never revoke after relock or expiry. The exact receipt remains
            // available for a new approved retry, even after native uninstall.
            let completion = row.flatMap { _ in target.liveRemovalCompletion }
            guard completion?() ?? target.permitsLiveSettings,
                  await IPTVConverterClient.revoke(slug: playlist.id),
                  store.markRemoval(.revoked, for: playlist, owner: owner, isCurrent: acknowledged)
            else { return false }
        }
        return store.finishRemoval(playlist, owner: owner, isCurrent: acknowledged)
    }
}

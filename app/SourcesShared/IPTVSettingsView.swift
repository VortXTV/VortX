import SwiftUI

/// Manage IPTV playlists: add an M3U URL or an Xtream Codes login (with an optional XMLTV EPG URL), list the
/// installed playlists, and remove them. Adding registers the source with the hosted converter worker, which
/// returns a slug; the app then installs `https://iptv.vortx.tv/c/<slug>/manifest.json` as a normal Stremio
/// add-on, so its channels appear in the existing Live tab with NO new playback code. Removing uninstalls the
/// add-on and revokes the slug server-side. Credentials stay in the Keychain (via `IPTVPlaylistStore`); only
/// the non-secret metadata is kept locally. Cross-platform (iOS / iPadOS / macOS / tvOS).
struct IPTVSettingsView: View {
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Live TV (IPTV)").screenTitleStyle()
                Text("Add an M3U playlist or an Xtream Codes login and its channels appear in your Live tab. Your details stay on this device and go only to VortX's converter over an encrypted connection. An optional XMLTV URL adds the now / next guide.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                if profiles.active?.isOwner == true, profiles.active?.isKids == false, !profiles.needsPicker {
                    if !store.playlists.isEmpty { installedSection }
                    addSection
                } else {
                    Text("Switch to Main to manage IPTV playlists.").font(Theme.Typography.body)
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    // MARK: Installed playlists

    @ViewBuilder private var installedSection: some View {
        let target = core.captureNativeAddonEditTarget()
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Your playlists").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ForEach(store.playlists) { playlist in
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
        .task(id: target?.generation) {
            refreshRemovals(target)
        }
    }

    private func refreshRemovals(_ target: CoreBridge.NativeAddonEditTarget?) {
        guard let target, let owner = core.nativePlaylistRemovalOwner(target),
              core.nativeAddonEditTargetIsCurrent(target) else { pendingRemovalIDs = []; return }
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
              let target = core.captureNativeAddonEditTarget(requirePublishedOrder: false) else {
            errorMessage = "Open Main and wait for your add-ons to load."
            return
        }
        errorMessage = nil
        isWorking = true
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedEPG = xmltvURL.trimmingCharacters(in: .whitespaces)
        let chosen = kind

        Task { @MainActor in
            defer { isWorking = false }
            guard core.nativeAddonEditorIsCurrent(target) else { return }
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

            guard core.nativeAddonEditorIsCurrent(target) else {
                errorMessage = "The profile changed. Reopen Main to add this playlist."
                return
            }
            switch result {
            case .failure(let err):
                errorMessage = err.errorDescription
            case .success(let reg):
                if let installError = await IPTVPlaylistAdmission.install(slug: reg.slug, url: reg.manifestURL,
                                                                          core: core, store: store) {
                    errorMessage = installError
                    return
                }
                guard core.nativeAddonEditorIsCurrent(target), !store.playlists.contains(where: { $0.id == reg.slug }) else {
                    errorMessage = "Your playlists changed. Open Main to review the installed add-ons."
                    return
                }
                let displayName = trimmedName.isEmpty ? defaultName(for: chosen) : trimmedName
                store.add(
                    IPTVPlaylist(id: reg.slug, name: displayName, kind: chosen == .m3u ? .m3u : .xtream,
                                 transportUrl: reg.manifestURL, createdAt: Date()),
                    credentials: credentials
                )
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
                refreshRemovals(core.captureNativeAddonEditTarget())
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
    static func install(slug: String, url: String, core: CoreBridge, store: IPTVPlaylistStore) async -> String? {
        guard matches(slug: slug, url: url), !store.playlists.contains(where: { $0.id == slug }) else {
            return "This playlist could not be matched to a new registration."
        }
        switch await core.installAddonConfirmed(urlString: url, requireExactIdentity: true) {
        case .installed: return nil
        case .alreadyInstalled: return "This add-on is already installed. Its existing settings were kept."
        case .failed(_, let message): return message
        }
    }

    static func matches(slug: String, url: String) -> Bool {
        guard !slug.isEmpty, slug != ".", slug != "..",
              slug.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.~".contains($0)) }) else { return false }
        return url == "https://iptv.vortx.tv/c/\(slug)/manifest.json"
    }

    private static var removalsInFlight = Set<String>()

    /// Different add-on identities (including a port, query or fragment) can still use
    /// the same converter capability. Never revoke a slug another installation needs.
    static func isAbsent(_ playlist: IPTVPlaylist, core: CoreBridge, exceptExact: Bool = false) -> Bool {
        var skipped = false
        for row in core.addonsForManagement {
            if exceptExact && !skipped && row.transportUrl == playlist.transportUrl {
                skipped = true
                continue
            }
            guard let key = VortxNativeWebsiteAddonEdits.memberKey(row.transportUrl),
                  let url = URL(string: key), let host = url.host else { return false }
            if host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "iptv.vortx.tv" {
                let parts = url.standardized.path(percentEncoded: false).split(separator: "/")
                if parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\\") }) { return false }
                if parts.count >= 2, parts[0] == "c", parts[1] == playlist.id { return false }
            }
        }
        return !exceptExact || skipped
    }

    static func remove(_ playlist: IPTVPlaylist, target: CoreBridge.NativeAddonEditTarget,
                       core: CoreBridge, store: IPTVPlaylistStore) async -> Bool {
        guard matches(slug: playlist.id, url: playlist.transportUrl),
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
            guard await IPTVConverterClient.revoke(slug: playlist.id),
                  store.markRemoval(.revoked, for: playlist, owner: owner, isCurrent: acknowledged)
            else { return false }
        }
        return store.finishRemoval(playlist, owner: owner, isCurrent: acknowledged)
    }
}

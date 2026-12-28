import SwiftUI

private extension Binding where Value == Bool {
    @MainActor func tracking(_ key: String) -> Binding<Bool> {
        let service: TrackerChange.Service = [ExternalSyncToggle.simklScrobble, ExternalSyncToggle.simklRatings,
            ExternalSyncToggle.simklWatchlist, ExternalSyncToggle.simklImportWatched].contains(key) ? .simkl : .trakt
        let viewer = TrackerViewer.capture(key)
        let displayed = TrackerDestination.capture(service, forReview: true)
        return Binding(get: { wrappedValue }, set: { enabled in
            guard let viewer, viewer.isCurrent(), let displayed,
                  TrackerDestination.capture(service, forReview: true) == displayed, wrappedValue != enabled else { return }
            wrappedValue = enabled
            TrackerPermission.revoke(key)
        })
    }
}

/// "External services" section for the shared VortX account/sync screen: connect Trakt (device-code
/// OAuth) and SIMKL (PIN flow), each with per-service scrobble + watchlist toggles. Cross-platform
/// (iPhone / iPad / Mac / Apple TV) because it is mounted inside `SyncSettingsView`, which both the iOS
/// and tvOS settings screens host, so both surfaces get the feature by construction (settings parity).
///
/// Keep setup failures visible. A build without Trakt credentials cannot start a connection.
struct ExternalServicesSettingsView: View {
    @ObservedObject private var profiles = ProfileStore.shared
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("External services")
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text("Sync what you watch and want to watch to your other accounts. This is separate from your VortX account and uses each service's own connection.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            if !profiles.needsPicker, TrackerViewer.capture() != nil {
                TraktConnectCard()
                if SIMKLAuth.isConfigured { SIMKLConnectCard() }
            } else {
                Text("Switch to an unlocked main profile to manage tracking.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .padding(.top, Theme.Space.lg)
    }
}

// MARK: - Shared building blocks

/// A card surface shared by both provider blocks, matching the account card styling in SyncSettingsView.
private struct ProviderCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) { content }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }
}

/// The code + QR panel shown while a device/PIN flow is pending. Kept OPAQUE (white QR plate + solid text):
/// a scan target and a one-time code must stay high-contrast even inside the now-glass ProviderCard parent.
private struct PairingPanel: View {
    let code: String
    let url: String
    let instruction: String
    let qr: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let qr {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white)
                        .frame(width: 180, height: 180)
                    Image(decorative: qr, scale: 1)
                        .interpolation(.none).resizable().scaledToFit()
                        .frame(width: 156, height: 156)
                }
            }
            Text(code)
                .font(.system(size: 34, weight: .heavy, design: .monospaced))
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(instruction)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            Text(url)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

// MARK: - Trakt

private struct TraktConnectCard: View {
    @State private var connected = false
    @State private var working = false
    @State private var code: TraktDeviceCode?
    @State private var qr: CGImage?
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var pollTask: Task<Void, Never>?
    private typealias Disconnect = TrackerConfirmation<TrackerViewer, TraktSessionID>
    @State private var pendingDisconnect: Disconnect?

    @AppStorage(ExternalSyncToggle.traktScrobble) private var scrobble = true
    @AppStorage(ExternalSyncToggle.traktWatchlist) private var watchlist = true
    @AppStorage(ExternalSyncToggle.traktImportWatched) private var importWatched = false
    @AppStorage(ExternalSyncToggle.traktResumeSuggestion) private var resumeSuggestion = false
    @AppStorage(ExternalSyncToggle.traktContinueWatching) private var traktContinueWatching = false
    // Defaults MUST match the `default:` each key is read with at runtime (see ExternalSyncToggle.isOn),
    // so a never-touched switch and the code behind it agree. Ratings default ON, like scrobble/watchlist.
    @AppStorage(ExternalSyncToggle.traktRatings) private var ratings = true
    // Default OFF: it adds a control to the detail page and announces viewing on the user's Trakt feed.
    @AppStorage(ExternalSyncToggle.traktCheckin) private var checkin = false

    var body: some View {
        ProviderCard {
            Text("Trakt").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            if let setup = TraktAuth.connectionSetupError {
                Text(setup.localizedDescription)
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            }
            if connected {
                Text("Connected").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                TrackerDeliveryStatus(service: .trakt)
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Toggle("Scrobble what you watch", isOn: $scrobble.tracking(ExternalSyncToggle.traktScrobble)).tint(Theme.Palette.accent)
                Toggle("Mirror Library additions and removals to the Trakt watchlist", isOn: $watchlist.tracking(ExternalSyncToggle.traktWatchlist)).tint(Theme.Palette.accent)
                Toggle("Show titles watched on Trakt as watched here", isOn: $importWatched.tracking(ExternalSyncToggle.traktImportWatched))
                    .tint(Theme.Palette.accent)
                    .onValueChange(of: importWatched) { on in
                        // Turning import ON must pull the Trakt watched history NOW. An earlier import-off
                        // refresh already armed TraktSyncEngine's staleness throttle (it stamps on every
                        // refresh, even the ones whose pull no-op'd while the toggle was off), so a plain
                        // rebuild's refreshIfStale would early-return and the badges would not appear until an
                        // unrelated engine event fired minutes later. refreshNow clears that throttle so the
                        // just-enabled watched titles import immediately.
                        guard TrackerViewer.capture() != nil else { return }
                        if on { TraktSyncEngine.shared.refreshNow() }
                        WatchedIndex.shared.externalShadowChanged()
                    }
                // Gates the detail page's rating chip AND its mirror. Turning it off never deletes a
                // rating: they live in the local shadow, so turning it back on brings them all back.
                Toggle("Rate titles and sync your ratings", isOn: $ratings.tracking(ExternalSyncToggle.traktRatings))
                    .tint(Theme.Palette.accent)
                // A SUGGESTION only: your position on this device is always what Play/Resume uses, and
                // nothing here changes it. The copy says "offer" deliberately, because a tap is required.
                Toggle("Offer to pick up where you left off on another device", isOn: $resumeSuggestion.tracking(ExternalSyncToggle.traktResumeSuggestion))
                    .tint(Theme.Palette.accent)
                    .onValueChange(of: resumeSuggestion) { on in
                        // Turning it off drops the cached positions now rather than leaving them on disk for
                        // a feature the user just declined. Turning it on lets the next pre-play open pull
                        // (refreshIfStale's own toggle gate blocked every earlier attempt).
                        if !on, !traktContinueWatching, TrackerViewer.capture() != nil {
                            TraktPlaybackShadow.shared.reset()
                        }
                    }
                Text("Choose Local / VortX, Trakt, or SIMKL and the range in Settings → Appearance → Continue Watching. The selected service owns only the read-only Home rail.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                // Adds an "I'm watching this" action to detail pages, for a cinema or someone else's TV.
                // Never fires on its own: what you play in VortX is already scrobbled, so this is only
                // for viewing VortX cannot see, and it always takes a deliberate tap.
                Toggle("Let me check in to what I watch elsewhere", isOn: $checkin.tracking(ExternalSyncToggle.traktCheckin))
                    .tint(Theme.Palette.accent)
                Text("A check-in can appear on your Trakt profile. Trakt may mark it watched when it expires or save progress if you end it early.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button("Disconnect Trakt") {
                    guard let viewer = TrackerViewer.capture(), let session = TraktAuth.storedSessionID else { return }
                    pendingDisconnect = Disconnect(viewer: viewer, session: session, item: "trakt")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .confirmationDialog("Disconnect Trakt?", isPresented: Binding(
                    get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }
                ), titleVisibility: .visible, presenting: pendingDisconnect) { shown in
                    Button("Disconnect Trakt", role: .destructive) { disconnect(shown) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("This clears private Trakt data on this device, including pending and uncertain changes. Your watch history on Trakt stays intact.")
                }
            } else if let code {
                PairingPanel(code: code.userCode, url: code.verificationURL,
                             instruction: "Go to the address below and enter this code to connect Trakt.", qr: qr)
                if !status.isEmpty {
                    Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Button("Cancel") { cancel() }.buttonStyle(ChipButtonStyle(selected: false))
            } else if TraktAuth.connectionSetupError == nil {
                Text("Connect Trakt to scrobble your progress and sync your watchlist.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Text("Disconnecting or losing authorization clears local Trakt changes, including interrupted ones.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button(working ? "Connecting…" : "Connect Trakt") { connect() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(working)
            }
        }
        .onAppear { reconcileConnection() }
        .onReceive(NotificationCenter.default.publisher(for: TraktAuth.sessionDidSettle)) { _ in
            reconcileConnection()
        }
        .onDisappear {
            pollTask?.cancel()
            Task { await TraktAuth.shared.cancelLoginAttempt() }
        }
    }

    private func reconcileConnection() {
        let signedIn = TraktAuth.isConfigured && TraktAuth.storedSessionID != nil
        if pendingDisconnect?.session != TraktAuth.storedSessionID { pendingDisconnect = nil }
        guard connected != signedIn else { return }
        connected = signedIn
        code = nil; qr = nil; status = ""; working = false; errorMessage = nil
    }

    private func connect() {
        pollTask?.cancel()
        working = true; errorMessage = nil; status = ""
        pollTask = Task {
            do {
                let dc = try await TraktAuth.shared.requestDeviceCode()
                let image = QRCodeImage.make(dc.verificationURL)
                await MainActor.run { code = dc; qr = image; working = false; status = "Waiting for you to authorize…" }
                _ = try await TraktAuth.shared.pollForToken(session: dc.session, interval: dc.interval, expiresIn: dc.expiresIn)
                // Authentication is a new account boundary. Supersede any signed-out no-op/in-flight pull
                // and fetch the enabled playback surface immediately instead of inheriting its stale throttle.
                await MainActor.run {
                    // This successful credential event is a NEW explicit owner entry, not an old
                    // provider completion trying to revive its retired read capability.
                    guard !Task.isCancelled, TraktAuth.storedSessionID != nil else { return }
                    TraktPlaybackShadow.shared.refreshNow()
                    TraktSyncEngine.shared.refreshIfStale()
                    connected = true; code = nil; qr = nil; status = ""
                }
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                await MainActor.run { working = false; code = nil; qr = nil; status = ""; errorMessage = message }
            }
        }
    }

    private func cancel() {
        pollTask?.cancel(); pollTask = nil
        Task { await TraktAuth.shared.cancelLoginAttempt() }
        code = nil; qr = nil; status = ""; working = false; errorMessage = nil
    }

    private func disconnect(_ shown: Disconnect) {
        Task { @MainActor in
            guard shown.matches(viewer: TrackerViewer.capture(), session: TraktAuth.storedSessionID, item: "trakt") else { return }
            guard await TraktAuth.shared.revokeAndSignOut(expected: shown.session) else {
                await MainActor.run { errorMessage = "Couldn't disconnect. Please try again." }
                return
            }
            guard TraktAuth.storedSessionID == nil, shown.viewer.isCurrent() else { return }
            // Clear the disconnected account’s private local state before another session can display it.
            TraktSyncEngine.shared.reset()
            // Same rule for the playback shadow: those are the disconnecting account's private positions,
            // and leaving them cached would offer one person's resume points to the next account here.
            TraktPlaybackShadow.shared.reset()
            // And the ratings shadow: one person's scores must not show as the next account's "Your
            // rating", nor drain to their Trakt from this device's queue. Same contamination rule.
            TraktRatingsStore.shared.reset()
            await MainActor.run {
                connected = false; code = nil; qr = nil; errorMessage = nil
                WatchedIndex.shared.externalShadowChanged()   // rebuild the read path without the shadow set
                // Drop Home rows built from PRIVATE / friends-only Trakt lists: those titles were readable
                // only through the session we just ended, so leaving them on-device would leak one account's
                // private list into the next account that connects here. Same cross-account contamination
                // rule as the shadow wipe above. Rows from PUBLIC lists survive (they never needed the
                // connection, and the user built them as browse rows).
                ImportedCatalogs.shared.removeConnectionScoped(provider: .trakt)
                NotificationCenter.default.post(name: TraktRailsModel.disconnectedNote, object: nil)   // clear the Home watchlist rail now
            }
        }
    }
}

// MARK: - SIMKL

private struct SIMKLConnectCard: View {
    @State private var connected = false
    @State private var working = false
    @State private var pin: SIMKLPin?
    @State private var qr: CGImage?
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var pollTask: Task<Void, Never>?
    private typealias Disconnect = TrackerConfirmation<TrackerViewer, SIMKLSessionID>
    @State private var pendingDisconnect: Disconnect?

    @AppStorage(ExternalSyncToggle.simklScrobble) private var scrobble = true
    @AppStorage(ExternalSyncToggle.simklWatchlist) private var watchlist = true
    // Default OFF, matching Trakt's importWatched: importing another service's history into the read path is
    // opt-in. Its default here MUST match the `default: false` every ExternalSyncToggle.isOn call site passes.
    @AppStorage(ExternalSyncToggle.simklImportWatched) private var importWatched = false
    // Default ON, the SIMKL peer of Trakt's ratings toggle, like scrobble/watchlist. Gates the detail page's
    // SIMKL rating chip AND its mirror; turning it off never deletes a rating (they live in the local shadow).
    @AppStorage(ExternalSyncToggle.simklRatings) private var ratings = true

    var body: some View {
        ProviderCard {
            Text("SIMKL").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            if connected {
                Text("Connected").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                TrackerDeliveryStatus(service: .simkl)
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Toggle("Mark watched when you finish", isOn: $scrobble.tracking(ExternalSyncToggle.simklScrobble)).tint(Theme.Palette.accent)
                Toggle("Add Library titles to SIMKL and allow dropping series", isOn: $watchlist.tracking(ExternalSyncToggle.simklWatchlist)).tint(Theme.Palette.accent)
                Toggle("Show titles watched on SIMKL as watched here", isOn: $importWatched.tracking(ExternalSyncToggle.simklImportWatched))
                    .tint(Theme.Palette.accent)
                    .onValueChange(of: importWatched) { on in
                        // Turning import ON must pull the SIMKL completed history NOW rather than on the next
                        // unrelated rebuild tick. refreshNow forces the schedule past the staleness throttle
                        // (see SIMKLWatchedShadow.refreshNow), so the just-enabled watched titles badge
                        // immediately. Mirrors the Trakt import toggle.
                        guard TrackerViewer.capture() != nil else { return }
                        if on { SIMKLWatchedShadow.shared.refreshNow() }
                        WatchedIndex.shared.externalShadowChanged()
                    }
                // Gates the detail page's SIMKL rating chip AND its mirror. Turning it off never deletes a
                // rating: they live in SIMKLRatingsStore's local shadow, so turning it back on brings them back.
                Toggle("Rate titles and sync your ratings", isOn: $ratings.tracking(ExternalSyncToggle.simklRatings))
                    .tint(Theme.Palette.accent)
                    .onValueChange(of: ratings) { on in
                        // Refresh the read-only shadow. An interrupted change always needs separate review.
                        if on, TrackerViewer.capture() != nil { SIMKLRatingsStore.shared.refreshNow() }
                    }
                Button("Disconnect SIMKL") {
                    guard let viewer = TrackerViewer.capture(), let session = SIMKLAuth.storedSessionID else { return }
                    pendingDisconnect = Disconnect(viewer: viewer, session: session, item: "simkl")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .confirmationDialog("Disconnect SIMKL?", isPresented: Binding(
                    get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }
                ), titleVisibility: .visible, presenting: pendingDisconnect) { shown in
                    Button("Disconnect SIMKL", role: .destructive) { disconnect(shown) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("This clears private SIMKL data on this device, including pending and uncertain changes. Your watch history on SIMKL stays intact.")
                }
            } else if let pin {
                PairingPanel(code: pin.userCode, url: pin.verificationUrl,
                             instruction: "Go to the address below and enter this code to connect SIMKL.", qr: qr)
                if !status.isEmpty {
                    Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Button("Cancel") { cancel() }.buttonStyle(ChipButtonStyle(selected: false))
            } else {
                Text("Connect SIMKL to mark titles watched and sync your plan-to-watch list.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                if let errorMessage {
                    Text(errorMessage).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                }
                Text("Disconnecting or losing authorization clears local SIMKL changes, including interrupted ones.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button(working ? "Connecting…" : "Connect SIMKL") { connect() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(working)
            }
        }
        .onAppear { reconcileConnection() }
        .onReceive(NotificationCenter.default.publisher(for: SIMKLAuth.sessionDidSettle)) { _ in
            reconcileConnection()
        }
        .onDisappear {
            pollTask?.cancel()
            Task { await SIMKLAuth.shared.cancelLoginAttempt() }
        }
    }

    private func reconcileConnection() {
        let session = SIMKLAuth.storedSessionID
        if pendingDisconnect?.session != session { pendingDisconnect = nil }
        let signedIn = SIMKLAuth.isConfigured && session != nil
        guard connected != signedIn else { return }
        connected = signedIn
        pin = nil; qr = nil; status = ""; working = false; errorMessage = nil
    }

    private func connect() {
        pollTask?.cancel()
        working = true; errorMessage = nil; status = ""
        pollTask = Task {
            do {
                let p = try await SIMKLAuth.shared.requestPin()
                let image = QRCodeImage.make(p.verificationUrl)
                await MainActor.run { pin = p; qr = image; working = false; status = "Waiting for you to authorize…" }
                _ = try await SIMKLAuth.shared.pollForToken(userCode: p.userCode, interval: p.interval, expiresIn: p.expiresIn)
                // Converge the just-connected account's existing SIMKL ratings into the local shadow now, so a
                // detail page shows "SIMKL rating · N" for titles already rated on SIMKL. Gated downstream on the
                // ratings toggle; no-op when it is off.
                SIMKLRatingsStore.shared.refreshNow()
                await MainActor.run {
                    guard !Task.isCancelled, SIMKLAuth.storedSessionID != nil else { return }
                    connected = true; pin = nil; qr = nil; status = ""
                    HomeContinueWatchingSelection.refreshCurrent()
                }
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                await MainActor.run { working = false; pin = nil; qr = nil; status = ""; errorMessage = message }
            }
        }
    }

    private func cancel() {
        pollTask?.cancel(); pollTask = nil
        Task { await SIMKLAuth.shared.cancelLoginAttempt() }
        pin = nil; qr = nil; status = ""; working = false; errorMessage = nil
    }

    private func disconnect(_ shown: Disconnect) {
        Task { @MainActor in
            guard shown.matches(viewer: TrackerViewer.capture(), session: SIMKLAuth.storedSessionID, item: "simkl") else { return }
            guard await SIMKLAuth.shared.signOut(expected: shown.session) else {
                await MainActor.run { errorMessage = "Couldn't disconnect. Please try again." }
                return
            }
            guard SIMKLAuth.storedSessionID == nil, shown.viewer.isCurrent() else { return }
            // Wipe the local SIMKL watched shadow so the imported badges drop now and one account's SIMKL
            // history can never badge covers for the next account that connects on this device (the same
            // cross-account contamination rule as the Trakt disconnect wipe).
            SIMKLWatchedShadow.shared.reset()
            // And the SIMKL ratings shadow: one person's SIMKL scores must not show as the next account's
            // "SIMKL rating", nor drain to their SIMKL from this device. Same contamination rule as Trakt.
            SIMKLRatingsStore.shared.reset()
            await MainActor.run {
                connected = false; pin = nil; qr = nil; errorMessage = nil
                WatchedIndex.shared.externalShadowChanged()   // rebuild the read path without the shadow set
                NotificationCenter.default.post(name: SIMKLRailsModel.disconnectedNote, object: nil)   // clear the Home plan-to-watch rail now
            }
        }
    }
}

/// Read only the active profile's durable records. An account or permission change retires a review.
private struct TrackerDeliveryStatus: View {
    let service: TrackerChange.Service
    @ObservedObject private var profiles = ProfileStore.shared
    @Environment(\.scenePhase) private var phase
    @AppStorage(ExternalSyncToggle.traktScrobble) private var scrobble = true
    @State private var revision = 0
    @State private var pending: TraktSyncEngine.PendingReview?
    @State private var task: Task<Void, Never>?
    @State private var feedback: String?

    var body: some View {
        let _ = revision
        Group {
            if !profiles.needsPicker, let destination = TrackerDestination.capture(service, forReview: true) {
                let ratings = destination.counts
                let series = service == .simkl ? TrackerDestination.capture(.simkl, drop: true, forReview: true)?.counts : nil
                let plays = review(destination)
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text(service == .trakt
                         ? String(localized: "On this device · Ratings, watches and watchlist")
                         : String(localized: "On this device · Ratings and series status"))
                        .font(Theme.Typography.label).accessibilityAddTraits(.isHeader)
                    if ratings.unavailable || series?.unavailable == true || (service == .trakt && plays == nil) {
                        Text("Some saved changes are unavailable. Check again after unlocking this device.")
                    } else {
                        let waiting = ratings.pending + (series?.pending ?? 0) + (plays?.pending ?? 0)
                        let held = ratings.uncertain + (series?.uncertain ?? 0) + (plays?.uncertain ?? 0)
                        Text("Pending · \(waiting)     Uncertain · \(held)").monospacedDigit()
                        if waiting > 0 || held > 0 {
                            Text("Open the original title to review a rating or status. Check uncertain changes with the service. They are never resent automatically.")
                        }
                    }
                    if service == .trakt {
                        Text("With scrobbling on, Trakt receives playback progress and completed watches.")
                        if let plays, plays.pending > 0 {
                            if scrobble {
                                Button("Review pending Trakt watches") { pending = plays }
                                    .buttonStyle(ChipButtonStyle())
                                    .disabled(task != nil)
                            } else {
                                Text("Enable Trakt scrobbling to review pending watches.")
                            }
                        }
                    } else {
                        Text("SIMKL receives completed watches when enabled. Library removals leave SIMKL unchanged.")
                    }
                    if task != nil { ProgressView("Checking Trakt…") }
                    if let feedback { Text(feedback) }
                }
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
                .privacySensitive()
                .confirmationDialog("Send pending watches to Trakt?", isPresented: Binding(
                    get: { pending != nil }, set: { if !$0 { pending = nil } }
                ), titleVisibility: .visible, presenting: pending) { shown in
                    Button("Send to Trakt") { retry(shown, destination: destination) }
                    Button("Cancel", role: .cancel) {}
                } message: { shown in
                    Text("Watched items waiting on this device · \(shown.pending). Only unsent watches for this profile and Trakt account will be sent.")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktSyncEngine.pendingChanged)) { _ in revision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: service == .trakt
                   ? TraktRatingsStore.changedNote : SIMKLRatingsStore.changedNote)) { _ in revision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: service == .trakt
                   ? TraktAuth.sessionDidSettle : SIMKLAuth.sessionDidSettle)) { _ in retire() }
        .onValueChange(of: profiles.activeID) { _ in retire() }
        .onValueChange(of: profiles.needsPicker) { _ in retire() }
        .onValueChange(of: scrobble) { _ in retire() }
        .onValueChange(of: phase) { if $0 == .background { retire() } }
        .onDisappear { retire() }
    }

    private func review(_ destination: TrackerDestination) -> TraktSyncEngine.PendingReview? {
        guard case .trakt(let session) = destination.session,
              let viewer = TrackerViewer.capture(ExternalSyncToggle.traktScrobble) else { return nil }
        return TraktSyncEngine.shared.review(viewer: viewer, session: session)
    }

    private func retry(_ shown: TraktSyncEngine.PendingReview, destination: TrackerDestination) {
        guard task == nil, scrobble, phase == .active,
              TrackerDestination.capture(.trakt, forReview: true) == destination else { return }
        feedback = nil
        task = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            let confirmed = await TraktSyncEngine.shared.retry(shown)
            guard !Task.isCancelled, TrackerDestination.capture(.trakt, forReview: true) == destination else { return }
            revision &+= 1
            feedback = String(localized: "Watches confirmed by Trakt · \(confirmed) of \(shown.pending)")
        }
    }

    private func retire() {
        task?.cancel()
        task = nil
        pending = nil
        feedback = nil
        revision &+= 1
    }
}

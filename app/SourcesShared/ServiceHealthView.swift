import SwiftUI

/// A read-only view of ordinary activity. No service is contacted on entry or refresh.
struct ServiceHealthView: View {
    typealias History = ServiceHealthHistory

    /// Keep the destination tied to the visit that actually presented it.
    struct SettingsLink: View {
        @ObservedObject private var session = ServiceHealthSession.shared

        var body: some View {
            if let owner = session.owner {
                NavigationLink {
                    ServiceHealthView(owner: owner)
                        #if os(macOS)
                        .macBackAffordance(reservingSpace: true)
                        #endif
                } label: {
                    #if os(tvOS)
                    Label("Service health", systemImage: "waveform.path.ecg")
                    #else
                    Text("Service health")
                    #endif
                }
                #if os(tvOS)
                .buttonStyle(ChipButtonStyle(selected: false))
                #endif
            }
        }
    }

    @State private var owner: UUID
    @ObservedObject private var session = ServiceHealthSession.shared
    @ObservedObject private var network = ConnectivityMonitor.shared
    @Environment(\.dismiss) private var dismiss
    @State private var refreshed = Date()
    @State private var cleared = false
    @State private var trakt: History.Access = .unknown
    @State private var simkl: History.Access = .unknown
    #if os(tvOS)
    @FocusState private var focused: History.Service?
    #endif

    init(owner: UUID) { _owner = State(initialValue: owner) }

    var body: some View {
        ScrollView {
            TimelineView(.periodic(from: refreshed, by: 5)) { _ in
                if session.isCurrent(owner) {
                    let rows = History.shared.rows(for: owner)
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text("Service health").screenTitleStyle().accessibilityAddTraits(.isHeader)
                        Text("Activity from the last 15 minutes for this profile on this device. Opening this screen makes no requests.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                        connection
                        section("Add-ons", rows: rows, services: [.addons])
                        section("Trackers", rows: rows, services: [.trakt, .simkl])
                        section("Lists", rows: rows, services: [.mdblist])
                        section("Debrid", rows: rows, services: History.Service.debridServices)
                        Text("Times cover add-on checks as a group, tracker and list requests, or the wait for debrid response headers. A response alone doesn’t confirm playback.")
                            .font(.callout)
                            .foregroundStyle(Theme.Palette.textSecondary)
                        Button {
                            guard session.isCurrent(owner) else { return }
                            History.shared.clear(for: owner)
                            cleared = true
                            refreshed = Date()
                        } label: {
                            Label("Clear recent service activity", systemImage: "trash")
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .padding(Theme.Space.sm)
                                .vortxSettingsCard()
                        }
                        .vortxCardButton()
                        .accessibilityHint("Only clears this profile’s recent service results on this device.")
                        if cleared, rows.allSatisfy({ $0.state == .unknown }) {
                            Text("Recent service activity cleared.")
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                    .frame(maxWidth: 1024, alignment: .leading)
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.vertical, Theme.Space.xl)
                    .fixedSize(horizontal: false, vertical: true)
                    .privacySensitive()
                } else {
                    Text("This setting is no longer available.").onAppear { dismiss() }
                }
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: ServiceHealthHistory.changed)
            .throttle(for: .milliseconds(150), scheduler: DispatchQueue.main, latest: true)) { _ in
            refreshed = Date()
        }
        .task(id: session.accessRevision) {
            guard session.isCurrent(owner) else { return }
            trakt = .unknown
            simkl = .unknown
            let first = TraktAuth.isConfigured ? Self.access(await TraktAuth.shared.serviceHealthStatus) : .unsupported
            guard !Task.isCancelled, session.isCurrent(owner) else { return }
            trakt = first
            let second = SIMKLAuth.isConfigured ? Self.access(await SIMKLAuth.shared.serviceHealthStatus) : .unsupported
            guard !Task.isCancelled, session.isCurrent(owner) else { return }
            simkl = second
        }
    }

    private static func access(_ status: (present: Bool, expiresAt: Date?)?) -> History.Access {
        guard let status else { return .unknown }
        guard status.present else { return .signedOut }
        return status.expiresAt.map(History.Access.expires) ?? .available
    }

    private var connection: some View {
        Group {
            if network.hasConfirmedOfflinePath {
                Label("No connection. Previous results are shown below.", systemImage: "wifi.slash")
            } else if network.launchOffline == nil || network.isOffline {
                Label("Connection unknown", systemImage: "questionmark.circle")
            } else {
                Label("Network path available", systemImage: "network")
            }
        }
        .font(.headline)
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }

    private func section(_ title: LocalizedStringKey, rows: [History.Row], services: [History.Service]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(title).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
            ForEach(rows.filter { services.contains($0.service) }, id: \.service) { row in
                let access: History.Access = row.service == .trakt ? trakt : row.service == .simkl ? simkl : .available
                card(row.showing(access))
            }
        }
    }

    private func card(_ row: History.Row) -> some View {
        let title = Text(row.service.title).font(.headline)
        let status = HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            Image(systemName: row.state.symbol).foregroundStyle(row.state.tint).accessibilityHidden(true)
            Text(row.state.label)
        }
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ViewThatFits(in: .horizontal) {
                HStack { title.fixedSize(); Spacer(minLength: Theme.Space.sm); status.fixedSize() }
                VStack(alignment: .leading, spacing: Theme.Space.xs) { title; status }
            }
            if let batch = row.manifests {
                Text("\(batch.responded) of \(batch.total) responded")
                if batch.blocked > 0 { Text("\(batch.blocked) blocked") }
            }
            if let age = row.ageSeconds, let ms = row.milliseconds {
                Group {
                    if age < 60 { Text("\(age) s ago · \(ms) ms") }
                    else { Text("\(age / 60) min ago · \(ms) ms") }
                }
                .font(.callout.monospacedDigit()).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.md)
        .vortxSettingsCard()
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        .focused($focused, equals: row.service)
        .focusEffectDisabled()
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.Palette.accent, lineWidth: focused == row.service ? 3 : 0)
                .allowsHitTesting(false)
        }
        #endif
    }
}

private extension ServiceHealthHistory.Service {
    var title: String {
        switch self {
        case .addons: String(localized: "Installed add-on manifests")
        case .trakt: "Trakt"
        case .simkl: "SIMKL"
        case .mdblist: "MDBList"
        case .realDebrid: DebridService.realDebrid.displayName
        case .allDebrid: DebridService.allDebrid.displayName
        case .premiumize: DebridService.premiumize.displayName
        case .torBox: DebridService.torBox.displayName
        }
    }
}

private extension ServiceHealthHistory.State {
    var label: LocalizedStringKey {
        switch self {
        case .unknown: "No recent result"
        case .expired: "History expired"
        case .unsupported: "Unsupported in this build"
        case .signedOut: "Signed out"
        case .expiredCredentials: "Credentials expired"
        case .recent(.responded): "Responded"
        case .recent(.partial): "Some requests failed"
        case .recent(.authRequired): "Authorization required"
        case .recent(.blocked): "Access blocked"
        case .recent(.quota): "Daily quota reached"
        case .recent(.rateLimited): "Rate limited"
        case .recent(.timeout): "Timed out"
        case .recent(.serviceError): "Server error"
        case .recent(.offline): "No connection"
        case .recent(.requestFailed): "Request failed"
        }
    }

    var symbol: String {
        switch self {
        case .unknown: "questionmark.circle"
        case .expired: "clock"
        case .unsupported: "minus.circle"
        case .signedOut, .expiredCredentials, .recent(.authRequired): "person.crop.circle.badge.exclamationmark"
        case .recent(.responded): "checkmark.circle"
        case .recent(.blocked): "hand.raised"
        case .recent(.offline): "wifi.slash"
        case .recent(.timeout), .recent(.rateLimited): "hourglass"
        default: "exclamationmark.triangle"
        }
    }

    @MainActor var tint: Color {
        switch self {
        case .recent(.responded): Theme.Palette.ok
        case .unknown, .expired, .unsupported, .signedOut: Theme.Palette.textSecondary
        default: Theme.Palette.warn
        }
    }
}

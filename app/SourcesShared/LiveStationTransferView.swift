import SwiftUI

/// The same adult viewer, station directory and settings must survive the whole preview.
@MainActor private struct LiveTransferVisit: Identifiable {
    let id = UUID()
    private let access: LiveStationAccess
    private let viewer: RecommendationFeedback.Viewer
    private let catalogue: UUID
    private let scope: LiveChannelLayout.Scope
    private let region: String
    let board: LiveStationBoard
    let directory: LiveStationTransfer
    let favourites: [String]

    init?(_ access: LiveStationAccess) {
        guard access.allowsAlternatives, !LiveStationPrivacy.settingsLocked,
              let viewer = LiveStationHistory.currentViewer, let catalogue = access.catalogue,
              catalogue.groupRepair == nil, let scope = access.layoutScope(for: LiveStationGroups.partition) else { return nil }
        self.access = access
        self.viewer = viewer
        self.catalogue = catalogue.id
        self.scope = scope
        region = LiveViewerLease.region
        board = catalogue.visible
        favourites = LiveTVPreferences.shared.favourites
        let installed = catalogue.alternatives.directory(for: catalogue.visible, hidden: CatalogPrefsStore.hidden(),
                                                           disabled: ProfileStore.activeDisabledAddons())
        let denied = LiveStationHistory.refusals(catalogue.id, region: region)
        let sources = Set(CoreBridge.shared.addons.filter { [region] in $0.liveAllowance?.permitsLive(in: region) != false }
            .map { LiveGuideChannel.digest($0.transportUrl) })
        let allowed = installed.entries.compactMap { entry -> String? in
            guard !denied.contains(entry.id), sources.contains(LiveGuideChannel.digest(entry.channel.addonBase)) else { return nil }
            return entry.id
        }
        directory = LiveStationTransfer(board: catalogue.visible, allowed: Set(allowed))
    }

    var current: Bool {
        access.allowsAlternatives && !LiveStationPrivacy.settingsLocked && viewer == LiveStationHistory.currentViewer &&
            region == LiveViewerLease.region && favourites == LiveTVPreferences.shared.favourites && access.catalogue?.id == catalogue
    }

    func merge(_ preview: LiveStationTransfer.Preview) -> Bool {
        guard current, preview.changed else { return false }
        return LiveTVPreferences.shared.mergeStationTransfer(preview.favourites, groups: preview.groups,
            previous: favourites, previousGroups: board.collections, scope: scope, current: { current })
    }
}

struct LiveStationTransferButton: View {
    @State private var visit: LiveTransferVisit?
    @State private var failed = false

    var body: some View {
        let access = LiveStationAccess()
        if access.allowsAlternatives, !LiveStationPrivacy.settingsLocked, LiveStationHistory.currentViewer != nil {
            Button {
                visit = LiveTransferVisit(access)
                failed = visit == nil
            } label: {
                Label("Transfer favourites", systemImage: "arrow.left.arrow.right")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.transfer")
            .sheet(item: $visit) { LiveStationTransferView(visit: $0) }
            .alert("Couldn’t read channel settings. Open Manage channels and try again.", isPresented: $failed) {
                Button("Done", role: .cancel) {}
            }
        }
    }
}

private struct LiveStationTransferView: View {
    let visit: LiveTransferVisit
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var viewer = RecommendationFeedback.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @ObservedObject private var preferences = CatalogPreferences.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @State private var input = ""
    @State private var preview: LiveStationTransfer.Preview?
    @State private var message: LocalizedStringKey?
    @State private var merged = false
    @State private var exported: String?
    #if os(tvOS)
    @State private var page = 0
    @State private var code: CGImage?
    #endif

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            HStack {
                Text("Transfer favourites").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.bordered)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                    if merged {
                        Text("Favourites and groups merged on this device.")
                    } else if hidden || !visit.current {
                        Text("The channel list has changed. Open Live TV to choose a channel.")
                    } else {
                        if let message { Text(message).font(Theme.Typography.cardTitle) }
                        if let preview {
                            review(preview)
                        } else if let exported {
                            exportText(exported)
                        } else {
                            editor
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Space.sm)
            }
        }
        .padding(Theme.Space.md)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onValueChange(of: hidden || !visit.current) { expired in if expired { reset() } }
        .onDisappear { reset() }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
        #if os(tvOS) || os(macOS)
        .onExitCommand {
            if preview != nil || exported != nil { reset() } else { dismiss() }
        }
        #endif
    }

    @ViewBuilder private var editor: some View {
        Text("Transfer visible favourites and snapshots of your groups between devices with the same sources. Group names stay private. Mixed groups are split by source.")
            .font(Theme.Typography.body)
        Text("The transfer contains anonymous matching codes. Share it only with devices you trust.")
            .foregroundStyle(Theme.Palette.textSecondary)
        Button("Export visible favourites and groups") {
            guard visit.current else { return }
            message = nil
            guard let text = visit.directory.export(favourites: visit.favourites) else {
                message = "No eligible selections, or this transfer exceeds 64 KB or 64 groups."
                return
            }
            exported = text
            #if os(tvOS)
            showCode(text, at: 0)
            #endif
        }
        .buttonStyle(.bordered)
        Text("Import").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
        #if os(tvOS)
        Text("Use the Apple TV keyboard on your phone to paste the transfer text.")
        #endif
        TextField("Transfer text (up to 64 KB)", text: Binding(get: { input }, set: { value in
            guard visit.current else { return }
            if value.utf8.count > LiveStationTransfer.byteLimit {
                input = ""
                message = "Transfer text is too long."
            } else { input = value; message = nil }
        }))
        .autocorrectionDisabled()
        #if !os(macOS)
        .textInputAutocapitalization(.never)
        #endif
        .frame(minHeight: 44)
        Button("Preview matches") {
            guard visit.current else { return }
            message = nil
            preview = visit.directory.preview(input, favourites: visit.favourites)
            if preview == nil { message = "Invalid transfer, mismatched source or insufficient room. Nothing changed." }
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        .disabled(input.isEmpty)
    }

    @ViewBuilder private func review(_ result: LiveStationTransfer.Preview) -> some View {
        Text("Review matches").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
        Text("\(result.matched.count) matched · \(result.missing) missing")
        Text("\(result.newFavourites) new favourites · \(result.newGroups) new groups")
        Text("Only exact matches will be added. Missing channels are skipped. Your existing choices stay in place.")
            .foregroundStyle(Theme.Palette.textSecondary)
        Button("Merge matches") {
            guard visit.current else { return }
            if visit.merge(result) {
                reset()
                merged = true
            } else {
                message = "Couldn’t finish the transfer. Check your favourites and try again."
            }
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        .disabled(!result.changed)
        Button("Cancel") { reset() }.buttonStyle(.bordered)
        ForEach(result.matched, id: \.self) { key in
            if let channel = visit.board.byKey[key]?.channel {
                Text(verbatim: channel.guideName.isPublicProviderCaption ? ReleaseGrid.stationName(channel) :
                        String(localized: "Event details hidden"))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    #if os(tvOS)
                    .focusable()
                    #endif
            }
        }
    }

    private func reset() {
        input = ""
        preview = nil
        exported = nil
        message = nil
        #if os(tvOS)
        code = nil
        page = 0
        #endif
    }

    @ViewBuilder private func exportText(_ text: String) -> some View {
        #if os(tvOS)
        let pages = (text.utf8.count + 999) / 1000
        Text("Scan as plain text. Join the parts in order without spaces before pasting.")
        Text("Part \(page + 1) of \(pages)").accessibilityAddTraits(.isHeader)
        if let code {
            Image(decorative: code, scale: 1).resizable().interpolation(.none).scaledToFit()
                .frame(height: 440).padding(Theme.Space.md).background(Color.white)
                .accessibilityLabel("Live favourites transfer code")
        } else {
            Text(verbatim: chunk(text, at: page)).font(.body.monospaced()).focusable()
        }
        HStack {
            Button("Previous") { showCode(text, at: page - 1) }.disabled(page == 0)
            Button("Next") { showCode(text, at: page + 1) }.disabled(page + 1 >= pages)
        }
        #else
        Text("Copy the transfer text, then paste it into Transfer favourites on your other device.")
        Button("Copy transfer text") {
            guard visit.current else { return }
            #if os(macOS)
            let board = NSPasteboard.general
            board.prepareForNewContents(with: .currentHostOnly)
            message = board.setString(text, forType: .string) ? "Copied" : "Couldn’t copy transfer text."
            #else
            UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
            message = "Copied"
            #endif
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        #endif
        Button("Back") { reset() }.buttonStyle(.bordered)
    }

    #if os(tvOS)
    private func chunk(_ text: String, at position: Int) -> String {
        String(text.dropFirst(position * 1000).prefix(1000))
    }

    private func showCode(_ text: String, at position: Int) {
        guard visit.current, position >= 0, position * 1000 < text.utf8.count else { return }
        page = position
        code = QRCodeImage.make(chunk(text, at: position))
    }
    #endif
}

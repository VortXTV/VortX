import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
import os

private struct HomeCatalogueFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let id = UUID()
    let data: Data
    let permitted: @Sendable () -> Bool
    private let valid = OSAllocatedUnfairLock(initialState: true)

    init(data: Data, permitted: @escaping @Sendable () -> Bool) {
        self.data = data
        self.permitted = permitted
    }

    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func revoke() { valid.withLock { $0 = false } }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard permitted(), valid.withLock({ $0 }) else { throw CocoaError(.userCancelled) }
        return FileWrapper(regularFileWithContents: data)
    }
}
#endif

struct HomeCatalogueExportView: View {
    let owner: HomeCatalogueStore.Owner
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var transfer: HomeCatalogueTransfer?
    @State private var message: String?
    #if os(tvOS)
    @State private var code: CGImage?
    #else
    @State private var document: HomeCatalogueFile?
    @State private var exporting = false
    #endif

    var body: some View {
        ZStack {
            #if os(tvOS)
            if let code, owner == store.owner {
                VStack(spacing: Theme.Space.md) {
                    Text("Scan as text, then paste the JSON into Xperience on the other device.")
                    Image(decorative: code, scale: 1).interpolation(.none).resizable().scaledToFit()
                        .padding(Theme.Space.lg).background(Color.white)
                        .accessibilityLabel("Xperience folder JSON")
                    Button("Done") { self.code = nil }.buttonStyle(ChipButtonStyle())
                }
                .padding(Theme.Space.screenInset)
                .onExitCommand { self.code = nil }
            } else { review }
            #else
            review
            #endif
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { refresh() }
        .onDisappear { retire() }
        .onReceive(CoreBridge.shared.$addons.receive(on: DispatchQueue.main)) { _ in refresh() }
        .onReceive(CoreBridge.shared.homeProfilePublished) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
        .onValueChange(of: store.revision) { _ in refresh() }
        .onValueChange(of: prefs.hidden) { _ in refresh() }
        .onValueChange(of: prefs.order) { _ in refresh() }
        #if !os(tvOS)
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "VortX folders.json") { [original = document?.id] result in
            guard original == document?.id, owner == store.owner else { return }
            if case .failure = result { message = String(localized: "Could not save the file. Try again.") }
            else { message = String(localized: "Folders saved.") }
            retire()
        }
        #endif
    }

    private var review: some View {
        ScrollView {
            if profiles.active?.isKids == false, owner == store.owner, let transfer {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text("Export folders").screenTitleStyle()
                    Text("Review the folder names and public catalogue IDs below. Install the same add-ons on the other device, then import this JSON under Xperience.")
                    Text("Hidden, ungrouped, ambiguous or private entries stay on this device.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    Text("\(transfer.included) catalogues included · \(transfer.omitted) skipped")
                        .font(Theme.Typography.cardTitle)
                    if transfer.collections.isEmpty {
                        Text("No folders can be exported. Group visible catalogues with unique public IDs and short, link-free folder names.")
                    }
                    #if !os(tvOS)
                    if !transfer.collections.isEmpty && transfer.data == nil {
                        Text("This layout exceeds the Xperience file limit. Choose fewer catalogues.")
                    } else if !transfer.collections.isEmpty {
                        Button("Save JSON file") { save(transfer) }.buttonStyle(ChipButtonStyle(selected: true))
                    }
                    #endif
                    if let message { Text(message).foregroundStyle(Theme.Palette.warn) }
                    ForEach(transfer.collections) { collection in
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            Label(collection.title, systemImage: collection.pinToTop ? "pin.fill" : "folder.fill")
                                .font(Theme.Typography.cardTitle)
                            ForEach(collection.folders.flatMap(\.sources), id: \.self) { source in
                                Text("\(source.addonId) · \(source.type) · \(source.catalogId)")
                                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            }
                            #if os(tvOS)
                            Button("Show folder QR code") { show(collection, in: transfer) }
                                .buttonStyle(ChipButtonStyle())
                            #endif
                        }
                        .padding(Theme.Space.md).frame(maxWidth: .infinity, alignment: .leading).vortxSettingsCard()
                    }
                }
                .padding(Theme.Space.screenInset)
                .frame(maxWidth: 1100, alignment: .leading)
            }
        }
    }

    private func current() -> HomeCatalogueTransfer? {
        guard owner == store.owner else { return nil }
        return HomeCatalogueTransfer(layout: store.layout, eligible: HomeCatalogueInventory(core: .shared).ids,
                                     installed: CoreBridge.shared.addonsForManagement)
    }

    private func refresh() {
        let next = current()
        if next != transfer {
            retire()
            message = nil
            transfer = next
        }
        if next == nil { dismiss() }
    }

    private func retire() {
        #if os(tvOS)
        code = nil
        #else
        document?.revoke()
        document = nil
        exporting = false
        #endif
    }

    #if os(tvOS)
    private func show(_ collection: HomeCatalogueTransfer.Collection, in transfer: HomeCatalogueTransfer) {
        guard current() == transfer, transfer.collections.contains(collection) else { refresh(); return }
        guard let data = try? JSONEncoder().encode([collection]), data.count <= 1800,
              let image = QRCodeImage.make(String(decoding: data, as: UTF8.self)) else {
            message = String(localized: "This folder is too large for one QR code. Split it into smaller folders to transfer them.")
            return
        }
        message = nil
        code = image
    }
    #else
    private func save(_ transfer: HomeCatalogueTransfer) {
        guard current() == transfer, let data = transfer.data,
              let capability = CoreBridge.shared.captureNativePlaybackReadCapability(owner.target) else { refresh(); return }
        retire()
        message = nil
        document = HomeCatalogueFile(data: data) { capability.isCurrent() && !ProfileStore.activeIsKids() }
        exporting = true
    }
    #endif
}

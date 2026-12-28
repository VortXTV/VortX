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
                                if let genre = source.genre {
                                    Text("Genre · \(genre)").font(Theme.Typography.label)
                                }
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

/// Applying a file to Home is a local, opt-in action. Saving a complete import remains
/// a separate account action and never changes these profile-specific layout choices.
struct HomeCatalogueImportPreview: View {
    @ObservedObject var model: XperienceCollectionsViewModel
    let original: XperiencePresentationIdentity
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var review: Review?
    @State private var message: String?

    private struct Review: Equatable {
        let original: XperiencePresentationIdentity
        let owner: HomeCatalogueStore.Owner
        let revision: UUID
        let plan: HomeCatalogueImport
    }

    var body: some View {
        if let owner = store.owner, model.previewIdentity == original, model.isLive {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Button { review = preview(owner); message = nil } label: {
                    Label("Preview Home folders", systemImage: "folder.badge.plus")
                }
                .buttonStyle(ChipButtonStyle()).disabled(model.busy)
                if let review, review.owner == owner, review.original == original, review.revision == store.revision {
                    let plan = review.plan
                    Text("\(plan.included) catalogues included · \(plan.omitted) skipped")
                        .font(Theme.Typography.cardTitle)
                    if plan.included == 0 {
                        Text("No visible Home catalogues match these sources and genres.")
                    } else {
                        Text("Move the listed catalogues into folders on this device. Each row will use the genre shown. Saving the full import is separate.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        ForEach(plan.groups) { group in
                            Label(group.title, systemImage: group.pinned ? "pin.fill" : "folder.fill")
                                .font(Theme.Typography.cardTitle)
                            ForEach(group.rows) { row in
                                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                    Text(row.title)
                                    if let genre = row.genre { Text("Genre · \(genre.value)") }
                                    else { Text("All genres") }
                                }
                                .font(Theme.Typography.label)
                            }
                        }
                        Button("Apply folders to Home") { apply(review) }
                            .buttonStyle(ChipButtonStyle(selected: true)).disabled(model.busy)
                    }
                }
                if let message { Text(message).font(Theme.Typography.label) }
            }
            .onValueChange(of: original) { _ in reset() }
            .onValueChange(of: model.bindingRows.map(\.selection)) { _ in reset() }
            .onValueChange(of: prefs.hidden) { _ in reset() }
        }
    }

    private func reset() { review = nil; message = nil }

    private func preview(_ owner: HomeCatalogueStore.Owner) -> Review? {
        guard owner == store.owner, let document = model.preview,
              let bindings = model.homeBindings(original) else { return nil }
        let plan = HomeCatalogueImport(document: document, bindings: bindings, layout: store.layout,
            eligible: HomeCatalogueInventory(core: .shared).ids, installed: CoreBridge.shared.addonsForManagement)
        return Review(original: original, owner: owner, revision: store.revision, plan: plan)
    }

    private func apply(_ prepared: Review) {
        guard prepared == review, preview(prepared.owner) == prepared,
              let next = prepared.plan.applying(to: store.layout), store.save(next, for: prepared.owner) else {
            review = nil
            message = String(localized: "Could not apply these folders. Preview them again.")
            return
        }
        review = nil
        message = String(localized: "Folders applied to Home on this device.")
    }
}

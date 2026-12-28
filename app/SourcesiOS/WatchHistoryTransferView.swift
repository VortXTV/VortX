import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct HistoryExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .commaSeparatedText] }
    let bytes: Data
    let owner: CoreBridge.NativePlaybackReadCapability

    init(bytes: Data, owner: CoreBridge.NativePlaybackReadCapability) {
        self.bytes = bytes
        self.owner = owner
    }
    init(configuration: ReadConfiguration) throws { throw PortableWatchHistory.Failure.invalid }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard owner.isCurrent(), !ProfileStore.activeIsKids() else { throw PortableWatchHistory.Failure.unavailable }
        return FileWrapper(regularFileWithContents: bytes)
    }
}

@MainActor
struct WatchHistoryTransferView: View {
    private typealias History = PortableWatchHistory
    private typealias Owner = CoreBridge.NativePlaybackReadCapability
    @EnvironmentObject private var profiles: ProfileStore
    @ObservedObject private var sync = VortXSyncManager.shared
    @State private var attempt = UUID()
    @State private var owner: Owner?
    @State private var selecting = false
    @State private var exporting = false
    @State private var exportType: UTType = .json
    @State private var document: HistoryExportDocument?
    @State private var partialExport: String?
    @State private var prepared: History?
    @State private var worker: Task<Void, Never>?
    @State private var notice: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Profile", value: profiles.active?.name ?? "—")
                Text("Move watched movies, episodes and playback positions without linking a tracking service.")
            }
            Section {
                Button { export(.csv) } label: {
                    Label("Export CSV", systemImage: "tablecells")
                }
                Button { export(.json) } label: {
                    Label("Export JSON", systemImage: "doc.text")
                }
            } header: {
                Text("Export")
            } footer: {
                Text("The file contains titles, IDs, dates and progress in plain text. Save it somewhere private.")
            }
            .disabled(unavailable || prepared != nil || partialExport != nil)
            if let partialExport {
                Section {
                    Text(partialExport)
                    Button("Save supported entries") {
                        guard owner?.isCurrent() == true && !unavailable else { fail(History.Failure.unavailable); return }
                        self.partialExport = nil
                        exporting = true
                    }
                    Button("Cancel", role: .cancel) { retire() }
                } header: { Text("Review export") }
            }
            Section {
                if let prepared {
                    review(prepared)
                } else {
                    Button {
                        if capture() != nil { selecting = true }
                    } label: {
                        Label("Choose CSV or JSON", systemImage: "square.and.arrow.down")
                    }
                    .disabled(unavailable || partialExport != nil)
                }
            } header: {
                Text("Import")
            } footer: {
                Text("Use a VortX export or a file with the same fields. Import keeps newer progress. If you use VortX sync, some accounts require a connection to check backup space and changes can reach your other devices.")
            }
            if worker != nil { ProgressView("Working…") }
            if let notice { Text(notice).accessibilityIdentifier("watchHistoryStatus") }
        }
        .formStyle(.grouped)
        .navigationTitle("Watch History")
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.json, .commaSeparatedText]) { [attempt] result in
            guard self.attempt == attempt, owner != nil else { return }
            switch result {
            case .success(let url): preview(url)
            case .failure(let error): fail(error)
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: exportType,
                      defaultFilename: "VortX-Watch-History") { [attempt] result in
            guard self.attempt == attempt, document != nil else { return }
            guard owner?.isCurrent() == true && !ProfileStore.activeIsKids() else { retire(); return }
            retire()
            if case .failure(let error) = result { fail(error) }
            if case .success = result { notice = String(localized: "Watch history exported.") }
        }
        .onValueChange(of: profiles.activeID) { _ in retire() }
        .onValueChange(of: profiles.active?.isKids) { _ in retire() }
        .onValueChange(of: sync.account?.id) { _ in retire() }
        .onValueChange(of: sync.isSignedIn) { _ in retire() }
        .onDisappear { if !selecting && !exporting { retire() } }
    }

    private var unavailable: Bool {
        worker != nil || selecting || exporting || profiles.active?.isKids != false || ProfileStore.activeIsKids()
    }

    @ViewBuilder
    private func review(_ history: History) -> some View {
        LabeledContent("Entries", value: history.entries.count.formatted())
        LabeledContent("Watched", value: history.entries.filter(\.watched).count.formatted())
        if history.duplicates > 0 {
            LabeledContent("Duplicates combined", value: history.duplicates.formatted())
        }
        Button("Import into \(profiles.active?.name ?? "—")") { confirm(history) }
            .disabled(unavailable)
        Button("Cancel", role: .cancel) { retire() }
            .disabled(worker != nil)
    }

    private func capture() -> Owner? {
        let core = CoreBridge.shared
        guard !unavailable, let captured = core.captureNativePlaybackReadCapability(core.captureNativePlaybackTarget()),
              captured.isCurrent() else { fail(History.Failure.unavailable); return nil }
        attempt = UUID()
        owner = captured
        document = nil
        notice = nil
        return captured
    }

    private func export(_ format: History.Format) {
        guard let source = capture(), let snapshot = CoreBridge.shared.historyFileSnapshot(for: source)
        else { fail(History.Failure.unavailable); return }
        worker = Task {
            do {
                let (history, bytes) = try await Task.detached(priority: .userInitiated) {
                    let history = try History.Snapshot(playback: JSONEncoder().encode(snapshot.playback),
                                                       library: JSONEncoder().encode(snapshot.library)).export()
                    return try (history, history.encoded(as: format))
                }.value
                guard !Task.isCancelled else { return }
                guard source.isCurrent(), !ProfileStore.activeIsKids() else { throw History.Failure.unavailable }
                document = HistoryExportDocument(bytes: bytes, owner: source)
                exportType = format == .csv ? .commaSeparatedText : .json
                worker = nil
                if history.skipped > 0 {
                    partialExport = String(localized: "This file can include \(history.entries.count) entries. \(history.skipped) unsupported entries will be left out.")
                } else { exporting = true }
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    nonisolated private static func read(_ url: URL) throws -> History {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, let format = History.Format(rawValue: url.pathExtension.lowercased()),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw History.Failure.invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var bytes = Data()
        while let part = try file.read(upToCount: 64 * 1024), !part.isEmpty {
            guard part.count <= History.maxBytes - bytes.count else { throw History.Failure.tooLarge }
            bytes.append(part)
        }
        return try History.read(bytes, as: format)
    }

    private func preview(_ url: URL) {
        guard let source = owner, source.isCurrent(), worker == nil, profiles.active?.isKids == false,
              !ProfileStore.activeIsKids() else { fail(History.Failure.unavailable); return }
        worker = Task {
            do {
                let history = try await Task.detached(priority: .userInitiated) { try Self.read(url) }.value
                guard !Task.isCancelled else { return }
                guard source.isCurrent(), !ProfileStore.activeIsKids() else { throw History.Failure.unavailable }
                worker = nil
                prepared = history
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func confirm(_ history: History) {
        guard let source = owner, source.isCurrent(), !unavailable else { fail(History.Failure.unavailable); return }
        worker = Task {
            do {
                let result = try await CoreBridge.shared.importWatchHistory(history, for: source)
                guard !Task.isCancelled else { return }
                guard source.isCurrent(), !ProfileStore.activeIsKids() else { retire(); return }
                retire()
                notice = result.imported == 0
                    ? String(localized: "Your watch history is already up to date.")
                    : String(localized: "Imported \(result.imported) entries. Kept \(result.unchanged) existing entries with the same or newer progress.")
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func retire() {
        attempt = UUID()
        worker?.cancel()
        worker = nil
        owner = nil
        prepared = nil
        partialExport = nil
        notice = nil
        document = nil
        selecting = false
        exporting = false
    }
    private func fail(_ error: Error) {
        retire()
        guard (error as? CocoaError)?.code != .userCancelled else { return }
        notice = (error as? History.Failure)?.errorDescription
            ?? (error as? XperiencePersistenceFailure)?.errorDescription
            ?? String(localized: "The history file could not be read or saved. Check the file and its location.")
    }
}

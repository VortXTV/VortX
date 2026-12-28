import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

struct DownloadDiskButton: View {
    var record: DownloadRecord?
    var offlineViewer: OfflineViewer?
    @State private var visit: DownloadDiskSession?
    @State private var unavailable = false

    var body: some View {
        Button {
            if let session = DownloadDiskSession(record: record, offlineViewer: offlineViewer) { visit = session }
            else { unavailable = true }
        } label: {
            if let record {
                #if os(tvOS)
                Label("Remove", systemImage: "trash")
                    .accessibilityLabel("Review removal of \(DownloadDisk.title(record.displayTitle))")
                #else
                Image(systemName: "trash")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    .accessibilityLabel("Review removal of \(DownloadDisk.title(record.displayTitle))")
                #endif
            } else {
                Label("Manage storage", systemImage: "internaldrive")
            }
        }
        #if os(tvOS)
        .buttonStyle(ChipButtonStyle())
        #else
        .modifier(DiskButtonStyle(icon: record != nil))
        #endif
        .sheet(item: $visit) { session in DownloadDiskReview(session: session) }
        .alert("Storage review unavailable", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Finish playback and choose the adult profile that saved this file.")
        }
    }
}

#if !os(tvOS)
private struct DiskButtonStyle: ViewModifier {
    let icon: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if icon { content.buttonStyle(.plain) }
        else { content.buttonStyle(ChipButtonStyle(profileTinted: true)) }
    }
}
#endif

private struct DownloadDiskReview: View {
    @ObservedObject var session: DownloadDiskSession
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @FocusState private var doneFocused: Bool
    @State private var deleting: DownloadDisk.Entry?
    #if !os(tvOS)
    @State private var picker = UUID()
    @State private var choosing = false
    @State private var destination = false
    @State private var moving = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text("Manage storage").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done", action: close)
                    .buttonStyle(ChipButtonStyle()).focused($doneFocused)
                    #if os(macOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            if session.current {
                if let notice = session.notice {
                    Text(notice).font(Theme.Typography.body).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                }
                #if !os(tvOS)
                if let source = session.source {
                    ScrollView { transfer(source) }
                } else { storage }
                #else
                storage
                #endif
            } else {
                Text("This storage review has ended. Reopen it to check this profile.")
            }
        }
        .padding(Theme.Space.lg)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 420, idealHeight: 620)
        #elseif os(tvOS)
        .onExitCommand(perform: close)
        #endif
        .task(id: session.revision) { await session.review() }
        .onAppear { doneFocused = true }
        .onDisappear { session.retire() }
        .onReceive(feedback.$revision.dropFirst()) { _ in if !session.current { close() } }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in
            if !session.current { close() }
        }
        .onReceive(playback.$activePlayers) { if $0 > 0 { close() } }
        .onValueChange(of: phase) { if $0 == .background { close() } }
        .alert("Delete permanently?", isPresented: Binding(
            get: { deleting != nil && session.current }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete permanently", role: .destructive) {
                doneFocused = true
                session.change(item, .delete)
            }
        } message: { item in
            Text("This removes \(DownloadDisk.title(item.record.displayTitle)) from this device, including its downloaded subtitles. You can’t undo this. Copies saved elsewhere are unchanged.")
        }
        #if !os(tvOS)
        .fileImporter(isPresented: $choosing, allowedContentTypes: destination ? [.folder] : [.movie, .data],
                      allowsMultipleSelection: false) { [picker, destination] result in
            guard picker == self.picker, session.current else { return }
            session.picked(result, destination: destination)
        }
        .alert("Move to this folder?", isPresented: $moving) {
            Button("Cancel", role: .cancel) {}
            Button("Move") { session.start(move: true) }
        } message: {
            Text("After verifying the copy, VortX moves the original to Recently Removed. Restore it to play in Downloads. Space is freed only after permanent deletion.")
        }
        #endif
    }

    private func close() {
        session.retire()
        dismiss()
    }

    private var storage: some View {
        let removed = session.entries.filter(\.removed)
        let active = session.entries.filter { !$0.removed }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                if !session.focused {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        let unmeasured = session.entries.contains { $0.identity != nil && $0.verified == nil }
                        metric("Verified on disk", unmeasured ? nil : total(session.entries.compactMap(\.verified)))
                        metric("Estimated progress", total(session.entries.compactMap(\.estimated)))
                        metric("Free on this device", session.available)
                        note("Verified sizes come from files, including Recently Removed. Estimates are reported transfer progress. Server saves and recordings have separate storage.")
                    }
                    .padding(Theme.Space.md).vortxSettingsCard()
                    #if os(tvOS)
                    note("Apple TV can reclaim files when storage runs low. It doesn’t offer a local folder picker.")
                    #else
                    Button { choose(destination: false) } label: {
                        Label("Copy a video I own", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(ChipButtonStyle())
                    #endif
                }
                if session.checking { ProgressView("Checking local files…") }
                else if session.entries.isEmpty { note("No downloads to review for this profile.") }
                Button { session.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .buttonStyle(ChipButtonStyle()).disabled(session.checking)
                if !removed.isEmpty {
                    Text("Recently Removed").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                    note("Restore any available file, or delete it permanently to free space. VortX never empties this list automatically.")
                    ForEach(removed) { row($0) }
                }
                if !active.isEmpty {
                    Text("Downloads").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                    ForEach(active) { row($0) }
                }
            }
            .padding(Theme.Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ entry: DownloadDisk.Entry) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(DownloadDisk.title(entry.record.displayTitle)).font(Theme.Typography.cardTitle)
                Text(status(entry)).font(Theme.Typography.body)
                if session.savedFromPlayer(entry) { note("Saved from player") }
                if entry.verified != nil || (entry.record.isHLSPackage && entry.identity != nil) {
                    metric("Verified size", entry.verified)
                }
                if let progress = entry.estimated { metric("Estimated progress", progress) }
                if entry.state == .partial, entry.record.bytesTotal > 0, !entry.record.isHLSPackage {
                    metric("Expected size", entry.record.bytesTotal)
                }
                if entry.record.isHLSPackage { note("System-managed package. Folder copies aren’t available.") }
                #if os(macOS)
                if entry.record.macDownloadLocationID != nil { note("Saved on a download drive.") }
                #endif
            }
            .accessibilityElement(children: .combine)
            if entry.removed {
                if entry.canRestore {
                    Button {
                        doneFocused = true
                        session.change(entry, .restore)
                    } label: { Label("Undo removal", systemImage: "arrow.uturn.backward") }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text(DownloadDisk.title(entry.record.displayTitle)))
                }
                if entry.canDelete {
                    Button(role: .destructive) { deleting = entry } label: {
                        Label("Delete permanently", systemImage: "trash.fill")
                    }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text(DownloadDisk.title(entry.record.displayTitle)))
                }
            } else {
                #if !os(tvOS)
                if entry.canCopy {
                    Button {
                        session.select(entry)
                        if session.source != nil { choose(destination: true) }
                    } label: { Label("Copy or move", systemImage: "folder") }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text(DownloadDisk.title(entry.record.displayTitle)))
                }
                #endif
                if entry.canRemove {
                    Button {
                        doneFocused = true
                        session.change(entry, .remove)
                    } label: { Label("Move to Recently Removed", systemImage: "trash") }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text(DownloadDisk.title(entry.record.displayTitle)))
                } else if entry.record.state != .completed {
                    note("Use the download queue to manage unfinished transfers.")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.md)
        .vortxSettingsCard()
        #if os(tvOS)
        .focusable(!entry.canRestore && !entry.canDelete && !entry.canRemove)
        #endif
    }

    private func status(_ entry: DownloadDisk.Entry) -> String {
        switch entry.state {
        case .completed: return String(localized: "Completed")
        case .partial: return String(localized: "Partial download")
        case .waiting: return String(localized: "No verified file yet")
        case .missing: return String(localized: "Missing file")
        case .changed: return String(localized: "File changed. The replacement is protected.")
        case .unavailable: return String(localized: "File unavailable. Check the drive and access permissions.")
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func total(_ bytes: [Int64]) -> Int64? {
        var total: Int64 = 0
        for count in bytes {
            guard count >= 0, total <= Int64.max - count else { return nil }
            total += count
        }
        return total
    }

    private func metric(_ name: LocalizedStringKey, _ value: Int64?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name)
            Spacer(minLength: Theme.Space.sm)
            if let value { Text(ByteCountFormatter.string(fromByteCount: value, countStyle: .file)).monospacedDigit() }
            else { Text("Unknown") }
        }
        .font(Theme.Typography.body)
        .accessibilityElement(children: .combine)
    }

    #if !os(tvOS)
    private func choose(destination: Bool) {
        guard session.current else { return }
        self.destination = destination
        picker = UUID()
        choosing = true
    }

    private func transfer(_ source: DownloadDiskCopy.Source) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text(session.sourceName ?? "").font(Theme.Typography.cardTitle)
            metric("File size", source.bytes)
            if let folder = session.folder {
                Text(folder.handle.url.lastPathComponent).font(Theme.Typography.cardTitle)
                metric("Free in destination", folder.available)
            }
            if let progress = session.progress {
                ProgressView(value: progress) {
                    if progress < 0.5 { Text("Copying…") }
                    else { Text("Verifying every byte…") }
                }
                .tint(Theme.Palette.accent)
                Button("Cancel copy", role: .cancel) { session.cancel() }.buttonStyle(ChipButtonStyle())
            } else {
                note("Choose a local folder. Only the video is copied. Keep this window open while the copy is verified.")
                Button { choose(destination: true) } label: { Label("Choose folder", systemImage: "folder") }
                    .buttonStyle(ChipButtonStyle())
                if session.canFit {
                    Button("Copy and verify") { session.start(move: false) }.buttonStyle(PrimaryActionStyle())
                    if session.canMove {
                        Button("Move and verify") { moving = true }.buttonStyle(ChipButtonStyle())
                    }
                }
                Button("Cancel", role: .cancel) { session.cancel() }.buttonStyle(ChipButtonStyle())
            }
        }
        .padding(Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    #endif
}

import Combine
import Foundation
import SwiftUI
import UIKit

/// The host can prepare a short-lived copy of a direct trailer already chosen for a settled Home poster.
/// No catalogue walk, launch-time lookup or background lease. The extension receives only a local receipt.
@MainActor enum TopShelfPreviews {
    private typealias Item = TopShelfSnapshot.Item
    private typealias Preview = TopShelfSnapshot.Preview

    private struct Grant {
        let title: PosterTrailer
        let sources: [URL]
        let media: URL
        let access: TVArtworkAccess
        let item: Item

        @MainActor var valid: Bool {
            access.isCurrent && enabled && PosterTrailerSession.permitted(.shared)
                && !LiveStationPrivacy.membership.withholds(title.id)
                && PosterTrailerSession.sources(title) == sources
        }
    }

    private struct Ready {
        let grant: Grant
        let preview: Preview
        let file: URL
    }

    private static var ready: [Ready] = []
    private static var pending: (ticket: UUID, grant: Grant, work: Task<Void, Never>)?
    private static var observer: AnyCancellable?
    private static var firstPublication = true

    /// Use the same Save Data rule as Home. Direct trailers lack dates and teaser labels, so
    /// a filtered selection must wait for a provider that can supply that metadata.
    private static var enabled: Bool {
        let defaults = UserDefaults.standard
        let networkUse = ConnectivityMonitor.shared.networkUse
        let filtered = defaults.bool(forKey: "stremiox.trailerAutoplayTeasersOnly")
            || (defaults.string(forKey: "stremiox.trailerAutoplayOrder") ?? "any") != "any"
        return TopShelfPlan.permitsPreview(TopShelfSnapshotWriter.gateInput(profiles: .shared),
            autoplay: defaults.object(forKey: "stremiox.autoplayTrailers") as? Bool ?? true,
            savesData: networkUse.pausesAutomaticTrailers,
            systemAllows: UIAccessibility.isVideoAutoplayEnabled && !UIAccessibility.isReduceMotionEnabled,
            requiresSelection: filtered)
    }

    private static var mayTransfer: Bool {
        let networkUse = ConnectivityMonitor.shared.networkUse
        guard !networkUse.pausesAutomaticTrailers else { return false }
        switch networkUse.cost {
        case .offline, .unknown: return false
        default: break
        }
        return UIApplication.shared.applicationState == .active && !FullscreenPlaybackGate.shared.playerActive
    }

    /// Only subscribe after an eligible offer. Revoke on the next main turn, after @Published commits.
    private static func observeRevocation() {
        guard observer == nil else { return }
        let events: [AnyPublisher<Void, Never>] = [
            CoreBridge.shared.$addons.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            ProfileStore.shared.$activeID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            ProfileStore.shared.$profiles.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            LiveStationPrivacy.shared.$revision.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            ConnectivityMonitor.shared.$networkUse.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            FullscreenPlaybackGate.shared.$activePlayers.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]
        let notifications = [UserDefaults.didChangeNotification, RemoteConfig.didInstall,
                             UIAccessibility.videoAutoplayStatusDidChangeNotification,
                             UIAccessibility.reduceMotionStatusDidChangeNotification,
                             UIApplication.willResignActiveNotification]
        observer = Publishers.MergeMany(events + notifications.map { name in
            NotificationCenter.default.publisher(for: name).map { _ in () }.eraseToAnyPublisher()
        }).receive(on: DispatchQueue.main).sink { _ in
            guard !ready.isEmpty || pending != nil else { return }
            if let load = pending, !mayTransfer || !load.grant.valid { cancelPending() }
            guard ready.contains(where: { !$0.grant.valid }) else { return }
            clear()
            TopShelfSnapshotWriter.publishCurrent()
        }
    }

    static func offer(_ trailer: TrailerRequest, for title: PosterTrailer, sources: [URL],
                      stillFocused: @escaping @MainActor @Sendable () -> Bool) -> UUID? {
        // A fresh match supersedes the old movie even if the provider changed to a manual-only source.
        if ready.contains(where: { $0.grant.title == title && $0.grant.media != trailer.directURL }) {
            discard { $0.grant.title == title }
            TopShelfSnapshotWriter.publishCurrent()
        }
        guard let direct = trailer.directURL, trailer.playableURL == direct,
              ["mp4", "m4v"].contains(direct.pathExtension.lowercased()),
              !sources.isEmpty, let item = TopShelfSnapshotWriter.previewItem(for: title),
              mayTransfer, let access = TVArtworkAccess() else { return nil }
        let grant = Grant(title: title, sources: sources, media: direct, access: access, item: item)
        guard grant.valid, let container = TopShelfSnapshot.containerURL else { return nil }
        if ready.contains(where: { $0.grant.title == title && $0.grant.valid &&
            TopShelfSnapshot.previewVideoURL(for: item.replacingPreview($0.preview), inContainer: container) != nil
        }) { return nil }
        observeRevocation()
        cancelPending()
        let ticket = UUID()
        let work = Task(priority: .utility) { @MainActor in
            defer { if pending?.ticket == ticket { pending = nil } }
            // Give the foreground player its initial buffers. A passing focus starts no transfer.
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && pending?.ticket == ticket && stillFocused() && mayTransfer && grant.valid
                    && TopShelfSnapshotWriter.previewItem(for: title) != nil
            }
            guard current(), await AddonURLGuard.validate(direct, access: .publicNetwork) == nil, current() else { return }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(ticket.uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let preview = await TopShelfPreviewFetcher.fetch(direct, to: temporary), current(),
                  let file = commit(temporary, preview: preview, item: item, container: container) else { return }
            discard { $0.grant.item.shelfIdentifier == item.shelfIdentifier }
            if ready.count >= 3 { remove(ready.removeFirst()) }
            ready.append(Ready(grant: grant, preview: preview, file: file))
            pending = nil
            TopShelfSnapshotWriter.publishCurrent()
        }
        pending = (ticket, grant, work)
        return ticket
    }

    static func cancel(_ ticket: UUID) {
        if pending?.ticket == ticket { cancelPending() }
    }

    /// A single same-volume rename makes a fully inspected, closed file visible. Never follow a directory link.
    private static func commit(_ temporary: URL, preview: Preview, item: Item, container: URL) -> URL? {
        let directory = Preview.directory(in: container)
        let file = preview.file(for: item, in: container)
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? manager.attributesOfItem(atPath: directory.path)[.type]) as? FileAttributeType == .typeDirectory,
              rename(temporary.path, file.path) == 0 else { return nil }
        guard TopShelfSnapshot.previewVideoURL(for: item.replacingPreview(preview), inContainer: container) == file else {
            try? manager.removeItem(at: file)
            return nil
        }
        return file
    }

    /// Recheck both title lists, ownership and permissions on every write. A relaunch has no current provider
    /// grants, so no previous launch's movie is reused. The branded backdrop and both actions stay unchanged.
    static func attaching(to content: TopShelfSnapshot.Content) -> TopShelfSnapshot.Content {
        if firstPublication {
            firstPublication = false
            clear()
        }
        guard !ready.isEmpty || pending != nil else { return content }
        guard content.layout == .spotlight else { clear(); return content }
        let shown = Set((content.items + content.recommended).filter { $0.wide != nil }.map(\.shelfIdentifier))
        func permitted(_ grant: Grant) -> Bool {
            shown.contains(grant.item.shelfIdentifier) && grant.valid
                && TopShelfSnapshotWriter.previewItem(for: grant.title) != nil
        }
        if let load = pending, !permitted(load.grant) { cancelPending() }
        discard { !permitted($0.grant) ||
            TopShelfSnapshot.previewVideoURL(for: $0.grant.item.replacingPreview($0.preview)) != $0.file }
        guard !ready.isEmpty else { return content }
        func decorate(_ item: Item) -> Item {
            item.replacingPreview(ready.first { $0.grant.item.shelfIdentifier == item.shelfIdentifier }?.preview)
        }
        return .init(items: content.items.map(decorate), recommended: content.recommended.map(decorate),
                     layout: content.layout, labels: content.labels)
    }

    private static func cancelPending() {
        pending?.work.cancel()
        pending = nil
    }

    private static func remove(_ entry: Ready) {
        let directory = entry.file.deletingLastPathComponent()
        let manager = FileManager.default
        guard (try? manager.attributesOfItem(atPath: directory.path)[.type]) as? FileAttributeType == .typeDirectory else { return }
        try? manager.removeItem(at: entry.file)
    }

    private static func discard(where refused: (Ready) -> Bool) {
        ready.removeAll { entry in
            guard refused(entry) else { return false }
            remove(entry)
            return true
        }
    }

    private static func clear() {
        cancelPending()
        ready.removeAll()
        guard TopShelfSnapshot.appGroupSource == .canonical || TopShelfSnapshot.appGroupSource == .dedicated,
              let container = TopShelfSnapshot.containerURL else { return }
        try? FileManager.default.removeItem(at: Preview.directory(in: container))
    }
}

/// Tells the Top Shelf writer while this page shows a moving preview, so no wide picture is made beside it.
struct TopShelfPreviewWatch: ViewModifier {
    @State private var page = UUID()
    @State private var moving = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(TrailerBackdropMovingKey.self) { [binding = $moving] in binding.wrappedValue = $0 }
            .onChange(of: moving) { (_: Bool, now: Bool) in TopShelfSnapshotWriter.previewMoved(now, on: page) }
            .onAppear { TopShelfSnapshotWriter.previewMoved(moving, on: page) }
            .onDisappear { TopShelfSnapshotWriter.previewMoved(false, on: page) }
    }
}

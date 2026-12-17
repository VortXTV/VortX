import SwiftUI

/// One presentation, one manual comparison. No persisted preferences, background refresh or playback changes.
@MainActor
final class CloudSourceSession: ObservableObject {
    struct Check: Sendable {
        let isCurrent: @MainActor @Sendable () -> Bool
        let verify: @Sendable () async throws -> CloudSourceOrder
    }

    enum State: Equatable { case idle, checking, unavailable, empty, ordered(Int) }
    @Published private(set) var state = State.idle
    private var work: Task<Void, Never>?
    private var order: CloudSourceOrder?
    private var isCurrent: (@MainActor @Sendable () -> Bool)?
    private var expiry = ContinuousClock.now

    var activeOrder: CloudSourceOrder? {
        guard let order, ContinuousClock.now < expiry, isCurrent?() == true else { return nil }
        return order
    }

    func clear() {
        work?.cancel()
        work = nil
        order = nil
        isCurrent = nil
        state = .idle
    }

    func start(_ check: Check?) {
        clear()
        guard let check, check.isCurrent() else { state = .unavailable; return }
        state = .checking
        let started = ContinuousClock.now
        expiry = started.advanced(by: .seconds(15))
        work = Task { [weak self] in
            let result = try? await withThrowingTaskGroup(of: CloudSourceOrder.self) { group in
                group.addTask { try await check.verify() }
                group.addTask {
                    try await Task.sleep(until: started.advanced(by: .seconds(8)), clock: .continuous)
                    throw CancellationError()
                }
                defer { group.cancelAll() }
                return try await group.next()
            }
            guard !Task.isCancelled else { return }
            guard check.isCurrent(), let result, ContinuousClock.now < started.advanced(by: .seconds(8)) else {
                self?.state = .unavailable
                return
            }
            guard !result.ids.isEmpty else { self?.state = .empty; return }
            self?.isCurrent = check.isCurrent
            self?.order = result
            self?.state = .ordered(result.ids.count)
            try? await Task.sleep(until: started.advanced(by: .seconds(15)), clock: .continuous)
            if !Task.isCancelled { self?.clear() }
        }
    }
}

struct CloudSourceOrderControl: View {
    @ObservedObject var session: CloudSourceSession
    @ObservedObject var sourceList: SourceListModel
    let meta: PlaybackMeta
    let isEpisode: Bool
    let filter: String?
    var onManual: @MainActor () -> Void = {}
    @ObservedObject private var keys = DebridKeys.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @Environment(\.scenePhase) private var scenePhase

    private var title: String {
        switch session.state {
        case .idle: "TorBox library first"
        case .checking: "Cancel library check"
        case .empty: "No library matches · Retry"
        case .unavailable: "Library unavailable · Retry"
        case .ordered(let count): "Clear library order · \(count)"
        }
    }

    var body: some View {
        if keys.isConfigured(.torBox), profiles.active?.isKids == false, !profiles.needsPicker,
           sourceList.isSettled, isEpisode || meta.type == "movie" {
            Button {
                switch session.state {
                case .ordered, .checking: session.clear()
                default:
                    guard scenePhase == .active else { return }
                    onManual()
                    session.start(sourceList.libraryCheck(meta: meta, isEpisode: isEpisode, filter: filter))
                }
            } label: {
                Label(title, systemImage: "icloud").fixedSize()
            }
            .buttonStyle(ChipButtonStyle(selected: session.activeOrder != nil, profileTinted: true))
            .accessibilityHint("Checks up to 100 sources and four TorBox transfers. Keeps every row and leaves Play unchanged.")
            .onDisappear { session.clear() }
            .onValueChange(of: scenePhase) { phase in if phase != .active { session.clear() } }
            .onValueChange(of: filter) { _ in session.clear() }
            .onValueChange(of: sourceList.quickFilters) { _ in session.clear() }
            .onValueChange(of: sourceList.libraryGeneration) { _ in session.clear() }
            .onValueChange(of: meta.videoId) { _ in session.clear() }
            .onValueChange(of: profiles.activeID) { _ in session.clear() }
            .onValueChange(of: keys.revision) { _ in session.clear() }
        }
    }
}

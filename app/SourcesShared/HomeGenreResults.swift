import Combine
import Foundation

/// A filtered row owns its own offset. Using an engine board generation here would
/// request the unfiltered catalogue and mix its results with the selected genre.
@MainActor final class HomeGenreResults: ObservableObject {
    typealias Fetch = @Sendable (URL, @escaping @Sendable () -> Bool) async throws -> [CoreMeta]

    @Published private(set) var items: [CoreMeta] = []
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var loaded = false
    private(set) var offset: Int?
    private var task: Task<Void, Never>?
    private var generation = UUID()

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        busy = false
    }

    func retire() {
        cancel()
        items = []
        offset = nil
        loaded = false
        failed = false
    }

    @discardableResult
    func load(_ source: HomeGenreCatalogues.Entry, filter: HomeCatalogueLayout.Genre,
              current: @escaping @MainActor @Sendable () -> Bool, permitted: @escaping @Sendable () -> Bool,
              fetch: Fetch? = nil) -> Task<Void, Never>? {
        guard !busy, !loaded || offset != nil, current(), permitted(),
              let url = source.url(for: filter, skip: offset) else { return nil }
        let original = UUID()
        generation = original
        let skipped = offset ?? 0
        failed = false
        busy = true
        task = Task { [weak self] in
            defer {
                if let self, self.generation == original { self.task = nil; self.busy = false }
            }
            guard !Task.isCancelled, self?.generation == original, current(), permitted() else { return }
            do {
                let page: [CoreMeta]
                if let fetch { page = try await fetch(url, permitted) }
                else { page = try await Self.fetch(url, current: current, permitted: permitted) }
                guard let self, !Task.isCancelled, generation == original, current(), permitted() else { return }
                guard page.allSatisfy(source.accepts) else { failed = true; return }
                var seen = Set(items.map(\.catalogIdentity))
                let batch = page.filter { seen.insert($0.catalogIdentity).inserted }
                let limit = XperienceCatalogClient.maximumItems
                items += batch.prefix(limit - items.count)
                // Providers count every returned item, including a repeated boundary item.
                let count = skipped + page.count
                offset = !batch.isEmpty && count < limit && source.url(for: filter, skip: count) != nil ? count : nil
                loaded = true
            } catch {
                guard let self, !Task.isCancelled, generation == original, current(), permitted() else { return }
                failed = true
            }
        }
        return task
    }

    private nonisolated static func fetch(_ url: URL, current: @escaping @MainActor @Sendable () -> Bool,
                                          permitted: @escaping @Sendable () -> Bool) async throws -> [CoreMeta] {
        guard permitted() else { throw CancellationError() }
        let response = try await AddonURLGuard.fetch(url, context: .xperienceCatalog, followRedirects: false,
                                                     beforeSend: current, permitted: permitted)
        guard response.finalURL == url, permitted() else { throw CancellationError() }
        return try XperienceCatalogClient.decode(response.data)
    }
}

import Combine
import Foundation

/// Manual list order only. Each installation retains its own slot and each occurrence
/// its exact original position on ties. Unknown sizes stay last in both directions.
enum NZBDisplayOrder: CaseIterable, Sendable {
    case original, largest, smallest, availability, status

    struct Fact {
        enum Status: Int { case played, opened, unknown, failed }
        var bytes: Int64?
        var cached: Bool
        var status: Status

        var availability: Int { status == .failed ? 2 : cached ? 0 : 1 }
    }

    func sorted<Row>(_ rows: [Row], fact: (Row) -> Fact) -> [Row] {
        guard self != .original, rows.count > 1 else { return rows }
        let facts = rows.map(fact)
        func key(_ index: Int) -> Int64 {
            let value = facts[index]
            switch self {
            case .original: return 0
            case .availability: return Int64(value.availability)
            case .status: return Int64(value.status.rawValue)
            case .largest, .smallest:
                guard let size = value.bytes, size > 0 else { return .max }
                return self == .largest ? -size : size - 1
            }
        }
        return rows.indices.sorted { key($0) < key($1) }.map { rows[$0] }
    }
}

/// A tap is the only producer. Gate it before scheduling, again before dispatch and
/// after the response. Cancel only the work belonging to the departing list.
@MainActor final class SourceRetryQueue: ObservableObject {
    enum Provider: Hashable { case addon(Int), indexer(Int, generation: Int) }
    struct Key: Hashable {
        let request: UUID
        let accountIntent: UInt64
        let profileVisit: UInt64
        let provider: Provider
    }
    private struct Attempt {
        let id: UUID
        let visit: UUID
        let task: Task<Void, Never>
    }
    private var attempts: [Key: Attempt] = [:]
    private var failures: [Key: UUID] = [:]

    // Match the detail page's eight stream workers. Overflow is never queued.
    func canStart(_ key: Key) -> Bool { attempts.count < 8 && attempts[key] == nil }
    func isRunning(_ key: Key) -> Bool { attempts[key] != nil }
    func failed(_ key: Key) -> Bool { failures[key] != nil }

    func begin(_ key: Key, visit: UUID, current: @escaping @MainActor () -> Bool,
               run: @escaping @MainActor () async -> Bool) {
        guard canStart(key), current() else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self, attempts[key]?.id == id else { return }
            defer {
                if attempts[key]?.id == id {
                    attempts[key] = nil
                    objectWillChange.send()
                }
            }
            guard !Task.isCancelled, current() else { return }
            let recovered = await run()
            guard !Task.isCancelled, attempts[key]?.id == id, !recovered, current() else { return }
            failures[key] = visit
        }
        failures[key] = nil
        attempts[key] = Attempt(id: id, visit: visit, task: task)
        objectWillChange.send()
    }

    func cancel(visit: UUID? = nil, request: UUID? = nil, indexerGeneration: Int? = nil) {
        func matches(_ key: Key, _ owner: UUID) -> Bool {
            if key.request == request || owner == visit { return true }
            if case .indexer(_, let generation) = key.provider { return generation == indexerGeneration }
            return false
        }
        let departing = attempts.filter { matches($0.key, $0.value.visit) }
        let previous = failures.count
        failures = failures.filter { !matches($0.key, $0.value) }
        for key in departing.keys { attempts[key] = nil }
        for attempt in departing.values { attempt.task.cancel() }
        if !departing.isEmpty || failures.count != previous { objectWillChange.send() }
    }

    func wait(for key: Key) async { await attempts[key]?.task.value }
}

/// Keep only the original query and its ordered provider identities. A retry must
/// read the current revision's key from secure storage again at the moment of use.
struct NZBRecoveryBatch: Sendable {
    let query: NZBIndexerClient.Search
    let providers: [(id: String, name: String)]
    var failed: Set<Int>

    func inserting<Group>(_ result: Group, into groups: [Group], slot: Int, id: (Group) -> String) -> [Group]? {
        guard failed.contains(slot), providers.indices.contains(slot),
              id(result) == "nzbindexer:" + providers[slot].id,
              !groups.contains(where: { id($0) == id(result) }) else { return nil }
        let next = Set(providers.dropFirst(slot + 1).map { "nzbindexer:" + $0.id })
        var updated = groups
        updated.insert(result, at: groups.firstIndex { next.contains(id($0)) } ?? groups.endIndex)
        return updated
    }
}

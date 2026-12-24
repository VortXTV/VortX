import CryptoKit
import Foundation

/// Device-only restrictions for one installed configuration. The raw transport, which may
/// contain an API key, is never a preference key or part of a playback record.
@MainActor final class InstalledDebridAccess {
    static let shared = InstalledDebridAccess()
    static let unresolved = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    struct Selection: Sendable {
        let id: UUID
        let slot: String
        let services: Set<DebridService>
        let isAttached: @MainActor @Sendable () -> Bool
    }

    private let read: (String) -> Any?
    private let write: (String, [String]) -> Void
    private var live: [UUID: Selection] = [:]
    private var bySlot: [String: UUID] = [:]

    init(read: @escaping (String) -> Any? = { UserDefaults.standard.object(forKey: $0) },
         write: @escaping (String, [String]) -> Void = { UserDefaults.standard.set($1, forKey: $0) }) {
        self.read = read
        self.write = write
    }

    nonisolated static func slot(namespace: String, profile: UUID, transport: String) -> String {
        let data = Data((namespace + "\0" + profile.uuidString + "\0" + transport).utf8)
        return "vortx.addonServices." + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func saved(_ slot: String) -> Set<DebridService> {
        guard let raw = read(slot) else { return Set(DebridService.allCases) }
        guard let names = raw as? [String] else { return [] }
        let services = Set(names.compactMap(DebridService.init(rawValue:)))
        return services.count == names.count ? services : []
    }

    func bind(slot: String, current: @escaping @MainActor @Sendable () -> Bool) -> Selection {
        if let prior = bySlot[slot], let selection = live[prior], selection.isAttached() { return selection }
        // A profile, account or installation transition must also retire any outstanding reads.
        for (id, old) in live where !old.isAttached() {
            bySlot[old.slot] = nil
            live[id] = nil
        }
        let selection = Selection(id: UUID(), slot: slot, services: saved(slot), isAttached: current)
        bySlot[slot] = selection.id
        live[selection.id] = selection
        return selection
    }

    func selection(_ id: UUID) -> Selection? {
        guard let value = live[id], value.isAttached() else { return nil }
        return value
    }

    /// The detached rank may compare only unrestricted installations. The snapshot
    /// cannot grant a tap. Recheck the selected ID's attachment on the main actor.
    var unrestrictedWatchSlots: [UUID: String] {
        let all = Set(DebridService.allCases)
        return live.compactMapValues { $0.services == all ? $0.slot : nil }
    }

    func permitsLegacy(_ slot: String, service: DebridService) -> Bool {
        saved(slot).contains(service)
    }

    func playbackSlot(for id: UUID?) -> String? {
        guard let id else { return nil }
        // An expired source cannot become an unrestricted standalone row after a restart.
        return selection(id)?.slot ?? ""
    }

    func permits(_ id: UUID?, _ service: DebridService) -> Bool {
        guard let id else { return true } // Standalone, locally produced rows have no add-on.
        return selection(id)?.services.contains(service) == true
    }

    func save(_ services: Set<DebridService>, replacing selection: Selection) -> Bool {
        guard let prior = self.selection(selection.id), prior.slot == selection.slot else { return false }
        let names = services.map(\.rawValue).sorted()
        live[prior.id] = nil
        bySlot[prior.slot] = nil
        write(prior.slot, names)
        return (read(prior.slot) as? [String]) == names
    }
}

/// Cache badges are shared by hash. If two installed add-ons offer the same file, only
/// ask services permitted by both. A selection still uses that row's own grant.
struct InstalledServiceBatch: Equatable, Sendable {
    private(set) var allowed: [String: Set<DebridService>] = [:]
    private(set) var origins: Set<UUID> = []
    private var choices: [UUID: Set<DebridService>] = [:]

    @MainActor mutating func insert(_ hash: String, origin: UUID?) {
        let services: Set<DebridService>
        if let origin {
            if let known = choices[origin] { services = known }
            else {
                let selection = InstalledDebridAccess.shared.selection(origin)
                services = selection?.services ?? []
                if selection != nil { origins.insert(origin) }
                choices[origin] = services
            }
        } else { services = Set(DebridService.allCases) }
        allowed[hash] = allowed[hash]?.intersection(services) ?? services
    }

    /// TorBox can identify one NZB by its provider digest or by the URL digest.
    /// A denied alias denies every linked key, including links across merged pages.
    mutating func restrictUsenetAliases(_ keysByURL: [String: Set<String>]) {
        var neighbors: [String: Set<String>] = [:]
        for keys in keysByURL.values where keys.count > 1 {
            guard let first = keys.first else { continue }
            for key in keys where key != first {
                neighbors[first, default: []].insert(key)
                neighbors[key, default: []].insert(first)
            }
        }
        var visited = Set(neighbors.keys.filter { allowed[$0]?.contains(.torBox) != true })
        var pending = Array(visited)
        while let key = pending.popLast() {
            allowed[key]?.remove(.torBox)
            for other in neighbors[key] ?? [] where visited.insert(other).inserted { pending.append(other) }
        }
    }

    func hashes(for service: DebridService) -> Set<String> {
        Set(allowed.compactMap { $0.value.contains(service) ? $0.key : nil })
    }

    @MainActor var isCurrent: Bool { origins.allSatisfy { InstalledDebridAccess.shared.selection($0) != nil } }
}

/// A credential lease may launch a detached task. Pass this narrower proof explicitly
/// across that boundary and check it at every HTTP request, including multi-step retries.
enum InstalledServiceRequest {
    @TaskLocal static var origins: Set<UUID> = []

    static func check() async throws {
        try Task.checkCancellation()
        let ids = origins
        if !ids.isEmpty {
            let valid = await MainActor.run { ids.allSatisfy { InstalledDebridAccess.shared.selection($0) != nil } }
            guard valid else { throw CancellationError() }
            try Task.checkCancellation()
        }
    }
}

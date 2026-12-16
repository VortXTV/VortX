import Foundation

/// Transport rules for the VortX streaming server. An unavailable server fails closed.
enum NativeTransportPolicy {
    #if os(macOS)
    /// The child and the app each own an independent connection budget. Serialize only
    /// conflicting logins between them. The engine still limits concurrent child streams.
    final class MacAdmission: @unchecked Sendable {
        static let shared = MacAdmission()
        enum Runtime { case child, repair }
        enum Conflict { case inUse, awaitingExit }
        private let lock = NSLock()
        private var child: (process: ObjectIdentifier, generation: UUID, published: @Sendable () -> Bool)?
        private var betweenChildren = false
        private struct Ticket {
            let runtime: Runtime
            let keys: Set<Int>
            let generation: UUID?
            var bound = false
            var createFinished = false
            var earlyDrain: Bool?
        }
        private var active: [UUID: Ticket] = [:]
        private var unconfirmed = Set<Int>()
        private var unknownChild = false

        func childStarted(_ process: Process, published: @escaping @Sendable () -> Bool = { true }) {
            lock.withLock {
                child = (ObjectIdentifier(process), UUID(), published)
                betweenChildren = false
            }
        }

        func childExited(_ process: Process) {
            guard !process.isRunning else { return }
            lock.withLock {
                guard child?.process == ObjectIdentifier(process) else { return }
                // A delivered stream belongs to this exact process. A pending request
                // could still reach a replacement that reuses the port.
                active = active.filter { !$0.value.bound || $0.value.generation != child?.generation }
                child = nil
                betweenChildren = true
                unknownChild = false
                unconfirmed.removeAll()
            }
        }

        /// Match the engine's account boundary without retaining any login or provider URL.
        /// An empty set means we cannot identify the whole route, so it conflicts with all.
        private static func accounts(_ servers: [String]) -> Set<Int> {
            var result = Set<Int>()
            for server in servers {
                guard let parts = URLComponents(string: server), var host = parts.host?.lowercased(),
                      let scheme = parts.scheme?.lowercased(), ["nntp", "nntps"].contains(scheme) else { return [] }
                while host.last == "." { host.removeLast() }
                guard !host.isEmpty else { return [] }
                var key = Hasher()
                key.combine(host)
                let user = parts.user ?? ""
                key.combine(user)
                if user.isEmpty {
                    key.combine(scheme)
                    key.combine(parts.port ?? (scheme == "nntps" ? 563 : 119))
                }
                result.insert(key.finalize())
            }
            return result
        }

        private func conflictLocked(_ runtime: Runtime, _ keys: Set<Int>) -> Conflict? {
            if runtime == .repair,
               unknownChild || (!unconfirmed.isEmpty && (keys.isEmpty || !unconfirmed.isDisjoint(with: keys))) {
                return .awaitingExit
            }
            if active.values.contains(where: { held in
                held.runtime != runtime && (keys.isEmpty || held.keys.isEmpty || !held.keys.isDisjoint(with: keys))
            }) { return .inUse }
            return nil
        }

        func repairConflict(_ servers: [String]) -> Conflict? {
            let keys = Self.accounts(servers)
            return lock.withLock { conflictLocked(.repair, keys) }
        }

        var publication: UUID? { lock.withLock { child?.generation } }

        var protectsMedia: Bool { lock.withLock { child != nil || betweenChildren } }

        private func currentLocked(_ publication: UUID?) -> Bool {
            !betweenChildren && publication == child?.generation && child?.published() != false
        }

        func isCurrent(_ publication: UUID?) -> Bool {
            lock.withLock { currentLocked(publication) }
        }

        func bindStream(_ ticket: UUID) -> Bool {
            lock.withLock {
                guard let held = active[ticket], held.runtime == .child, held.earlyDrain == nil,
                      currentLocked(held.generation) else { return false }
                active[ticket]?.bound = true
                return true
            }
        }

        func begin(_ runtime: Runtime, servers: [String], publication: UUID? = nil) -> UUID? {
            let keys = Self.accounts(servers)
            return lock.withLock {
                if runtime == .child && !currentLocked(publication) { return nil }
                guard conflictLocked(runtime, keys) == nil else { return nil }
                let ticket = UUID()
                active[ticket] = Ticket(runtime: runtime, keys: keys, generation: child?.generation)
                return ticket
            }
        }

        // Cancellation runs in a separate session. Its acknowledgement can
        // precede a queued create that reaches the next owner of the same port.
        func createFinished(_ ticket: UUID) {
            lock.withLock {
                active[ticket]?.createFinished = true
                if let drained = active[ticket]?.earlyDrain { releaseLocked(ticket, drained: drained) }
            }
        }

        func end(_ ticket: UUID, drained: Bool = false) {
            lock.withLock {
                if let held = active[ticket], held.runtime == .child, !held.createFinished {
                    active[ticket]?.earlyDrain = drained
                    return
                }
                releaseLocked(ticket, drained: drained)
            }
        }

        private func releaseLocked(_ ticket: UUID, drained: Bool) {
            guard let held = active.removeValue(forKey: ticket), held.runtime == .child else { return }
            if let generation = held.generation {
                if child == nil { return } // The exact process has exited.
                if drained && generation == child?.generation { return }
            }
            // An old child, missing proof or a reused port cannot establish that
            // all sockets drained. Keep the login blocked until verified exit.
            if held.keys.isEmpty { unknownChild = true }
            unconfirmed.formUnion(held.keys)
        }
    }
    #endif

    /// App launches must verify upstream TLS even when the parent shell carries a daemon-only
    /// development override. Preserve the rest of the environment and the server's normal policy.
    static func nativeServerEnvironment(from inherited: [String: String]) -> [String: String] {
        var environment = inherited
        environment["VORTX_PROXY_INSECURE_TLS"] = "0"
        return environment
    }

    /// A running process alone does not prove it owns its listening port. The caller supplies
    /// only this launch's unique port-file receipt, emitted by the native daemon after bind.
    static func boundNativePort(processRunning: Bool, receipt: String?) -> Int? {
        guard processRunning, let receipt,
              let port = Int(receipt.trimmingCharacters(in: .whitespacesAndNewlines)), port == 11470 else { return nil }
        return port
    }

    /// Only a literal loopback origin can receive provider credentials. No DNS aliases, URL
    /// credentials, custom paths or redirects are accepted by the credential-control client.
    static func localControlBase(_ raw: String) -> URL? {
        guard let parts = URLComponents(string: raw), parts.scheme == "http",
              let host = parts.host, ["127.0.0.1", "[::1]", "::1"].contains(host),
              let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        return parts.url
    }
}

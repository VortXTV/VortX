#if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || VORTX_PROTECTED_CONTROL_TEST
import Foundation
import os

/// One process-selected listener. Only the FIFO below mutates runtime/stop state.
/// The lock publishes immutable snapshots and fences foreground and owner changes
/// synchronously, including while a native start or a prior shutdown is suspended.
final class ProtectedNzbSession: @unchecked Sendable {
    typealias Control = ProtectedNzbControl
    struct Admission: Sendable {
        fileprivate let current: Control.Current
    }

    final class Binding: Sendable {
        fileprivate let control: Control
        fileprivate let owner: Control.Owner
        private let admission: Admission
        var mediaPort: UInt16 { owner.port }

        fileprivate init(control: Control, owner: Control.Owner, admission: Admission) {
            self.control = control
            self.owner = owner
            self.admission = admission
        }

        func isCurrent() -> Bool { admission.current() && owner.isCurrent() }

        func create(route: Control.Route, body: Data, requested: Int64?, free: Int64?,
                    savedEligibility: [String]? = nil, routeDeadline: ContinuousClock.Instant? = nil) async throws -> Control.Created {
            guard isCurrent() else { throw CancellationError() }
            return try await control.create(owner, route: route, request: body, requestedBytes: requested,
                                            freeBytes: free, savedEligibility: savedEligibility,
                                            routeDeadline: routeDeadline, retainLease: true, isCurrent: admission.current)
        }

        func cancel(_ operation: UUID) async {
            // A lost acknowledgement remains reserved in this client's bounded
            // submission table. Another submit must settle it before dispatch.
            for _ in 0..<3 {
                if (try? await control.closeLease(owner, operation: operation)) != nil { return }
            }
        }
    }

    /// A read can only borrow an already attached owner. It cannot warm a
    /// listener, attach credentials, extend a lease or revive a forgotten book.
    struct History: Sendable, Equatable {
        let id: UUID
        fileprivate weak var session: ProtectedNzbSession?
        fileprivate weak var binding: Binding?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

        func belongs(to source: Binding) -> Bool { binding === source && isCurrent() }

        /// Lock-only check for the final book commit. Session mutation never
        /// enters the book or invokes observers while holding the session lock.
        var attached: Bool {
            guard let binding else { return false }
            return session?.state.withLock { $0.binding === binding && $0.readable == id } == true
        }

        func isCurrent() -> Bool { binding?.isCurrent() == true && attached }

        func lookup(_ request: Data, current: @escaping Control.Current) async throws -> Control.Reply {
            guard let binding, isCurrent() else { throw Control.Failure.retired }
            return try await binding.control.lookup(binding.owner, route: .saved, request: request) {
                isCurrent() && current()
            }
        }
    }

    var readableHistory: History? {
        let (binding, id) = state.withLock { ($0.binding, $0.readable) }
        guard let binding, let id, binding.isCurrent() else { return nil }
        return History(id: id, session: self, binding: binding)
    }

    private struct State {
        var tail: Task<Void, Never>?
        var launch: UUID?
        var revision = UUID()
        var port: Int?
        var binding: Binding?
        var readable: UUID?
        var forgetID: UUID?
        var failed = false

        mutating func enqueue(_ action: @escaping @Sendable () async -> Void) {
            let previous = tail
            tail = Task.detached(priority: .userInitiated) {
                await previous?.value
                await action()
            }
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let gate: @Sendable () -> UUID?
    private let linked: @Sendable () -> Control?
    private let home: @Sendable () -> String
    private var runtime: (client: Control, owner: Control.Owner)?
    private var retired = false
    private var stopping: Control?

    init(home: @escaping @Sendable () -> String, gate: @escaping @Sendable () -> UUID?,
         linked: @escaping @Sendable () -> Control?) {
        self.home = home
        self.gate = gate
        self.linked = linked
    }

    var port: Int? { state.withLock { $0.port } }
    var mediaPublication: UUID? { state.withLock { $0.failed || $0.port == nil ? nil : $0.launch } }
    var status: String {
        let (port, binding, failed) = state.withLock { ($0.port, $0.binding, $0.failed) }
        if failed { return "Native streaming unavailable." }
        guard port != nil else { return "Enabled, waiting to start" }
        return binding?.isCurrent() == true ? "Media and local controls ready." : "Media ready."
    }

    func startIfNeeded() {
        state.withLock { state in
            guard state.launch == nil else { return }
            let launch = UUID()
            state.launch = launch
            state.failed = false
            state.enqueue { [self] in
                guard isLive(launch) else { return }
                do {
                    try await finishStop()
                    guard let client = linked() else { throw Control.Failure.unavailable }
                    let directory = home()
                    guard (directory as NSString).isAbsolutePath else { throw Control.Failure.unavailable }
                    // The bootstrap owner keeps media available before remote settings
                    // load. No caller can use it to perform a credential operation.
                    stopping = client
                    let owner = try await client.start(home: directory) { [weak self] in self?.isLive(launch) == true }
                    stopping = nil
                    runtime = (client, owner)
                    retired = false
                    self.state.withLock { if $0.launch == launch { $0.port = Int(owner.port) } }
                } catch { fail(launch) }
            }
        }
    }

    private func isLive(_ launch: UUID) -> Bool { state.withLock { $0.launch == launch } }

    private func fail(_ launch: UUID) {
        state.withLock {
            guard $0.launch == launch else { return }
            $0.port = nil
            $0.binding = nil
            $0.failed = true
        }
    }

    private func finishStop() async throws {
        guard let stopping else { return }
        try await stopping.retryFailedStop(ifPending: true)
        self.stopping = nil
    }

    func stop(wait: Bool = false) {
        let barrier = wait ? DispatchSemaphore(value: 0) : nil
        let hadOwner = state.withLock { state in
            let attached = state.binding != nil
            state.launch = nil
            state.binding = nil
            state.port = nil
            state.enqueue { [self] in
                defer { barrier?.signal() }
                do {
                    if let runtime {
                        self.runtime = nil
                        stopping = runtime.client
                        try await runtime.client.stop(runtime.owner)
                        stopping = nil
                    } else {
                        try await finishStop()
                    }
                } catch {
                    self.state.withLock { if $0.launch == nil { $0.failed = true } }
                }
            }
            return attached
        }
        if hadOwner { NotificationCenter.default.post(name: UsenetReleaseMemory.didChange, object: nil) }
        barrier?.wait()
    }

    /// Provider authority must survive neither an edit during warm-up nor an
    /// unavailable listener accidentally turning local consent into cloud consent.
    func providerFence() -> Control.Current {
        let original = state.withLock { $0.revision }
        return { [weak self] in self?.state.withLock { $0.revision == original } == true }
    }

    func capture(when current: @escaping Control.Current) -> Admission? {
        let (launch, revision) = state.withLock { ($0.launch, $0.revision) }
        guard let launch, let generation = gate(), current() else { return nil }
        return Admission { [weak self] in
            guard let self, self.gate() == generation, current() else { return false }
            return self.state.withLock { $0.launch == launch && $0.revision == revision && !$0.failed }
        }
    }

    /// A provider save, even a password-only edit, invalidates in-flight reads immediately.
    func invalidateOwner() {
        let hadOwner = state.withLock { state in
            state.revision = UUID()
            guard let binding = state.binding, let launch = state.launch else { return false }
            state.binding = nil
            state.enqueue { [self] in
                guard runtime?.owner === binding.owner, !retired else { return }
                do { try await retire(binding.control, binding.owner) }
                catch { fail(launch) }
            }
            return true
        }
        if hadOwner { NotificationCenter.default.post(name: UsenetReleaseMemory.didChange, object: nil) }
    }

    private func retire(_ client: Control, _ owner: Control.Owner) async throws {
        do {
            try await client.retire(owner)
            retired = true
        } catch {
            runtime = nil
            stopping = client
            throw error
        }
    }

    func binding(for admission: Admission) async throws -> Binding {
        guard admission.current(), !Task.isCancelled else { throw CancellationError() }
        let binding: Binding = try await withCheckedThrowingContinuation { continuation in
            state.withLock { state in
                state.enqueue { [self] in
                    do { continuation.resume(returning: try await bind(admission)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }
        guard admission.current(), binding.isCurrent(), !Task.isCancelled else { throw CancellationError() }
        return binding
    }

    private func bind(_ admission: Admission) async throws -> Binding {
        let (launch, existing) = state.withLock { ($0.launch, $0.binding) }
        guard let launch, let runtime, admission.current() else { throw CancellationError() }
        if let existing, existing.isCurrent() { return existing }
        do {
            if !retired { try await retire(runtime.client, runtime.owner) }
            guard admission.current() else { throw CancellationError() }
            // Only the listener lifetime controls attachment. A profile change during
            // attachment must neither stop the torrent listener nor publish a stale owner.
            let next = try await runtime.client.attach(after: runtime.owner) { [weak self] in self?.isLive(launch) == true }
            self.runtime = (runtime.client, next)
            retired = false
            let result = Binding(control: runtime.client, owner: next, admission: admission)
            guard result.isCurrent() else { throw CancellationError() }
            state.withLock {
                guard $0.launch == launch else { return }
                $0.binding = result
                $0.readable = UUID()
                $0.forgetID = nil
            }
            if existing != nil { NotificationCenter.default.post(name: UsenetReleaseMemory.didChange, object: nil) }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.runtime = nil
            stopping = runtime.client
            fail(launch)
            throw error
        }
    }

    /// A Settings action belongs to the exact screen owner and listener it
    /// observed. Even an absent binding must not be replaced on a delayed tap.
    func captureForget(when current: @escaping Control.Current)
        -> @Sendable (@escaping @MainActor @Sendable (Bool) -> Void) -> Bool {
        let (launch, revision, original) = state.withLock { ($0.launch, $0.revision, $0.binding) }
        return { [weak self] complete in
            guard let self, current(), original?.isCurrent() != false else { return false }
            return self.state.withLock { state in
                guard state.launch == launch, state.revision == revision, state.binding === original else { return false }
                // Revoke existing snapshots before queuing the operation. A lost
                // reply keeps reads closed until a later explicit retry succeeds.
                let id = UUID()
                state.readable = nil
                state.forgetID = id
                state.enqueue {
                    let confirmed: Bool
                    if let original {
                        confirmed = (try? await original.control.forgetMemory(original.owner) {
                            current() && original.isCurrent()
                        }) != nil
                    } else { confirmed = false }
                    // Synchronous shutdown can wait on this FIFO from the main
                    // thread. Never wait for the screen callback in that queue.
                    Task { @MainActor in
                        guard current(), original?.isCurrent() != false else { return }
                        let accepted = self.state.withLock { state in
                            guard state.binding === original, state.forgetID == id,
                                  state.launch == launch, state.revision == revision else { return false }
                            if confirmed { state.readable = UUID() }
                            return true
                        }
                        if accepted { complete(confirmed) }
                    }
                }
                return true
            }
        }
    }
}
#endif

import Foundation
import os

/// One device, one unlocked visit, at most one observation per known service.
/// Only opaque visit and request generations cross the transport boundary.
final class ServiceHealthHistory: Sendable {
    static let shared = ServiceHealthHistory()
    static let changed = Notification.Name("vortx.serviceHealth.changed")
    static let lifetime: Duration = .seconds(15 * 60)

    enum Service: CaseIterable, Sendable {
        case addons, trakt, simkl, mdblist, realDebrid, allDebrid, premiumize, torBox

        static let debridServices: [Self] = [.realDebrid, .allDebrid, .premiumize, .torBox]

        static func debrid(host: String?) -> Self? {
            switch host {
            case "api.real-debrid.com": .realDebrid
            case "api.alldebrid.com": .allDebrid
            case "www.premiumize.me": .premiumize
            case "api.torbox.app": .torBox
            default: nil
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case responded, partial, authRequired, blocked, quota, rateLimited, timeout, serviceError, offline, requestFailed

        static func http(_ status: Int) -> Self {
            switch status {
            case 200..<300: .responded
            case 401: .authRequired
            case 403: .blocked
            case 408, 504: .timeout
            case 429: .rateLimited
            case 500..<600: .serviceError
            default: .requestFailed
            }
        }

        static func transport(_ error: Error) -> Self? {
            if error is CancellationError { return nil }
            switch (error as? URLError)?.code {
            case .cancelled: return nil
            case .timedOut: return .timeout
            case .notConnectedToInternet: return .offline
            default: return .requestFailed
            }
        }
    }

    struct Manifests: Equatable, Sendable {
        private(set) var total = 0
        private(set) var responded = 0
        private(set) var blocked = 0

        mutating func include(_ outcome: Outcome) {
            total += 1
            if outcome == .responded { responded += 1 }
            if outcome == .blocked { blocked += 1 }
        }

        var result: Outcome? {
            guard total > 0 else { return nil }
            if responded == total { return .responded }
            if blocked == total { return .blocked }
            return responded > 0 ? .partial : .requestFailed
        }
    }

    enum Access: Equatable, Sendable { case unknown, available, unsupported, signedOut, expires(Date) }
    enum State: Equatable, Sendable {
        case unknown, expired, recent(Outcome), unsupported, signedOut, expiredCredentials
    }

    struct Row: Equatable, Sendable {
        let service: Service
        let state: State
        var milliseconds: Int?
        var ageSeconds: Int?
        var manifests: Manifests?

        func showing(_ access: Access, now: Date = .now) -> Row {
            switch access {
            case .available: self
            case .unknown: Row(service: service, state: .unknown)
            case .unsupported: Row(service: service, state: .unsupported)
            case .signedOut: Row(service: service, state: .signedOut)
            case .expires(let deadline): deadline <= now ? Row(service: service, state: .expiredCredentials) : self
            }
        }
    }

    struct Request: Sendable {
        fileprivate let service: Service
        fileprivate let ordinal: UInt64
        fileprivate let started: ContinuousClock.Instant

        /// Owner admission precedes an asynchronous credential lookup. Time only transport.
        func startingNow() -> Self { .init(service: service, ordinal: ordinal, started: .now) }
    }

    private struct Record: Sendable {
        let ordinal: UInt64
        let received: ContinuousClock.Instant
        let milliseconds: Int
        let outcome: Outcome
        let manifests: Manifests?
    }

    private struct Storage: Sendable {
        var owner: UUID?
        var ordinal: UInt64 = 0
        var debridRevision: UInt64 = 0
        var retired: [Service: UInt64] = [:]
        var records: [Service: Record] = [:]

        mutating func retire(_ services: [Service]) {
            for service in services {
                retired[service] = ordinal
                records[service] = nil
            }
        }
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    func activate(_ owner: UUID?) {
        storage.withLock {
            guard $0.owner != owner else { return }
            $0.retire(Service.allCases)
            $0.owner = owner
        }
    }

    func clear(for owner: UUID) {
        storage.withLock {
            guard $0.owner == owner else { return }
            $0.retire(Service.allCases)
        }
        notify()
    }

    func retire(_ services: [Service]) {
        storage.withLock { $0.retire(services) }
        notify()
    }

    /// A multi-request operation keeps its original admission across all awaits.
    /// Each actual request still gets its own ordering and transport timer.
    struct Permit: Sendable { fileprivate let ordinal: UInt64 }
    @TaskLocal static var debrid: Permit?
    @TaskLocal static var batch: Permit?

    func batchPermit() -> Permit {
        storage.withLock {
            guard $0.owner != nil, !Task.isCancelled else { return Permit(ordinal: 0) }
            $0.ordinal &+= 1
            return Permit(ordinal: $0.ordinal)
        }
    }

    func setDebridRevision(_ revision: UInt64) {
        storage.withLock {
            $0.retire(Service.debridServices)
            $0.debridRevision = revision
        }
        notify()
    }

    func debridPermit(revision: UInt64) -> Permit? {
        storage.withLock {
            guard $0.owner != nil, $0.debridRevision == revision else { return nil }
            $0.ordinal &+= 1
            return Permit(ordinal: $0.ordinal)
        }
    }

    func beginDebrid(_ service: Service) -> Request? {
        guard let permit = Self.debrid, Service.debridServices.contains(service) else { return nil }
        return storage.withLock {
            guard $0.owner != nil, permit.ordinal > ($0.retired[service] ?? 0), !Task.isCancelled else { return nil }
            $0.ordinal &+= 1
            return Request(service: service, ordinal: $0.ordinal, started: .now)
        }
    }

    /// Time the response headers. No address, request, response or error survives this call.
    func debridResponse<Value: Sendable>(host: String?,
        _ request: @Sendable () async throws -> (Value, URLResponse)) async throws -> (Value, URLResponse) {
        guard let service = Service.debrid(host: host), let observation = beginDebrid(service) else {
            return try await request()
        }
        do {
            let result = try await request()
            if let response = result.1 as? HTTPURLResponse, response.url?.host == host {
                finish(observation, .http(response.statusCode))
            }
            return result
        } catch {
            finish(observation, .transport(error))
            throw error
        }
    }

    func begin(_ service: Service, at time: ContinuousClock.Instant = .now) -> Request? {
        let permit = Self.batch
        return storage.withLock {
            guard $0.owner != nil, !Task.isCancelled else { return nil }
            if let permit, permit.ordinal <= ($0.retired[service] ?? 0) { return nil }
            $0.ordinal &+= 1
            return Request(service: service, ordinal: $0.ordinal, started: time)
        }
    }

    func finish(_ request: Request?, _ outcome: Outcome?, manifests: Manifests? = nil,
                at time: ContinuousClock.Instant = .now) {
        guard let request, let outcome, time >= request.started, !Task.isCancelled else { return }
        let duration = (time - request.started).components
        let milliseconds = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        let changed = storage.withLock { state in
            let service = request.service
            guard state.owner != nil, request.ordinal > (state.retired[service] ?? 0),
                  request.ordinal > (state.records[service]?.ordinal ?? 0) else { return false }
            state.records[service] = Record(ordinal: request.ordinal, received: time, milliseconds: milliseconds,
                                            outcome: outcome, manifests: manifests)
            return true
        }
        if changed { notify() }
    }

    func rows(for owner: UUID, at time: ContinuousClock.Instant = .now) -> [Row] {
        let records = storage.withLock { $0.owner == owner ? $0.records : nil }
        guard let records else { return [] }
        return Service.allCases.map { service in
            guard let record = records[service] else { return Row(service: service, state: .unknown) }
            let age = time - record.received
            guard age >= .zero, age < Self.lifetime else { return Row(service: service, state: .expired) }
            return Row(service: service, state: .recent(record.outcome), milliseconds: record.milliseconds,
                       ageSeconds: Int(age.components.seconds), manifests: record.manifests)
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

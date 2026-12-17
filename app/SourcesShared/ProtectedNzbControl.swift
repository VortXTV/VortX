#if ((os(iOS) || os(tvOS)) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER) || VORTX_PROTECTED_CONTROL_TEST
import Foundation
import Darwin
import os

/// A session never consults a published media URL to find its control channel.
final class ProtectedNzbControl: @unchecked Sendable {
    typealias Invoke = @convention(c) (UnsafePointer<UInt8>?, UInt32, UnsafePointer<UInt8>?, UInt32) -> UnsafeMutablePointer<CChar>?
    typealias Release = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias Recover = @Sendable (Data, Data, Data) -> Data?
    typealias RecoverDescriptors = @Sendable (Data, Int32, Int32, Int32) -> UInt32
    typealias RecoverVolumes = @Sendable (Data, Int32, [Int32], Int32) -> UInt32
    static let maximumParityFiles = 32
    private typealias VolumeFunction = @convention(c) (
        UnsafePointer<UInt8>?, UInt32, Int32, UnsafePointer<Int32>?, UInt32, Int32
    ) -> UInt32
    private typealias DescriptorFunction = @convention(c) (
        UnsafePointer<UInt8>?, UInt32, Int32, Int32, Int32
    ) -> UInt32
    private typealias RecoverBytes = @convention(c) (
        UnsafePointer<UInt8>?, UInt32, UnsafePointer<UInt8>?, UInt32, UnsafePointer<UInt8>?, UInt32,
        UnsafeMutablePointer<UInt8>?, UInt32
    ) -> UInt32
    typealias Call = @Sendable (Data, Data) -> Data?
    typealias Current = @Sendable () -> Bool
    private typealias Object = OwnerHistoryExactJSON.Object
    private static let controlLimit = 16 * 1024
    static let bodyLimit = 2 * 1024 * 1024

    enum Failure: Error { case unavailable, invalid, expired, retired }
    enum Route: String, Sendable { case saved, addon }
    struct Reply: Sendable {
        let status: Int
        let body: Data
        var selectedGapBytes: Int64?
    }
    struct Created: Sendable {
        let operation: UUID
        let reply: Reply
    }
    final class Owner: Sendable {
        let port: UInt16
        fileprivate let id: String
        private let current: OSAllocatedUnfairLock<Current?>
        func isCurrent() -> Bool {
            guard let check = current.withLock({ $0 }), check() else { return false }
            return current.withLock { $0 != nil }
        }
        fileprivate func revoke() { current.withLock { $0 = nil } }
        fileprivate init(port: UInt16, id: String, isCurrent: @escaping Current) {
            self.port = port
            self.id = id
            self.current = OSAllocatedUnfairLock(initialState: isCurrent)
        }
    }

    // All mutable lifecycle state and native invocations are confined to this worker.
    // Only short submit/poll calls run here. A pending create never occupies the queue.
    private let worker = DispatchQueue(label: "com.stremiox.protected-nzb", qos: .userInitiated)
    private let call: Call?
    private var runtime: String?
    private var supportsEligibility = false
    private var supportsBackup = false
    private var supportsPreparationBudget = false
    private var supportsGapBytes = false
    private var owner: Owner?
    private enum Phase { case fresh, active, retired, stopOnly, closed }
    private var phase = Phase.fresh

    // One slot per submitted operation, including unresolved cancellation. Limit these
    // before dispatch, not when a lost acknowledgement already needs somewhere to go.
    private enum Submission: Equatable { case sent, cleanup(ticket: String?, cancel: Bool) }
    private var submissions: [UUID: Submission] = [:]
    private static let submissionLimit = 8

    private let recovery: Recover?
    private let descriptorRecovery: RecoverDescriptors?
    private let volumeRecovery: RecoverVolumes?
    var supportsVolumes: Bool { supportsDescriptors && volumeRecovery != nil }
    var supportsDescriptors: Bool { descriptorRecovery != nil }
    private var recoveryVersion: Int { supportsDescriptors ? 2 : 1 }

    init(recovery: Recover? = nil, descriptors: RecoverDescriptors? = nil,
         volumes: RecoverVolumes? = nil, call: Call?) {
        self.recovery = recovery
        self.descriptorRecovery = descriptors
        self.volumeRecovery = volumes
        self.call = call
    }

    deinit {
        // No submitted call can still retain this object. Teardown stays off the caller's thread.
        owner?.revoke()
        guard let runtime, let call else { return }
        worker.async {
            if let bytes = try? JSONSerialization.data(withJSONObject: ["op": "stop", "runtime": runtime]) {
                _ = call(bytes, Data())
            }
        }
    }

    /// A local inventory only. A request still needs the exact versions in its launch receipt.
    static var protectedFeatures: UInt32 {
        guard let image = dlopen(nil, RTLD_LAZY) else { return 0 }
        defer { dlclose(image) }
        guard let probe = dlsym(image, "vortx_server_protected_capabilities_v1"),
              let release = dlsym(image, "vortx_string_free") else { return 0 }
        var feature = Dl_info(), disposer = Dl_info()
        guard dladdr(probe, &feature) != 0, dladdr(release, &disposer) != 0,
              feature.dli_fbase == disposer.dli_fbase else { return 0 }
        let bits = unsafeBitCast(probe, to: (@convention(c) () -> UInt32).self)()
        return bits <= 7 ? bits : 0
    }

    /// Older slices can lack the protected entry. A stripped static symbol is unavailable too.
    static func linked() -> ProtectedNzbControl? {
        guard let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let invoke = dlsym(image, "vortx_server_protected_v1"),
              let release = dlsym(image, "vortx_string_free") else { return nil }
        var entry = Dl_info()
        var disposer = Dl_info()
        guard dladdr(invoke, &entry) != 0, dladdr(release, &disposer) != 0,
              entry.dli_fbase == disposer.dli_fbase else { return nil }
        return ProtectedNzbControl(call: bridge(unsafeBitCast(invoke, to: Invoke.self),
                                                release: unsafeBitCast(release, to: Release.self)))
    }

    /// Repair has a separate control entry. All available functions must belong to its image.
    /// Only an absent descriptor entry permits the older small-file path.
    static func linkedRecovery() -> ProtectedNzbControl? {
        let features = protectedFeatures
        guard features & 4 == 4, let image = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(image) }
        guard let invoke = dlsym(image, "vortx_server_recovery_control_v1"),
              let transform = dlsym(image, "vortx_server_recover_file_v1"),
              let release = dlsym(image, "vortx_string_free") else { return nil }
        var entry = Dl_info(), work = Dl_info(), disposer = Dl_info()
        guard dladdr(invoke, &entry) != 0, dladdr(transform, &work) != 0, dladdr(release, &disposer) != 0,
              entry.dli_fbase == work.dli_fbase, entry.dli_fbase == disposer.dli_fbase else { return nil }
        var descriptors: RecoverDescriptors?
        if let symbol = dlsym(image, "vortx_server_recover_descriptors_v2") {
            var files = Dl_info()
            guard features == 7, dladdr(symbol, &files) != 0, files.dli_fbase == entry.dli_fbase else { return nil }
            let repair = unsafeBitCast(symbol, to: DescriptorFunction.self)
            descriptors = { control, original, parity, output in
                guard (1...controlLimit).contains(control.count) else { return 0 }
                return control.withUnsafeBytes { bytes in
                    repair(bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count), original, parity, output)
                }
            }
        }
        var volumes: RecoverVolumes?
        if let symbol = dlsym(image, "vortx_server_recover_volumes_v2") {
            var files = Dl_info()
            guard descriptors != nil, dladdr(symbol, &files) != 0, files.dli_fbase == entry.dli_fbase else { return nil }
            let repair = unsafeBitCast(symbol, to: VolumeFunction.self)
            volumes = { control, original, parity, output in
                guard (1...controlLimit).contains(control.count), (2...maximumParityFiles).contains(parity.count)
                else { return 0 }
                return control.withUnsafeBytes { bytes in
                    parity.withUnsafeBufferPointer { parts in
                        repair(bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count), original,
                               parts.baseAddress, UInt32(parts.count), output)
                    }
                }
            }
        }
        let convert = unsafeBitCast(transform, to: RecoverBytes.self)
        let recover: Recover = { control, original, parity in
            let length = original.count
            guard control.count <= controlLimit, (12...8_388_608).contains(length),
                  (64...8_388_608).contains(parity.count) else { return nil }
            var result = Data(count: length)
            let count: UInt32 = result.withUnsafeMutableBytes { output in
                control.withUnsafeBytes { c in
                    original.withUnsafeBytes { a in
                        parity.withUnsafeBytes { b in
                            convert(c.bindMemory(to: UInt8.self).baseAddress, UInt32(c.count),
                                    a.bindMemory(to: UInt8.self).baseAddress, UInt32(a.count),
                                    b.bindMemory(to: UInt8.self).baseAddress, UInt32(b.count),
                                    output.bindMemory(to: UInt8.self).baseAddress, UInt32(output.count))
                        }
                    }
                }
            }
            guard count == length else {
                result.resetBytes(in: 0..<length)
                return nil
            }
            return result
        }
        return ProtectedNzbControl(recovery: recover, descriptors: descriptors, volumes: volumes,
                                   call: bridge(unsafeBitCast(invoke, to: Invoke.self),
                                                release: unsafeBitCast(release, to: Release.self)))
    }

    static func bridge(_ invoke: @escaping Invoke, release: @escaping Release) -> Call {
        { control, body in
            guard !control.isEmpty, control.count <= controlLimit, body.count <= bodyLimit else { return nil }
            return control.withUnsafeBytes { (a: UnsafeRawBufferPointer) -> Data? in
                body.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Data? in
                    guard let text = invoke(a.bindMemory(to: UInt8.self).baseAddress, UInt32(a.count),
                                            b.bindMemory(to: UInt8.self).baseAddress, UInt32(b.count)) else { return nil }
                    defer { release(text) }
                    let n = strnlen(text, bodyLimit + 1)
                    guard n > 0, n <= bodyLimit else { return nil }
                    return Data(bytes: text, count: n)
                }
            }
        }
    }

    private func run<T: Sendable>(cleanup: Bool = false, _ action: @escaping @Sendable () throws -> T) async throws -> T {
        try await runChecked(cleanup: cleanup) { _ in try action() }
    }

    private func runChecked<T: Sendable>(cleanup: Bool = false,
        _ action: @escaping @Sendable (Current) throws -> T) async throws -> T {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.async {
                    if !cleanup && cancelled.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        do { continuation.resume(returning: try action({ cancelled.withLock { $0 } })) }
                        catch is CancellationError { continuation.resume(throwing: CancellationError()) }
                        catch let error as Failure { continuation.resume(throwing: error) }
                        catch { continuation.resume(throwing: Failure.invalid) }
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func hex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.contains { $0 != 48 } &&
            value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func integer(_ bytes: Data) throws -> Int {
        guard !bytes.isEmpty, bytes.allSatisfy({ (48...57).contains($0) }),
              let value = Int(String(decoding: bytes, as: UTF8.self)) else { throw Failure.invalid }
        return value
    }

    private static func object(_ bytes: Data) throws -> Object {
        guard !bytes.isEmpty, bytes.count <= bodyLimit, String(data: bytes, encoding: .utf8) != nil,
              let object = try? Object(bytes) else { throw Failure.invalid }
        return object
    }

    private func send(_ envelope: [String: Any], body: Data = Data(), submission: UUID? = nil) throws -> Object {
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
              data.count <= Self.controlLimit, body.count <= Self.bodyLimit, let call else { throw Failure.unavailable }
        if let submission {
            guard submissions.count < Self.submissionLimit, submissions[submission] == nil else {
                throw Failure.unavailable
            }
            submissions[submission] = .sent
        }
        guard let raw = call(data, body) else { throw Failure.unavailable }
        let result = try Self.object(raw)
        if try result.text("kind") == "error" {
            guard Set(result.fields.keys) == ["kind", "code"] else { throw Failure.invalid }
            let code = try result.text("code")
            // These exact initial refusals precede operation admission. A malformed reply,
            // lost result, or the same code on a later poll proves no such thing.
            if let submission, code == "invalid" || code == "capacity" { submissions[submission] = nil }
            switch code {
            case "retired" where envelope["op"] as? String == "stop": throw StopAlreadyRevoked()
            case "ticket_missing" where envelope["op"] as? String == "abandon": throw TicketAlreadyGone()
            case "retired", "operation_mismatch", "ticket_missing": throw Failure.retired
            case "unsupported", "busy", "unavailable", "already_attached", "capacity": throw Failure.unavailable
            default: throw Failure.invalid
            }
        }
        return result
    }

    private static func checkCapabilities(_ bytes: Data) throws -> Object {
        let caps = try Object(bytes)
        let selection = try Object(caps.required("selection"))
        let outcomes = try Object(caps.required("outcomes"))
        let yes = Data("true".utf8)
        let formats = try JSONDecoder().decode([String].self, from: caps.required("archives"))
        guard try integer(caps.required("version")) == 1,
              try integer(caps.required("segmentHealth")) == 1,
              ["raw", "multipartYenc", "checksumsRequired", "operationCancellation", "diskPreload"].allSatisfy({ caps[$0] == yes }),
              try caps.text("operationIdFormat") == "uuid",
              Set(["rar4-store", "rar5-store", "7z-copy"]).isSubset(of: Set(formats)),
              Set(selection.fields.keys) == ["fileIdx", "fileMustInclude", "episode", "fileIdxOrder", "regexSyntax"],
              ["fileIdx", "fileMustInclude", "episode"].allSatisfy({ selection[$0] == yes }),
              try selection.text("fileIdxOrder") == "nzb-media-or-archive-entry-order",
              try selection.text("regexSyntax") == "bare-or-js-ims",
              try integer(outcomes.required("version")) == 2, try outcomes.text("scope") == "ownerMemory",
              try outcomes.text("postHash") == "sha256-playable-first-segment-ids-v2",
              try outcomes.text("deadIdentity") == "sha256-playable-message-ids-v1",
              try outcomes.text("hint") == "deadHint", try outcomes.text("missingCode") == "missing_on_every_provider",
              outcomes["lookup"] == nil, outcomes["forget"] == nil else { throw Failure.invalid }
        return caps
    }

    func start(home: String, isCurrent: @escaping Current) async throws -> Owner {
        let attached = try await run { [self] in
            guard phase == .fresh, recovery == nil, !home.isEmpty, !home.utf8.contains(0), isCurrent() else { throw Failure.unavailable }
            // A lost launch receipt cannot authorise a second launch or disclose an ID to stop.
            phase = .closed
            let challenge = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
            guard Self.hex(challenge, count: 64) else { throw Failure.invalid }
            let result = try send(["op": "start", "version": 1, "challenge": challenge,
                                   "serverHome": home, "port": 0, "cacheSize": 134_217_728, "btMaxConnections": 35])
            let operations = try JSONDecoder().decode([String].self, from: result.required("operations"))
            let identifier = try result.text("runtime")
            guard Set(result.fields.keys) == ["kind", "version", "challenge", "runtime", "port", "operations", "capabilities"],
                  try result.text("kind") == "launched", try Self.integer(result.required("version")) == 1,
                  try result.text("challenge") == challenge, Self.hex(identifier, count: 48),
                  let port = UInt16(exactly: try Self.integer(result.required("port"))), port > 0,
                  operations.count == 10, Set(operations) == ["attach", "retire", "stop", "submit", "poll",
                                                             "abandon", "cancel", "remove", "lookup", "forgetMemory"]
            else { throw Failure.invalid }
            let caps = try Self.checkCapabilities(result.required("capabilities"))
            supportsEligibility = caps["savedProviderEligibility"] == Data("1".utf8)
            supportsBackup = caps["savedProviderBackup"] == Data("1".utf8)
            supportsPreparationBudget = caps["preparationBudgetMs"] == Data("1".utf8)
            supportsGapBytes = caps["selectedGapBytes"] == Data("1".utf8)
            // Never stop an unverified identifier from a rejected launch.
            runtime = identifier
            return try bind(runtime: identifier, expected: "0", port: port, isCurrent: isCurrent)
        }
        return try await delivered(attached)
    }

    func startRecovery(isCurrent: @escaping Current) async throws -> Owner {
        let attached = try await run { [self] in
            guard recovery != nil, phase == .fresh, isCurrent() else { throw Failure.unavailable }
            phase = .closed
            let challenge = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
            guard Self.hex(challenge, count: 64) else { throw Failure.invalid }
            var launch: [String: Any] = ["op": "startRecovery", "version": 1, "challenge": challenge]
            if supportsDescriptors { launch["downloadRecovery"] = recoveryVersion }
            let result = try send(launch)
            let identifier = try result.text("runtime")
            guard try result.text("kind") == "launched", result["version"] == Data("1".utf8),
                  try result.text("challenge") == challenge, Self.hex(identifier, count: 48),
                  result["port"] == Data("0".utf8) else { throw Failure.invalid }
            // This echoed, no-listener launch belongs to us even when its capabilities do not.
            runtime = identifier
            do {
                let operations = try JSONDecoder().decode([String].self, from: result.required("operations"))
                let caps = try Self.object(result.required("capabilities"))
                guard result.fields.count == 7, operations.count == 8,
                      Set(operations) == ["attach", "retire", "stop", "submit", "poll", "abandon", "cancel", "remove"],
                      caps.fields.count == 2, caps["downloadRecovery"] == Data(String(recoveryVersion).utf8),
                      caps["selectedGapBytes"] == Data("1".utf8) else { throw Failure.invalid }
            } catch {
                try? stopOnWorker(identifier)
                throw error
            }
            supportsGapBytes = true
            return try bind(runtime: identifier, expected: "0", port: 0, isCurrent: isCurrent)
        }
        return try await delivered(attached)
    }

    private func recoveryRequest(owner bound: Owner, created: Created, key: String,
                                 post: String, digest: String, requested: Int64, free: Int64) async throws -> Data {
        guard bound.port == 0, created.reply.status == 200 else { throw Failure.invalid }
        return try await run { [self] in
            _ = try envelope("submit", bound)
            guard let runtime, submissions[created.operation] == .sent,
                  Self.hex(key, count: 32), Self.hex(post, count: 64), Self.hex(digest, count: 64) else {
                throw Failure.invalid
            }
            return try JSONSerialization.data(withJSONObject: [
                "version": recoveryVersion, "runtime": runtime, "owner": bound.id, "key": key, "postHash": post,
                "operationId": created.operation.uuidString.lowercased(), "sha256": digest,
                "requestedBytes": requested, "freeBytes": free
            ])
        }
    }

    func recover(_ bound: Owner, created: Created, key: String, post: String, digest: String,
                 requested: Int64, free: Int64, original: Data, parity: Data) async throws -> Data {
        guard let recovery, !supportsDescriptors else { throw Failure.unavailable }
        let control = try await recoveryRequest(owner: bound, created: created, key: key, post: post,
                                                digest: digest, requested: requested, free: free)
        // Keep the serial command lane available to cancel or retire a busy repair.
        guard !Task.isCancelled, bound.isCurrent(), let result = recovery(control, original, parity),
              !Task.isCancelled, bound.isCurrent() else { throw Failure.retired }
        return result
    }

    func recoverDescriptors(_ bound: Owner, created: Created, key: String, post: String, digest: String,
                            length: Int64, free: Int64, original: Int32, parity: [Int32], output: Int32) async throws {
        guard let descriptorRecovery, length >= 12, length <= free / 2,
              (1...Self.maximumParityFiles).contains(parity.count), parity.count == 1 || supportsVolumes,
              original >= 0, output >= 0, parity.allSatisfy({ $0 >= 0 }),
              Set([original, output] + parity).count == parity.count + 2
        else { throw Failure.invalid }
        let control = try await recoveryRequest(owner: bound, created: created, key: key, post: post,
                                                digest: digest, requested: length, free: free)
        guard !Task.isCancelled, bound.isCurrent() else { throw Failure.retired }
        let status = parity.count == 1
            ? descriptorRecovery(control, original, parity[0], output)
            : volumeRecovery?(control, original, parity, output)
        guard status == 1, !Task.isCancelled, bound.isCurrent() else { throw Failure.retired }
    }

    func attach(after previous: Owner, isCurrent: @escaping Current) async throws -> Owner {
        let attached = try await run { [self] in
            guard let runtime, owner === previous, phase == .retired else { throw Failure.retired }
            return try bind(runtime: runtime, expected: previous.id, port: previous.port, isCurrent: isCurrent)
        }
        return try await delivered(attached)
    }

    private func delivered(_ attached: Owner) async throws -> Owner {
        guard attached.isCurrent(), !Task.isCancelled else {
            try? await stop(attached)
            throw CancellationError()
        }
        return attached
    }

    private func bind(runtime: String, expected: String, port: UInt16, isCurrent: @escaping Current) throws -> Owner {
        do {
            guard isCurrent() else { throw Failure.retired }
            let result = try send(["op": "attach", "runtime": runtime, "expectedOwner": expected])
            let id = try result.text("owner")
            guard Set(result.fields.keys) == ["kind", "owner"], try result.text("kind") == "attached",
                  Self.hex(id, count: 16), id != expected, isCurrent() else { throw Failure.invalid }
            let bound = Owner(port: port, id: id, isCurrent: isCurrent)
            owner = bound
            phase = .active
            return bound
        } catch {
            try? stopOnWorker(runtime)
            throw error
        }
    }

    private func envelope(_ op: String, _ bound: Owner, cleanup: Bool = false) throws -> [String: Any] {
        guard let runtime, phase == .active, owner === bound, cleanup || bound.isCurrent() else { throw Failure.retired }
        return ["op": op, "runtime": runtime, "owner": bound.id]
    }

    private func confirm(_ command: [String: Any], _ kind: String) throws {
        let result = try send(command)
        guard result.fields.count == 1, try result.text("kind") == kind else { throw Failure.invalid }
    }

    func retire(_ bound: Owner) async throws {
        try await run(cleanup: true) { [self] in
            let command = try envelope("retire", bound, cleanup: true)
            bound.revoke()
            do {
                try confirm(command, "retired")
                phase = .retired
                submissions.removeAll()
            } catch {
                if let runtime { try? stopOnWorker(runtime) }
                throw error
            }
        }
    }

    func stop(_ bound: Owner) async throws {
        try await run(cleanup: true) { [self] in
            guard let runtime, owner === bound else { throw Failure.retired }
            try stopOnWorker(runtime)
        }
    }

    /// A failed attachment or a cancelled delivery can leave no owner in the caller's hands.
    /// This permits only a stop already requested for this client's verified runtime.
    func retryFailedStop(ifPending: Bool = false) async throws {
        try await run(cleanup: true) { [self] in
            if ifPending && (phase == .closed || phase == .fresh) { return }
            guard phase == .stopOnly, let runtime else { throw Failure.retired }
            try stopOnWorker(runtime)
        }
    }

    private struct StopAlreadyRevoked: Error {}
    private struct TicketAlreadyGone: Error {}

    private func stopOnWorker(_ id: String) throws {
        owner?.revoke()
        phase = .stopOnly
        do { try confirm(["op": "stop", "runtime": id], "stopped") }
        catch is StopAlreadyRevoked { /* A prior stop may have lost its reply. A new start still checks availability. */ }
        phase = .closed
        submissions.removeAll()
        runtime = nil
        owner = nil
    }

    private static func decode(_ result: Object) throws -> Reply {
        guard Set(result.fields.keys) == ["kind", "status", "body"], try result.text("kind") == "reply" else {
            throw Failure.invalid
        }
        let status = try integer(result.required("status"))
        let bytes = try result.required("body")
        let fields = try Object(bytes)
        if status == 200 {
            guard fields["error"] == nil else { throw Failure.invalid }
        } else {
            guard (400...599).contains(status), !(try fields.text("error")).isEmpty, fields["key"] == nil else {
                throw Failure.invalid
            }
        }
        return Reply(status: status, body: bytes)
    }

    private enum Step: Sendable { case pending(String), done(Reply) }

    func create(_ bound: Owner, route: Route, request: Data, requestedBytes: Int64?, freeBytes: Int64?,
                savedEligibility: [String]? = nil, routeDeadline: ContinuousClock.Instant? = nil,
                retainLease: Bool = false, isCurrent: @escaping Current) async throws -> Created {
        let ceiling = ContinuousClock.now.advanced(by: .seconds(45))
        let deadline = min(routeDeadline ?? ceiling, ceiling)
        let operation = UUID()
        let payload = try await run { [self] in
            _ = try envelope("submit", bound)
            guard isCurrent(), (requestedBytes ?? 0) >= 0, (freeBytes ?? 0) >= 0 else { throw Failure.invalid }
            var object = try Self.object(request)
            let allowed: Set<String> = ["servers", "nzbUrls", "nzbUrl", "episode", "fileIdx", "fileMustInclude", "segmentHealth"]
            guard Set(object.fields.keys).isSubset(of: allowed),
                  object["servers"] != nil, object["nzbUrls"] != nil || object["nzbUrl"] != nil else { throw Failure.invalid }
            if recovery != nil {
                guard bound.port == 0, route == .saved, savedEligibility == nil,
                      requestedBytes == 0, freeBytes == nil, object["nzbUrl"] != nil, object["nzbUrls"] == nil,
                      object["segmentHealth"] == Data("true".utf8) else { throw Failure.invalid }
                object.set("downloadRecovery", Data(String(recoveryVersion).utf8))
            }
            if let savedEligibility {
                guard supportsEligibility, route == .saved, (1...16).contains(savedEligibility.count),
                      savedEligibility.contains("unmetered"), savedEligibility.contains(where: { $0 != "unmetered" }),
                      savedEligibility.allSatisfy({ ["unmetered", "metered", "blocked"].contains($0)
                          || ($0 == "backup" && supportsBackup) }),
                      try OwnerHistoryExactJSON.array(object.required("servers")).count == savedEligibility.count
                else { throw Failure.invalid }
                object.set("savedProviderEligibility", try JSONSerialization.data(withJSONObject: [
                    "version": 1, "byOrdinal": savedEligibility
                ]))
            }
            object.set("operationId", try OwnerHistoryExactJSON.string(operation.uuidString.lowercased()))
            let requestedGap = supportsGapBytes && savedEligibility == nil && object["segmentHealth"] == Data("true".utf8)
            return (object: object, requestedGap: requestedGap)
        }
        var ticket: String?
        do {
            while true {
                try Task.checkCancellation()
                let expected = ticket
                let step: Step = try await runChecked { [self] cancelled in
                    // Another operation can fail between payload preparation and this turn.
                    if expected == nil {
                        _ = try envelope("submit", bound)
                        for (id, state) in submissions where state != .sent {
                            guard settle(bound, operation: id) else { throw Failure.unavailable }
                        }
                    }
                    guard ContinuousClock.now < deadline else { throw Failure.expired }
                    guard isCurrent() else { throw Failure.retired }
                    let result: Object
                    if let expected {
                        var poll = try envelope("poll", bound)
                        poll["ticket"] = expected
                        guard !cancelled() else { throw CancellationError() }
                        guard ContinuousClock.now < deadline else { throw Failure.expired }
                        result = try send(poll)
                    } else {
                        var submit = try envelope("submit", bound)
                        submit["route"] = route.rawValue
                        if let requestedBytes { submit["requestedBytes"] = requestedBytes }
                        if let freeBytes { submit["freeBytes"] = freeBytes }
                        guard !cancelled() else { throw CancellationError() }
                        // Queueing and settling previous operations also spend this route's time.
                        // The caller cannot supply or override this field in its request.
                        let left = ContinuousClock.now.duration(to: deadline)
                        guard left >= .milliseconds(1) else { throw Failure.expired }
                        var object = payload.object
                        if supportsPreparationBudget {
                            let parts = min(left, .seconds(30)).components
                            let ms = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
                            object.set("preparationBudgetMs", Data(String(ms).utf8))
                        }
                        let bytes = try object.encoded()
                        guard bytes.count <= Self.bodyLimit else { throw Failure.invalid }
                        guard !cancelled() else { throw CancellationError() }
                        guard ContinuousClock.now.duration(to: deadline) >= .milliseconds(1) else { throw Failure.expired }
                        result = try send(submit, body: bytes, submission: operation)
                    }
                    if try result.text("kind") == "pending" {
                        let next = try result.text("ticket")
                        guard Set(result.fields.keys) == ["kind", "ticket"], Self.hex(next, count: 16),
                              expected == nil || next == expected else { throw Failure.invalid }
                        return .pending(next)
                    }
                    var reply = try Self.decode(result)
                    if reply.status == 200 {
                        var body = try Object(reply.body)
                        guard Self.hex(try body.text("key"), count: 32) else { throw Failure.invalid }
                        if let raw = body["selectedGapBytes"] {
                            // Even a numeric token outside Foundation's range must
                            // leave a successful stream and its part count intact.
                            body.remove("selectedGapBytes")
                            reply = Reply(status: reply.status, body: try body.encoded())
                            if payload.requestedGap, let value = try? Self.integer(raw), value > 0 {
                                reply.selectedGapBytes = Int64(value)
                            }
                        }
                    } else if expected == nil {
                        submissions[operation] = nil
                    }
                    return .done(reply)
                }
                if case .pending(let next) = step { ticket = next }
                guard isCurrent(), bound.isCurrent() else { throw Failure.retired }
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.expired }
                if case .done(let reply) = step {
                    // A mobile lease keeps its slot until an acknowledged close or retirement.
                    // Undelivered requests still take the compensation path below.
                    if !retainLease || reply.status != 200 {
                        worker.async { [self] in
                            if owner === bound { submissions[operation] = nil }
                        }
                    }
                    return Created(operation: operation, reply: reply)
                }
                try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25))), clock: .continuous)
            }
        } catch {
            // A terminal poll can race cancellation. Compensate only if this operation
            // crossed the native boundary and the same owner still holds its slot.
            let outstanding = ticket
            try? await run(cleanup: true) { [self] in
                guard owner === bound, phase == .active, submissions[operation] == .sent else { return }
                submissions[operation] = .cleanup(ticket: outstanding, cancel: true)
                if !settle(bound, operation: operation) { _ = settle(bound, operation: operation) }
            }
            throw error
        }
    }

    // The poll ticket and the created stream have independent lifetimes. Keep the
    // slot until both are gone, and never replay an acknowledged command.
    private func settle(_ bound: Owner, operation: UUID) -> Bool {
        guard case .cleanup(var ticket, var cancel) = submissions[operation] else { return false }
        if let outstanding = ticket {
            do {
                var abandon = try envelope("abandon", bound, cleanup: true)
                abandon["ticket"] = outstanding
                try confirm(abandon, "abandoned")
                ticket = nil
            } catch is TicketAlreadyGone { ticket = nil }
            catch { /* Keep the ticket for the original owner's retry. */ }
        }
        if cancel, (try? end(bound, operation: operation, key: nil)) != nil { cancel = false }
        let done = ticket == nil && !cancel
        submissions[operation] = done ? nil : .cleanup(ticket: ticket, cancel: cancel)
        return done
    }

    private func end(_ bound: Owner, operation: UUID, key: String?) throws {
        var command = try envelope(key == nil ? "cancel" : "remove", bound, cleanup: true)
        command["operationId"] = operation.uuidString.lowercased()
        if let key {
            guard Self.hex(key, count: 32) else { throw Failure.invalid }
            command["key"] = key
        }
        try confirm(command, key == nil ? "cancelled" : "removed")
    }

    func closeLease(_ bound: Owner, operation: UUID) async throws {
        try await run(cleanup: true) { [self] in
            guard owner === bound, phase == .active, let state = submissions[operation] else { return }
            if state == .sent { submissions[operation] = .cleanup(ticket: nil, cancel: true) }
            guard settle(bound, operation: operation) else { throw Failure.unavailable }
        }
    }

    func cancel(_ bound: Owner, operation: UUID) async throws {
        try await run(cleanup: true) { [self] in try end(bound, operation: operation, key: nil) }
    }

    func remove(_ bound: Owner, operation: UUID, key: String) async throws {
        try await run(cleanup: true) { [self] in try end(bound, operation: operation, key: key) }
    }

    func lookup(_ bound: Owner, route: Route, request: Data, isCurrent: @escaping Current = { true }) async throws -> Reply {
        let reply = try await runChecked { [self] cancelled in
            let fields = try Self.object(request)
            guard Set(fields.fields.keys).isSubset(of: ["nzbUrls", "postHashes", "servers"]) else {
                throw Failure.invalid
            }
            var command = try envelope("lookup", bound)
            command["route"] = route.rawValue
            guard !cancelled(), isCurrent() else { throw Failure.retired }
            let reply = try Self.decode(send(command, body: request))
            if reply.status == 200 {
                let body = try Object(reply.body)
                for (input, output) in [("nzbUrls", "links"), ("postHashes", "posts")] {
                    let expected = try fields[input].map { try OwnerHistoryExactJSON.array($0).count } ?? 0
                    guard try OwnerHistoryExactJSON.array(body.required(output)).count == expected else {
                        throw Failure.invalid
                    }
                }
            }
            return reply
        }
        guard bound.isCurrent(), isCurrent() else { throw Failure.retired }
        try Task.checkCancellation()
        return reply
    }

    /// This acknowledgement never settles a legacy on-disk forget.
    func forgetMemory(_ bound: Owner, isCurrent: @escaping Current = { true }) async throws {
        try await run { [self] in
            guard isCurrent() else { throw Failure.retired }
            let result = try send(envelope("forgetMemory", bound))
            guard Set(result.fields.keys) == ["kind", "scope"], try result.text("kind") == "forgotten",
                  try result.text("scope") == "ownerMemory" else { throw Failure.invalid }
        }
        guard bound.isCurrent(), isCurrent() else { throw Failure.retired }
        try Task.checkCancellation()
    }
}
#endif

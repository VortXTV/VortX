#if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER) || VORTX_PROTECTED_CONTROL_TEST
import CryptoKit
import Foundation
import Darwin

/// One foreground operation, with no playback port and no URL or document grants persisted.
actor UsenetDownloadRepair {
    typealias Control = ProtectedNzbControl
    typealias Current = Control.Current
    typealias Reader = @Sendable (_ parity: Bool, _ acceptsLength: (Int) -> Bool) -> Data?
    typealias Disk = @Sendable () -> (requested: Int64?, free: Int64?)
    struct Verified: Sendable {
        let data: Data
        let container: String
    }

    static let shared = UsenetDownloadRepair { Control.linkedRecovery() }
    static let maximum = 8 * 1024 * 1024
    static let requirements = "Use a raw MP4 or MKV at its original length. Archive entries cannot be repaired. "
        + "The source must have a verified start and confirmed missing parts. "
        + "Choose a matching PAR2 file and supply the original video’s SHA-256. "
        + "Each local file can be up to \(maximum / (1024 * 1024)) MiB."
    private let factory: @Sendable () -> Control?
    private var busy = false
    private var uncertain: Control?
    #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
    private var admission: UUID?
    #endif

    init(factory: @escaping @Sendable () -> Control?) { self.factory = factory }

    /// Open only the local regular file chosen by the viewer. A directory, symbolic link,
    /// growing file, remote volume or cloud placeholder cannot substitute for that input.
    static func readLocal(_ url: URL, accepts: (Int) -> Bool) -> Data? {
        guard url.isFileURL, (url.host ?? "").isEmpty else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .volumeIsLocalKey]),
              values.isUbiquitousItem != true, values.volumeIsLocal == true else { return nil }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let length = Int(exactly: info.st_size), (1...maximum).contains(length), accepts(length) else { return nil }
        var bytes = Data(count: length)
        let complete = bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < length {
                guard accepts(length) else { return false }
                let count = Darwin.read(fd, base.advanced(by: offset), min(262_144, length - offset))
                guard count > 0 else { return false }
                offset += count
            }
            return fstat(fd, &info) == 0 && info.st_size == length && accepts(length)
        }
        if !complete { bytes.resetBytes(in: 0..<length); return nil }
        return bytes
    }

    static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validSelection(_ file: UsenetNodeClient.Selection) -> Bool {
        if let index = file.fileIdx, UInt32(exactly: index) == nil { return false }
        if let pattern = file.fileMustInclude,
           pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pattern.utf8.count > 1024 { return false }
        if let tag = file.episode,
           UInt32(exactly: tag.season) == nil || tag.episode == 0 || UInt32(exactly: tag.episode) == nil { return false }
        return file.fileIdx != nil || file.fileMustInclude != nil || file.episode != nil
    }

    static func validLink(_ raw: String) -> Bool {
        guard let url = URLComponents(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host, url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 443) else { return false }
        return UsenetNodeClient.eligibleHost(host)
    }

    private static func allowance(_ length: Int, _ disk: Disk) -> (Int64, Int64)? {
        let snapshot = disk()
        guard (12...maximum).contains(length), let free = snapshot.free, free > 0 else { return nil }
        let bound: Int64 = 40 * 1024 * 1024
        let requested = min(snapshot.requested ?? bound, bound, free / 2)
        return requested >= 2 * length ? (requested, free) : nil
    }

    /// The capability probe never receives an index link, provider, or document.
    func available(current: @escaping Current) async -> Bool {
        await operate(current: current) { _, _ in true } == true
    }

    private func operate<T: Sendable>(current: @escaping Current, servers: [String] = [],
                                      work: (Control, Control.Owner) async throws -> T) async -> T? {
        guard !busy, !Task.isCancelled, current() else { return nil }
        busy = true
        defer { busy = false }
        if let pending = uncertain {
            do { try await pending.retryFailedStop(ifPending: true); uncertain = nil }
            catch { return nil }
        }
        #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
        // A failed stop owns its login until a later retry succeeds, even after
        // cancellation or loss of the viewer. Capability probes need no account.
        if let previous = admission {
            NativeTransportPolicy.MacAdmission.shared.end(previous)
            admission = nil
        }
        if !servers.isEmpty {
            guard let ticket = NativeTransportPolicy.MacAdmission.shared.begin(.repair, servers: servers) else { return nil }
            admission = ticket
        }
        defer {
            if uncertain == nil, let ticket = admission {
                NativeTransportPolicy.MacAdmission.shared.end(ticket)
                admission = nil
            }
        }
        #endif
        guard let control = factory() else { return nil }
        let owner: Control.Owner
        do { owner = try await control.startRecovery(isCurrent: current) }
        catch {
            do { try await control.retryFailedStop(ifPending: true) } catch { uncertain = control }
            return nil
        }
        let watchdog = Task.detached {
            while !Task.isCancelled && current() {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            if !Task.isCancelled { try? await control.retire(owner) }
        }
        let result = await withTaskCancellationHandler {
            try? await work(control, owner)
        } onCancel: {
            Task { try? await control.retire(owner) }
        }
        watchdog.cancel()
        await watchdog.value
        let retired = (try? await control.retire(owner)) != nil
        do { try await control.stop(owner) }
        catch {
            do { try await control.retryFailedStop(ifPending: true) } catch { uncertain = control }
            return nil
        }
        return retired && !Task.isCancelled && current() ? result : nil
    }

    func repair(link: String, servers: [String], selection: UsenetNodeClient.Selection, digest: String,
                read: @escaping Reader, disk: @escaping Disk, current: @escaping Current) async -> Verified? {
        guard Self.validDigest(digest), Self.validLink(link), Self.validSelection(selection), current(),
              (1...UsenetNodeClient.providerLimit).contains(servers.count),
              servers.allSatisfy({ $0.hasPrefix("nntps://") && UsenetNodeClient.outcomeServer($0) != nil }),
              Self.allowance(12, disk) != nil else { return nil }
        var payload: [String: Any] = ["servers": servers, "nzbUrl": link, "segmentHealth": true]
        if let index = selection.fileIdx { payload["fileIdx"] = index }
        if let pattern = selection.fileMustInclude, !pattern.isEmpty { payload["fileMustInclude"] = pattern }
        if let episode = selection.episode {
            payload["episode"] = ["season": episode.season, "episode": episode.episode]
        }
        guard payload.count > 3, let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return await operate(current: current, servers: servers) { control, owner in
            let created = try await control.create(owner, route: .saved, request: body, requestedBytes: 0, freeBytes: nil,
                                                   routeDeadline: .now.advanced(by: .seconds(35)),
                                                   retainLease: true, isCurrent: current)
            do {
                let result = try await Self.verify(control: control, owner: owner, created: created, digest: digest,
                                                   read: read, disk: disk)
                try await control.remove(owner, operation: created.operation, key: result.key)
                return result.file
            } catch {
                try? await control.closeLease(owner, operation: created.operation)
                throw error
            }
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func verify(control: Control, owner: Control.Owner, created: Control.Created, digest: String,
                               read: Reader, disk: @escaping Disk) async throws -> (key: String, file: Verified) {
        let reply = created.reply
        guard reply.status == 200, let gap = reply.selectedGapBytes, gap > 0, gap < maximum,
              let fields = try? OwnerHistoryExactJSON.Object(reply.body),
              Set(fields.fields.keys) == ["key", "postHash", "segmentHealth"],
              let key = try? fields.text("key"), let post = try? fields.text("postHash"), validDigest(post),
              let health = try? OwnerHistoryExactJSON.Object(fields.required("segmentHealth")),
              health.fields.count == 1, let raw = health["missingParts"], raw.allSatisfy({ (48...57).contains($0) }),
              let parts = Int32(String(decoding: raw, as: UTF8.self)), parts > 0 else { throw Control.Failure.invalid }
        func accepts(_ size: Int) -> Bool {
            !Task.isCancelled && owner.isCurrent() && size > gap && allowance(size, disk) != nil
        }
        guard accepts(max(12, Int(gap) + 1)), var original = read(false, accepts) else { throw Control.Failure.unavailable }
        defer { original.resetBytes(in: 0..<original.count) }
        guard accepts(original.count), hash(original) != digest,
              var parity = read(true, { (64...maximum).contains($0) && accepts(original.count) })
        else { throw Control.Failure.invalid }
        defer { parity.resetBytes(in: 0..<parity.count) }
        guard (64...maximum).contains(parity.count), parity.starts(with: "PAR2\0PKT".utf8),
              accepts(original.count), let (requested, free) = allowance(original.count, disk)
        else { throw Control.Failure.invalid }
        let output = try await control.recover(owner, created: created, key: key, post: post, digest: digest,
                                               requested: requested, free: free, original: original, parity: parity)
        guard accepts(output.count), original.count == output.count, hash(output) == digest else { throw Control.Failure.invalid }
        let format: String
        if output.dropFirst(4).starts(with: "ftyp".utf8) { format = "mp4" }
        else if output.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { format = "mkv" }
        else { throw Control.Failure.invalid }
        return (key, Verified(data: output, container: format))
    }
}
#endif

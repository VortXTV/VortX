#if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER) || VORTX_PROTECTED_CONTROL_TEST
import CryptoKit
import Foundation
import Darwin
import os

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

    enum Repaired: Sendable {
        case bytes(Verified)
        case file(VerifiedFile)
    }

    private enum Input: Sendable {
        case bytes(Reader)
        case files(URL, [URL], URL)

        var requiresVolumes: Bool {
            if case .files(_, let parity, _) = self { return parity.count > 1 }
            return false
        }

        var descriptors: Bool {
            if case .files = self { return true }
            return false
        }
    }

    static let shared = UsenetDownloadRepair { Control.linkedRecovery() }
    static let maximum = 8 * 1024 * 1024
    private static let gib: Int64 = 1024 * 1024 * 1024
    private static let defaultVideoLimit = 2 * gib
    private static let videoLimit = 16 * gib
    private static let parityLimit: Int64 = 512 * 1024 * 1024
    private static let commonRequirements = "Use a raw MP4 or MKV at its original length. Archive entries cannot be repaired. "
        + "The source must have a verified start and confirmed missing parts. "
        + "Supply the original video’s SHA-256. "
    private static let storageRequirements = "Local videos use your saved storage limit, up to \(videoLimit / gib) GiB. "
        + "The default is \(defaultVideoLimit / gib) GiB. A zero limit disables repair. Keep the app open with twice the video size free."
    static let volumeRequirements = commonRequirements
        + "Choose up to \(Control.maximumParityFiles) complete PAR2 files from the same set, up to 512 MiB total. "
        + storageRequirements
    static let fileRequirements = commonRequirements + "Choose one matching PAR2 file up to 512 MiB. " + storageRequirements
    static let requirements = commonRequirements + "Choose one matching PAR2 file. Each local file can be up to \(maximum / (1024 * 1024)) MiB."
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
        digest.utf8.count == 64 && digest.utf8.contains { $0 != 48 } && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validSelection(_ file: UsenetNodeClient.Selection) -> Bool {
        if let index = file.fileIdx, UInt32(exactly: index) == nil { return false }
        if let pattern = file.fileMustInclude,
           pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pattern.utf8.count > 1024 { return false }
        if let tag = file.episode,
           UInt32(exactly: tag.season) == nil || tag.episode == 0 || UInt32(exactly: tag.episode) == nil { return false }
        return file.fileIdx != nil || file.fileMustInclude != nil || file.episode != nil
    }

    // Add-ons may put the same target in both fields. Unlike playback, repair
    // must account for every raw entry, including the bytes of signed queries.
    static func singleRepairLink(singular: String?, plural: [String]?) -> String? {
        guard let link = singular ?? plural?.first, validLink(link),
              (plural ?? []).allSatisfy({ $0.utf8.elementsEqual(link.utf8) }) else { return nil }
        return link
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
        await descriptorSupport(current: current) != nil
    }

    /// Nil indicates an unavailable session. Only a successful legacy probe permits an in-memory repair.
    func descriptorSupport(current: @escaping Current) async -> (descriptors: Bool, volumes: Bool)? {
        await operate(current: current) { control, _, _ in (control.supportsDescriptors, control.supportsVolumes) }
    }

    private func operate<T: Sendable>(current: @escaping Current, servers: [String] = [],
                                      descriptors: Bool? = nil, requiresVolumes: Bool = false,
                                      work: (Control, Control.Owner, OSAllocatedUnfairLock<Draft?>) async throws -> T) async -> T? {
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
        guard let control = factory(), descriptors == nil || descriptors == control.supportsDescriptors,
              !requiresVolumes || control.supportsVolumes else { return nil }
        let owner: Control.Owner
        do { owner = try await control.startRecovery(isCurrent: current) }
        catch {
            do { try await control.retryFailedStop(ifPending: true) } catch { uncertain = control }
            return nil
        }
        // If the viewer goes away during a blocked transform, remove the name immediately.
        // The native call keeps its open descriptors until it returns.
        let draft = OSAllocatedUnfairLock<Draft?>(initialState: nil)
        @Sendable func interrupt() async {
            draft.withLock { $0 }?.remove()
            try? await control.retire(owner)
        }
        let watchdog = Task.detached {
            while !Task.isCancelled && current() {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            if !Task.isCancelled { await interrupt() }
        }
        let result = await withTaskCancellationHandler {
            try? await work(control, owner, draft)
        } onCancel: {
            Task { await interrupt() }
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
        guard case let .bytes(file)? = await repaired(link: link, servers: servers, selection: selection,
                                                      digest: digest, input: .bytes(read), disk: disk, current: current)
        else { return nil }
        return file
    }

    func repairFiles(link: String, servers: [String], selection: UsenetNodeClient.Selection, digest: String,
                     original: URL, parity: URL, descriptors: Bool, scratch: URL = FileManager.default.temporaryDirectory,
                     disk: @escaping Disk, current: @escaping Current) async -> Repaired? {
        await repairFiles(link: link, servers: servers, selection: selection, digest: digest, original: original,
                          parity: [parity], descriptors: descriptors, volumes: false, scratch: scratch, disk: disk, current: current)
    }

    func repairFiles(link: String, servers: [String], selection: UsenetNodeClient.Selection, digest: String,
                     original: URL, parity: [URL], descriptors: Bool, volumes: Bool,
                     scratch: URL = FileManager.default.temporaryDirectory,
                     disk: @escaping Disk, current: @escaping Current) async -> Repaired? {
        guard (1...Control.maximumParityFiles).contains(parity.count), parity.count == 1 || (descriptors && volumes),
              !parity.contains(original), Set(parity).count == parity.count else { return nil }
        let input: Input = descriptors ? .files(original, parity, scratch) : .bytes { useParity, accepts in
            guard current() else { return nil }
            return Self.readLocal(useParity ? parity[0] : original, accepts: accepts)
        }
        return await repaired(link: link, servers: servers, selection: selection,
                              digest: digest, input: input, disk: disk, current: current)
    }

    private func repaired(link: String, servers: [String], selection: UsenetNodeClient.Selection, digest: String,
                          input: Input, disk: @escaping Disk, current: @escaping Current) async -> Repaired? {
        guard !Task.isCancelled, Self.validDigest(digest), Self.validLink(link), Self.validSelection(selection), current(),
              (1...UsenetNodeClient.providerLimit).contains(servers.count),
              servers.allSatisfy({ $0.hasPrefix("nntps://") && UsenetNodeClient.outcomeServer($0) != nil }),
              input.descriptors ? Self.fileAllowance(12, disk) != nil : Self.allowance(12, disk) != nil else { return nil }
        var payload: [String: Any] = ["servers": servers, "nzbUrl": link, "segmentHealth": true]
        if let index = selection.fileIdx { payload["fileIdx"] = index }
        if let pattern = selection.fileMustInclude, !pattern.isEmpty { payload["fileMustInclude"] = pattern }
        if let episode = selection.episode {
            payload["episode"] = ["season": episode.season, "episode": episode.episode]
        }
        guard payload.count > 3, let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return await operate(current: current, servers: servers, descriptors: input.descriptors,
                             requiresVolumes: input.requiresVolumes) { control, owner, draft in
            let created = try await control.create(owner, route: .saved, request: body, requestedBytes: 0, freeBytes: nil,
                                                   routeDeadline: .now.advanced(by: .seconds(35)),
                                                   retainLease: true, isCurrent: current)
            do {
                let evidence = try Self.evidence(created.reply, descriptors: input.descriptors)
                let result: Repaired
                switch input {
                case .bytes(let read):
                    result = .bytes(try await Self.verify(control: control, owner: owner, created: created,
                                                          evidence: evidence, digest: digest, read: read, disk: disk))
                case let .files(original, parity, scratch):
                    result = .file(try await Self.verifyFiles(control: control, owner: owner, created: created,
                                                              evidence: evidence, digest: digest, original: original,
                                                              parity: parity, scratch: scratch, draft: draft,
                                                              disk: disk, current: current))
                }
                try await control.remove(owner, operation: created.operation, key: evidence.key)
                return result
            } catch {
                try? await control.closeLease(owner, operation: created.operation)
                throw error
            }
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct Evidence {
        let key: String
        let post: String
        let gap: Int64
    }

    private static func evidence(_ reply: Control.Reply, descriptors: Bool) throws -> Evidence {
        guard reply.status == 200, let gap = reply.selectedGapBytes, gap > 0,
              gap < (descriptors ? videoLimit : Int64(maximum)),
              let fields = try? OwnerHistoryExactJSON.Object(reply.body),
              Set(fields.fields.keys) == ["key", "postHash", "segmentHealth"],
              let key = try? fields.text("key"), let post = try? fields.text("postHash"), validDigest(post),
              let health = try? OwnerHistoryExactJSON.Object(fields.required("segmentHealth")),
              health.fields.count == 1, let raw = health["missingParts"], raw.allSatisfy({ (48...57).contains($0) }),
              let parts = Int32(String(decoding: raw, as: UTF8.self)), parts > 0 else { throw Control.Failure.invalid }
        return Evidence(key: key, post: post, gap: gap)
    }

    private static func verify(control: Control, owner: Control.Owner, created: Control.Created, evidence: Evidence,
                               digest: String, read: Reader, disk: @escaping Disk) async throws -> Verified {
        func accepts(_ size: Int) -> Bool {
            !Task.isCancelled && owner.isCurrent() && size > evidence.gap && allowance(size, disk) != nil
        }
        guard accepts(max(12, Int(evidence.gap) + 1)), var original = read(false, accepts) else { throw Control.Failure.unavailable }
        defer { original.resetBytes(in: 0..<original.count) }
        guard accepts(original.count), hash(original) != digest,
              var parity = read(true, { (64...maximum).contains($0) && accepts(original.count) })
        else { throw Control.Failure.invalid }
        defer { parity.resetBytes(in: 0..<parity.count) }
        guard (64...maximum).contains(parity.count), parity.starts(with: "PAR2\0PKT".utf8),
              accepts(original.count), let (requested, free) = allowance(original.count, disk)
        else { throw Control.Failure.invalid }
        let output = try await control.recover(owner, created: created, key: evidence.key,
                                               post: evidence.post, digest: digest,
                                               requested: requested, free: free, original: original, parity: parity)
        guard accepts(output.count), original.count == output.count, hash(output) == digest else { throw Control.Failure.invalid }
        let format: String
        if output.dropFirst(4).starts(with: "ftyp".utf8) { format = "mp4" }
        else if output.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { format = "mkv" }
        else { throw Control.Failure.invalid }
        return Verified(data: output, container: format)
    }

    static func fileAllowance(_ length: Int64, _ disk: Disk) -> Int64? {
        let quota = disk()
        guard (12...videoLimit).contains(length), (quota.requested ?? defaultVideoLimit) >= length,
              let free = quota.free, free / 2 >= length else { return nil }
        return free
    }

    private static func attributes(_ fd: Int32) -> stat? {
        var info = stat()
        return fstat(fd, &info) == 0 ? info : nil
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private static func unchanged(_ original: stat, _ fd: Int32) -> Bool {
        guard let now = attributes(fd) else { return false }
        return sameFile(original, now) && original.st_nlink == now.st_nlink && original.st_size == now.st_size
            && original.st_mode == now.st_mode && original.st_uid == now.st_uid
            && original.st_mtimespec.tv_sec == now.st_mtimespec.tv_sec
            && original.st_mtimespec.tv_nsec == now.st_mtimespec.tv_nsec
            && original.st_ctimespec.tv_sec == now.st_ctimespec.tv_sec
            && original.st_ctimespec.tv_nsec == now.st_ctimespec.tv_nsec
    }

    /// Keep the picker's scope alive for the whole descriptor operation, including every await.
    private final class Local: Sendable {
        let fd: Int32
        let info: stat
        private let url: URL
        private let scoped: Bool

        init(_ url: URL, directory: Bool = false) throws {
            guard url.isFileURL, (url.host ?? "").isEmpty, !url.path.utf8.contains(0) else { throw Control.Failure.invalid }
            let access = url.startAccessingSecurityScopedResource()
            var opened: Int32 = -1
            var accepted = false
            defer {
                if !accepted {
                    if opened >= 0 { Darwin.close(opened) }
                    if access { url.stopAccessingSecurityScopedResource() }
                }
            }
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .volumeIsLocalKey])
            guard values.isUbiquitousItem != true, values.volumeIsLocal == true else { throw Control.Failure.invalid }
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (directory ? O_DIRECTORY : 0)
            opened = url.withUnsafeFileSystemRepresentation { $0.map { Darwin.open($0, flags) } ?? -1 }
            var volume = statfs()
            guard opened >= 0, let info = attributes(opened),
                  fstatfs(opened, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                  info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  directory || (info.st_nlink == 1 && info.st_mode & 0o022 == 0)
            else { throw Control.Failure.invalid }
            self.fd = opened
            self.info = info
            self.url = url
            self.scoped = access
            accepted = true
        }

        var current: Bool {
            var path = stat()
            return url.withUnsafeFileSystemRepresentation { name in
                guard let name, lstat(name, &path) == 0, sameFile(info, path) else { return false }
                return info.st_mode & S_IFMT == S_IFDIR || unchanged(info, fd)
            }
        }

        var available: Int64? {
            var volume = statfs()
            guard fstatfs(fd, &volume) == 0 else { return nil }
            let bytes = UInt64(volume.f_bsize).multipliedReportingOverflow(by: volume.f_bavail)
            return bytes.overflow ? nil : Int64(exactly: bytes.partialValue)
        }

        deinit {
            Darwin.close(fd)
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// Never truncate a caller-supplied path. Keep each draft in its own destination directory
    /// so the completed export can be renamed without replacing a pre-existing document.
    private final class Draft: Sendable {
        let folder: Local
        let name = ".vortx-repair-" + UUID().uuidString.lowercased()
        let fd: Int32
        private let initial: stat

        init(in folder: Local) throws {
            let opened = openat(folder.fd, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard opened >= 0 else { throw Control.Failure.unavailable }
            guard let info = attributes(opened), info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
                  info.st_nlink == 1, info.st_size == 0 else {
                if let held = attributes(opened), Self.owns(name, in: folder, matching: held) {
                    unlinkat(folder.fd, name, 0)
                }
                Darwin.close(opened)
                throw Control.Failure.invalid
            }
            self.folder = folder
            self.fd = opened
            initial = info
        }

        private static func owns(_ path: String, in folder: Local, matching held: stat) -> Bool {
            var current = stat()
            return fstatat(folder.fd, path, &current, AT_SYMLINK_NOFOLLOW) == 0 && sameFile(held, current)
        }

        func owns(_ path: String) -> Bool { Self.owns(path, in: folder, matching: initial) }

        func checked(_ length: Int64) throws -> stat {
            guard folder.current, owns(name), let info = attributes(fd), sameFile(initial, info),
                  info.st_mode == initial.st_mode, info.st_uid == initial.st_uid, info.st_nlink == 1,
                  info.st_size == length else { throw Control.Failure.invalid }
            return info
        }

        @discardableResult func remove() -> Bool {
            owns(name) && unlinkat(folder.fd, name, 0) == 0
        }

        deinit {
            remove()
            Darwin.close(fd)
        }
    }

    private static func header(_ fd: Int32) throws -> Data {
        var bytes = Data(count: 12)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, 0) }
        guard count == bytes.count else { throw Control.Failure.invalid }
        return bytes
    }

    private static func container(_ fd: Int32) throws -> String {
        let bytes = try header(fd)
        if bytes.dropFirst(4).starts(with: "ftyp".utf8) { return "mp4" }
        if bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { return "mkv" }
        throw Control.Failure.invalid
    }

    /// Positional reads leave all file cursors untouched. Only one bounded block is resident.
    private static func checksum(_ fd: Int32, length: Int64, copyTo destination: Int32? = nil,
                                 current: Current) throws -> String {
        var hash = SHA256()
        var block = Data(count: 256 * 1024)
        defer { block.resetBytes(in: 0..<block.count) }
        try block.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw Control.Failure.unavailable }
            var offset: Int64 = 0
            while offset < length {
                guard !Task.isCancelled, current() else { throw Control.Failure.retired }
                let count = pread(fd, base, min(raw.count, Int(length - offset)), offset)
                guard count > 0 else { throw Control.Failure.invalid }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: count))
                if let destination, pwrite(destination, base, count, offset) != count { throw Control.Failure.unavailable }
                offset += Int64(count)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyFiles(control: Control, owner: Control.Owner, created: Control.Created,
                                    evidence: Evidence, digest: String, original: URL, parity: [URL], scratch: URL,
                                    draft: OSAllocatedUnfairLock<Draft?>,
                                    disk: @escaping Disk, current: @escaping Current) async throws -> VerifiedFile {
        guard !Task.isCancelled, owner.isCurrent() else { throw Control.Failure.retired }
        let video = try Local(original)
        let length = video.info.st_size
        guard length > evidence.gap, fileAllowance(length, disk) != nil, owner.isCurrent() else { throw Control.Failure.invalid }
        let format = try container(video.fd)
        // An intact local video needs no access to any parity document.
        guard try checksum(video.fd, length: length, current: owner.isCurrent) != digest, video.current
        else { throw Control.Failure.invalid }
        var parts: [Local] = []
        var remaining = parityLimit
        for url in parity {
            guard !Task.isCancelled, owner.isCurrent() else { throw Control.Failure.retired }
            let part = try Local(url)
            guard part.info.st_size >= 64, part.info.st_size <= remaining,
                  !sameFile(video.info, part.info), !parts.contains(where: { sameFile($0.info, part.info) }),
                  try header(part.fd).starts(with: "PAR2\0PKT".utf8) else { throw Control.Failure.invalid }
            remaining -= part.info.st_size
            parts.append(part)
        }
        guard !Task.isCancelled, owner.isCurrent(), video.current, parts.allSatisfy(\.current)
        else { throw Control.Failure.invalid }
        let folder = try Local(scratch, directory: true)
        guard let local = folder.available, let free = fileAllowance(length, disk), local / 2 >= length
        else { throw Control.Failure.unavailable }
        let output = try Draft(in: folder)
        draft.withLock { $0 = output }
        defer { draft.withLock { $0 = nil } }
        let empty = try output.checked(0)
        guard !sameFile(empty, video.info), !parts.contains(where: { sameFile(empty, $0.info) }),
              video.current, parts.allSatisfy(\.current),
              !Task.isCancelled, owner.isCurrent() else { throw Control.Failure.invalid }
        try await control.recoverDescriptors(owner, created: created, key: evidence.key, post: evidence.post,
                                             digest: digest, length: length, free: min(local, free),
                                             original: video.fd, parity: parts.map(\.fd), output: output.fd)
        let repaired = try output.checked(length)
        guard !Task.isCancelled, owner.isCurrent(), video.current, parts.allSatisfy(\.current),
              try container(output.fd) == format,
              try checksum(output.fd, length: length, current: owner.isCurrent) == digest,
              !Task.isCancelled, owner.isCurrent(), video.current, parts.allSatisfy(\.current),
              unchanged(repaired, output.fd), output.remove()
        else { throw Control.Failure.invalid }
        // The verified data now has no pathname. Only the pending user export owns a descriptor.
        return try VerifiedFile(output.fd, length: length, container: format, digest: digest, current: current)
    }

    actor VerifiedFile {
        nonisolated let container: String
        private let digest: String
        private let current: Current
        private let info: stat
        private var descriptor: Int32?

        fileprivate init(_ fd: Int32, length: Int64, container: String, digest: String, current: @escaping Current) throws {
            guard let info = attributes(fd), info.st_size == length, info.st_nlink == 0 else { throw Control.Failure.invalid }
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw Control.Failure.unavailable }
            descriptor = copy
            self.container = container
            self.digest = digest
            self.current = current
            self.info = info
        }

        deinit { if let descriptor { Darwin.close(descriptor) } }

        /// A second explicit pick is required after the repair owner has quiesced. Publish only a
        /// complete, verified local copy. A cancellation never removes a file we did not create.
        func save(in directory: URL) async -> URL? {
            guard let fd = descriptor else { return nil }
            descriptor = nil
            defer { Darwin.close(fd) }
            do {
                guard !Task.isCancelled, current(), unchanged(info, fd) else { return nil }
                let folder = try Local(directory, directory: true)
                guard let free = folder.available, free >= info.st_size, folder.current, current() else { return nil }
                let draft = try Draft(in: folder)
                // A source or viewer can retire without dismissing the picker or cancelling
                // this task. A blocked disk call must not keep the partial copy visible.
                let watchdog = Task.detached(priority: .utility) { [current, weak draft] in
                    while !Task.isCancelled {
                        guard current() else { draft?.remove(); return }
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    }
                }
                defer { watchdog.cancel() }
                return try await withTaskCancellationHandler {
                    guard try checksum(fd, length: info.st_size, copyTo: draft.fd, current: current) == digest,
                          !Task.isCancelled, current(), unchanged(info, fd), fsync(draft.fd) == 0 else { return nil }
                    let saved = try draft.checked(info.st_size)
                    guard try UsenetDownloadRepair.container(draft.fd) == container,
                          try checksum(draft.fd, length: info.st_size, current: current) == digest,
                          !Task.isCancelled, current(), unchanged(saved, draft.fd), folder.current, draft.owns(draft.name)
                    else { return nil }
                    let name = "Repaired copy " + UUID().uuidString.prefix(8) + "." + container
                    guard renameatx_np(folder.fd, draft.name, folder.fd, name, UInt32(RENAME_EXCL)) == 0 else { return nil }
                    guard !Task.isCancelled, current(), folder.current, draft.owns(name) else {
                        if draft.owns(name) { unlinkat(folder.fd, name, 0) }
                        return nil
                    }
                    return directory.appendingPathComponent(name)
                } onCancel: {
                    Task.detached(priority: .utility) { draft.remove() }
                }
            } catch { return nil }
        }
    }
}
#endif

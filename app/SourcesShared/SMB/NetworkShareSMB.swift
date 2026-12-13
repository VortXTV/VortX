import Foundation

/// Lists SMB folders through libsmbclient (declared in VortXSMBShim.h; linked by MPVKit-GPL). Each listing uses
/// its own context on a background thread, so blocking network calls never touch the main thread and nothing
/// is shared between listings. The login goes to libsmbclient through its authentication callback, never in
/// the listing URL.
enum NetworkShareSMBClient {
    private static let timeoutMilliseconds: Int32 = 15_000

    /// The visible contents of `folder` (a server root lists its shares).
    static func list(_ folder: URL, root: URL, login: NetworkShareClient.Login) async throws -> [NetworkShareEntry] {
        try await directory(folder, root: root, login: login).visible
    }

    static func directory(_ folder: URL, root: URL, login: NetworkShareClient.Login) async throws -> NetworkShareDirectory {
        guard NetworkSharePolicy.isInside(folder, root: root) else { throw NetworkShareError.redirectedAway }
        let raw = try await Task.detached(priority: .userInitiated) {
            try readDirectory(folder.absoluteString, login: login)
        }.value
        // Check the raw names even when libsmbclient could not classify the marker.
        return NetworkShareDirectory(NetworkSharePolicy.smbEntries(raw, directory: folder),
                                     direct: !raw.contains { NetworkSharePolicy.isMarker($0.name) })
    }

    static func readSubtitle(_ file: URL, beside video: URL, root: URL, login: NetworkShareClient.Login,
                             permitted: @escaping @Sendable () -> Bool) async throws -> Data {
        guard !Task.isCancelled, permitted(), root.scheme == "smb",
              NetworkSharePolicy.permitsSubtitle(file, beside: video, root: root),
              file.path.split(separator: "/").count >= 2 else { throw NetworkShareError.redirectedAway }
        let task = Task.detached(priority: .userInitiated) { () throws -> Data in
            try withContext(login: login, caption: file, permitted: permitted) { context, credentials in
                guard let open = smbc_getFunctionOpen(context), let read = smbc_getFunctionRead(context),
                      let close = smbc_getFunctionClose(context), !Task.isCancelled, permitted(),
                      let handle = open(context, file.absoluteString, O_RDONLY, 0) else { throw NetworkShareError.unreachable }
                defer { _ = close(context, handle) }
                let limit = NetworkSharePolicy.maxSubtitleBytes
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 16_384)
                while !Task.isCancelled && permitted() && !credentials.refused {
                    let n = buffer.withUnsafeMutableBytes { bytes in
                        read(context, handle, bytes.baseAddress, min(bytes.count, limit + 1 - data.count))
                    }
                    guard !credentials.refused, n >= 0, n <= limit - data.count else { throw NetworkShareError.unreachable }
                    if n == 0 {
                        guard !data.isEmpty, permitted(), !Task.isCancelled else { throw NetworkShareError.unreachable }
                        return data
                    }
                    data.append(contentsOf: buffer.prefix(n))
                }
                throw CancellationError()
            }
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private static func withContext<T>(login: NetworkShareClient.Login, caption: URL? = nil,
                                       permitted: @escaping @Sendable () -> Bool = { true },
                                       perform: (OpaquePointer, NetworkShareSMBCredentials) throws -> T) throws -> T {
        guard let context = smbc_new_context() else { throw NetworkShareError.unreachable }
        let credentials = NetworkShareSMBCredentials(username: login.username, password: login.password, caption: caption, permitted: permitted)
        let box = Unmanaged.passRetained(credentials)
        defer {
            smbc_free_context(context, 1)
            box.release()
        }
        smbc_setTimeout(context, timeoutMilliseconds)
        smbc_setOptionUserData(context, box.toOpaque())
        // With a login, never fall back to guest; without one, guest is the point.
        smbc_setOptionNoAutoAnonymousLogin(context, login.username.isEmpty ? 0 : 1)
        smbc_setFunctionAuthDataWithContext(context, { context, server, share, workgroup, workgroupLength, username, usernameLength, password, passwordLength in
            guard let context, let data = smbc_getOptionUserData(context) else { return }
            let credentials = Unmanaged<NetworkShareSMBCredentials>.fromOpaque(data).takeUnretainedValue()
            guard credentials.allows(server: server, share: share) else {
                credentials.refused = true
                smbCopy([0], into: username, capacity: usernameLength)
                smbCopy([0], into: password, capacity: passwordLength)
                return
            }
            smbCopy(credentials.workgroup, into: workgroup, capacity: workgroupLength)
            smbCopy(credentials.username, into: username, capacity: usernameLength)
            smbCopy(credentials.password, into: password, capacity: passwordLength)
        })
        guard smbc_init_context(context) != nil else { throw NetworkShareError.unreachable }
        guard !credentials.refused else { throw NetworkShareError.unauthorized }
        return try perform(context, credentials)
    }

    private static func readDirectory(_ url: String, login: NetworkShareClient.Login) throws -> [(name: String, type: UInt32)] {
        try withContext(login: login) { context, _ in
            guard let open = smbc_getFunctionOpendir(context), let read = smbc_getFunctionReaddir(context),
                  let close = smbc_getFunctionClosedir(context) else { throw NetworkShareError.unreachable }
            errno = 0
            guard let directory = open(context, url) else { throw error(for: errno) }
            defer { _ = close(context, directory) }
            var entries: [(name: String, type: UInt32)] = []
            // `name` is a C flexible array (`char name[1]`) running past the struct, NUL-terminated.
            guard let nameOffset = MemoryLayout<smbc_dirent>.offset(of: \.name) else { throw NetworkShareError.unreachable }
            while true {
                errno = 0
                guard let entry = read(context, directory) else {
                    if errno != 0 { throw error(for: errno) }
                    break
                }
                let name = String(cString: (UnsafeRawPointer(entry) + nameOffset).assumingMemoryBound(to: CChar.self))
                entries.append((name, entry.pointee.smbc_type))
            }
            return entries
        }
    }

    private static func error(for code: Int32) -> NetworkShareError {
        switch code {
        case EACCES, EPERM: return .unauthorized
        case ENOENT, ENOTDIR, EINVAL: return .notAShare
        default: return .unreachable
        }
    }
}

/// The credentials the auth callback hands libsmbclient, kept alive for the context's lifetime. File-level (as is
/// `smbCopy`) because a C callback cannot capture context, not even an enum's metatype.
private final class NetworkShareSMBCredentials {
    let workgroup: [CChar]
    let username: [CChar]
    let password: [CChar]

    var refused = false
    let caption: URL?
    let permitted: @Sendable () -> Bool

    func allows(server: UnsafePointer<CChar>?, share: UnsafePointer<CChar>?) -> Bool {
        guard let caption else { return true }
        guard !refused, permitted(), !Task.isCancelled, let server, let share,
              let host = caption.host, let directory = caption.path.split(separator: "/").first else { return false }
        return String(cString: server).lowercased() == host.lowercased()
            && String(cString: share).utf8.elementsEqual(directory.utf8)
    }

    init(username: String, password: String, caption: URL?, permitted: @escaping @Sendable () -> Bool) {
        self.caption = caption
        self.permitted = permitted
        // "DOMAIN\\user" logs in to a domain; a bare name uses the server's own accounts.
        let parts = username.split(separator: "\\", maxSplits: 1).map(String.init)
        workgroup = Array((parts.count == 2 ? parts[0] : "WORKGROUP").utf8CString)
        self.username = Array((parts.count == 2 ? parts[1] : username).utf8CString)
        self.password = Array(password.utf8CString)
    }
}

/// Copies a NUL-terminated buffer into libsmbclient's fixed-size field, truncating safely.
private func smbCopy(_ source: [CChar], into destination: UnsafeMutablePointer<CChar>?, capacity: Int32) {
    guard let destination, capacity > 0 else { return }
    let count = min(source.count, Int(capacity))
    source.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        destination.update(from: base, count: count)
    }
    destination[Int(capacity) - 1] = 0
}

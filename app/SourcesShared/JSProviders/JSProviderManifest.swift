import Foundation
import CryptoKit

/// The community provider registry format: a remote `manifest.json` listing one or more bundled provider
/// `.js` files. VortX ships NO curated or bundled provider list; the user pastes their OWN manifest URL and
/// VortX fetches the manifest and each pre-built provider file from it.
///
/// Every field is decoded defensively (all optional, unknown keys ignored) so a manifest with extra or missing
/// cosmetic fields still loads.
struct JSProviderManifest: Decodable, Equatable {
    let name: String?
    let version: String?
    let scrapers: [Entry]

    /// A deliberately small registry limit. The runtime executes sequentially, but accepting an arbitrary
    /// registry still turns a paste action into unbounded disk and network work.
    static let maximumEntries = 24

    struct Entry: Decodable, Equatable, Identifiable {
        let id: String
        let name: String?
        let version: String?
        let supportedTypes: [String]?
        let filename: String
        let sha256: String
        let enabled: Bool?
        let hasSettings: Bool?
        let contentLanguage: [String]?
        let logo: String?

        var displayName: String { name ?? id }
        var isEnabled: Bool { enabled ?? true }
        var supportsSettings: Bool { hasSettings ?? false }
        /// The community contract's `supportedTypes` are `"movie"` / `"tv"`; default to both when absent.
        func supports(mediaType: String) -> Bool {
            let types = (supportedTypes ?? ["movie", "tv"]).map { $0.lowercased() }
            return types.contains(mediaType.lowercased())
        }

        /// Validate every execution-relevant field before it can become a filename, cache component, or
        /// runtime identifier. Cosmetic fields intentionally remain permissive.
        var isSafeForInstallation: Bool {
            let decodedFilename = filename.removingPercentEncoding ?? filename
            let idIsSafe = id.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", options: .regularExpression) != nil
            let filenameIsSafe = !filename.isEmpty
                && filename.count <= 256
                && filename.hasSuffix(".js")
                && !decodedFilename.contains("\\")
                && !decodedFilename.contains("?")
                && !decodedFilename.contains("#")
                && decodedFilename.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
                && URL(string: filename)?.scheme == nil
            let types = supportedTypes ?? ["movie", "tv"]
            let typesAreSafe = !types.isEmpty && types.allSatisfy {
                ["movie", "tv"].contains($0.lowercased())
            }
            let digestIsSafe = sha256.range(of: "^[A-Fa-f0-9]{64}$", options: .regularExpression) != nil
            return idIsSafe && filenameIsSafe && typesAreSafe && digestIsSafe
        }
    }
}

// decodeIfPresent would treat an explicit null permission as an omitted field and grant the default.
extension JSProviderManifest.Entry {
    private enum CodingKeys: String, CodingKey {
        case id, name, version, supportedTypes, filename, sha256, enabled, hasSettings, contentLanguage, logo
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        version = try fields.decodeIfPresent(String.self, forKey: .version)
        supportedTypes = fields.contains(.supportedTypes) ? try fields.decode([String].self, forKey: .supportedTypes) : nil
        filename = try fields.decode(String.self, forKey: .filename)
        sha256 = try fields.decode(String.self, forKey: .sha256)
        enabled = fields.contains(.enabled) ? try fields.decode(Bool.self, forKey: .enabled) : nil
        hasSettings = try fields.decodeIfPresent(Bool.self, forKey: .hasSettings)
        contentLanguage = try fields.decodeIfPresent([String].self, forKey: .contentLanguage)
        logo = try fields.decodeIfPresent(String.self, forKey: .logo)
    }
}

/// One installed provider: the manifest entry plus its fetched, pre-built JS code. Cached to disk so a repeat
/// launch does not re-download and providers keep working offline.
struct JSInstalledProvider: Equatable, Identifiable {
    let id: String
    let name: String
    let version: String?
    let supportedTypes: [String]
    let hasSettings: Bool
    let code: String
    let codeDigest: String

    func supports(mediaType: String) -> Bool {
        supportedTypes.map { $0.lowercased() }.contains(mediaType.lowercased())
    }
}

/// Fetches a manifest and its provider `.js` files over `URLSession`. Manifest/code hosting is the ONE narrow
/// backend-first role: the provider LOGIC updates propagate remotely (a fixed provider is a new bundle), while
/// EXECUTION stays on-device. The requests here go out on the user's IP like everything else.
enum JSProviderManifestLoader {

    enum LoadError: Error, Equatable {
        case invalidManifestURL
        case manifestFetchFailed(Int)
        case manifestDecodeFailed
        case manifestTooLarge
        case invalidEntries
        case providerFetchFailed(id: String, status: Int)
        case providerTooLarge(id: String)
        case providerDigestMismatch(id: String)
    }

    private static let maximumManifestBytes = 256 * 1024
    private static let maximumProviderBytes = 2 * 1024 * 1024

    private static func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        return URLSession(configuration: cfg, delegate: ManifestNoRedirectDelegate(), delegateQueue: nil)
    }

    private enum DownloadResult {
        case success(data: Data, status: Int)
        case failed(status: Int)
        case tooLarge
    }

    /// Stream into a bounded buffer instead of letting `URLSession.data(for:)` allocate an arbitrary response.
    /// Redirects are refused by the session delegate, so DNS validation cannot be bypassed after the first URL.
    private static func download(_ request: URLRequest, maximumBytes: Int) async -> DownloadResult {
        do {
            let (bytes, response) = try await session().bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed(status: 0) }
            guard (200...299).contains(http.statusCode) else { return .failed(status: http.statusCode) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumBytes else { return .tooLarge }
                data.append(byte)
            }
            return .success(data: data, status: http.statusCode)
        } catch {
            return .failed(status: 0)
        }
    }

    /// Normalize a pasted repo/manifest URL to a manifest.json URL: a bare directory or repo URL gets
    /// `manifest.json` appended; an explicit `...manifest.json` is used as-is.
    static func manifestURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              JSProviderURLPolicy.default.isAllowed(url) else { return nil }
        if url.lastPathComponent.lowercased() == "manifest.json" { return url }
        return url.appendingPathComponent("manifest.json")
    }

    /// Resolve a provider entry's `filename` (relative, e.g. `providers/4khdhub.js`) against the manifest URL's
    /// directory. Provider paths are deliberately relative, preventing a manifest from delegating execution to
    /// a different origin.
    static func providerURL(for entry: JSProviderManifest.Entry, manifestURL: URL) -> URL? {
        guard entry.isSafeForInstallation else { return nil }
        let base = manifestURL.deletingLastPathComponent()
        guard let url = URL(string: entry.filename, relativeTo: base)?.absoluteURL,
              url.scheme?.caseInsensitiveCompare(manifestURL.scheme ?? "") == .orderedSame,
              url.host?.caseInsensitiveCompare(manifestURL.host ?? "") == .orderedSame,
              url.port == manifestURL.port,
              JSProviderURLPolicy.default.isAllowed(url) else { return nil }
        return url
    }

    /// Fetch and decode the manifest.
    static func fetchManifest(from raw: String, current: @MainActor @Sendable () -> Bool = { true }) async -> Result<(url: URL, manifest: JSProviderManifest), LoadError> {
        guard await current(), let url = manifestURL(from: raw),
              await JSProviderURLPolicy.default.isAllowedResolved(url), await current() else {
            return .failure(.invalidManifestURL)
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(JSProviderURLPolicy.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        let result = await download(request, maximumBytes: maximumManifestBytes)
        let data: Data
        switch result {
        case let .success(value, _): data = value
        case let .failed(status): return .failure(.manifestFetchFailed(status))
        case .tooLarge: return .failure(.manifestTooLarge)
        }
        return decodeManifest(data, url: url)
    }

    static func decodeManifest(_ data: Data, url: URL) -> Result<(url: URL, manifest: JSProviderManifest), LoadError> {
        guard data.count <= maximumManifestBytes,
              (try? VortxNativeBootstrapArchive.requireUnambiguousJSON(data)) != nil,
              let manifest = try? JSONDecoder().decode(JSProviderManifest.self, from: data) else {
            return .failure(.manifestDecodeFailed)
        }
        guard manifest.scrapers.count <= JSProviderManifest.maximumEntries,
              Set(manifest.scrapers.map(\.id)).count == manifest.scrapers.count,
              manifest.scrapers.allSatisfy(\.isSafeForInstallation) else {
            return .failure(.invalidEntries)
        }
        return .success((url, manifest))
    }

    /// Fetch one provider's pre-built JS text.
    static func fetchProviderCode(for entry: JSProviderManifest.Entry, manifestURL: URL,
                                  current: @MainActor @Sendable () -> Bool = { true }) async -> Result<(code: String, digest: String), LoadError> {
        guard await current(), entry.isEnabled, let url = providerURL(for: entry, manifestURL: manifestURL),
              await JSProviderURLPolicy.default.isAllowedResolved(url), await current() else {
            return .failure(.providerFetchFailed(id: entry.id, status: 0))
        }
        var request = URLRequest(url: url)
        request.setValue(JSProviderURLPolicy.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        let result = await download(request, maximumBytes: maximumProviderBytes)
        let data: Data
        let code: Int
        switch result {
        case let .success(value, status):
            data = value
            code = status
        case let .failed(status): return .failure(.providerFetchFailed(id: entry.id, status: status))
        case .tooLarge: return .failure(.providerTooLarge(id: entry.id))
        }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return .failure(.providerFetchFailed(id: entry.id, status: code))
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest.caseInsensitiveCompare(entry.sha256) == .orderedSame else {
            return .failure(.providerDigestMismatch(id: entry.id))
        }
        return .success((text, digest))
    }

    /// Fetch the manifest and every enabled provider's code, returning the installable set. Failed providers are
    /// skipped (fail-soft), so one bad entry does not sink the rest.
    typealias Validated = @MainActor @Sendable (JSProviderManifest) -> Void

    static func install(from raw: String, current: @MainActor @Sendable () -> Bool = { true },
                        validated: @escaping Validated = { _ in }) async -> Result<(manifestName: String?, providers: [JSInstalledProvider]), LoadError> {
        let manifestResult = await fetchManifest(from: raw, current: current)
        guard case let .success((manifestURL, manifest)) = manifestResult else {
            if case let .failure(error) = manifestResult { return .failure(error) }
            return .failure(.manifestDecodeFailed)
        }
        await validated(manifest)
        var installed: [JSInstalledProvider] = []
        var lastFailure: LoadError?
        for entry in manifest.scrapers where entry.isEnabled {
            guard !Task.isCancelled, await current() else { return .failure(.invalidEntries) }
            switch await fetchProviderCode(for: entry, manifestURL: manifestURL, current: current) {
            case let .failure(error): lastFailure = error
            case let .success((code, digest)):
                installed.append(JSInstalledProvider(
                    id: entry.id,
                    name: entry.displayName,
                    version: entry.version,
                    supportedTypes: entry.supportedTypes ?? ["movie", "tv"],
                    hasSettings: entry.supportsSettings,
                    code: code,
                    codeDigest: digest
                ))
            }
        }
        if installed.isEmpty, let lastFailure { return .failure(lastFailure) }
        return .success((manifest.name, installed))
    }
}

private final class ManifestNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

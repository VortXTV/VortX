import Foundation
import CoreFoundation
import CryptoKit

/// Authenticated, immutable source capture only. This value is NOT a kernel receipt, a completed
/// import, or permission to publish. No keychain, journal, baseline, membership or watch write.
/// Intended production path: app/SourcesShared/VortxNativeOwnerHistorySource.swift.
enum VortxNativeOwnerHistorySource {
    enum Failure: Error, Equatable {
        case invalidCapture, wrongIdentity, invalidResponse, credentialCarrier, unsupportedURL
        case invalidArchive
    }
    static let maximumBytes = AuthenticatedHTTPTransport.snapshotResponseLimit
    static let maximumRows = 100_000

    /// What the source gate left out instead of rejecting a whole Stremio source (#304). Counts
    /// only: never the values, URLs or add-on identities themselves.
    struct Admission: Sendable, Equatable {
        /// Add-on descriptors whose transport is not a public https URL, such as Stremio's
        /// protected Local Files add-on on 127.0.0.1. Such an add-on cannot serve history metadata.
        var skippedAddons = 0
        /// Display values carrying a URL this gate does not admit: http logos and posters,
        /// query-string images and stremio:/// deep links.
        var strippedValues = 0
        static func + (lhs: Self, rhs: Self) -> Self {
            .init(skippedAddons: lhs.skippedAddons + rhs.skippedAddons,
                  strippedValues: lhs.strippedValues + rhs.strippedValues)
        }
    }

    /// Created from an acknowledged state before any network await. The caller must additionally
    /// hold the original install/account/profile/registry/credential generations through its
    /// VortxMutationAuthority; these bytes do not substitute for those ABA-sensitive leases.
    struct Capture: Sendable {
        let scope: String
        let ownerProfileID: UUID
        let profileID: UUID
        let verifiedUID: String
        let nativeDocumentBytes: Data
        let accountBindingBytes: Data

        init(scope: VortxAccountScope, profileID: UUID, verifiedUID: String, state: VortxJSON) throws {
            guard validLabel(scope.account), validUID(verifiedUID),
                  let ownerID = UUID(uuidString: scope.ownerProfileID),
                  ownerID.uuidString == scope.ownerProfileID,
                  state["activeProfileId"] == .string(profileID.uuidString),
                  let native = state["nativeSync"],
                  VortxNativeHostFieldEvidence.json(native["scope"], .string(scope.account)),
                  native["ownerProfileId"] == .string(scope.ownerProfileID),
                  let owner = state["roster"]?["profiles"]?[scope.ownerProfileID],
                  owner["owner"] == .bool(true), owner["deleted"] == .bool(false),
                  let profile = state["roster"]?["profiles"]?[profileID.uuidString],
                  profile["deleted"] == .bool(false) else { throw Failure.invalidCapture }
            let binding = try VortxNativeProfiles.expectedBinding(state: state, profileID: profileID)
            let kind = binding.account["kind"]
            // The owner remains local_only; another initiating profile must share this owner.
            // pending_own, own, local secondary profiles and an arbitrary owner never qualify.
            guard (profileID == ownerID && profile["owner"] == .bool(true)
                    && kind == .string("local_only"))
                || (profileID != ownerID && profile["owner"] == .bool(false)
                    && kind == .string("shared")
                    && binding.account["value"] == .string(ownerID.uuidString))
            else { throw Failure.invalidCapture }
            self.scope = scope.account; ownerProfileID = ownerID; self.profileID = profileID
            self.verifiedUID = verifiedUID
            nativeDocumentBytes = try VortxNativeHostFieldEvidence.canonicalData(native)
            accountBindingBytes = try VortxNativeHostFieldEvidence.canonicalData(binding.document)
        }

        /// Raw acknowledged-state entry point for source-bearing snapshots. Decode only the
        /// small admission projection; ownerHistory and unrelated native data never pass through
        /// VortxJSON/Double. The caller still owns the original Session/FIFO/credential authority.
        init(scope: VortxAccountScope, profileID: UUID, verifiedUID: String, snapshotData: Data) throws {
            typealias Exact = OwnerHistoryExactJSON
            let root = try Exact.Object(snapshotData)
            let nativeBytes = try root.required("nativeSync")
            let native = try Exact.Object(nativeBytes)
            let profiles = try Exact.Object(Exact.Object(root.required("roster")).required("profiles"))
            func decoded(_ bytes: Data) throws -> VortxJSON { try JSONDecoder().decode(VortxJSON.self, from: bytes) }
            var projectedProfiles: [String: VortxJSON] = [:]
            for id in Set([scope.ownerProfileID, profileID.uuidString]) {
                let profile = try Exact.Object(profiles.required(id))
                var projection: [String: VortxJSON] = [:]
                for key in ["owner", "deleted", "account"] {
                    if let bytes = profile[key] { projection[key] = try decoded(bytes) }
                }
                projectedProfiles[id] = .object(projection)
            }
            var projectedNative: [String: VortxJSON] = [
                "scope": try decoded(native.required("scope")),
                "ownerProfileId": try decoded(native.required("ownerProfileId"))
            ]
            if let slotsBytes = native["accountSlots"] {
                let slots = try Exact.Object(slotsBytes)
                if let slotBytes = slots[profileID.uuidString] {
                    let slot = try Exact.Object(slotBytes)
                    if let binding = slot["activeBinding"] {
                        projectedNative["accountSlots"] = .object([profileID.uuidString:
                            .object(["activeBinding": try decoded(binding)])])
                    }
                }
            }
            let projection: VortxJSON = .object([
                "activeProfileId": try decoded(root.required("activeProfileId")),
                "nativeSync": .object(projectedNative),
                "roster": .object(["profiles": .object(projectedProfiles)])
            ])
            // Reuse the actual existing owner/shared role and causal binding checks, rather
            // than introduce a second interpretation of admission from the raw envelope.
            let checked = try Self(scope: scope, profileID: profileID, verifiedUID: verifiedUID, state: projection)
            self.scope = checked.scope; ownerProfileID = checked.ownerProfileID
            self.profileID = checked.profileID; self.verifiedUID = checked.verifiedUID
            nativeDocumentBytes = try Exact.canonical(nativeBytes)
            accountBindingBytes = checked.accountBindingBytes
        }

        /// Rechecks the same identity and complete raw native document; it never recaptures an
        /// authority or grants a new read. Numeric spellings and unknown source fields remain exact.
        func matches(snapshotData: Data) -> Bool {
            guard let next = try? Self(scope: .init(account: scope, ownerProfileID: ownerProfileID.uuidString),
                                       profileID: profileID, verifiedUID: verifiedUID, snapshotData: snapshotData)
            else { return false }
            return nativeDocumentBytes == next.nativeDocumentBytes && accountBindingBytes == next.accountBindingBytes
        }

        /// A complete native document change, including unrelated pending native work, invalidates
        /// preparation. This is a preflight helper, NOT a substitute for the final kernel CAS.
        func matches(state: VortxJSON) -> Bool {
            guard state["activeProfileId"] == .string(profileID.uuidString),
                  let native = state["nativeSync"],
                  let bytes = try? VortxNativeHostFieldEvidence.canonicalData(native),
                  let binding = try? VortxNativeProfiles.expectedBinding(state: state, profileID: profileID),
                  let bindingBytes = try? VortxNativeHostFieldEvidence.canonicalData(binding.document) else { return false }
            return nativeDocumentBytes == bytes && accountBindingBytes == bindingBytes
        }
    }

    /// No auth token, credential slot, request headers or response diagnostics can be encoded.
    /// The exact source bytes (including unknown JSON fields and original number spellings) remain
    /// the interpretation authority. The archive is proposed data for an atomic encrypted journal;
    /// returning it never claims that such a journal or a source receipt has been committed.
    struct Source: Sendable {
        let scope: String
        let ownerProfileID: UUID
        let profileID: UUID
        let verifiedUID: String
        let response: Data
        let archive: Data
        let rowCount: Int
        /// Live capture only; an archive decode never strips anything.
        let admission: Admission
        var sourceDocumentSHA256: String { digest(response) }
        var sourceArchiveSHA256: String { digest(archive) }
        fileprivate init(scope: String, ownerProfileID: UUID, profileID: UUID, verifiedUID: String,
                         response: Data, archive: Data, rowCount: Int, admission: Admission = .init()) {
            self.scope = scope; self.ownerProfileID = ownerProfileID; self.profileID = profileID
            self.verifiedUID = verifiedUID; self.response = response; self.archive = archive
            self.rowCount = rowCount; self.admission = admission
        }
    }

    typealias Verify = @Sendable (String) async throws -> String
    typealias Send = @Sendable (URLRequest) async throws -> AuthenticatedHTTPResponse

    static func fetch(capture: Capture, authKey: String, authority: any VortxMutationAuthority,
                      verify: Verify = { try await LinkAuthService.authenticatedIdentity(authKey: $0).uid },
                      send: Send = { try await AuthenticatedHTTPTransport.shared.send($0,
                          allowedHosts: ["api.strem.io"], maxResponseBytes: maximumBytes) }) async throws -> Source {
        guard !authKey.isEmpty else { throw Failure.invalidCapture }
        try check(authority)
        let uid = try await verify(authKey)
        try check(authority)
        guard validUID(uid), Data(uid.utf8) == Data(capture.verifiedUID.utf8) else { throw Failure.wrongIdentity }
        var request = URLRequest(url: URL(string: "https://api.strem.io/api/datastoreGet")!)
        request.httpMethod = "POST"; request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "authKey": authKey, "collection": "libraryItem", "all": true
        ])
        let result = try await send(request)
        try check(authority)
        guard (200..<300).contains(result.statusCode) else { throw Failure.invalidResponse }
        var admission = Admission()
        let response = try admittingSupportedURLs(result.data, prohibitedCredential: authKey, admission: &admission)
        let count = try validateResponse(response, prohibitedCredential: authKey)
        let envelope: [String: Any] = [
            "schemaVersion": 1, "kind": "vortx.owner-history.raw/1", "scope": capture.scope,
            "ownerProfileId": capture.ownerProfileID.uuidString, "profileId": capture.profileID.uuidString,
            "verifiedStreamingUid": uid, "libraryResponseBase64": response.base64EncodedString()
        ]
        let archive = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        let source = Source(scope: capture.scope, ownerProfileID: capture.ownerProfileID, profileID: capture.profileID,
                            verifiedUID: uid, response: response, archive: archive, rowCount: count, admission: admission)
        try check(authority)
        return source
    }

    /// Strict cold decoding under an already authenticated encrypted journal/peer envelope. The
    /// caller supplies the expected binding; archive assertions are never authentication by themselves.
    /// Revalidates all raw bytes, not merely a supplied source/archive digest.
    static func decodeArchive(_ archive: Data, scope: String, ownerProfileID: UUID,
                              profileID: UUID, verifiedUID: String) throws -> Source {
        guard archive.count <= maximumBytes * 2, validLabel(scope), validUID(verifiedUID) else { throw Failure.invalidArchive }
        try VortxNativeBootstrapArchive.requireUnambiguousJSON(archive)
        guard let object = try AuthenticatedHTTPTransport.jsonObject(from: archive) as? [String: Any],
              Set(object.keys) == ["schemaVersion", "kind", "scope", "ownerProfileId", "profileId",
                                   "verifiedStreamingUid", "libraryResponseBase64"],
              let schema = object["schemaVersion"] as? NSNumber, CFGetTypeID(schema) != CFBooleanGetTypeID(),
              schema.stringValue == "1", object["kind"] as? String == "vortx.owner-history.raw/1",
              exact(object["scope"], scope), exact(object["ownerProfileId"], ownerProfileID.uuidString),
              exact(object["profileId"], profileID.uuidString), exact(object["verifiedStreamingUid"], verifiedUID),
              let encoded = object["libraryResponseBase64"] as? String,
              let response = Data(base64Encoded: encoded), response.base64EncodedString() == encoded else { throw Failure.invalidArchive }
        let count = try validateResponse(response, prohibitedCredential: nil)
        return Source(scope: scope, ownerProfileID: ownerProfileID, profileID: profileID, verifiedUID: verifiedUID,
                      response: response, archive: archive, rowCount: count)
    }

    private static func check(_ authority: any VortxMutationAuthority) throws {
        try Task.checkCancellation()
        try authority.withActive {}
        try Task.checkCancellation()
    }
    private static func exact(_ value: Any?, _ expected: String) -> Bool {
        guard let value = value as? String else { return false }
        return Data(value.utf8) == Data(expected.utf8)
    }
    private static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    private static func validUID(_ value: String) -> Bool { validLabel(value) }
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func canonical(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }
    private static func validateResponse(_ bytes: Data, prohibitedCredential: String?) throws -> Int {
        let object = try credentialFreeObject(bytes, prohibitedCredential: prohibitedCredential)
        guard object["error"] == nil || object["error"] is NSNull,
              let rows = object["result"] as? [Any], rows.count <= maximumRows,
              rows.allSatisfy({ $0 is [String: Any] }) else { throw Failure.invalidResponse }
        return rows.count
    }
    /// Shared with exact original-addon/metadata framing. Inspection never returns sanitized
    /// source bytes; the caller retains Data only when every check succeeds on those exact bytes.
    static func credentialFreeObject(_ bytes: Data, prohibitedCredential: String?,
                                     checkingURLs: Bool = true) throws -> [String: Any] {
        guard bytes.count <= maximumBytes else { throw Failure.invalidResponse }
        try VortxNativeBootstrapArchive.requireUnambiguousJSON(bytes)
        guard let object = try AuthenticatedHTTPTransport.jsonObject(from: bytes) as? [String: Any] else { throw Failure.invalidResponse }
        // Use the real recursive privacy inspector, but NEVER use its rewritten output as source.
        // Any exclusion or rewrite is a whole-source hold; unknown safe fields remain in bytes.
        let inspected = try VortxNativeBootstrapArchive.encode(document: bytes)
        guard let checked = try AuthenticatedHTTPTransport.jsonObject(from: inspected) as? [String: Any],
              let exclusions = checked["excludedCredentialPaths"] as? [String], exclusions.isEmpty else { throw Failure.credentialCarrier }
        // Compare the inspector's complete serialized tree without another NSNumber
        // roundtrip (which can turn -0 into 0). Both sides still traverse the same
        // privacy policy; only the original caller bytes are ever retained as evidence.
        let host = try OwnerHistoryExactJSON.Object(inspected).required("hostDocument")
        guard try OwnerHistoryExactJSON.canonical(host)
            == OwnerHistoryExactJSON.canonical(canonical(object)) else { throw Failure.credentialCarrier }
        try inspectText(object, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs)
        return object
    }

    /// One unsupported URL must not reject a whole, otherwise normal Stremio source (#304). An
    /// unaffected response is returned unchanged, and anything this pre-pass cannot read is left to
    /// the strict gate. Otherwise the credential and privacy checks run whole-source on the ORIGINAL
    /// bytes first, and only values carrying an unsupported URL are left out; every other value keeps
    /// its exact bytes. The caller still runs the complete strict gate over the returned bytes, which
    /// are the only bytes ever retained.
    static func admittingSupportedURLs(_ bytes: Data, prohibitedCredential: String?,
                                       admission: inout Admission) throws -> Data {
        guard bytes.count <= maximumBytes,
              let object = (try? AuthenticatedHTTPTransport.jsonObject(from: bytes)) as? [String: Any] else { return bytes }
        do { try inspectText(object, prohibitedCredential: nil); return bytes }
        catch Failure.unsupportedURL {} catch { return bytes }
        _ = try credentialFreeObject(bytes, prohibitedCredential: prohibitedCredential, checkingURLs: false)
        var stripped = 0
        guard let admitted = try withoutUnsupportedURLs(bytes, stripped: &stripped, depth: 0) else { throw Failure.unsupportedURL }
        admission.strippedValues += stripped
        return admitted
    }

    /// The add-on collection first leaves out whole descriptors whose transport is unsupported,
    /// so a skipped add-on never survives as a descriptor without its transport URL.
    static func admittingAddonCollection(_ bytes: Data, prohibitedCredential: String?,
                                         admission: inout Admission) throws -> Data {
        typealias Exact = OwnerHistoryExactJSON
        if bytes.count <= maximumBytes, var root = try? Exact.Object(bytes), let resultBytes = root["result"],
           var result = try? Exact.Object(resultBytes), let rows = result["addons"],
           let descriptors = try? Exact.array(rows) {
            let kept = descriptors.filter { !hasUnsupportedTransport($0) }
            if kept.count != descriptors.count {
                // Credentials stay a whole-source hold, even inside a descriptor about to be skipped.
                _ = try credentialFreeObject(bytes, prohibitedCredential: prohibitedCredential, checkingURLs: false)
                admission.skippedAddons += descriptors.count - kept.count
                result.set("addons", joinedArray(kept))
                root.set("result", try result.encoded())
                return try admittingSupportedURLs(root.encoded(), prohibitedCredential: prohibitedCredential,
                                                  admission: &admission)
            }
        }
        return try admittingSupportedURLs(bytes, prohibitedCredential: prohibitedCredential, admission: &admission)
    }

    private static func hasUnsupportedTransport(_ descriptor: Data) -> Bool {
        guard let object = try? OwnerHistoryExactJSON.Object(descriptor), let raw = object["transportUrl"],
              let transport = try? JSONDecoder().decode(String.self, from: raw) else { return false }
        return isUnsupportedURL(transport)
    }
    private static func isUnsupportedURL(_ text: String) -> Bool {
        do { try inspectText(text, prohibitedCredential: nil); return false }
        catch Failure.unsupportedURL { return true } catch { return false }
    }
    private static let credentialWords = ["token", "secret", "password", "passwd", "passkey", "apikey", "authkey", "credential"]
    private static let credentialParts: Set<String> = ["auth", "key", "sig", "signature", "sid", "session", "pass", "pwd"]
    /// Checks each URL token on its own, so prose around a URL ("Need help? Paste your API key",
    /// "mail dev@...") is never read as that URL's query or userinfo (#304). A token ends only at
    /// whitespace or at a character RFC 3986 never allows in a URL, so a URL is always checked whole.
    private static func namesCredential(_ text: String) -> Bool {
        text.split(whereSeparator: { $0.isWhitespace || "\"<>\\^`{|}".contains($0) })
            .contains(where: urlTokenNamesCredential)
    }
    private static func urlTokenNamesCredential(_ token: Substring) -> Bool {
        guard let marker = token.range(of: "://") else { return false }
        let rest = token[marker.upperBound...]
        if rest.prefix(while: { !"/?#".contains($0) }).contains("@") { return true }
        guard let query = rest.firstIndex(of: "?").map({ rest[rest.index(after: $0)...] }) else { return false }
        for pair in query.prefix(while: { $0 != "#" }).split(whereSeparator: { $0 == "&" || $0 == ";" }) {
            let raw = String(pair.prefix { $0 != "=" })
            let name = (raw.removingPercentEncoding ?? raw).lowercased()
            if credentialWords.contains(where: { name.contains($0) }) { return true }
            let parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            if parts.contains(where: credentialParts.contains) { return true }
        }
        return false
    }
    private static func joinedArray(_ values: [Data]) -> Data {
        var result = Data([91])
        for (index, value) in values.enumerated() {
            if index > 0 { result.append(44) }
            result.append(value)
        }
        result.append(93)
        return result
    }
    /// nil means `bytes` itself is left out. A value with nothing to leave out returns its original
    /// bytes; a rewritten object or array keeps the exact bytes of every retained member.
    private static func withoutUnsupportedURLs(_ bytes: Data, stripped: inout Int, depth: Int) throws -> Data? {
        guard depth <= 64 else { throw Failure.credentialCarrier }
        switch bytes.first(where: { ![9, 10, 13, 32].contains($0) }) {
        case 123:
            var object = try OwnerHistoryExactJSON.Object(bytes)
            var changed = false
            for key in object.fields.keys.sorted() {
                guard let value = object[key] else { continue }
                if isUnsupportedURL(key) {
                    object.remove(key); stripped += 1; changed = true; continue
                }
                let kept = try withoutUnsupportedURLs(value, stripped: &stripped, depth: depth + 1)
                guard kept != value else { continue }
                changed = true
                if let kept { object.set(key, kept) } else { object.remove(key) }
            }
            return changed ? try object.encoded() : bytes
        case 91:
            var kept: [Data] = [], changed = false
            for value in try OwnerHistoryExactJSON.array(bytes) {
                let next = try withoutUnsupportedURLs(value, stripped: &stripped, depth: depth + 1)
                if next != value { changed = true }
                if let next { kept.append(next) }
            }
            return changed ? joinedArray(kept) : bytes
        case 34:
            guard isUnsupportedURL(try JSONDecoder().decode(String.self, from: bytes)) else { return bytes }
            stripped += 1
            return nil
        default:
            return bytes
        }
    }

    private static func inspectText(_ value: Any, prohibitedCredential: String?, checkingURLs: Bool = true,
                                    depth: Int = 0) throws {
        guard depth <= 64 else { throw Failure.credentialCarrier }
        if let object = value as? [String: Any] {
            for (key, nested) in object {
                try inspectText(key, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
                try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
            }
        } else if let array = value as? [Any] {
            for nested in array {
                try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
            }
        } else if let text = value as? String {
            if let prohibitedCredential, Data(text.utf8).range(of: Data(prohibitedCredential.utf8)) != nil {
                throw Failure.credentialCarrier
            }
            // A URL that names a credential (userinfo, or a credential-named query parameter) is
            // never a display value to leave out; it keeps the whole-source hold even while URL
            // admission is deferred.
            if text.contains("://"), namesCredential(text) { throw Failure.credentialCarrier }
            if checkingURLs, text.contains("://") {
                guard let url = URLComponents(string: text), url.scheme == "https", let host = url.host,
                      !host.isEmpty, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                      url.port == nil || url.port == 443,
                      host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".internal"),
                      host != "localhost", !host.allSatisfy({ $0.isNumber || $0 == "." }) else { throw Failure.unsupportedURL }
            }
            // Traverse every structured carrier accepted by the real privacy inspector, including
            // quoted JSON scalars and plist. Checking objects/arrays alone misses encoded secrets
            // under innocuous keys. Unknown binary Data cannot become admitted evidence.
            for (carrierIndex, data) in [Data(text.utf8), Data(base64Encoded: text)].compactMap({ $0 }).enumerated() {
                if let nested = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                   nested is [String: Any] || nested is [Any] || nested is String {
                    try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
                } else if carrierIndex > 0,
                          let nested = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                    try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
                }
            }
        } else if let data = value as? Data {
            if let nested = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
            } else if let nested = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                try inspectText(nested, prohibitedCredential: prohibitedCredential, checkingURLs: checkingURLs, depth: depth + 1)
            } else { throw Failure.credentialCarrier }
        }
    }
}

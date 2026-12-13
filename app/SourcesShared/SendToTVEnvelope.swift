import CryptoKit
import Foundation

/// Why an envelope or payload was refused. Only the code is shown or recorded, never the details inside.
enum SendToTVReason: String, CaseIterable, Error, Sendable {
    case malformed
    case unsupportedVersion
    case tooLarge
    case badKey
    case unreadable
    case invalidPayload
}

/// One thing sent to the TV. Passwords, keys and add-on addresses never print.
enum SendToTVItem: Equatable, Sendable {
    case usenetProvider(name: String, host: String, port: Int, useSSL: Bool, username: String, password: String, maxConnections: Int)
    case indexer(name: String, endpoint: String, apiKey: String)
    /// An add-on address can carry a private configuration, so it never prints.
    case addon(url: String)
    /// `service` is one of `SendToTVEnvelope.apiKeyServices`.
    case apiKey(service: String, key: String)
    case subtitleFile(fileName: String, data: Data, language: String? = nil)

    var type: String {
        switch self {
        case .usenetProvider: return "usenetProvider"
        case .indexer: return "indexer"
        case .addon: return "addon"
        case .apiKey: return "apiKey"
        case .subtitleFile: return "subtitleFile"
        }
    }
}

extension SendToTVItem: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        switch self {
        case .usenetProvider(let name, let host, let port, let useSSL, _, _, let maxConnections):
            return "usenetProvider(name: \(name), host: \(host), port: \(port), useSSL: \(useSSL), username: redacted, "
                + "password: redacted, maxConnections: \(maxConnections))"
        case .indexer(let name, _, _):
            return "indexer(name: \(name), endpoint: redacted, apiKey: redacted)"
        case .addon:
            return "addon(url: redacted)"
        case .apiKey(let service, _):
            return "apiKey(service: \(service), key: redacted)"
        case .subtitleFile(let fileName, let data, let language):
            return "subtitleFile(fileName: \(fileName), language: \(language ?? "none"), bytes: \(data.count))"
        }
    }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

/// List order is kept: the first usenet server stays the primary on the TV.
struct SendToTVPayload: Equatable, Sendable {
    let items: [SendToTVItem]
}

/// A one time X25519 key pair: the TV's session, or a phone's key for one send. The private key never prints.
struct SendToTVKeyPair: Sendable {
    let publicKey: String
    private let privateKey: Data

    /// Restores a key pair from its raw 32 byte private key, or nil for any other size.
    init?(privateKey: Data) {
        guard privateKey.count == 32, let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else {
            return nil
        }
        self.publicKey = DeviceCodecSupport.base64URL(key.publicKey.rawRepresentation)
        self.privateKey = Data(privateKey)
    }

    static func generate() -> SendToTVKeyPair {
        guard let pair = SendToTVKeyPair(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation) else {
            preconditionFailure("A fresh send to TV key could not be made.")
        }
        return pair
    }

    /// The shared secret with `peer`, or nil for a non-canonical, low order or otherwise unusable key.
    func agree(_ peer: Data) -> Data? {
        guard SendToTVEnvelope.isCanonicalPublicKey(peer),
              let ours = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey),
              let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer),
              let shared = try? ours.sharedSecretFromKeyAgreement(with: theirs)
        else { return nil }
        let secret = shared.withUnsafeBytes { Data($0) }
        return secret.contains { $0 != 0 } ? secret : nil
    }
}

extension SendToTVKeyPair: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "SendToTVKeyPair(publicKey: \(publicKey))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["publicKey": publicKey]) }
}

struct SendToTVSealed: Sendable, CustomStringConvertible {
    let envelope: String
    let matchCode: String

    var description: String { "SendToTVSealed(matchCode: \(matchCode))" }
}

struct SendToTVOpened: Equatable, Sendable {
    let payload: SendToTVPayload
    let matchCode: String
    let senderPublicKey: String
}

/// Send to TV: the end to end envelope that carries usenet servers, indexers, add-on addresses, API keys and a
/// subtitle file from a phone to a TV, so nobody types a password with a remote. The Apple twin of
/// SendToTvEnvelope.kt and sendToTv.ts, held to the same bytes by scripts/tests/fixtures/send-to-tv-vectors.json.
///
/// It reuses the existing pairing primitive (X25519, HKDF-SHA256, AES-256-GCM with the nonce in front, as in
/// `PairingCrypto`) under its own salt and info, with both public keys bound into the derivation. The TV shows a QR
/// code with its one time public key; the phone seals to it and both screens show a six digit matching code derived
/// from the shared secret, so a relay that swapped keys cannot make the codes agree. The TV saves nothing until the
/// viewer confirms the codes match, and drops its key pair after the first accepted send.
///
/// Dark: nothing in the app calls this yet. The relay that would carry the envelope does not exist.
enum SendToTVEnvelope {
    static let version: Int64 = 1
    static let salt = "vortx-send-to-tv-salt-v1"
    static let info = "vortx-send-to-tv-v1"
    static let matchInfo = "vortx-send-to-tv-match-v1"
    static let aad = "vortx/send-to-tv/v1"
    static let matchDigits = 6
    static let publicKeyBytes = 32
    static let nonceBytes = 12
    static let tagBytes = 16
    static let maxPayloadBytes = 3_145_728
    static let maxEnvelopeBytes = 4_195_328
    static let maxSubtitleBytes = 2_097_152
    static let maxItems = 32
    static let maxUsenetProviders = 16
    /// What the indexer stores on every TV hold: 8 indexers, names up to 100 bytes. Server names share the name limit.
    static let maxIndexers = 8
    static let maxAddons = 30
    static let maxSubtitleFiles = 1
    static let maxNameBytes = 100
    static let maxHostBytes = 253
    static let maxCredentialBytes = 256
    static let maxURLBytes = 2048
    static let maxAPIKeyBytes = 512
    static let maxFileNameBytes = 255
    static let maxConnections = 100
    static let apiKeyServices = ["allDebrid", "fanart", "mdblist", "premiumize", "realDebrid", "skipdb", "tmdb", "torBox"]

    /// Every item type with its required and optional fields (besides `type`).
    static let itemFields: [String: CodecFields] = [
        "usenetProvider": CodecFields(["host", "maxConnections", "name", "password", "port", "useSSL", "username"]),
        "indexer": CodecFields(["apiKey", "endpoint", "name"]),
        "addon": CodecFields(["url"]),
        "apiKey": CodecFields(["key", "service"]),
        "subtitleFile": CodecFields(["data", "fileName"], optional: ["language"]),
    ]

    private static let matchModulus: UInt32 = 1_000_000

    // MARK: Payload rules

    private static func isName(_ value: CanonicalValue?) -> Bool {
        DeviceCodecSupport.isBoundedText(value, minimum: 1, maximum: maxNameBytes) && !DeviceCodecSupport.isBlank(value?.string ?? "")
    }

    private static func isHostLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else { return false }
        return label.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }

    private static func isBareHost(_ value: CanonicalValue?) -> Bool {
        guard let host = value?.string, (1...maxHostBytes).contains(host.utf8.count), DeviceCodecSupport.isPrintableASCII(host) else {
            return false
        }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isHostLabel)
    }

    private static func isURL(_ value: CanonicalValue?, schemes: [String]) -> Bool {
        guard let url = value?.string, url.utf8.count <= maxURLBytes, DeviceCodecSupport.isPrintableASCII(url) else { return false }
        let bytes = Array(url.utf8)
        return schemes.contains { scheme in
            let prefix = Array(scheme.utf8)
            return bytes.count > prefix.count && bytes.starts(with: prefix) && bytes[prefix.count] != 0x2F
        }
    }

    private static func isASCIIKey(_ value: CanonicalValue?, maximum: Int) -> Bool {
        guard let key = value?.string else { return false }
        return (1...maximum).contains(key.utf8.count) && DeviceCodecSupport.isPrintableASCII(key)
    }

    private static func isFileName(_ value: CanonicalValue?) -> Bool {
        guard DeviceCodecSupport.isBoundedText(value, minimum: 1, maximum: maxFileNameBytes), let name = value?.string else { return false }
        let bytes = Array(name.utf8)
        return !DeviceCodecSupport.isBlank(name) && !bytes.contains(0x2F) && !bytes.contains(0x5C) && bytes != [0x2E] && bytes != [0x2E, 0x2E]
    }

    private static func isLanguage(_ value: CanonicalValue?) -> Bool {
        guard let bytes = value?.string?.utf8, (2...35).contains(bytes.count) else { return false }
        return bytes.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }

    private static func shape(of type: String) -> CodecFields? {
        itemFields.first { DeviceCodecSupport.same($0.key, type) }?.value
    }

    private static func isValidItem(_ value: CanonicalValue) -> Bool {
        guard let item = value.object, let type = item["type"]?.string, let shape = shape(of: type) else { return false }
        let present = item.keys.filter { !DeviceCodecSupport.same($0, "type") }
        let allowed = shape.required + shape.optional
        let hasRequired = shape.required.allSatisfy { name in present.contains { DeviceCodecSupport.same($0, name) } }
        let onlyAllowed = present.allSatisfy { name in allowed.contains { DeviceCodecSupport.same($0, name) } }
        guard hasRequired, onlyAllowed else { return false }
        switch type {
        case "usenetProvider":
            return isName(item["name"]) && isBareHost(item["host"]) && DeviceCodecSupport.inRange(item["port"], 1...65_535)
                && item["useSSL"]?.bool != nil && DeviceCodecSupport.inRange(item["maxConnections"], 1...Int64(maxConnections))
                && DeviceCodecSupport.isBoundedText(item["username"], minimum: 1, maximum: maxCredentialBytes)
                && DeviceCodecSupport.isBoundedText(item["password"], minimum: 1, maximum: maxCredentialBytes)
        case "indexer":
            return isName(item["name"]) && isURL(item["endpoint"], schemes: ["https://"])
                && isASCIIKey(item["apiKey"], maximum: maxCredentialBytes)
        case "addon":
            return isURL(item["url"], schemes: ["https://", "http://"])
        case "apiKey":
            let service = item["service"]?.string ?? ""
            return apiKeyServices.contains { DeviceCodecSupport.same($0, service) } && isASCIIKey(item["key"], maximum: maxAPIKeyBytes)
        case "subtitleFile":
            let data = item["data"]?.string.flatMap { DeviceCodecSupport.data(base64URL: $0) }
            return isFileName(item["fileName"]) && (!item.has("language") || isLanguage(item["language"]))
                && (1...maxSubtitleBytes).contains(data?.count ?? 0)
        default:
            return false
        }
    }

    private static func isUnique(_ values: [String]) -> Bool { Set(values.map { Data($0.utf8) }).count == values.count }

    /// Nil when the canonical payload object is a valid v1 payload, otherwise why it is refused.
    private static func payloadReason(_ payload: CanonicalObject?) -> SendToTVReason? {
        guard let payload, let version = payload["v"]?.integer, version >= 1 else { return .invalidPayload }
        guard version == self.version else { return .unsupportedVersion }
        let keys = payload.keys
        guard keys.count == 2, DeviceCodecSupport.same(keys[0], "items"), DeviceCodecSupport.same(keys[1], "v"),
              let items = payload["items"]?.array, (1...maxItems).contains(items.count), items.allSatisfy(isValidItem)
        else { return .invalidPayload }
        let objects = items.compactMap(\.object)
        func ofType(_ type: String) -> [CanonicalObject] {
            objects.filter { object in object["type"]?.string.map { DeviceCodecSupport.same($0, type) } == true }
        }
        let services = ofType("apiKey").compactMap { $0["service"]?.string }
        let urls = ofType("addon").compactMap { $0["url"]?.string }
        let withinLimits = ofType("usenetProvider").count <= maxUsenetProviders && ofType("indexer").count <= maxIndexers
            && urls.count <= maxAddons && ofType("subtitleFile").count <= maxSubtitleFiles && isUnique(services) && isUnique(urls)
        return withinLimits ? nil : .invalidPayload
    }

    private static func fields(of item: SendToTVItem) -> CanonicalValue {
        var pairs: [(String, CanonicalValue)] = [("type", .string(item.type))]
        switch item {
        case .usenetProvider(let name, let host, let port, let useSSL, let username, let password, let maxConnections):
            pairs += [("name", .string(name)), ("host", .string(host)), ("port", .integer(Int64(port))), ("useSSL", .bool(useSSL)),
                      ("username", .string(username)), ("password", .string(password)),
                      ("maxConnections", .integer(Int64(maxConnections)))]
        case .indexer(let name, let endpoint, let apiKey):
            pairs += [("name", .string(name)), ("endpoint", .string(endpoint)), ("apiKey", .string(apiKey))]
        case .addon(let url):
            pairs.append(("url", .string(url)))
        case .apiKey(let service, let key):
            pairs += [("service", .string(service)), ("key", .string(key))]
        case .subtitleFile(let fileName, let data, let language):
            pairs += [("fileName", .string(fileName)), ("data", .string(DeviceCodecSupport.base64URL(data)))]
            if let language { pairs.append(("language", .string(language))) }
        }
        return .object(CanonicalObject(pairs))
    }

    private static func item(from fields: CanonicalObject) -> SendToTVItem? {
        func text(_ key: String) -> String? { fields[key]?.string }
        func number(_ key: String) -> Int? { fields[key]?.integer.map { Int($0) } }
        switch text("type") ?? "" {
        case "usenetProvider":
            guard let name = text("name"), let host = text("host"), let port = number("port"), let useSSL = fields["useSSL"]?.bool,
                  let username = text("username"), let password = text("password"), let connections = number("maxConnections")
            else { return nil }
            return .usenetProvider(name: name, host: host, port: port, useSSL: useSSL, username: username, password: password,
                                   maxConnections: connections)
        case "indexer":
            guard let name = text("name"), let endpoint = text("endpoint"), let apiKey = text("apiKey") else { return nil }
            return .indexer(name: name, endpoint: endpoint, apiKey: apiKey)
        case "addon":
            return text("url").map { .addon(url: $0) }
        case "apiKey":
            guard let service = text("service"), let key = text("key") else { return nil }
            return .apiKey(service: service, key: key)
        case "subtitleFile":
            guard let fileName = text("fileName"), let data = text("data").flatMap({ DeviceCodecSupport.data(base64URL: $0) }) else {
                return nil
            }
            return .subtitleFile(fileName: fileName, data: data, language: text("language"))
        default:
            return nil
        }
    }

    /// The canonical bytes of a valid payload, or why it cannot travel.
    static func encode(_ payload: SendToTVPayload) -> Result<Data, SendToTVReason> {
        let plain = CanonicalObject([("items", .array(payload.items.map(fields(of:)))), ("v", .integer(version))])
        if let reason = payloadReason(plain) { return .failure(reason) }
        guard let encoded = DeviceCodecSupport.canonicalEncode(.object(plain)) else { return .failure(.invalidPayload) }
        return encoded.count > maxPayloadBytes ? .failure(.tooLarge) : .success(encoded)
    }

    /// The payload in `bytes` when they are its exact canonical form and every item is in bounds.
    static func parsePayload(_ bytes: Data) -> Result<SendToTVPayload, SendToTVReason> {
        guard bytes.count <= maxPayloadBytes else { return .failure(.tooLarge) }
        let value = DeviceCodecSupport.canonicalParseObject(bytes)
        if let reason = payloadReason(value) { return .failure(reason) }
        let items = (value?["items"]?.array ?? []).compactMap { $0.object.flatMap(item(from:)) }
        return .success(SendToTVPayload(items: items))
    }

    // MARK: Keys and codes

    /// X25519 public keys must be canonical: the top bit clear and the value below 2^255 - 19.
    static func isCanonicalPublicKey(_ key: Data) -> Bool {
        let bytes = Array(key)
        guard bytes.count == publicKeyBytes, bytes[31] & 0x80 == 0 else { return false }
        if bytes[31] != 0x7F || bytes[0] < 0xED { return true }
        return bytes[1...30].contains { $0 != 0xFF }
    }

    private static func derive(secret: Data, tvPublic: Data, senderPublic: Data) -> (key: Data, matchCode: String) {
        let saltBytes = Data(salt.utf8)
        let key = DeviceCodecSupport.hkdfSHA256(ikm: secret, salt: saltBytes, info: Data(info.utf8) + tvPublic + senderPublic, length: 32)
        let code = DeviceCodecSupport.hkdfSHA256(ikm: secret, salt: saltBytes, info: Data(matchInfo.utf8) + tvPublic + senderPublic,
                                                 length: 4)
        let number = code.reduce(UInt32(0)) { total, byte in (total << 8) | UInt32(byte) }
        let digits = String(number % matchModulus)
        return (key, String(repeating: "0", count: max(0, matchDigits - digits.count)) + digits)
    }

    private static func matchCode(_ ours: SendToTVKeyPair, peer peerText: String, oursIsTV: Bool) -> Result<String, SendToTVReason> {
        guard let own = DeviceCodecSupport.data(base64URL: ours.publicKey), own.count == publicKeyBytes,
              let peer = DeviceCodecSupport.data(base64URL: peerText), peer.count == publicKeyBytes else { return .failure(.malformed) }
        guard let secret = ours.agree(peer) else { return .failure(.badKey) }
        let derived = oursIsTV ? derive(secret: secret, tvPublic: own, senderPublic: peer)
            : derive(secret: secret, tvPublic: peer, senderPublic: own)
        return .success(derived.matchCode)
    }

    /// The code the TV shows once a phone's public key arrives.
    static func matchCodeOnTV(_ tv: SendToTVKeyPair, senderPublicKey: String) -> Result<String, SendToTVReason> {
        matchCode(tv, peer: senderPublicKey, oursIsTV: true)
    }

    /// The code the phone shows for the TV it scanned.
    static func matchCodeOnSender(_ sender: SendToTVKeyPair, tvPublicKey: String) -> Result<String, SendToTVReason> {
        matchCode(sender, peer: tvPublicKey, oursIsTV: false)
    }

    /// For a screen that asks the viewer to type the other screen's code: compares without an early exit.
    static func matchCodesEqual(_ a: String, _ b: String) -> Bool { DeviceCodecSupport.constantTimeEquals(a, b) }

    // MARK: Sealing and opening

    /// Phone side: seals the payload to the TV's scanned public key with a fresh key pair and nonce.
    static func seal(_ payload: SendToTVPayload, toTVPublicKey tvPublicKey: String) -> Result<SendToTVSealed, SendToTVReason> {
        seal(payload, tvPublicKey: tvPublicKey, sender: SendToTVKeyPair.generate(), nonce: DeviceCodecSupport.randomBytes(nonceBytes))
    }

    /// Shared vectors only: a fixed sender key and nonce make the envelope repeatable, which the app must never be.
    static func sealUsingFixedKeys(_ payload: SendToTVPayload, toTVPublicKey tvPublicKey: String, senderPrivateKey: Data,
                                   nonce: Data) -> Result<SendToTVSealed, SendToTVReason> {
        guard let sender = SendToTVKeyPair(privateKey: senderPrivateKey) else { return .failure(.badKey) }
        return seal(payload, tvPublicKey: tvPublicKey, sender: sender, nonce: nonce)
    }

    private static func seal(_ payload: SendToTVPayload, tvPublicKey: String, sender: SendToTVKeyPair,
                             nonce: Data) -> Result<SendToTVSealed, SendToTVReason> {
        guard let tvPublic = DeviceCodecSupport.data(base64URL: tvPublicKey), tvPublic.count == publicKeyBytes,
              let senderPublic = DeviceCodecSupport.data(base64URL: sender.publicKey), senderPublic.count == publicKeyBytes,
              nonce.count == nonceBytes else { return .failure(.malformed) }
        let plain: Data
        switch encode(payload) {
        case .success(let bytes): plain = bytes
        case .failure(let reason): return .failure(reason)
        }
        guard let secret = sender.agree(tvPublic) else { return .failure(.badKey) }
        let derived = derive(secret: secret, tvPublic: tvPublic, senderPublic: senderPublic)
        guard let sealed = DeviceCodecSupport.aesGCMSeal(key: derived.key, nonce: nonce, plaintext: plain, aad: Data(aad.utf8)) else {
            return .failure(.malformed)
        }
        let envelope = CanonicalObject([
            ("box", .string(DeviceCodecSupport.base64URL(nonce + sealed))), ("sender", .string(sender.publicKey)), ("v", .integer(version)),
        ])
        guard let bytes = DeviceCodecSupport.canonicalEncode(.object(envelope)) else { return .failure(.malformed) }
        return .success(SendToTVSealed(envelope: String(decoding: bytes, as: UTF8.self), matchCode: derived.matchCode))
    }

    /// TV side: opens an envelope with the session key pair shown in the QR code.
    static func open(_ envelopeText: String, with tv: SendToTVKeyPair) -> Result<SendToTVOpened, SendToTVReason> {
        guard envelopeText.utf8.count <= maxEnvelopeBytes else { return .failure(.tooLarge) }
        guard let envelope = DeviceCodecSupport.canonicalParseObject(Data(envelopeText.utf8)),
              let version = envelope["v"]?.integer, version >= 1 else { return .failure(.malformed) }
        guard version == self.version else { return .failure(.unsupportedVersion) }
        let keys = envelope.keys
        guard keys.count == 3, DeviceCodecSupport.same(keys[0], "box"), DeviceCodecSupport.same(keys[1], "sender"),
              DeviceCodecSupport.same(keys[2], "v") else { return .failure(.malformed) }
        let overhead = nonceBytes + tagBytes
        guard let senderText = envelope["sender"]?.string, let sender = DeviceCodecSupport.data(base64URL: senderText),
              sender.count == publicKeyBytes, let box = envelope["box"]?.string.flatMap({ DeviceCodecSupport.data(base64URL: $0) }),
              (overhead + 1...overhead + maxPayloadBytes).contains(box.count)
        else { return .failure(.malformed) }
        guard let tvPublic = DeviceCodecSupport.data(base64URL: tv.publicKey), tvPublic.count == publicKeyBytes,
              let secret = tv.agree(sender) else { return .failure(.badKey) }
        let derived = derive(secret: secret, tvPublic: tvPublic, senderPublic: sender)
        guard let plain = DeviceCodecSupport.aesGCMOpen(key: derived.key, nonce: box.prefix(nonceBytes), sealed: box.dropFirst(nonceBytes),
                                                        aad: Data(aad.utf8)) else { return .failure(.unreadable) }
        switch parsePayload(plain) {
        case .success(let payload):
            return .success(SendToTVOpened(payload: payload, matchCode: derived.matchCode, senderPublicKey: senderText))
        case .failure(let reason):
            return .failure(reason)
        }
    }
}

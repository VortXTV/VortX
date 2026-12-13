import CryptoKit
import Foundation

/// Why a command was refused. Only the code is shown or recorded, never the details inside.
enum DeviceLinkReason: String, CaseIterable, Error, Sendable {
    case malformed
    case unsupportedVersion
    case tooLarge
    case notForThisDevice
    case unknownSender
    case badSignature
    case unreadable
    case invalidCommand
    case stale
    case replayed
}

/// One remote control command. Commands that carry private text never print it.
enum DeviceLinkCommand: Equatable, Sendable {
    enum AudioPreset: String, CaseIterable, Sendable {
        case normal
        case dialogue
        case night
    }

    case play
    case pause
    case stop
    case nextEpisode
    case previousEpisode
    case skipIntro
    /// Asks the receiver to send back an `open` for what it is playing, so playback moves to the sender.
    case movePlaybackHere
    case seek(positionMs: Int64)
    case seekBy(deltaMs: Int64)
    /// `sourceKey` picks the exact source the sender was watching; it can hold a private link, so it never prints.
    case open(mediaId: String, videoId: String? = nil, sourceKey: String? = nil, positionMs: Int64? = nil)
    case audioTrack(trackId: String)
    /// A nil `trackId` turns subtitles off.
    case subtitleTrack(trackId: String?)
    case subtitleDelay(delayMs: Int64)
    /// At least one field is set. `textColor` is six upper case hex digits, such as FFD60A.
    case subtitleStyle(sizePercent: Int64? = nil, textColor: String? = nil, backgroundOpacityPercent: Int64? = nil)
    case audioPreset(preset: AudioPreset)
    /// Zero minutes cancels the timer.
    case sleepTimer(minutes: Int64)
    /// Text typed on a phone for a field on the TV. It can be a password, so it never prints.
    case keyboardText(text: String, submit: Bool)

    var type: String {
        switch self {
        case .play: return "play"
        case .pause: return "pause"
        case .stop: return "stop"
        case .nextEpisode: return "nextEpisode"
        case .previousEpisode: return "previousEpisode"
        case .skipIntro: return "skipIntro"
        case .movePlaybackHere: return "movePlaybackHere"
        case .seek: return "seek"
        case .seekBy: return "seekBy"
        case .open: return "open"
        case .audioTrack: return "audioTrack"
        case .subtitleTrack: return "subtitleTrack"
        case .subtitleDelay: return "subtitleDelay"
        case .subtitleStyle: return "subtitleStyle"
        case .audioPreset: return "audioPreset"
        case .sleepTimer: return "sleepTimer"
        case .keyboardText: return "keyboardText"
        }
    }
}

extension DeviceLinkCommand: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private static let privateFields = ["sourceKey", "text"]

    var description: String {
        let fields = DeviceLinkWire.fields(of: self).members.filter { !DeviceCodecSupport.same($0.key, "type") }
        let shown = fields.map { (member: CanonicalObject.Member) -> String in
            let hidden = Self.privateFields.contains { DeviceCodecSupport.same($0, member.key) }
            return "\(member.key): \(hidden ? "redacted" : DeviceLinkWire.display(member.value))"
        }
        return "\(type)(\(shown.joined(separator: ", ")))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

/// One device's signing identity. The seed never prints; save it with `exportSeed()` in the device's Keychain.
struct DeviceLinkIdentity: Sendable {
    let deviceID: String
    let publicKey: Data
    private let seed: Data

    /// Restores an identity from its 32 byte Ed25519 seed, or nil for any other size.
    init?(seed: Data) {
        guard seed.count == 32, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        let publicKey = key.publicKey.rawRepresentation
        guard let deviceID = DeviceLinkWire.deviceID(for: publicKey) else { return nil }
        self.deviceID = deviceID
        self.publicKey = publicKey
        self.seed = Data(seed)
    }

    static func generate() -> DeviceLinkIdentity {
        guard let identity = DeviceLinkIdentity(seed: Curve25519.Signing.PrivateKey().rawRepresentation) else {
            preconditionFailure("A fresh device link key could not be made.")
        }
        return identity
    }

    func exportSeed() -> Data { seed }

    func sign(_ message: Data) -> Data? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return try? key.signature(for: message)
    }
}

extension DeviceLinkIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "DeviceLinkIdentity(deviceID: \(deviceID))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["deviceID": deviceID]) }
}

/// A command that opened: who sent it, where in their sequence, and what it asks for.
struct DeviceLinkOpened: Equatable, Sendable {
    let from: String
    let to: String
    let sequence: Int64
    let sentAtMs: Int64
    let nonce: String
    let command: DeviceLinkCommand
}

/// Device link: one versioned, sealed command codec so a phone, a browser or a Mac can drive another VortX device on
/// the same account. The Apple twin of DeviceLinkWire.kt and deviceLink.ts, held to the same bytes by
/// scripts/tests/fixtures/device-link-vectors.json.
///
/// A command is canonical JSON sealed with AES-256-GCM under a key derived from the account vault key (HKDF-SHA256
/// with its own salt and info), so the relay only sees routing data. The clear header (sender, receiver, sequence,
/// send time, nonce) is the AES-GCM additional data and is signed with the sending device's Ed25519 key, so the relay
/// can neither read, forge, redirect nor reorder a command. The receiver checks the signature against the key whose
/// hash is the sender's device id, and `DeviceLinkReplayGuard` refuses anything stale, out of order or seen before.
///
/// Dark: nothing in the app calls this yet. The account relay, device registry and remote control screens come later.
enum DeviceLinkWire {
    static let version: Int64 = 1
    static let keySalt = "vortx-device-link-salt-v1"
    static let keyInfo = "vortx-device-link-v1"
    static let domain = "vortx/device-link/v1"
    static let deviceIDDomain = "vortx/device-link/device/v1\n"
    static let deviceIDBytes = 16
    static let nonceBytes = 12
    static let tagBytes = 16
    static let signatureBytes = 64
    static let publicKeyBytes = 32
    static let maxCommandBytes = 8192
    static let maxWireBytes = 16_384
    static let freshnessWindowMs: Int64 = 120_000
    static let nonceMemory = 1024
    static let senderMemory = 64
    static let maxPositionMs: Int64 = 86_400_000
    static let maxSubtitleDelayMs: Int64 = 600_000
    static let maxSleepMinutes: Int64 = 720
    static let maxIDBytes = 256
    static let maxSourceKeyBytes = 4096
    static let maxTrackIDBytes = 128
    static let maxKeyboardBytes = 512
    static let subtitleSizePercent: ClosedRange<Int64> = 50...300
    static let backgroundOpacityPercent: ClosedRange<Int64> = 0...100

    private static let none = CodecFields([])

    /// Every command type with its required and optional fields (besides `type`).
    static let commandFields: [String: CodecFields] = [
        "play": none, "pause": none, "stop": none,
        "seek": CodecFields(["positionMs"]), "seekBy": CodecFields(["deltaMs"]),
        "open": CodecFields(["mediaId"], optional: ["positionMs", "sourceKey", "videoId"]),
        "nextEpisode": none, "previousEpisode": none, "skipIntro": none,
        "audioTrack": CodecFields(["trackId"]), "subtitleTrack": CodecFields(["trackId"]),
        "subtitleDelay": CodecFields(["delayMs"]),
        "subtitleStyle": CodecFields([], optional: ["backgroundOpacityPercent", "sizePercent", "textColor"]),
        "audioPreset": CodecFields(["preset"]), "sleepTimer": CodecFields(["minutes"]),
        "keyboardText": CodecFields(["submit", "text"]), "movePlaybackHere": none,
    ]

    private static let envelopeKeys = ["box", "from", "nonce", "sentAt", "seq", "sig", "to", "v"]

    // MARK: Keys and identities

    /// The command key for this account, or nil unless the vault key is exactly 32 bytes.
    static func commandKey(fromVault vaultKey: Data) -> Data? {
        guard vaultKey.count == 32 else { return nil }
        return DeviceCodecSupport.hkdfSHA256(ikm: vaultKey, salt: Data(keySalt.utf8), info: Data(keyInfo.utf8), length: 32)
    }

    /// A device id is the first 16 bytes of a hash of its public key, so an id cannot be claimed by another key.
    static func deviceID(for publicKey: Data) -> String? {
        guard publicKey.count == publicKeyBytes else { return nil }
        let digest = DeviceCodecSupport.sha256(Data(deviceIDDomain.utf8) + publicKey)
        return DeviceCodecSupport.base64URL(digest.prefix(deviceIDBytes))
    }

    static func isDeviceID(_ value: String) -> Bool { DeviceCodecSupport.data(base64URL: value)?.count == deviceIDBytes }

    /// The next sequence after `previous`: never below the clock, so a sender that lost its counter still rises.
    static func nextSequence(after previous: Int64, nowMs: Int64) -> Int64? {
        let maxSafe = DeviceCodecSupport.maxSafeInteger
        guard (0..<maxSafe).contains(previous), (0...maxSafe).contains(nowMs) else { return nil }
        return max(previous + 1, nowMs)
    }

    // MARK: Commands

    private static func isToken(_ value: CanonicalValue?, maximum: Int) -> Bool {
        guard DeviceCodecSupport.isBoundedText(value, minimum: 1, maximum: maximum), let text = value?.string else { return false }
        return DeviceCodecSupport.isPrintableASCII(text) && !text.utf8.contains(0x22) && !text.utf8.contains(0x5C)
    }

    private static func isTextColor(_ value: CanonicalValue?) -> Bool {
        guard let bytes = value?.string?.utf8, bytes.count == 6 else { return false }
        return bytes.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x46).contains($0) }
    }

    private static func shape(of type: String) -> CodecFields? {
        commandFields.first { DeviceCodecSupport.same($0.key, type) }?.value
    }

    private static func isValid(_ command: CanonicalObject) -> Bool {
        guard let type = command["type"]?.string, let shape = shape(of: type) else { return false }
        let present = command.keys.filter { !DeviceCodecSupport.same($0, "type") }
        let allowed = shape.required + shape.optional
        let hasRequired = shape.required.allSatisfy { name in present.contains { DeviceCodecSupport.same($0, name) } }
        let onlyAllowed = present.allSatisfy { name in allowed.contains { DeviceCodecSupport.same($0, name) } }
        guard hasRequired, onlyAllowed else { return false }
        func absentOr(_ key: String, _ rule: (CanonicalValue?) -> Bool) -> Bool { !command.has(key) || rule(command[key]) }
        switch type {
        case "seek":
            return DeviceCodecSupport.inRange(command["positionMs"], 0...maxPositionMs)
        case "seekBy":
            return DeviceCodecSupport.inRange(command["deltaMs"], -maxPositionMs...maxPositionMs) && command["deltaMs"]?.integer != 0
        case "open":
            return isToken(command["mediaId"], maximum: maxIDBytes)
                && absentOr("videoId") { isToken($0, maximum: maxIDBytes) }
                && absentOr("sourceKey") { DeviceCodecSupport.isBoundedText($0, minimum: 1, maximum: maxSourceKeyBytes) }
                && absentOr("positionMs") { DeviceCodecSupport.inRange($0, 0...maxPositionMs) }
        case "audioTrack":
            return isToken(command["trackId"], maximum: maxTrackIDBytes)
        case "subtitleTrack":
            return command["trackId"]?.isNull == true || isToken(command["trackId"], maximum: maxTrackIDBytes)
        case "subtitleDelay":
            return DeviceCodecSupport.inRange(command["delayMs"], -maxSubtitleDelayMs...maxSubtitleDelayMs)
        case "subtitleStyle":
            return !present.isEmpty
                && absentOr("sizePercent") { DeviceCodecSupport.inRange($0, subtitleSizePercent) }
                && absentOr("backgroundOpacityPercent") { DeviceCodecSupport.inRange($0, backgroundOpacityPercent) }
                && absentOr("textColor") { isTextColor($0) }
        case "audioPreset":
            return preset(command["preset"]) != nil
        case "sleepTimer":
            return DeviceCodecSupport.inRange(command["minutes"], 0...maxSleepMinutes)
        case "keyboardText":
            return command["submit"]?.bool != nil
                && DeviceCodecSupport.isBoundedText(command["text"], minimum: 0, maximum: maxKeyboardBytes)
        default:
            return true
        }
    }

    private static func preset(_ value: CanonicalValue?) -> DeviceLinkCommand.AudioPreset? {
        guard let text = value?.string else { return nil }
        return DeviceLinkCommand.AudioPreset.allCases.first { DeviceCodecSupport.same($0.rawValue, text) }
    }

    /// The wire members of a command, before any check.
    static func fields(of command: DeviceLinkCommand) -> CanonicalObject {
        var pairs: [(String, CanonicalValue)] = [("type", .string(command.type))]
        func add(_ key: String, _ value: CanonicalValue?) { if let value { pairs.append((key, value)) } }
        switch command {
        case .play, .pause, .stop, .nextEpisode, .previousEpisode, .skipIntro, .movePlaybackHere:
            break
        case .seek(let positionMs):
            add("positionMs", .integer(positionMs))
        case .seekBy(let deltaMs):
            add("deltaMs", .integer(deltaMs))
        case .open(let mediaId, let videoId, let sourceKey, let positionMs):
            add("mediaId", .string(mediaId))
            add("videoId", videoId.map(CanonicalValue.string))
            add("sourceKey", sourceKey.map(CanonicalValue.string))
            add("positionMs", positionMs.map(CanonicalValue.integer))
        case .audioTrack(let trackId):
            add("trackId", .string(trackId))
        case .subtitleTrack(let trackId):
            add("trackId", trackId.map(CanonicalValue.string) ?? .null)
        case .subtitleDelay(let delayMs):
            add("delayMs", .integer(delayMs))
        case .subtitleStyle(let sizePercent, let textColor, let backgroundOpacityPercent):
            add("sizePercent", sizePercent.map(CanonicalValue.integer))
            add("textColor", textColor.map(CanonicalValue.string))
            add("backgroundOpacityPercent", backgroundOpacityPercent.map(CanonicalValue.integer))
        case .audioPreset(let preset):
            add("preset", .string(preset.rawValue))
        case .sleepTimer(let minutes):
            add("minutes", .integer(minutes))
        case .keyboardText(let text, let submit):
            add("text", .string(text))
            add("submit", .bool(submit))
        }
        return CanonicalObject(pairs)
    }

    private static func command(from fields: CanonicalObject) -> DeviceLinkCommand? {
        guard let type = fields["type"]?.string else { return nil }
        switch type {
        case "play": return .play
        case "pause": return .pause
        case "stop": return .stop
        case "nextEpisode": return .nextEpisode
        case "previousEpisode": return .previousEpisode
        case "skipIntro": return .skipIntro
        case "movePlaybackHere": return .movePlaybackHere
        case "seek": return fields["positionMs"]?.integer.map { .seek(positionMs: $0) }
        case "seekBy": return fields["deltaMs"]?.integer.map { .seekBy(deltaMs: $0) }
        case "open":
            guard let mediaId = fields["mediaId"]?.string else { return nil }
            return .open(mediaId: mediaId, videoId: fields["videoId"]?.string, sourceKey: fields["sourceKey"]?.string,
                         positionMs: fields["positionMs"]?.integer)
        case "audioTrack": return fields["trackId"]?.string.map { .audioTrack(trackId: $0) }
        case "subtitleTrack": return .subtitleTrack(trackId: fields["trackId"]?.string)
        case "subtitleDelay": return fields["delayMs"]?.integer.map { .subtitleDelay(delayMs: $0) }
        case "subtitleStyle":
            return .subtitleStyle(sizePercent: fields["sizePercent"]?.integer, textColor: fields["textColor"]?.string,
                                  backgroundOpacityPercent: fields["backgroundOpacityPercent"]?.integer)
        case "audioPreset": return preset(fields["preset"]).map { .audioPreset(preset: $0) }
        case "sleepTimer": return fields["minutes"]?.integer.map { .sleepTimer(minutes: $0) }
        case "keyboardText":
            guard let text = fields["text"]?.string, let submit = fields["submit"]?.bool else { return nil }
            return .keyboardText(text: text, submit: submit)
        default: return nil
        }
    }

    /// Safe text for a field in a description; private fields never reach here.
    static func display(_ value: CanonicalValue) -> String {
        switch value {
        case .null: return "nil"
        case .bool(let flag): return String(flag)
        case .integer(let number): return String(number)
        case .string(let text): return text
        case .array, .object: return "..."
        }
    }

    /// The canonical bytes of a valid command, or nil.
    static func encode(_ command: DeviceLinkCommand) -> Data? {
        let object = fields(of: command)
        guard isValid(object), let bytes = DeviceCodecSupport.canonicalEncode(.object(object)), bytes.count <= maxCommandBytes else {
            return nil
        }
        return bytes
    }

    /// The command in `bytes` when they are its exact canonical form and every field is in bounds, else nil.
    static func parseCommand(_ bytes: Data) -> DeviceLinkCommand? {
        guard bytes.count <= maxCommandBytes, let fields = DeviceCodecSupport.canonicalParseObject(bytes), isValid(fields) else {
            return nil
        }
        return command(from: fields)
    }

    // MARK: Sealing

    private static func header(from: String, to: String, sequence: Int64, sentAtMs: Int64, nonce: String) -> String {
        [domain, from, to, String(sequence), String(sentAtMs), nonce].joined(separator: "\n")
    }

    /// Seals one command for one device with a fresh random nonce.
    static func seal(_ command: DeviceLinkCommand, key: Data, identity: DeviceLinkIdentity, to: String, sequence: Int64,
                     sentAtMs: Int64) -> Result<String, DeviceLinkReason> {
        sealWith(command, key: key, identity: identity, to: to, sequence: sequence, sentAtMs: sentAtMs,
                 nonce: DeviceCodecSupport.randomBytes(nonceBytes))
    }

    /// Shared vectors only. Reusing a nonce under one key breaks AES-GCM, so the app always calls `seal`.
    static func sealUsingFixedNonce(_ command: DeviceLinkCommand, key: Data, identity: DeviceLinkIdentity, to: String,
                                    sequence: Int64, sentAtMs: Int64, nonce: Data) -> Result<String, DeviceLinkReason> {
        sealWith(command, key: key, identity: identity, to: to, sequence: sequence, sentAtMs: sentAtMs, nonce: nonce)
    }

    private static func sealWith(_ command: DeviceLinkCommand, key: Data, identity: DeviceLinkIdentity, to: String,
                                 sequence: Int64, sentAtMs: Int64, nonce: Data) -> Result<String, DeviceLinkReason> {
        let positive: ClosedRange<Int64> = 1...DeviceCodecSupport.maxSafeInteger
        guard key.count == 32, nonce.count == nonceBytes, isDeviceID(to), isDeviceID(identity.deviceID),
              positive.contains(sequence), positive.contains(sentAtMs) else { return .failure(.malformed) }
        guard let plain = encode(command) else { return .failure(.invalidCommand) }
        let nonceText = DeviceCodecSupport.base64URL(nonce)
        let headerText = header(from: identity.deviceID, to: to, sequence: sequence, sentAtMs: sentAtMs, nonce: nonceText)
        guard let sealed = DeviceCodecSupport.aesGCMSeal(key: key, nonce: nonce, plaintext: plain, aad: Data(headerText.utf8)) else {
            return .failure(.malformed)
        }
        let box = DeviceCodecSupport.base64URL(sealed)
        guard let signature = identity.sign(Data((headerText + "\n" + box).utf8)) else { return .failure(.malformed) }
        let wire = CanonicalObject([
            ("box", .string(box)), ("from", .string(identity.deviceID)), ("nonce", .string(nonceText)),
            ("sentAt", .integer(sentAtMs)), ("seq", .integer(sequence)), ("sig", .string(DeviceCodecSupport.base64URL(signature))),
            ("to", .string(to)), ("v", .integer(version)),
        ])
        guard let bytes = DeviceCodecSupport.canonicalEncode(.object(wire)) else { return .failure(.malformed) }
        return .success(String(decoding: bytes, as: UTF8.self))
    }

    // MARK: Opening

    private static func verified(publicKey: Data, signature: Data, message: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: message)
    }

    /// Opens one wire addressed to `receiverID`. Checks run cheapest first and every refusal is a reason code only:
    /// size, canonical form, version, shape, receiver, sender id binding, signature, decryption, command.
    static func open(_ wire: String, key: Data, receiverID: String,
                     senderPublicKey: (String) -> Data?) -> Result<DeviceLinkOpened, DeviceLinkReason> {
        guard wire.utf8.count <= maxWireBytes else { return .failure(.tooLarge) }
        guard let envelope = DeviceCodecSupport.canonicalParseObject(Data(wire.utf8)),
              let version = envelope["v"]?.integer, version >= 1 else { return .failure(.malformed) }
        guard version == self.version else { return .failure(.unsupportedVersion) }
        let keys = envelope.keys
        guard keys.count == envelopeKeys.count, zip(keys, envelopeKeys).allSatisfy({ DeviceCodecSupport.same($0.0, $0.1) }) else {
            return .failure(.malformed)
        }
        let positive: ClosedRange<Int64> = 1...DeviceCodecSupport.maxSafeInteger
        guard let from = envelope["from"]?.string, let to = envelope["to"]?.string,
              let sequence = envelope["seq"]?.integer, let sentAt = envelope["sentAt"]?.integer,
              let nonceText = envelope["nonce"]?.string, let boxText = envelope["box"]?.string,
              let nonce = DeviceCodecSupport.data(base64URL: nonceText), let box = DeviceCodecSupport.data(base64URL: boxText),
              let signature = envelope["sig"]?.string.flatMap({ DeviceCodecSupport.data(base64URL: $0) }),
              isDeviceID(from), isDeviceID(to), positive.contains(sequence), positive.contains(sentAt),
              nonce.count == nonceBytes, signature.count == signatureBytes,
              (tagBytes + 1...maxCommandBytes + tagBytes).contains(box.count)
        else { return .failure(.malformed) }
        guard DeviceCodecSupport.constantTimeEquals(to, receiverID) else { return .failure(.notForThisDevice) }
        guard let publicKey = senderPublicKey(from), let boundID = deviceID(for: publicKey),
              DeviceCodecSupport.constantTimeEquals(boundID, from) else { return .failure(.unknownSender) }
        let headerText = header(from: from, to: to, sequence: sequence, sentAtMs: sentAt, nonce: nonceText)
        guard verified(publicKey: publicKey, signature: signature, message: Data((headerText + "\n" + boxText).utf8)) else {
            return .failure(.badSignature)
        }
        guard key.count == 32,
              let plain = DeviceCodecSupport.aesGCMOpen(key: key, nonce: nonce, sealed: box, aad: Data(headerText.utf8)) else {
            return .failure(.unreadable)
        }
        guard let command = parseCommand(plain) else { return .failure(.invalidCommand) }
        return .success(DeviceLinkOpened(from: from, to: to, sequence: sequence, sentAtMs: sentAt, nonce: nonceText, command: command))
    }

    /// Opens and admits in one step: a command reaches the player only if both pass.
    static func receive(_ wire: String, key: Data, receiverID: String, replayGuard: inout DeviceLinkReplayGuard, nowMs: Int64,
                        senderPublicKey: (String) -> Data?) -> Result<DeviceLinkOpened, DeviceLinkReason> {
        let opened = open(wire, key: key, receiverID: receiverID, senderPublicKey: senderPublicKey)
        guard case .success(let value) = opened else { return opened }
        if let reason = replayGuard.admit(from: value.from, sequence: value.sequence, nonce: value.nonce, sentAtMs: value.sentAtMs,
                                          nowMs: nowMs) {
            return .failure(reason)
        }
        return opened
    }
}

/// Refuses a command that is outside the freshness window, not above its sender's last sequence, or carries a nonce
/// seen recently. Remembers at most `DeviceLinkWire.senderMemory` senders (least recently heard forgotten first) and
/// `DeviceLinkWire.nonceMemory` nonces; save `highWater` and pass it back after a restart so old commands stay
/// refused. A value type: keep one in the actor or main actor that receives commands.
struct DeviceLinkReplayGuard: Sendable {
    private struct Sender: Sendable {
        let id: String
        let sequence: Int64
    }

    private struct SeenNonce: Sendable {
        let nonce: String
        let sentAtMs: Int64
    }

    private var senders: [Sender] = []
    private var nonces: [SeenNonce] = []

    init(highWater: [String: Int64] = [:]) {
        let usable = highWater.filter { DeviceLinkWire.isDeviceID($0.key) && (0...DeviceCodecSupport.maxSafeInteger).contains($0.value) }
        let oldestFirst = usable.sorted { left, right in
            left.value != right.value ? left.value < right.value : DeviceCodecSupport.bytesPrecede(left.key, right.key)
        }
        senders = oldestFirst.suffix(DeviceLinkWire.senderMemory).map { Sender(id: $0.key, sequence: $0.value) }
    }

    /// The highest accepted sequence per sender, to save between launches.
    var highWater: [String: Int64] {
        Dictionary(senders.map { ($0.id, $0.sequence) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Nil when the command is fresh and records it; otherwise `.stale` or `.replayed`.
    mutating func admit(from: String, sequence: Int64, nonce: String, sentAtMs: Int64, nowMs: Int64) -> DeviceLinkReason? {
        let (earliest, earliestOverflow) = nowMs.subtractingReportingOverflow(DeviceLinkWire.freshnessWindowMs)
        let (latest, latestOverflow) = nowMs.addingReportingOverflow(DeviceLinkWire.freshnessWindowMs)
        if (!earliestOverflow && sentAtMs < earliest) || (!latestOverflow && sentAtMs > latest) { return .stale }
        let index = senders.firstIndex { DeviceCodecSupport.same($0.id, from) }
        if let index, sequence <= senders[index].sequence { return .replayed }
        if nonces.contains(where: { DeviceCodecSupport.same($0.nonce, nonce) }) { return .replayed }
        if let index {
            senders.remove(at: index)
        } else if senders.count >= DeviceLinkWire.senderMemory {
            senders.removeFirst()
        }
        senders.append(Sender(id: from, sequence: sequence))
        if !earliestOverflow { nonces.removeAll { $0.sentAtMs < earliest } }
        if nonces.count >= DeviceLinkWire.nonceMemory { nonces.removeFirst() }
        nonces.append(SeenNonce(nonce: nonce, sentAtMs: sentAtMs))
        return nil
    }
}

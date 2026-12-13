import Foundation

// Executable contract for the device link command codec: the Apple twin of deviceLink.ts and DeviceLinkWire.kt.
// Every case comes from the shared vectors file named by the first argument (device-link-vectors.json, fixed TEST
// keys only), so a command sealed on one device opens the same way on every other. Pure Foundation and CryptoKit:
// no relay, player, saved data or network. Run by scripts/test-device-codecs.sh.

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixture shapes

private enum JSONValue: Decodable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
    }
}

private struct Fields: Decodable { let required: [String]; let optional: [String] }
private struct Identity: Decodable { let seed: String; let publicKey: String; let deviceId: String }
private struct RegistryEntry: Decodable { let deviceId: String; let publicKey: String }
private struct NextSequenceVector: Decodable { let previous: Int64; let nowMs: Int64; let next: Int64? }
private struct CommandVector: Decodable { let id: String; let canonical: String }
private struct SealVector: Decodable {
    let id: String; let command: String; let to: String; let sequence: Int64; let sentAtMs: Int64
    let nonce: String; let header: String; let box: String; let signature: String; let wire: String
}
private struct OpenVector: Decodable {
    let id: String; let wire: String; let receiver: String; let outcome: String
    let from: String?; let sequence: Int64?; let sentAtMs: Int64?; let nonce: String?; let command: String?
}
private struct ReplayStep: Decodable { let wire: String; let nowMs: Int64; let outcome: String }
private struct ReplayScenario: Decodable {
    let id: String; let highWater: [String: Int64]; let steps: [ReplayStep]; let highWaterAfter: [String: Int64]
}
private struct GuardStep: Decodable {
    let from: String; let sequence: Int64; let nonce: String; let sentAtMs: Int64; let nowMs: Int64; let outcome: String
}
private struct GuardFixture: Decodable { let steps: [GuardStep]; let highWaterAfter: [String: Int64] }

private struct VectorsFile: Decodable {
    let schema: String
    let version: Int
    let constants: [String: JSONValue]
    let reasons: [String]
    let commandTypes: [String: Fields]
    let vaultKey: String
    let commandKey: String
    let identities: [String: Identity]
    let registry: [RegistryEntry]
    let nextSequence: [NextSequenceVector]
    let commands: [CommandVector]
    let seal: [SealVector]
    let open: [OpenVector]
    let replay: [ReplayScenario]
    let guardFixture: GuardFixture

    enum CodingKeys: String, CodingKey {
        case schema, version, constants, reasons, commandTypes, vaultKey, commandKey, identities, registry, nextSequence
        case commands, seal, open, replay
        case guardFixture = "guard"
    }
}

private func bytes(_ text: String) -> Data { DeviceCodecSupport.data(base64URL: text) ?? Data() }
private func text(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }

private func outcome<Value>(_ result: Result<Value, DeviceLinkReason>) -> String {
    switch result {
    case .success: return "opened"
    case .failure(let reason): return reason.rawValue
    }
}

private func ourConstants() -> [String: JSONValue] {
    typealias W = DeviceLinkWire
    func number<T: BinaryInteger>(_ value: T) -> JSONValue { .number(Double(value)) }
    return [
        "version": number(W.version), "keySalt": .string(W.keySalt), "keyInfo": .string(W.keyInfo), "domain": .string(W.domain),
        "deviceIdDomain": .string(W.deviceIDDomain), "deviceIdBytes": number(W.deviceIDBytes), "nonceBytes": number(W.nonceBytes),
        "tagBytes": number(W.tagBytes), "signatureBytes": number(W.signatureBytes), "publicKeyBytes": number(W.publicKeyBytes),
        "maxCommandBytes": number(W.maxCommandBytes), "maxWireBytes": number(W.maxWireBytes),
        "freshnessWindowMs": number(W.freshnessWindowMs), "nonceMemory": number(W.nonceMemory), "senderMemory": number(W.senderMemory),
        "maxPositionMs": number(W.maxPositionMs), "maxSubtitleDelayMs": number(W.maxSubtitleDelayMs),
        "maxSleepMinutes": number(W.maxSleepMinutes), "maxIdBytes": number(W.maxIDBytes), "maxSourceKeyBytes": number(W.maxSourceKeyBytes),
        "maxTrackIdBytes": number(W.maxTrackIDBytes), "maxKeyboardBytes": number(W.maxKeyboardBytes),
        "subtitleSizePercent": .array([number(W.subtitleSizePercent.lowerBound), number(W.subtitleSizePercent.upperBound)]),
        "backgroundOpacityPercent": .array([number(W.backgroundOpacityPercent.lowerBound), number(W.backgroundOpacityPercent.upperBound)]),
        "audioPresets": .array(DeviceLinkCommand.AudioPreset.allCases.map { .string($0.rawValue) }),
        "maxSafeInteger": number(DeviceCodecSupport.maxSafeInteger),
    ]
}

/// Every member of a canonical wire except the signature, which CryptoKit randomises on each seal.
private func withoutSignature(_ wire: String) -> String? {
    guard let object = DeviceCodecSupport.canonicalParseObject(Data(wire.utf8)) else { return nil }
    let kept = CanonicalObject(members: object.members.filter { !DeviceCodecSupport.same($0.key, "sig") })
    return text(DeviceCodecSupport.canonicalEncode(.object(kept)))
}

@main enum DeviceLinkWireTests {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count > 1 else {
            print("usage: DeviceLinkWireTests <device-link-vectors.json>")
            exit(2)
        }
        let file = try JSONDecoder().decode(VectorsFile.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        let key = bytes(file.commandKey)
        var registry: [String: Data] = [:]
        for entry in file.registry { registry[entry.deviceId] = bytes(entry.publicKey) }
        let lookup: (String) -> Data? = { registry[$0] }
        func receiverID(_ name: String) -> String { file.identities[name]?.deviceId ?? "" }
        func identity(_ name: String) -> DeviceLinkIdentity? { file.identities[name].flatMap { DeviceLinkIdentity(seed: bytes($0.seed)) } }
        func command(_ id: String) -> DeviceLinkCommand? {
            file.commands.first { $0.id == id }.flatMap { DeviceLinkWire.parseCommand(Data($0.canonical.utf8)) }
        }

        group("the vectors file is the one this twin reads") {
            check("schema", file.schema == "vortx.device-link.vectors")
            check("version", file.version == 1)
        }

        group("constants, reasons and command types match the shared file") {
            check("constants", ourConstants() == file.constants)
            check("reasons", DeviceLinkReason.allCases.map(\.rawValue) == file.reasons)
            check("command type names", Set(DeviceLinkWire.commandFields.keys) == Set(file.commandTypes.keys))
            for (type, fields) in file.commandTypes {
                check("\(type) fields", DeviceLinkWire.commandFields[type] == CodecFields(fields.required, optional: fields.optional))
            }
        }

        group("the command key comes from the account vault key and nothing shorter") {
            check("vault key", DeviceLinkWire.commandKey(fromVault: bytes(file.vaultKey)) == key)
            check("short vault key", DeviceLinkWire.commandKey(fromVault: Data(count: 31)) == nil)
        }

        group("each test identity has the shared public key and a device id bound to it") {
            for (name, expected) in file.identities {
                let id = identity(name)
                check("\(name) public key", id.map { DeviceCodecSupport.base64URL($0.publicKey) } == expected.publicKey)
                check("\(name) device id", id?.deviceID == expected.deviceId)
                check("\(name) id from key", DeviceLinkWire.deviceID(for: bytes(expected.publicKey)) == expected.deviceId)
                var dumped = ""
                if let id { dump(id, to: &dumped) }
                check("\(name) never prints its seed", !dumped.isEmpty && !dumped.contains(expected.seed) && !String(describing: id).contains(expected.seed))
            }
            check("short seed", DeviceLinkIdentity(seed: Data(count: 31)) == nil)
            check("short public key", DeviceLinkWire.deviceID(for: Data(count: 31)) == nil)
        }

        group("the next sequence never repeats, even after a restart that lost the counter") {
            for vector in file.nextSequence {
                check("\(vector.previous) at \(vector.nowMs)", DeviceLinkWire.nextSequence(after: vector.previous, nowMs: vector.nowMs) == vector.next)
            }
        }

        group("every command encodes to the shared canonical bytes and parses back") {
            for vector in file.commands {
                let parsed = DeviceLinkWire.parseCommand(Data(vector.canonical.utf8))
                check(vector.id, parsed.flatMap { text(DeviceLinkWire.encode($0)) } == vector.canonical)
            }
        }

        group("typed commands written by hand give the same bytes") {
            let canonical = Dictionary(uniqueKeysWithValues: file.commands.map { ($0.id, $0.canonical) })
            let cases: [(String, DeviceLinkCommand)] = [
                ("seek", .seek(positionMs: 754_321)),
                ("subtitles off", .subtitleTrack(trackId: nil)),
                ("phone keyboard", .keyboardText(text: "Pâtisserie \"rêve\" \\ ⭐", submit: false)),
                ("open the title only", .open(mediaId: "tt0111161")),
                ("subtitle style", .subtitleStyle(sizePercent: 120, textColor: "FFD60A", backgroundOpacityPercent: 40)),
                ("play", .play),
                ("move playback here", .movePlaybackHere),
            ]
            for (id, command) in cases { check(id, text(DeviceLinkWire.encode(command)) == canonical[id]) }
            check("no zero seek", DeviceLinkWire.encode(.seekBy(deltaMs: 0)) == nil)
            check("an empty style", DeviceLinkWire.encode(.subtitleStyle()) == nil)
            check("lower case colour", DeviceLinkWire.encode(.subtitleStyle(textColor: "ffd60a")) == nil)
        }

        group("commands that carry private text never print it") {
            let typed = DeviceLinkCommand.keyboardText(text: "hunter2", submit: true)
            let source = DeviceLinkCommand.open(mediaId: "tt1", sourceKey: "https://debrid.example/token-abc")
            for (secret, value) in [("hunter2", typed), ("token-abc", source)] {
                var dumped = ""
                dump(value, to: &dumped)
                check("\(secret) description", !String(describing: value).contains(secret))
                check("\(secret) debug description", !String(reflecting: value).contains(secret))
                check("\(secret) dump", !dumped.contains(secret))
            }
        }

        group("sealing with the fixed nonce gives the shared wire apart from the randomised signature") {
            guard let sender = identity("sender") else { return check("sender identity", false) }
            for vector in file.seal {
                guard let command = DeviceLinkWire.parseCommand(Data(vector.command.utf8)) else { check(vector.id, false); continue }
                let sealed = DeviceLinkWire.sealUsingFixedNonce(
                    command, key: key, identity: sender, to: vector.to, sequence: vector.sequence, sentAtMs: vector.sentAtMs,
                    nonce: bytes(vector.nonce))
                guard case .success(let wire) = sealed else { check(vector.id, false); continue }
                check("\(vector.id) every field but the signature", withoutSignature(wire) == withoutSignature(vector.wire))
                let opened = DeviceLinkWire.open(wire, key: key, receiverID: vector.to, senderPublicKey: lookup)
                check("\(vector.id) our signature verifies", (try? opened.get().command) == command)
            }
        }

        group("every open vector reaches the shared outcome") {
            for vector in file.open {
                let opened = DeviceLinkWire.open(vector.wire, key: key, receiverID: receiverID(vector.receiver), senderPublicKey: lookup)
                check("\(vector.id) outcome", outcome(opened) == vector.outcome)
                guard case .success(let value) = opened else { continue }
                check("\(vector.id) from", value.from == vector.from)
                check("\(vector.id) sequence", value.sequence == vector.sequence)
                check("\(vector.id) sent at", value.sentAtMs == vector.sentAtMs)
                check("\(vector.id) nonce", value.nonce == vector.nonce)
                check("\(vector.id) command", text(DeviceLinkWire.encode(value.command)) == vector.command)
            }
        }

        group("a wire over the size limit is tooLarge before anything is parsed") {
            let limit = DeviceLinkWire.maxWireBytes
            let long = "{" + String(repeating: "a", count: limit)
            check("long", outcome(DeviceLinkWire.open(long, key: key, receiverID: receiverID("receiver"), senderPublicKey: lookup)) == "tooLarge")
            let wide = String(repeating: "é", count: limit / 2) + "a"
            check("wide is short in characters", wide.count <= limit)
            check("wide", outcome(DeviceLinkWire.open(wide, key: key, receiverID: receiverID("receiver"), senderPublicKey: lookup)) == "tooLarge")
        }

        group("sealing refuses bad commands and bad headers without sending anything") {
            guard let sender = identity("sender") else { return check("sender identity", false) }
            let to = receiverID("receiver")
            func seal(_ command: DeviceLinkCommand, key: Data? = nil, to target: String? = nil, sequence: Int64 = 1, sentAtMs: Int64 = 1) -> String {
                outcome(DeviceLinkWire.seal(command, key: key ?? bytes(file.commandKey), identity: sender, to: target ?? to,
                                            sequence: sequence, sentAtMs: sentAtMs))
            }
            check("long keyboard text", seal(.keyboardText(text: String(repeating: "a", count: 513), submit: false)) == "invalidCommand")
            check("long source", seal(.open(mediaId: "tt1", sourceKey: String(repeating: "a", count: 4097))) == "invalidCommand")
            check("sequence zero", seal(.play, sequence: 0) == "malformed")
            check("unsafe time", seal(.play, sentAtMs: DeviceCodecSupport.maxSafeInteger + 1) == "malformed")
            check("short receiver", seal(.play, to: String(to.dropFirst())) == "malformed")
            check("short key", seal(.play, key: Data(count: 16)) == "malformed")
        }

        group("a fresh identity round trips and random nonces differ every time") {
            let fresh = DeviceLinkIdentity.generate()
            let to = receiverID("receiver")
            var nonces: Set<String> = []
            for sequence in Int64(1)...8 {
                guard let seek = command("seek"),
                      case .success(let wire) = DeviceLinkWire.seal(seek, key: key, identity: fresh, to: to, sequence: sequence,
                                                                    sentAtMs: 1_765_432_100_000),
                      case .success(let opened) = DeviceLinkWire.open(wire, key: key, receiverID: to, senderPublicKey: { id in
                          id == fresh.deviceID ? fresh.publicKey : nil
                      })
                else { check("round trip \(sequence)", false); continue }
                check("command \(sequence)", opened.command == .seek(positionMs: 754_321))
                nonces.insert(opened.nonce)
            }
            check("eight nonces", nonces.count == 8)
            check("restored from its seed", DeviceLinkIdentity(seed: fresh.exportSeed())?.deviceID == fresh.deviceID)
        }

        group("replayed and stale commands are refused, in order, with the shared high water left behind") {
            for scenario in file.replay {
                var replayGuard = DeviceLinkReplayGuard(highWater: scenario.highWater)
                for (index, step) in scenario.steps.enumerated() {
                    let received = DeviceLinkWire.receive(step.wire, key: key, receiverID: receiverID("receiver"),
                                                          replayGuard: &replayGuard, nowMs: step.nowMs, senderPublicKey: lookup)
                    check("\(scenario.id) step \(index)", outcome(received) == step.outcome)
                }
                check("\(scenario.id) high water", replayGuard.highWater == scenario.highWaterAfter)
            }
        }

        group("the guard forgets the least recently heard sender first but still remembers its nonces") {
            var replayGuard = DeviceLinkReplayGuard()
            for (index, step) in file.guardFixture.steps.enumerated() {
                let reason = replayGuard.admit(from: step.from, sequence: step.sequence, nonce: step.nonce, sentAtMs: step.sentAtMs,
                                               nowMs: step.nowMs)
                check("guard step \(index)", (reason?.rawValue ?? "opened") == step.outcome)
            }
            check("high water", replayGuard.highWater == file.guardFixture.highWaterAfter)
        }

        group("a refused open never records anything in the guard") {
            var replayGuard = DeviceLinkReplayGuard()
            guard let notMine = file.open.first(where: { $0.outcome == "notForThisDevice" }) else { return check("vector", false) }
            let received = DeviceLinkWire.receive(notMine.wire, key: key, receiverID: receiverID("other"), replayGuard: &replayGuard,
                                                  nowMs: 1_765_432_100_000, senderPublicKey: lookup)
            check("refused", outcome(received) == "notForThisDevice")
            check("nothing recorded", replayGuard.highWater.isEmpty)
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}

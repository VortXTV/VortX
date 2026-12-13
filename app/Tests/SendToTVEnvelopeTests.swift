import Foundation

// Executable contract for the send-to-TV envelope: the Apple twin of sendToTv.ts and SendToTvEnvelope.kt. Every
// case comes from the shared vectors file named by the first argument (send-to-tv-vectors.json, fixed TEST keys
// only), so details sent from a phone open the same way on every TV. Pure Foundation and CryptoKit: no relay,
// saved data or network. Run by scripts/test-device-codecs.sh.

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
private struct KeyFixture: Decodable { let privateKey: String; let publicKey: String }
private struct MatchCodeVector: Decodable { let tv: String; let sender: String; let matchCode: String }
private struct PayloadVector: Decodable { let id: String; let canonical: String }
private struct SealVector: Decodable { let id: String; let payload: String; let nonce: String; let envelope: String; let matchCode: String }
private struct OpenVector: Decodable {
    let id: String; let envelope: String; let tv: String; let outcome: String; let matchCode: String?; let payload: String?
}

private struct VectorsFile: Decodable {
    let schema: String
    let version: Int
    let constants: [String: JSONValue]
    let reasons: [String]
    let itemTypes: [String: Fields]
    let keys: [String: KeyFixture]
    let matchCodes: [MatchCodeVector]
    let payloads: [PayloadVector]
    let seal: [SealVector]
    let open: [OpenVector]
}

private func bytes(_ text: String) -> Data { DeviceCodecSupport.data(base64URL: text) ?? Data() }
private func text(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }

private func outcome<Value>(_ result: Result<Value, SendToTVReason>) -> String {
    switch result {
    case .success: return "opened"
    case .failure(let reason): return reason.rawValue
    }
}

private func encoded(_ payload: SendToTVPayload?) -> String? {
    payload.flatMap { try? SendToTVEnvelope.encode($0).get() }.flatMap(text)
}

private func ourConstants() -> [String: JSONValue] {
    typealias E = SendToTVEnvelope
    func number<T: BinaryInteger>(_ value: T) -> JSONValue { .number(Double(value)) }
    return [
        "version": number(E.version), "salt": .string(E.salt), "info": .string(E.info), "matchInfo": .string(E.matchInfo),
        "aad": .string(E.aad), "matchDigits": number(E.matchDigits), "publicKeyBytes": number(E.publicKeyBytes),
        "nonceBytes": number(E.nonceBytes), "tagBytes": number(E.tagBytes), "maxPayloadBytes": number(E.maxPayloadBytes),
        "maxEnvelopeBytes": number(E.maxEnvelopeBytes), "maxSubtitleBytes": number(E.maxSubtitleBytes), "maxItems": number(E.maxItems),
        "maxUsenetProviders": number(E.maxUsenetProviders), "maxIndexers": number(E.maxIndexers), "maxAddons": number(E.maxAddons),
        "maxSubtitleFiles": number(E.maxSubtitleFiles), "maxNameBytes": number(E.maxNameBytes), "maxHostBytes": number(E.maxHostBytes),
        "maxCredentialBytes": number(E.maxCredentialBytes), "maxUrlBytes": number(E.maxURLBytes), "maxApiKeyBytes": number(E.maxAPIKeyBytes),
        "maxFileNameBytes": number(E.maxFileNameBytes), "maxConnections": number(E.maxConnections),
        "apiKeyServices": .array(E.apiKeyServices.map { .string($0) }),
    ]
}

@main enum SendToTVEnvelopeTests {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count > 1 else {
            print("usage: SendToTVEnvelopeTests <send-to-tv-vectors.json>")
            exit(2)
        }
        let file = try JSONDecoder().decode(VectorsFile.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        func pair(_ name: String) -> SendToTVKeyPair? { file.keys[name].flatMap { SendToTVKeyPair(privateKey: bytes($0.privateKey)) } }
        func publicKey(_ name: String) -> String { file.keys[name]?.publicKey ?? "" }
        func payload(_ canonical: String) -> SendToTVPayload? { try? SendToTVEnvelope.parsePayload(Data(canonical.utf8)).get() }
        func canonicalPayload(_ id: String) -> String { file.payloads.first { $0.id == id }?.canonical ?? "" }

        group("the vectors file is the one this twin reads") {
            check("schema", file.schema == "vortx.send-to-tv.vectors")
            check("version", file.version == 1)
        }

        group("constants, reasons and item types match the shared file") {
            check("constants", ourConstants() == file.constants)
            check("reasons", SendToTVReason.allCases.map(\.rawValue) == file.reasons)
            check("item type names", Set(SendToTVEnvelope.itemFields.keys) == Set(file.itemTypes.keys))
            for (type, fields) in file.itemTypes {
                check("\(type) fields", SendToTVEnvelope.itemFields[type] == CodecFields(fields.required, optional: fields.optional))
            }
        }

        group("each test key pair has the shared public key and never prints its private key") {
            for (name, expected) in file.keys {
                let keyPair = pair(name)
                check("\(name) public key", keyPair?.publicKey == expected.publicKey)
                var dumped = ""
                if let keyPair { dump(keyPair, to: &dumped) }
                check("\(name) private key hidden", !dumped.isEmpty && !dumped.contains(expected.privateKey)
                      && !String(describing: keyPair).contains(expected.privateKey))
            }
            check("short private key", SendToTVKeyPair(privateKey: Data(count: 31)) == nil)
        }

        group("the TV and the phone derive the same short matching code") {
            for vector in file.matchCodes {
                guard let tv = pair(vector.tv), let sender = pair(vector.sender) else { check("pairs", false); continue }
                check("\(vector.tv) on the TV", (try? SendToTVEnvelope.matchCodeOnTV(tv, senderPublicKey: publicKey(vector.sender)).get()) == vector.matchCode)
                check("\(vector.tv) on the phone", (try? SendToTVEnvelope.matchCodeOnSender(sender, tvPublicKey: publicKey(vector.tv)).get()) == vector.matchCode)
            }
            check("same code", SendToTVEnvelope.matchCodesEqual("969691", "969691"))
            check("one digit off", !SendToTVEnvelope.matchCodesEqual("969691", "969692"))
            check("one digit short", !SendToTVEnvelope.matchCodesEqual("969691", "96969"))
        }

        group("every payload encodes to the shared canonical bytes and parses back") {
            for vector in file.payloads { check(vector.id, encoded(payload(vector.canonical)) == vector.canonical) }
        }

        group("a payload written by hand gives the same bytes and hides its secrets") {
            let addon = SendToTVPayload(items: [.addon(url: "http://192.168.1.20:7000/manifest.json")])
            check("one add-on", encoded(addon) == canonicalPayload("one add-on"))
            if case .subtitleFile(_, let data, let language)? = payload(canonicalPayload("one subtitle file"))?.items.first {
                check("subtitle text", String(decoding: data, as: UTF8.self).contains("Hello there."))
                check("no language", language == nil)
            } else {
                check("one subtitle file", false)
            }
            guard let everything = payload(canonicalPayload("everything at once")) else { return check("everything", false) }
            for item in everything.items {
                var dumped = ""
                dump(item, to: &dumped)
                let printed = [String(describing: item), String(reflecting: item), dumped]
                // A one letter password such as "x" turns up inside any text, so short secrets rely on the marker alone.
                func hidden(_ secret: String) -> Bool {
                    printed.allSatisfy { $0.contains("redacted") && (secret.count < 4 || !$0.contains(secret)) }
                }
                switch item {
                case .usenetProvider(_, _, _, _, let username, let password, _): check("usenet", hidden(username) && hidden(password))
                case .indexer(_, _, let apiKey): check("indexer", hidden(apiKey))
                case .apiKey(_, let key): check("api key", hidden(key))
                case .addon(let url): check("add-on", hidden(url))
                case .subtitleFile: check("subtitle", printed.allSatisfy { !$0.contains("Hello there.") })
                }
            }
        }

        group("sealing with the fixed keys gives the shared envelope and code") {
            let senderPrivate = bytes(file.keys["sender"]?.privateKey ?? "")
            for vector in file.seal {
                guard let value = payload(vector.payload) else { check(vector.id, false); continue }
                let sealed = SendToTVEnvelope.sealUsingFixedKeys(value, toTVPublicKey: publicKey("tv"), senderPrivateKey: senderPrivate,
                                                                  nonce: bytes(vector.nonce))
                check("\(vector.id) envelope", (try? sealed.get().envelope) == vector.envelope)
                check("\(vector.id) code", (try? sealed.get().matchCode) == vector.matchCode)
            }
        }

        group("every open vector reaches the shared outcome") {
            for vector in file.open {
                guard let tv = pair(vector.tv) else { check(vector.id, false); continue }
                let opened = SendToTVEnvelope.open(vector.envelope, with: tv)
                check("\(vector.id) outcome", outcome(opened) == vector.outcome)
                guard case .success(let value) = opened else { continue }
                check("\(vector.id) code", value.matchCode == vector.matchCode)
                check("\(vector.id) sender", value.senderPublicKey == publicKey("sender"))
                check("\(vector.id) payload", encoded(value.payload) == vector.payload)
            }
        }

        group("an envelope over the size limit is tooLarge before anything is parsed") {
            guard let tv = pair("tv") else { return check("tv", false) }
            let long = String(repeating: "a", count: SendToTVEnvelope.maxEnvelopeBytes + 1)
            check("long", outcome(SendToTVEnvelope.open(long, with: tv)) == "tooLarge")
        }

        group("a subtitle file at the limit travels, one byte more is refused before sealing") {
            guard let tv = pair("tv") else { return check("tv", false) }
            let limit = SendToTVEnvelope.maxSubtitleBytes
            func file(_ size: Int) -> SendToTVPayload {
                SendToTVPayload(items: [.subtitleFile(fileName: "Big.ass", data: Data(repeating: 65, count: size))])
            }
            guard case .success(let sealed) = SendToTVEnvelope.seal(file(limit), toTVPublicKey: tv.publicKey),
                  case .success(let opened) = SendToTVEnvelope.open(sealed.envelope, with: tv),
                  case .subtitleFile(_, let data, _)? = opened.payload.items.first
            else { return check("round trip", false) }
            check("size kept", data.count == limit)
            check("codes agree", opened.matchCode == sealed.matchCode)
            check("one byte more", outcome(SendToTVEnvelope.seal(file(limit + 1), toTVPublicKey: tv.publicKey)) == "invalidPayload")
        }

        group("sealing refuses bad payloads and bad TV keys") {
            let tvKey = publicKey("tv")
            let addon = SendToTVItem.addon(url: "https://a.example/x")
            func refused(_ items: [SendToTVItem], _ key: String? = nil) -> String {
                outcome(SendToTVEnvelope.seal(SendToTVPayload(items: items), toTVPublicKey: key ?? tvKey))
            }
            check("no items", refused([]) == "invalidPayload")
            check("ftp", refused([.addon(url: "ftp://addon.example/manifest.json")]) == "invalidPayload")
            check("space in key", refused([.apiKey(service: "tmdb", key: "a b")]) == "invalidPayload")
            check("zero key", refused([addon], DeviceCodecSupport.base64URL(Data(count: 32))) == "badKey")
            check("short key", refused([addon], "short") == "malformed")
            check("two different services", refused([.apiKey(service: "tmdb", key: "k"), .apiKey(service: "torBox", key: "k")]) == "opened")
            let bom = String(decoding: [0xEF, 0xBB, 0xBF] as [UInt8], as: UTF8.self)
            check("byte order mark name", refused([.usenetProvider(name: bom, host: "news.example.net", port: 563, useSSL: true,
                                                                   username: "u", password: "p", maxConnections: 4)]) == "invalidPayload")
        }

        group("fresh keys on both sides round trip and agree on the code") {
            let session = SendToTVKeyPair.generate()
            guard let everything = payload(canonicalPayload("everything at once")),
                  case .success(let sealed) = SendToTVEnvelope.seal(everything, toTVPublicKey: session.publicKey),
                  case .success(let opened) = SendToTVEnvelope.open(sealed.envelope, with: session)
            else { return check("round trip", false) }
            check("six digits", sealed.matchCode.count == 6 && sealed.matchCode.allSatisfy(\.isNumber))
            check("codes agree", opened.matchCode == sealed.matchCode)
            check("payload kept", encoded(opened.payload) == encoded(everything))
            check("another TV cannot read it", outcome(SendToTVEnvelope.open(sealed.envelope, with: SendToTVKeyPair.generate())) == "unreadable")
        }

        print("\(checks - failures)/\(checks) checks passed")
        if failures > 0 { exit(1) }
    }
}

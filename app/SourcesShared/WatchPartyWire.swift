import CryptoKit
import Foundation
import Security

/// E2E codec for the opaque relay frame. `roomKey` must be a dedicated random
/// 256-bit party key, never the account backup key. Key distribution/rotation is
/// intentionally supplied by a separate reviewed adapter.
enum WatchPartyWire {
    struct Control: Codable, Equatable {
        let action: String
        let mediaId: String
        let positionMs: Int64
        let selection: Selection?

        init(action: String, mediaId: String, positionMs: Int64, selection: Selection? = nil) {
            self.action = action
            self.mediaId = mediaId
            self.positionMs = positionMs
            self.selection = selection
        }

        static let browse = Self(action: "browse", mediaId: "vortx_lobby_v1", positionMs: 0)
        var isPlayback: Bool { ["play", "pause", "seek"].contains(action) }
    }

    /// Display hints inside the authenticated envelope. A card is never a URL, source or playback permit.
    struct Selection: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let title: String
        let overview: String
        let poster: String
        let season: Int
        let episode: Int
        var match: String? = nil

        private static func safeText(_ value: String, limit: Int) -> Bool {
            guard value.utf8.count <= limit else { return false }
            let normalized = value.precomposedStringWithCompatibilityMapping
            guard normalized.unicodeScalars.allSatisfy({ scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: return false
                default: return !"/\\@=<>[]*\u{0060}\u{fffd}".unicodeScalars.contains(scalar)
                }
            }) else { return false }
            let unsafe = #"(?i)(?:[a-z0-9_-]{24,}|[a-z0-9_-]+\.[a-z]{2,}\b|www\.|://|\beyj[a-z0-9_-]*\.[a-z0-9_-]+\.[a-z0-9_-]+|(?:https?|ftp|file|data|javascript|magnet|mailto|(?:(?:access|refresh|auth|id)[_ -]?)?token|pass(?:word|wd)?|bearer|authorization|(?:api|auth|session)[_ -]?key|(?:client[_ -]?)?secret|signature|cookie|credential|session[_ -]?id)\s*[:=]|\bbearer\s+\S|(?:^|\s)#{1,6}\s|__|~~)"#
            return normalized.range(of: unsafe, options: .regularExpression) == nil
        }

        /// Collapse control characters and stop on a whole character before applying the exact inbound limits.
        static func literal(_ input: String, limit: Int) -> String? {
            var text = ""
            var pendingSpace = false
            for character in input.prefix(limit + 1) {
                if character.unicodeScalars.allSatisfy({ $0.properties.isWhitespace || $0.properties.generalCategory == .control }) {
                    pendingSpace = !text.isEmpty
                    continue
                }
                if text.utf8.count + (pendingSpace ? 1 : 0) + character.utf8.count > limit { break }
                if pendingSpace { text.append(" "); pendingSpace = false }
                text.append(character)
            }
            return safeText(text, limit: limit) ? text : nil
        }

        /// One slash inside a public title (e.g. Fate/stay night) can be ordinary
        /// punctuation. Never repair paths, URLs, account strings or encoded markup.
        static func publicTitle(_ input: String) -> String? {
            guard input.contains("/") else { return literal(input, limit: 240) }
            guard input.utf8.count <= 2_048, !input.contains("?"), !input.contains("%"),
                  !input.contains("#"), !input.contains(".") else { return nil }
            let parts = input.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].last?.isLetter == true,
                  parts[1].first?.isLetter == true else { return nil }
            let text = parts.joined(separator: " ")
            guard safeText(text, limit: 2_048) else { return nil }
            return literal(text, limit: 240)
        }

        static func posterPath(_ value: String) -> Bool {
            value.utf8.count <= 102 && value.range(of: #"\A/[a-zA-Z0-9_-]{1,96}\.(jpg|png|webp)\z"#,
                                                   options: .regularExpression) != nil
        }

        var valid: Bool {
            guard type == "movie" || type == "series", (0...99_999).contains(season), (0...99_999).contains(episode),
                  id.utf8.count <= 128, id.isEmpty || id.range(of: #"\A[A-Za-z0-9:_-]+\z"#, options: .regularExpression) != nil,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Self.safeText(title, limit: 240), Self.safeText(overview, limit: 1_400),
                  poster.isEmpty || Self.posterPath(poster),
                  match.map(WatchPartySourceMatch.valid) ?? true else { return false }
            return true
        }
    }

    static func playbackToken(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 512 else { return nil }
        let input = Data("vortx/watch-party/title/v1\n".utf8) + Data(value.utf8)
        let digest = Data(SHA256.hash(data: input))
        let token = digest.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return WatchPartyWire.canonicalTitleToken(token)
    }

    static func makeRoomKey() -> Data? {
        var bytes = Data(repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : nil
    }

    static func associatedData(roomGeneration: String, leaderTerm: Int64, serverSequence: Int64) -> Data? {
        guard token(roomGeneration), leaderTerm > 0, serverSequence > 0 else { return nil }
        return Data("vortx/watch-party/v1\n\(roomGeneration)\n\(leaderTerm)\n\(serverSequence)".utf8)
    }

    static func seal(_ control: Control, roomKey: Data, roomGeneration: String,
                     leaderTerm: Int64, serverSequence: Int64) -> String? {
        guard roomKey.count == 32, valid(control),
              let aad = associatedData(roomGeneration: roomGeneration, leaderTerm: leaderTerm, serverSequence: serverSequence),
              let plaintext = try? JSONEncoder.sorted.encode(control),
              let box = try? AES.GCM.seal(plaintext, using: SymmetricKey(data: roomKey), authenticating: aad) else { return nil }
        return box.combined?.base64EncodedString()
    }

    static func open(_ ciphertext: String, roomKey: Data, roomGeneration: String,
                     leaderTerm: Int64, serverSequence: Int64) -> Control? {
        guard roomKey.count == 32, let bytes = Data(base64Encoded: ciphertext),
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let aad = associatedData(roomGeneration: roomGeneration, leaderTerm: leaderTerm, serverSequence: serverSequence),
              let clear = try? AES.GCM.open(box, using: SymmetricKey(data: roomKey), authenticating: aad),
              let object = try? JSONSerialization.jsonObject(with: clear) as? [String: Any],
              validShape(object),
              let decoded = try? JSONDecoder().decode(Control.self, from: clear), valid(decoded) else { return nil }
        return decoded
    }

    /// Exact URL-safe media token for the transport. Callers must fail when their
    /// current title has no canonical token; this codec never truncates or maps it.
    static func canonicalTitleToken(_ value: String) -> String? {
        canonicalMediaId(value) ? value : nil
    }

    private static func token(_ value: String) -> Bool {
        canonicalAsciiToken(value, maximumLength: 128)
    }

    private static func validShape(_ object: [String: Any]) -> Bool {
        func integer(_ value: Any?) -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
            return ["q", "i", "s", "l", "Q", "I"].contains(String(cString: number.objCType))
        }
        let keys: Set<String> = ["action", "mediaId", "positionMs"]
        guard integer(object["positionMs"]) else { return false }
        if Set(object.keys) == keys { return true }
        guard Set(object.keys) == keys.union(["selection"]),
              let card = object["selection"] as? [String: Any],
              integer(card["season"]), integer(card["episode"]) else { return false }
        let required: Set<String> = ["type", "id", "title", "overview", "poster", "season", "episode"]
        return Set(card.keys) == required ||
            (Set(card.keys) == required.union(["match"]) && card["match"] is String)
    }

    static func valid(_ control: Control) -> Bool {
        if control.action == "browse" { return control == .browse }
        guard control.mediaId != Control.browse.mediaId, canonicalMediaId(control.mediaId),
              (0...86_400_000).contains(control.positionMs) else { return false }
        if let selection = control.selection {
            guard selection.valid, WatchPartySourceMatch.valid(control.mediaId) else { return false }
            // A selected episode must describe the same video whose controls it accompanies.
            guard !selection.id.isEmpty else { return false }
            let video: String
            if selection.type == "series" {
                guard selection.episode > 0 else { return false }
                video = "\(selection.id):\(selection.season):\(selection.episode)"
            } else {
                guard selection.season == 0, selection.episode == 0 else { return false }
                video = selection.id
            }
            guard playbackToken(video) == control.mediaId else { return false }
            if control.action == "select" { return control.positionMs == 0 && selection.match == nil }
        }
        return control.isPlayback
    }

    /// Integration must pass a canonical title token verbatim; this codec never truncates or normalizes IDs.
    private static func canonicalMediaId(_ value: String) -> Bool {
        canonicalAsciiToken(value, maximumLength: 256)
    }

    private static func canonicalAsciiToken(_ value: String, maximumLength: Int) -> Bool {
        guard !value.isEmpty, value.count <= maximumLength else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (65...90).contains(scalar.value) || (97...122).contains(scalar.value) ||
                (48...57).contains(scalar.value) || scalar.value == 95 || scalar.value == 45
        }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}


/// A comparison hint for eligible public sources only. It grants no playback permission.
enum WatchPartySourceMatch {
    static func valid(_ value: String) -> Bool {
        // SHA-256 without base64url padding has two zero bits in its final character.
        value.utf8.count == 43 &&
            value.range(of: #"[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]"#, options: .regularExpression) != nil
    }

    static func token(titleToken: String, videoHash: String?, videoSize: Int64?,
                      infoHash: String?, fileIdx: Int?, filename: String?) -> String? {
        guard valid(titleToken), hex(videoHash, length: 16), hex(infoHash, length: 40) else { return nil }
        if let videoSize, videoSize <= 0 { return nil }
        if let fileIdx, infoHash == nil || Int32(exactly: fileIdx) == nil || fileIdx < 0 { return nil }

        let identity: String
        if let videoHash, let videoSize {
            identity = "video\n\(videoHash.lowercased())\n\(videoSize)"
        } else if let infoHash, let fileIdx {
            identity = "torrent\n\(infoHash.lowercased())\n\(fileIdx)"
        } else if infoHash == nil, let filename, let videoSize, releaseName(filename) {
            identity = "file\n\(filename)\n\(videoSize)"
        } else { return nil }
        let input = "vortx/watch-party/source/v1\n\(titleToken)\n\(identity)"
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func hex(_ value: String?, length: Int) -> Bool {
        guard let value else { return true }
        return value.utf8.count == length && value.utf8.contains(where: { $0 != 48 }) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    // Require a title before a release marker. Preserve the original name byte for byte in the digest.
    private static func releaseName(_ name: String) -> Bool {
        guard name.utf8.count <= 255, name.utf8.allSatisfy({ $0 < 128 }), !name.contains("..") else { return false }
        let lower = name.lowercased()
        guard lower.range(of: #"\A[a-z0-9\[(][a-z0-9 ._'()\[\]-]*\.(mkv|mp4|m4v|avi|webm|mov|ts|m2ts|mpg|mpeg)\z"#,
                          options: .regularExpression) != nil else { return false }
        let words = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.contains(where: { ["http", "https", "www", "com", "net", "org", "sample", "trailer"].contains($0) }) else { return false }
        let generic = ["video", "movie", "film", "file", "stream", "episode", "season", "series", "title", "download", "part", "disc", "cd", "untitled"]
        var titled = false
        for word in words {
            if word.range(of: #"\A((19|20)[0-9]{2}|s[0-9]{1,4}e[0-9]{1,5}|(480|576|720|1080|1440|2160|4320)p|[48]k|bluray|webrip|webdl|remux|hdtv|dvdrip)\z"#,
                          options: .regularExpression) != nil { return titled }
            if !generic.contains(word), word.range(of: "[a-z]{2}", options: .regularExpression) != nil { titled = true }
        }
        return false
    }
}

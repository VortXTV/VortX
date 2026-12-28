import CoreText
import Foundation

/// Presentation only. Keep the original field for identity, matching, storage and actions.
/// Pass the result to plain Text, never to a markup parser or a URL initializer.
extension String {
    var addonDisplayText: String { AddonDisplayText.render(self) }
    var addonDisplayParagraph: String { AddonDisplayText.render(self, multiline: true) }

    // Keep admission and rendering separate. Never feed decoded text back through the formatter.
    func passesDisplayCheck(_ permits: (String) -> Bool) -> Bool {
        guard permits(self) else { return false }
        let visible = addonDisplayText.withoutDisplayIsolates
        return visible.utf8.elementsEqual(utf8) || permits(visible)
    }

    /// Provider identities, local server labels and public listings must never contain endpoints or credentials.
    var isPublicProviderCaption: Bool {
        utf8.count <= 1024 && passesDisplayCheck { text in
            let normalized = text.precomposedStringWithCompatibilityMapping
            return !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                normalized.rangeOfCharacter(from: .controlCharacters) == nil &&
                AddonDisplayText.privateCaption.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) == nil
        }
    }

    // Run existing speech and privacy rules on text without presentation-only boundaries.
    var withoutDisplayIsolates: String {
        guard utf8.contains(0xE2) else { return self }
        return String(unicodeScalars.filter { $0 != "\u{2066}" && $0 != "\u{2068}" && $0 != "\u{2069}" })
    }
}

enum AddonDisplayText {
    fileprivate static let privateCaption = try! NSRegularExpression(
        pattern: #"(?i)://|www\.|@|[?&]\w+=|[\p{L}0-9-]+[.。．｡][a-z]{2,}\b|\b(?:bearer|cookie|password|session|authorization|api[_ -]?key|access[_ -]?token|token)(?:\s*[:=]|\s+)\S*|\bsecret\s*[:=]|[a-z0-9_-]{32,}"#)

    private static let limit = 8_192

    static func render(_ raw: String, multiline: Bool = false,
                       supportsFlag: (String) -> Bool = hasFlagGlyph,
                       regionName: (String) -> String? = { Locale.current.localizedString(forRegionCode: $0) }) -> String {
        // The common scrolling path needs no parser, regular expression, font probe or retained cache.
        if raw.utf8.count <= limit && raw.utf8.allSatisfy({ $0 >= 32 && $0 < 127 && $0 != 38 && $0 != 60 }) { return raw }
        let prefix = raw.unicodeScalars.prefix(limit)
        var text = String(prefix)
        if prefix.endIndex != raw.endIndex { text.append("…") }
        // Split breaks first so a spaced "/&gt;" cannot look like the start of a path.
        if text.utf8.contains(60) || text.utf8.contains(38) {
            text = lineBreak.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                      withTemplate: "\n")
        }

        if text.utf8.contains(38) { text = decodeWords(text) }

        var result = ""
        var flags = [UInt32: String]()
        var previousCR = false
        var rtl = false
        var scalars = text.unicodeScalars.makeIterator()
        var next = scalars.next()
        while let scalar = next {
            next = scalars.next()
            defer { previousCR = scalar == "\r" }
            switch scalar.value {
            case 10 where previousCR: continue
            case 10, 13, 0x85, 0x2028, 0x2029: result.append(multiline ? "\n" : " ")
            case 9, 0xA0: result.append(" ")
            case 0...31, 127...159, 0x200B, 0xFEFF: continue
            case 0x1F1E6...0x1F1FF:
                guard let second = next, (0x1F1E6...0x1F1FF).contains(second.value) else {
                    result.unicodeScalars.append(scalar)
                    continue
                }
                next = scalars.next()
                let key = (scalar.value - 0x1F1E6) * 26 + second.value - 0x1F1E6
                if flags[key] == nil {
                    let pair = String(scalar) + String(second)
                    let region = String(UnicodeScalar(65 + key / 26)!) + String(UnicodeScalar(65 + key % 26)!)
                    flags[key] = supportsFlag(pair) ? pair : "[\(regionName(region) ?? region)]"
                }
                if let value = flags[key] { result += value }
            default:
                guard !scalar.properties.isBidiControl, !scalar.properties.isNoncharacterCodePoint else { continue }
                if !rtl { rtl = rightToLeft(scalar) }
                result.unicodeScalars.append(scalar)
            }
        }
        guard rtl || !flags.isEmpty else { return result }
        return isolate(result)
    }

    /// The explicitly opened reader promises all of the text. Decode bounded blocks before
    /// splitting into focus stops, keeping a trailing entity, break tag or CRLF together.
    static func fullSynopsis(_ raw: String) -> String {
        var rest = raw.unicodeScalars[...]
        var output = ""
        while !rest.isEmpty {
            let block = rest.prefix(limit)
            let boundary = block.endIndex == rest.endIndex ? rest.endIndex :
                block.suffix(96).firstIndex { $0 == " " || $0 == "&" || $0 == "<" || $0 == "\r" } ?? block.endIndex
            output += String(rest[..<boundary]).addonDisplayParagraph.withoutDisplayIsolates
            rest = rest[boundary...]
        }
        return output
    }

    /// Shape the actual sequence. Two individually available regional indicators don't prove flag support.
    private static func hasFlagGlyph(_ pair: String) -> Bool {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: pair))
        return CTLineGetGlyphCount(line) == 1
    }

    private static func rightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EEFF:
            return true
        default: return false
        }
    }

    private static let lineBreak = try! NSRegularExpression(
        pattern: #"(?i)(?:<|&(?:amp;)?(?:lt|#60|#x3c);)br[ \t]*/?(?:>|&(?:amp;)?(?:gt|#62|#x3e);)"#)

    // Isolate each line from adjacent counters and punctuation. Keep technical labels such as
    // S02E03, 5.1 and 2160p together inside right-to-left text, including Arabic-Indic digits.
    private static let tokens = try! NSRegularExpression(pattern: #"[\p{Latin}\p{Nd}][\p{Latin}\p{Nd}\p{M}]*(?:[./:+-][\p{Latin}\p{Nd}][\p{Latin}\p{Nd}\p{M}]*)*"#)
    static func isolate(_ value: String) -> String {
        if !value.utf8.contains(10) { return isolateLine(value) }
        return value.components(separatedBy: "\n").map(isolateLine).joined(separator: "\n")
    }

    private static func isolateLine(_ line: String) -> String {
        guard line.unicodeScalars.contains(where: rightToLeft) else { return line }
        let body = tokens.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line),
                                                   withTemplate: "\u{2066}$0\u{2069}")
        return "\u{2068}" + body + "\u{2069}"
    }

    /// Some source descriptions include links amongst their prose. Preserve those tokens exactly.
    private static func decodeWords(_ value: String) -> String {
        var result = ""
        let scalars = value.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex {
            if scalars[start].properties.isWhitespace {
                result.unicodeScalars.append(scalars[start])
                start = scalars.index(after: start)
                continue
            }
            let end = scalars[start...].firstIndex(where: { $0.properties.isWhitespace }) ?? scalars.endIndex
            let word = String(scalars[start..<end])
            if word.utf8.contains(38), !isMachineValue(word) {
                let once = decode(word)
                let twice = once.utf8.contains(38) ? decode(once) : once
                result += isMachineValue(twice) ? word : twice
            } else {
                result += word
            }
            start = end
        }
        return result
    }

    private static func isMachineValue(_ word: String) -> Bool {
        if word.contains("://") || word.hasPrefix("/") { return true }
        let lower = word.lowercased()
        if ["magnet:", "file:", "mailto:", "data:"].contains(where: lower.hasPrefix) { return true }
        guard let dot = lower.lastIndex(of: ".") else { return false }
        switch lower[dot...] {
        case ".mkv", ".mp4", ".m4v", ".mov", ".avi", ".webm", ".ts", ".srt", ".vtt", ".ass", ".ssa", ".torrent":
            return true
        default: return false
        }
    }

    private static func decode(_ value: String) -> String {
        let bytes = Array(value.utf8)
        var result = [UInt8]()
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 38, let end = bytes[(index + 1)..<min(bytes.count, index + 34)].firstIndex(of: 59),
               let replacement = entity(String(decoding: bytes[(index + 1)..<end], as: UTF8.self)) {
                result += replacement.utf8
                index = end + 1
            } else {
                result.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func entity(_ name: String) -> String? {
        guard name.hasPrefix("#") else { return named[name] }
        let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
        let digits = name.dropFirst(hex ? 2 : 1)
        guard digits.first != "+", digits.first != "-",
              let code = UInt32(digits, radix: hex ? 16 : 10), let scalar = UnicodeScalar(code) else { return nil }
        return String(scalar)
    }

    private static let named: [String: String] = {
        var values = [
            "amp": "&", "AMP": "&", "quot": "\"", "QUOT": "\"", "apos": "'", "lt": "<", "LT": "<",
            "gt": ">", "GT": ">", "nbsp": " ", "NonBreakingSpace": " ", "NewLine": "\n", "Tab": "\t",
            "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•", "trade": "™", "euro": "€",
            "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
            "lsaquo": "‹", "rsaquo": "›", "prime": "′", "Prime": "″", "minus": "−",
            "lrm": "", "rlm": "", "zwnj": "\u{200C}", "zwj": "\u{200D}",
            "ensp": " ", "emsp": " ", "thinsp": "\u{2009}", "times": "×", "frac12": "½",
            "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ",
            "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "hearts": "♥", "star": "☆",
            "COPY": "©", "REG": "®", "colon": ":", "sol": "/", "equals": "=", "commat": "@"
        ]
        let latin = """
        iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """
        for (offset, name) in latin.split(whereSeparator: \.isWhitespace).enumerated() {
            values[String(name)] = String(UnicodeScalar(0xA1 + offset)!)
        }
        return values
    }()
}

/// Only for plain labels and generated WebVTT. The original styled script stays with its renderer.
enum PlainCaptionText {
    nonisolated static func display(_ raw: String) -> String {
        guard raw.utf8.contains(0x5c) else { return raw }
        let scalars = raw.unicodeScalars
        var result = String.UnicodeScalarView()
        var drawing = false
        var cursor = scalars.startIndex
        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            let next = scalars.index(after: cursor)
            if scalar == "{" {
                // Stop at another opening brace as well. A broken block cannot swallow all
                // remaining dialogue or force repeated scans over the rest of a long cue.
                var end = next
                while end < scalars.endIndex && scalars[end] != "}" && scalars[end] != "{" {
                    scalars.formIndex(after: &end)
                }
                if end < scalars.endIndex, scalars[end] == "}" {
                    let body = scalars[next..<end].drop { $0 == " " || $0 == "\t" }
                    if body.first == "\\" {
                        // A path can span several override blocks. Colour and position changes
                        // do not end drawing mode. Only a numeric \p command or a style reset does.
                        for command in body.split(separator: "\\") {
                            if command.first == "r" { drawing = false }
                            guard command.first == "p" else { continue }
                            let digits = command.dropFirst().drop { $0 == " " || $0 == "\t" }
                                .prefix { (48...57).contains($0.value) }
                            if !digits.isEmpty { drawing = digits.contains { $0 != "0" } }
                        }
                        cursor = scalars.index(after: end)
                        continue
                    }
                }
            }
            cursor = next
            if drawing { continue }
            if scalar == "\\", next < scalars.endIndex {
                switch scalars[next] {
                case "n", "N": result.append("\n")
                case "h": result.append(" ")
                default: result.append(scalar); continue
                }
                scalars.formIndex(after: &cursor)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }
}

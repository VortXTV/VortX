import Foundation

/// With the picture off mpv reports how far it decoded the audio. A paused title must therefore get its
/// exact seek first and only then lose the picture.
@main
enum MPVPausedFrameTests {
    static func body(of declaration: String, in source: String) -> String {
        guard let start = source.range(of: declaration), let open = source[start.upperBound...].firstIndex(of: "{") else {
            return ""
        }
        var depth = 0
        for index in source[open...].indices {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1 }
            if depth == 0 { return String(source[open...index]) }
        }
        return ""
    }

    static func isOrdered(_ parts: [String], in source: String) -> Bool {
        var from = source.startIndex
        for part in parts {
            guard let found = source.range(of: part, range: from..<source.endIndex) else { return false }
            from = found.upperBound
        }
        return true
    }

    static func main() throws {
        let source = try String(contentsOfFile: "app/Sources/Player/MPVMetalViewController.swift", encoding: .utf8)
        let background = body(of: "@objc public func enterBackground()", in: source)
        let hold = body(of: "private func holdPausedFrame()", in: source)
        let foreground = body(of: "@objc public func enterForeground()", in: source)
        let pictureOff = "mpv_set_property_string(mpv, \"vid\", \"no\")"
        let checks = [
            ("the picture goes off after the seek that holds the frame",
             isOrdered(["pause()", "applyPausedCacheClamp(", "holdPausedFrame()", pictureOff], in: background)),
            ("the picture goes off once", background.components(separatedBy: pictureOff).count == 2),
            ("a buffer that is not trimmed still gets the seek, a trimmed one no second",
             isOrdered(["!pausedCacheClamped", "cacheFlushFlight.current == nil", "getFlag(MPVProperty.pause)",
                        "flushDemuxerCachePreservingPosition("], in: hold)),
            ("live and previews are left alone", hold.contains("!startMuted") && hold.contains("!configuredLiveMode")),
            ("coming back starts no seek of its own",
             !foreground.isEmpty && !foreground.contains("seek") && !foreground.contains("flushDemuxerCache")),
        ]
        for (name, passed) in checks { print("\(passed ? "PASS" : "FAIL") \(name)") }
        if checks.contains(where: { !$0.1 }) { exit(1) }
    }
}

// The version 1 theme file on Apple: the reader, the contrast floors with their fixes and notes, the ranges and size
// caps, the canonical writer and the custom web styles cleaner, replayed against the shared fixture
// (scripts/fixtures/theme-file-v1.json) that the Android unit tests and the web tests replay too.
// Run: bash scripts/test-theme-file.sh
import Foundation
import SwiftUI

@main private enum ThemeFileChecks {
    nonisolated(unsafe) static var failures = 0

    @MainActor static func main() throws {
        let path = CommandLine.arguments.dropFirst().first ?? "scripts/fixtures/theme-file-v1.json"
        let fixture = try object(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))))
        check(fixture["schema"] as? String == "vortx.theme-file.fixture" && fixture["version"] as? Int == 1, "fixture version 1")

        try constants(fixture)
        try colourMaths(fixture)
        try builtInAccents(fixture)
        try themeCases(try list(fixture["cases"]))
        try cssCases(try object(fixture["css"]))
        try wording(try object(fixture["copy"]))
        try localTheme()

        print(failures == 0 ? "All theme file checks passed" : "\(failures) theme file check(s) failed")
        if failures > 0 { exit(1) }
    }

    // MARK: - Constants

    static func constants(_ fixture: [String: Any]) throws {
        check(ThemeFile.format == fixture["format"] as? String, "format tag")
        check(ThemeFile.version == fixture["themeVersion"] as? Int, "theme version")
        let limits = try object(fixture["limits"])
        check(ThemeFile.maxFileBytes == limits["maxFileBytes"] as? Int, "file size cap")
        check(ThemeFile.maxDepth == limits["maxDepth"] as? Int, "nesting cap")
        check(ThemeFile.maxNameLength == limits["maxNameLength"] as? Int, "name length cap")
        check(ThemeFile.maxAuthorLength == limits["maxAuthorLength"] as? Int, "creator's name length cap")
        check(ThemeFile.maxWebCssBytes == limits["maxWebCssBytes"] as? Int, "web styles size cap")
        for (key, range) in [("textScale", ThemeFile.textScaleRange), ("cornerScale", ThemeFile.cornerScaleRange)] {
            let want = try object(limits[key])
            check(range.min == want["min"] as? Double && range.max == want["max"] as? Double
                && range.defaultValue == want["default"] as? Double, "\(key) range")
        }
        let chrome = try object(limits["chrome"])
        check(ThemeFileChrome.allCases.map(\.rawValue) == chrome["values"] as? [String], "background styles")
        check(ThemeFile.defaultChrome.rawValue == chrome["default"] as? String, "default background style")
        let depth = try object(limits["depth"])
        check(ThemeFileDepth.allCases.map(\.rawValue) == depth["values"] as? [String], "depths")
        check(ThemeFile.defaultDepth.rawValue == depth["default"] as? String, "default depth")

        check(ThemeFile.inks == fixture["inks"] as? [String: String], "inks")
        let floors = try object(fixture["floors"])
        check(ThemeFile.textContrastFloor == floors["text"] as? Double, "text floor")
        check(ThemeFile.uiContrastFloor == floors["ui"] as? Double, "control floor")
        check(Dictionary(uniqueKeysWithValues: ThemeFile.surfaceTextFloors.map { ($0.surface, $0.ink) })
            == floors["surfaces"] as? [String: String], "surface floors")
        let ladders = try object(fixture["ladders"])
        check(ThemeFile.oledLadder == ladders["oled"] as? [String], "true black ladder")
        check(ThemeFile.tintedBrightness == ladders["tintedBrightness"] as? [Double], "tinted ladder")
        check(ThemeFile.accentBrightMixSteps == fixture["accentBrightMixSteps"] as? Int, "glow mix")
        let keys = try object(fixture["colorKeys"])
        check(ThemeFile.optionalColorKeys == keys["optional"] as? [String], "optional colour keys")
        check(ThemeFile.fixedColorKeys == keys["fixed"] as? [String], "fixed colour keys")
        check(ThemeFile.topLevelKeys == fixture["topLevelKeys"] as? [String], "top level keys")
    }

    // MARK: - Colour maths

    static func colourMaths(_ fixture: [String: Any]) throws {
        for raw in try list(fixture["contrastVectors"]) {
            let v = try object(raw)
            let a = ThemeFileColor.parse(v["a"] as? String ?? ""), b = ThemeFileColor.parse(v["b"] as? String ?? "")
            let want = v["ratio"] as? Double ?? -1
            let got = a.flatMap { a in b.map { ThemeFileColor.contrast(a, $0) } } ?? -9
            check(abs(got - want) < 0.0001, "contrast \(v["a"] ?? "") on \(v["b"] ?? ""): \(got) want \(want)")
        }
        for raw in try list(fixture["mixVectors"]) {
            let v = try object(raw)
            let color = ThemeFileColor.parse(v["color"] as? String ?? "")
            let got = color.map { ThemeFileColor.hex(ThemeFileColor.mix($0, towardWhite: v["toward"] as? String == "white",
                                                                         steps: v["steps"] as? Int ?? 0)) }
            check(got == v["result"] as? String, "mix \(v["color"] ?? "") toward \(v["toward"] ?? "") by \(v["steps"] ?? "")")
        }
        for raw in try list(fixture["tintVectors"]) {
            let v = try object(raw)
            let accent = ThemeFileColor.parse(v["accent"] as? String ?? "")
            let got = accent.map { ThemeFileColor.hex(ThemeFileColor.tintedDark($0, brightness: v["brightness"] as? Double ?? 0)) }
            check(got == v["result"] as? String, "tinted \(v["accent"] ?? "") at \(v["brightness"] ?? "")")
        }
    }

    static func builtInAccents(_ fixture: [String: Any]) throws {
        for raw in try list(fixture["builtInAccents"]) {
            let accent = try object(raw)
            for chrome in ThemeFileChrome.allCases {
                let input: [String: Any] = ["format": ThemeFile.format, "version": 1, "name": accent["id"] ?? "",
                                            "chrome": chrome.rawValue,
                                            "colors": ["accent": accent["base"] ?? "", "accentBright": accent["bright"] ?? ""]]
                let text = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
                guard case .accepted(let theme, let notes) = ThemeFile.validate(text) else {
                    check(false, "built in \(accent["id"] ?? "") on \(chrome.rawValue) is accepted"); continue
                }
                check(notes.isEmpty && theme.colors.accent == accent["base"] as? String
                    && theme.colors.accentBright == accent["bright"] as? String,
                      "built in \(accent["id"] ?? "") on \(chrome.rawValue) passes with no notes")
            }
        }
    }

    // MARK: - Theme cases

    static func caseResult(_ c: [String: Any]) throws -> ThemeFileResult {
        if let base64 = c["textBase64"] as? String {
            return ThemeFile.validate(data: Data(base64Encoded: base64) ?? Data())
        }
        if let text = c["text"] as? String { return ThemeFile.validate(text) }
        var input = try object(c["input"])
        if let pad = c["pad"] as? [String: Any], let key = pad["key"] as? String, let char = pad["char"] as? String,
           let count = pad["count"] as? Int {
            input[key] = (pad["before"] as? String ?? "") + String(repeating: char, count: count) + (pad["after"] as? String ?? "")
        }
        return ThemeFile.validate(String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self))
    }

    static func plain(_ theme: ThemeFileTheme) -> [String: Any] {
        let c = theme.colors
        var out: [String: Any] = [
            "name": theme.name, "chrome": theme.chrome.rawValue, "textScale": theme.textScale,
            "cornerScale": theme.cornerScale, "depth": theme.depth.rawValue,
            "colors": ["accent": c.accent, "accentBright": c.accentBright, "onAccent": c.onAccent, "canvas": c.canvas,
                       "surface1": c.surface1, "surface2": c.surface2, "surface3": c.surface3, "hairline": c.hairline,
                       "focusRing": c.focusRing, "playerAccent": c.playerAccent],
        ]
        if let author = theme.author { out["author"] = author }
        if let css = theme.webCss { out["webCss"] = css }
        return out
    }

    static func notes(_ raw: Any?) throws -> [ThemeFileNote] {
        try list(raw).map { item in
            let note = try object(item)
            return ThemeFileNote(code: note["code"] as? String ?? "", field: note["field"] as? String)
        }
    }

    static func themeCases(_ cases: [Any]) throws {
        for raw in cases {
            let c = try object(raw)
            let name = c["name"] as? String ?? "?"
            let expect = try object(c["expect"])
            let result = try caseResult(c)
            if let refusal = expect["refused"] as? String {
                check(result == .refused(ThemeFileRefusal(rawValue: refusal) ?? .unreadable), "\(name): refused as \(refusal)")
                continue
            }
            guard case .accepted(let theme, let gotNotes) = result else {
                check(false, "\(name): accepted (got \(result))"); continue
            }
            var got = plain(theme)
            if let length = expect["webCssLength"] as? Int {
                check(theme.webCss?.utf16.count == length, "\(name): web styles length \(length)")
                got["webCss"] = nil
            }
            check(NSDictionary(dictionary: got).isEqual(to: try object(expect["theme"])), "\(name): theme (got \(got))")
            check(gotNotes == (try notes(expect["notes"])), "\(name): notes (got \(gotNotes))")
            if let canonical = expect["canonical"] as? String {
                check(ThemeFile.encode(theme) == canonical, "\(name): canonical text")
            }
            // Written out by VortX and read again, a theme stays under the file cap, is unchanged and has nothing to say.
            let written = ThemeFile.encode(theme)
            check(written.utf8.count <= ThemeFile.maxFileBytes, "\(name): written out within the file cap")
            if case .accepted(let again, let againNotes) = ThemeFile.validate(written) {
                check(again == theme && againNotes.isEmpty, "\(name): reads back unchanged")
            } else {
                check(false, "\(name): reads back unchanged")
            }
        }
    }

    // MARK: - Web styles

    static func cssCases(_ css: [String: Any]) throws {
        check(ThemeCSS.allowedAtRules == css["allowedAtRules"] as? [String], "allowed @ rules")
        check(ThemeCSS.allowedFunctions == css["allowedFunctions"] as? [String], "allowed functions")
        check(ThemeCSS.allowedDataImages == css["allowedDataImages"] as? [String], "allowed built in images")
        check(ThemeCSS.noteOrder == css["noteOrder"] as? [String], "web styles note order")
        for raw in try list(css["cases"]) {
            let c = try object(raw)
            let name = c["name"] as? String ?? "?"
            let result = ThemeCSS.sanitize(c["input"] as? String ?? "")
            check(result.css == c["output"] as? String, "web styles \(name) (got \(result.css.debugDescription))")
            check(result.notes == c["notes"] as? [String], "web styles \(name): notes (got \(result.notes))")
            check(ThemeCSS.sanitize(result.css).css == result.css, "web styles \(name): cleaning twice changes nothing")
        }
    }

    // MARK: - Words

    static func wording(_ copy: [String: Any]) throws {
        check(ThemeFileCopy.untitledName == copy["untitledName"] as? String, "untitled name")
        let refusals = try object(copy["refusals"])
        check(Set(refusals.keys) == Set(ThemeFileRefusal.allCases.map(\.rawValue)), "every refusal has words")
        for refusal in ThemeFileRefusal.allCases {
            check(ThemeFileCopy.message(refusal) == refusals[refusal.rawValue] as? String, "refusal \(refusal.rawValue)")
        }
        let fields = try object(copy["fields"])
        for (code, template) in try object(copy["notes"]) {
            let template = template as? String ?? ""
            if template.contains("{field}") {
                for (field, label) in fields {
                    let want = template.replacingOccurrences(of: "{field}", with: label as? String ?? "")
                    check(ThemeFileCopy.message(ThemeFileNote(code: code, field: field)) == want, "note \(code) for \(field)")
                }
            } else {
                check(ThemeFileCopy.message(ThemeFileNote(code: code, field: nil)) == template, "note \(code)")
            }
        }
    }

    @MainActor static func localTheme() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.json")
        let raw = ##"{"format":"vortx-theme","version":1,"name":"Private name","author":"Private creator","chrome":"oled","textScale":1.26,"colors":{"accent":"#fff","accentBright":"#626262","surface1":"#fff"},"webCss":"body{color:red}"}"##
        var bytes = Data(raw.utf8)
        bytes.append(Data(repeating: 32, count: ThemeFile.maxFileBytes - bytes.count))
        try bytes.write(to: file)
        guard case .accepted(let input, let notes) = LocalThemeFile.read(file) else {
            throw FixtureError.bad("exactly 64 KB must open")
        }
        check(!notes.isEmpty && input.colors.canvas == "#000000", "corrections reach the preview")
        let suite = "theme-file-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw FixtureError.bad("isolated defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = LocalThemeVisit(key: "one.a", owner: 1, selection: UUID())
        let b = LocalThemeVisit(key: "one.b", owner: 1, selection: UUID())
        let back = LocalThemeVisit(key: "one.a", owner: 1, selection: UUID())
        let other = LocalThemeVisit(key: "two.a", owner: 2, selection: a.selection)
        let rebound = LocalThemeVisit(key: "one.a", owner: 3, selection: a.selection)
        let storage = LocalThemeFile.prefix + a.key
        check(defaults.object(forKey: storage) == nil, "a preview has no side effects")
        for stale in [nil, b, back, other, rebound] {
            check(!a.save(input, current: stale, defaults: defaults), "a retired picker cannot apply")
        }
        check(a.save(input, current: a, defaults: defaults), "explicit apply")
        let saved = defaults.string(forKey: storage) ?? ""
        check(!saved.isEmpty && !saved.contains("Private") && !saved.contains("webCss") && !saved.contains("author"),
              "file metadata and web styles never enter the local record")
        guard let local = back.load(defaults: defaults) else { throw FixtureError.bad("local round trip") }
        check(local == LocalThemeFile.native(input) && local.textScale == 1.26, "same profile reload")
        let manager = ThemeManager.shared
        let baseline = (manager.accentID, manager.oled, manager.textScale)
        let initial = (manager.accent, manager.onAccent, manager.canvas)
        let sample = LocalThemeFile.appearance(local) { true }
        manager.localAppearance = sample
        check(manager.accent == sample.accent && manager.accentBright == sample.bright && manager.onAccent == sample.onAccent
            && manager.canvas == sample.canvas && manager.surface1 == sample.surface1 && manager.surface2 == sample.surface2
            && manager.surface3 == sample.surface3 && manager.hairline == sample.hairline && manager.focusRing == sample.focusRing
            && !manager.playerGlassUsesCrimson && manager.playerGlassAccent == sample.playerAccent
            && manager.effectiveTextScale == 1.26, "the live palette, text and player consume the preview")
        check((manager.accentID, manager.oled, manager.textScale) == baseline, "portable profile choices stay unchanged")
        manager.localAppearance = LocalThemeFile.appearance(local) { false }
        check(manager.imported == nil && (manager.accent, manager.onAccent, manager.canvas) == initial
            && manager.effectiveTextScale == baseline.2, "a retired appearance immediately falls back to the profile")
        manager.localAppearance = nil
        check(b.load(defaults: defaults) == nil && other.load(defaults: defaults) == nil, "profile and account isolation")
        check(!a.save(nil, current: back, defaults: defaults), "a retired picker cannot reset")
        let ink = ThemeFileColor.parse(local.colors.onAccent)!
        check(ThemeFileColor.contrast(ink, ThemeFileColor.parse(local.colors.accentBright)!) >= 4.5,
              "one Apple label colour must pass on accent and glow")
        check(back.save(nil, current: back, defaults: defaults) && a.load(defaults: defaults) == nil, "explicit reset")
        for visit in [a, b, other] {
            check(visit.save(input, current: visit, defaults: defaults), "seed independent local choices")
        }
        LocalThemeFile.remove(viewerKey: a.key, defaults: defaults)
        check(a.load(defaults: defaults) == nil && b.load(defaults: defaults) == local && other.load(defaults: defaults) == local,
              "deleting one profile preserves another profile and another account with the same profile ID")
        defaults.set(raw, forKey: storage)
        check(a.load(defaults: defaults) == nil, "only the local projection reloads")
        bytes.append(32)
        try bytes.write(to: file)
        check(LocalThemeFile.read(file) == .refused(.tooLarge), "bounded read rejects 64 KB plus one")
        try Data([0xff]).write(to: file)
        check(LocalThemeFile.read(file) == .refused(.unreadable), "no forgiving text conversion")
        check(LocalThemeFile.read(folder) == .refused(.unreadable), "directories refused")
        let alias = folder.appendingPathComponent("alias.json")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        check(LocalThemeFile.read(alias) == .refused(.unreadable), "symbolic links refused")
        check(LocalThemeFile.read(URL(string: "https://fixture.invalid/theme.json")!) == .refused(.unreadable),
              "no remote URL handling")
    }

    // MARK: - Helpers

    enum FixtureError: Error { case bad(String) }
    static func object(_ value: Any?) throws -> [String: Any] {
        guard let value = value as? [String: Any] else { throw FixtureError.bad("expected an object") }
        return value
    }
    static func list(_ value: Any?) throws -> [Any] {
        guard let value = value as? [Any] else { throw FixtureError.bad("expected a list") }
        return value
    }
    static func check(_ condition: Bool, _ label: String) {
        if condition { print("PASS  \(label)") } else { failures += 1; print("FAIL  \(label)") }
    }
}

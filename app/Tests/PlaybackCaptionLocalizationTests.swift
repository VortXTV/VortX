// Run from the repository root with swift app/Tests/PlaybackCaptionLocalizationTests.swift.
// Inspect the actual catalogue, including non-English word forms, without changing AppleLanguages.
import Foundation

private struct Catalogue: Decodable {
    struct Translation: Decodable {
        struct Unit: Decodable { let value: String }
        struct Form: Decodable { let stringUnit: Unit }
        let stringUnit: Unit?
        let variations: [String: [String: Form]]?
    }
    struct Entry: Decodable { let localizations: [String: Translation]? }
    let strings: [String: Entry]
}

private let data = try Data(contentsOf: URL(fileURLWithPath: "app/Resources/Localizable.xcstrings"))
private let catalogue = try JSONDecoder().decode(Catalogue.self, from: data)

private func value(_ key: String, _ language: String, plural: String? = nil) -> String {
    let item = catalogue.strings[key]?.localizations?[language]
    let text: String?
    if let plural { text = item?.variations?["plural"]?[plural]?.stringUnit.value }
    else { text = item?.stringUnit?.value }
    guard let text, !text.isEmpty else { fatalError("Missing \(language) form for \(key)") }
    return text
}

let segments = try String(contentsOfFile: "app/Sources/Player/SkipSegments.swift", encoding: .utf8)
for (name, object, genitive) in [("Intro", "заставку", "заставки"), ("Recap", "пересказ", "пересказа"),
                                  ("Credits", "титры", "титров"), ("Preview", "анонс", "анонса")] {
    for (key, translated) in [
        ("Skip \(name)", "Пропустить \(object)"),
        ("Skip \(name) in %llds", "Пропустить \(object) через %lld с"),
        ("Skip \(name.lowercased()) now", "Пропустить \(object) сейчас"),
        ("Cancel automatic skip for \(name.lowercased())", "Отменить автопропуск \(genitive)")
    ] {
        let literal = key.replacingOccurrences(of: "%lld", with: #"\(seconds)"#)
        precondition(segments.contains("String(localized: \"\(literal)\")"), "Missing lookup for \(key)")
        precondition(value(key, "en") == key && value(key, "ru") == translated, key)
    }
}

for (locale, form, count, expected) in [
    ("en", "other", 0, "0 sources"), ("en", "one", 1, "1 source"), ("en", "other", 2, "2 sources"),
    ("ru", "many", 0, "0 источников"), ("ru", "one", 1, "1 источник"), ("ru", "few", 2, "2 источника"),
    ("ru", "many", 11, "11 источников"), ("ru", "one", 21, "21 источник")
] {
    let format = value("%lld sources", locale, plural: form)
    precondition(format.hasPrefix("%lld ") && String(format: format, Int64(count)) == expected, expected)
}
let detail = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
precondition(detail.contains(#"if count == 0 { return loading ? String(localized: "Searching") : String(localized: "None found") }"#))
precondition(detail.contains(#"let sourceCount = String(localized: "\(count) sources")"#) &&
             detail.contains(#".accessibilityLabel(Text(verbatim: "\(title), \(sourceCount)"))"#))
precondition(detail.contains(#"sourceAddonTab(title: String(localized: "All")"#) &&
             detail.contains("sourceAddonTab(title: group.addon,") && !detail.contains("LocalizedStringKey(group.addon)"))

let profiles = try String(contentsOfFile: "app/SourcesShared/ProfilesView.swift", encoding: .utf8)
precondition(profiles.contains(#"String(localized: "Edit \(profile.name)") : profile.name"#) &&
             profiles.contains("Text(profile.name)") && !profiles.contains("LocalizedStringKey(profile.name)"))
let name = "Edit %@ 100% • Жанна"
precondition(String(format: value("Edit %@", "ru"), name) == "Изменить профиль «\(name)»")

let link = try String(contentsOfFile: "app/SourcesShared/LinkLoginView.swift", encoding: .utf8)
for key in ["Creating code…", "Refresh code", "Signing in…", "Waiting for sign-in…", "This code expired. Refresh it to try again."] {
    precondition(link.contains("String(localized: \"\(key)\")") && value(key, "ru") != key, key)
}
precondition(link.contains("Text(code.code)") && link.contains("Text(code.link)"))
let signIn = try String(contentsOfFile: "app/SourcesiOS/iOSSignInView.swift", encoding: .utf8)
precondition(signIn.contains(#"String(localized: "Signing in…") : String(localized: "Sign In")"#))
precondition(signIn.contains(#"String(localized: "Scan the QR code, or enter the code at link.stremio.com"#))
print("PASS  Playback, source counts, sign-in status and profile caption localisation")

import Foundation

/// The words for theme file refusals and notes, ready for the import screen that comes with applying themes. Word for
/// word the same as Android (res/values/strings_theme_file.xml) and the web (themeFile.ts); the shared fixture
/// scripts/fixtures/theme-file-v1.json keeps all three equal.
enum ThemeFileCopy {
    static let untitledName = "Untitled theme"

    static func message(_ refusal: ThemeFileRefusal) -> String {
        switch refusal {
        case .tooLarge: "This theme file is too big. Theme files can be up to 64 KB."
        case .unreadable: "This isn't a theme file VortX can read."
        case .newerVersion: "This theme was made for a newer version of VortX. Update VortX to use it."
        case .noAccent: "This theme has no accent colour, so VortX can't use it."
        }
    }

    private static let notes: [String: String] = [
        "nameMissing": "This theme had no name, so it's called Untitled theme.",
        "nameShortened": "The theme's name was shortened to 40 characters.",
        "authorShortened": "The creator's name was shortened to 40 characters.",
        "invalidValue": "VortX couldn't read the {field} in this theme, so it used the default.",
        "oledCanvas": "True black keeps the background black, so this theme's background colour wasn't used.",
        "contrastDarkened": "The {field} was too light for text to stay easy to read, so it was made darker.",
        "contrastLightened": "The {field} was too dark to stand out clearly, so it was made lighter.",
        "rangeAdjusted": "The {field} was outside the range VortX supports, so it was set to the nearest value.",
        "fixedColors": "VortX keeps its own text, warning and status colours, so the theme's versions weren't used.",
        "notUsed": "Some parts of this file aren't used by VortX themes, so they were left out.",
        "webCssTooLarge": "The custom web styles were over 16 KB, so they were left out.",
        "webCssImport": "Custom web styles can't load other style sheets, so those lines were removed.",
        "webCssLinks": "Custom web styles can only use built in images, so links to other files were removed.",
        "webCssRules": "Some @ rules in the custom web styles aren't supported, so they were removed.",
        "webCssFunctions": "Some functions in the custom web styles aren't supported, so they were removed.",
        "webCssEscapes": "Backslash escapes outside quotes were removed from the custom web styles.",
        "webCssCharacters": "Some characters that can't be used in custom web styles were removed.",
    ]

    /// How a viewer would name each setting, used inside a note.
    private static let fields: [String: String] = [
        "author": "creator's name",
        "chrome": "background style",
        "depth": "depth setting",
        "textScale": "text size",
        "cornerScale": "corner rounding",
        "webCss": "custom web styles",
        "accent": "accent colour",
        "accentBright": "accent glow colour",
        "canvas": "background colour",
        "surface1": "panel colour",
        "surface2": "button colour",
        "surface3": "highlight colour",
        "hairline": "divider colour",
        "focusRing": "focus ring colour",
        "playerAccent": "player accent colour",
    ]

    /// The note in plain words, with the setting named the way a viewer would call it.
    static func message(_ note: ThemeFileNote) -> String {
        let template = notes[note.code] ?? ""
        let field = note.field.map { fields[$0] ?? $0 } ?? ""
        return template.replacingOccurrences(of: "{field}", with: field)
    }
}

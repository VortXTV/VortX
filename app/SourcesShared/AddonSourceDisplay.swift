import Foundation

/// Apply the player's existing redaction both before decoding and after it. This catches
/// disguised private labels while leaving caption matching and filename fallback untouched.
enum AddonSourceDisplay {
    static func lines(name: String?, description: String?, filename: String?) -> [String] {
        let authored = SourcePresentationPolicy.text(name: name, description: description, filename: nil)
        guard !authored.isEmpty else {
            return SourcePresentationPolicy.playerText(name: nil, description: nil, filename: filename)
        }
        return SourcePresentationPolicy.playerLines(authored) { $0.addonDisplayParagraph.withoutDisplayIsolates }
            .map(AddonDisplayText.isolate)
    }
}

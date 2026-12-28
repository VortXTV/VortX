// The shared indexer editor's real view tree, read from the type SwiftUI builds for its body rather than from the
// source text: the Test section, with its result row, must sit inside the editor's Form where people can reach it.
// Only CoreBridge and the platform storage seams are stood in (the Keychain is an in-memory stub), so nothing
// touches saved app data. Run: bash scripts/test-nzb-indexer-client.sh
import SwiftUI

@main @MainActor private enum NZBIndexerSettingsViewChecks {
    static var failures = 0

    static func main() {
        let config = NZBIndexerConfig(name: "Fixture", endpoint: "https://indexer.example/api")
        let editor = NZBIndexerEditor(config: config, scope: NZBIndexerStore.captureScope(), revision: 1) {}
        let tree = String(reflecting: type(of: editor.body))
        let form = genericArguments(after: "Form<", in: tree)
        check(form != nil, "the editor's body is a Form")
        let inForm = form ?? ""
        check(inForm.contains("Picker<") && inForm.contains("NZBSearchMode"), "the editor exposes a search mode picker")
        check(inForm.contains("NZBFormatPreviewSection"), "offline field preview is reachable in the editor")
        let settings = String(reflecting: type(of: NZBIndexerSettingsView().body))
        check(settings.contains("NZBQuotaLine"), "a saved indexer's last quota is reachable in settings")
        check(inForm.contains("NZBIndexerTestResultRow"), "the Test section and its result row are inside the Form")
        check(inForm.components(separatedBy: "NZBIndexerTestResultRow").count == 2, "the Form shows one test result row")
        check(!tree.replacingOccurrences(of: inForm, with: "").contains("NZBIndexerTestResultRow"),
              "no test result row outside the Form")

        print(failures == 0 ? "All indexer editor checks passed" : "\(failures) indexer editor check(s) failed")
        if failures > 0 { exit(1) }
    }

    /// The text between `marker` and its matching closing bracket in a reflected type name. The arrow of a
    /// function type (`->`) is not a bracket.
    static func genericArguments(after marker: String, in tree: String) -> String? {
        guard let open = tree.range(of: marker) else { return nil }
        var depth = 1
        var index = open.upperBound
        var previous: Character = "<"
        while index < tree.endIndex {
            defer { previous = tree[index]; index = tree.index(after: index) }
            switch tree[index] {
            case "<": depth += 1
            case ">" where previous != "-":
                depth -= 1
                if depth == 0 { return String(tree[open.upperBound..<index]) }
            default: break
            }
        }
        return nil
    }

    static func check(_ condition: Bool, _ label: String) {
        if condition { print("PASS  \(label)") } else { failures += 1; print("FAIL  \(label)") }
    }
}

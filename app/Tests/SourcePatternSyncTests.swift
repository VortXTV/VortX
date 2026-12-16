import Foundation

@main
struct SourcePatternSyncTests {
    static func main() throws {
        let first = try SourcePatternTerms.parse(" Remux\r\nH.265\nremux\n+dual-audio\n")
        precondition(first.terms == ["remux", "h.265", "+dual-audio"])
        precondition(first.wire == "v1\nremux\nh.265\n+dual-audio")
        let decoded = try SourcePatternTerms.decode(first.wire)
        precondition(decoded == first)
        // Shared wire comparison must be byte-exact across UTF-16 and Swift string equality.
        let nfc = try SourcePatternTerms.parse("\u{1100}\u{1161}\n\u{AC00}")
        precondition(nfc.wire!.utf8.elementsEqual("v1\n\u{AC00}".utf8))
        precondition((try? SourcePatternTerms.decode("v1\n\u{1100}\u{1161}")) == nil)
        let deletion = try SourcePatternTerms.decode(nil)
        precondition(deletion.terms.isEmpty && deletion.wire == nil)
        let hidden = try SourcePatternTerms.parse("remux\nweb-dl")
        precondition(SourcePatternTerms.localExceptions(nil) == .empty)
        precondition(SourcePatternTerms.localExceptions(hidden.wire) == hidden)
        for unknown in ["v2\nremux" as Any, "invalid" as Any, [1] as Any] {
            let mask = SourcePatternTerms.localExceptions(unknown)
            precondition(mask == nil)
            precondition(first.active(except: mask ?? .empty, enabled: true, kids: true) == first.terms)
        }
        precondition(first.active(except: hidden, enabled: false).isEmpty)
        precondition(first.active(except: hidden, enabled: true) == ["h.265", "+dual-audio"])
        let changed = try SourcePatternTerms.parse("web-dl\nuhd")
        precondition(changed.active(except: hidden, enabled: true) == ["uhd"])
        precondition(changed.active(except: hidden, enabled: true, kids: true) == ["web-dl", "uhd"])
        precondition(!first.wire!.contains("web-dl"))
        for bad in ["", " ", "a\nsecret=abcd", "https://example.invalid", "user@domain.invalid",
                    "[a-z]", "(a+)+", "h.26\\d", "a\rxyz", "a\n...", "abc\u{202E}",
                    String(repeating: "a", count: 49), String(repeating: "a\n", count: 1025),
                    (1...33).map(String.init).joined(separator: "\n")] {
            precondition((try? SourcePatternTerms.parse(bad)) == nil)
        }
        for bad in ["v1\n", "v2\nhd", "v1\nHD", "v1\nhd\nhd", "v1\nhd\n\nlocal"] {
            precondition((try? SourcePatternTerms.decode(bad)) == nil)
        }
        let full = try SourcePatternTerms.parse((1...32).map(String.init).joined(separator: "\n"))
        precondition((try? full.toggling("33")) == nil)
        let less = try full.toggling("12")
        precondition(!less.terms.contains("12"))
        print("PASS source pattern syntax, canonical exchange, deletion, local exceptions, off and child behaviour")
    }
}

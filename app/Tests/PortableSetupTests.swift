import Foundation

@main private enum PortableSetupTests {
    @MainActor static func main() throws {
        typealias Setup = PortableSetup
        func fixture(_ name: String) throws -> String {
            try String(contentsOfFile: "test-fixtures/portable-setup/" + name + ".txt", encoding: .utf8)
        }
        let all = Set(Setup.Group.allCases)
        let stock = SimpleViewOptions()
        let saved = SimpleViewOptions(simple: true, gradient: .ocean, typeface: .rounded, comfortable: true,
                                      compactTop: true, safeMargins: true)
        let local = Setup(saved, screen: .compact)
        let apple = try fixture("apple")
        precondition(local.code(all) == apple.trimmingCharacters(in: .newlines))
        precondition(local.code([.font, .simple]) == "VX1-F2-S1")
        precondition(local.code([]) == nil && local.code([.margin]) == nil)
        precondition(Setup(saved, screen: .tv).code(all) == "VX1-G2-F2-C1-S1-M1")
        precondition(Setup(saved, screen: .desktop).code(all) == "VX1-G2-F2-C1-S1")
        let web = Setup(code: try fixture("web"))!
        let android = Setup(code: try fixture("android"))!
        precondition(web.skipped(on: .compact) == [.margin])
        precondition(android.skipped(on: .tv) == [.font, .navigation])
        precondition(android.skipped(on: .desktop) == [.font, .navigation, .margin])
        precondition(Setup(code: "vx1-n2\r\n")?.skipped(on: .compact) == [.navigation])
        let next = web.applying([.font, .simple], to: saved, screen: .compact)
        var expected = saved
        expected.typeface = .serif
        expected.simple = false
        precondition(next == expected && web.applying([], to: saved, screen: .compact) == saved)
        let tv = android.applying(all, to: stock, screen: .tv)
        precondition(tv == SimpleViewOptions(simple: true, gradient: .dusk, comfortable: true, safeMargins: true))
        precondition(Setup(stock, screen: .tv).applying(all, to: tv, screen: .tv) == stock)
        for bad in try fixture("invalid").components(separatedBy: "\n") + ["VX1-S1\u{0}", "VX1-C1\nVX1-F2", String(repeating: " ", count: 33) + "VX1-G1"] {
            precondition(Setup(code: bad) == nil, bad)
        }
        let suite = "PortableSetupTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let visit = SimpleViewVisit(key: "never-exported", owner: 1, selection: UUID(), account: 1)
        let stale = SimpleViewVisit(key: visit.key, owner: 1, selection: UUID(), account: 1)
        defaults.set("private", forKey: "unrelated")
        precondition(visit.save(saved, replacing: stock, current: visit, defaults: defaults))
        precondition(!visit.save(next, replacing: saved, current: nil, defaults: defaults))
        precondition(!visit.save(next, replacing: saved, current: stale, defaults: defaults))
        precondition(visit.save(next, replacing: saved, current: visit, defaults: defaults))
        precondition(!visit.save(saved, replacing: next, current: stale, defaults: defaults))
        precondition(visit.save(saved, replacing: next, current: visit, defaults: defaults))
        precondition(!visit.save(stock, replacing: next, current: visit, defaults: defaults))
        precondition(visit.load(defaults: defaults) == saved && defaults.string(forKey: "unrelated") == "private")
        print("PASS three portable files, supported groups, malformed codes, partial import, reset and viewer-bound undo")
    }
}

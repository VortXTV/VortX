import Foundation

@main struct HomeProjectionTests {
    static func main() {
        typealias Item = HomeProjection.Item
        typealias Row = HomeProjection.Row
        typealias Selection = HomeProjection.Selection
        let rows: [Row] = [
            Row(false, 2, [Item(1), Item(2)]),
            Row(true, 3, [Item(1), Item(4, 20), Item(3, 20), Item(3, 21), Item(5, 25, false), Item(6)]),
            Row(true, 4, [Item(3), Item(0), Item(0), Item(5), Item(4)]),
            Row(false, 1, [Item(4)], allowed: false),
            Row(true, 1, []),
        ]
        let expected = [Selection(0, [0,1]), Selection(1, [3,1,5]), Selection(2, [1,2,3])]
        func disabled(_ input: [String: Any]) -> [Selection]? { fatalError("unexpected policy query") }
        let project = HomeProjection.project
        precondition(project(true, true, [0,1], rows, false, disabled) == expected)
        precondition(project(true, false, [1], rows, false, disabled) == [expected[0]])
        precondition(project(false, true, [1], rows, true, disabled).isEmpty)
        precondition(project(true, true, [], [], true, disabled).isEmpty)
        let ordinary = Row(false, 2, [Item(1), Item(1, 3), Item(2, 5)])
        let ranked = Row(true, 2, [Item(1), Item(2, 7), Item(3, 7)])
        precondition(project(true, true, [1], [ordinary, ranked], false, disabled)
            == [Selection(0, [0,1]), Selection(1, [1,2])])
        var asked = 0
        let result = project(true, true, [1,0], rows, true) { request in
            asked += 1
            precondition(Set(request.keys) == ["viewerEligible", "tasteEnabled", "excluded", "rows"])
            let rawRows = request["rows"] as! [[String: Any]]
            let entries = rawRows[1]["items"] as! [[String: Any]]
            precondition(Set(rawRows[1].keys) == ["slot", "allowed", "personalised", "cap", "items"])
            precondition(Set(entries[3].keys) == ["slot", "identity", "taste", "allowed"])
            precondition(entries[3]["taste"] as? UInt16 == 21)
            precondition(request["excluded"] as? [UInt32] == [1])
            return expected
        }
        precondition(asked == 1 && result == expected)
        let malformed: [[Selection]?] = [nil, [], Array(expected.reversed()), [Selection(0, [9,9])]]
        for bad in malformed {
            precondition(project(true, true, [1], rows, true) { _ in bad } == expected)
        }
        precondition(HomeProjection.providerID(1) == 1)
        for raw in [true, "2", -5, 0, 1.2, NSNull()] as [Any] {
            precondition(HomeProjection.providerID(raw) == nil)
        }
        let huge = Row(true, 1, Array(repeating: Item(0), count: 4097))
        precondition(project(true, true, [], [huge], true, disabled) == [Selection(0, [0])])
        let movie = HomeProjection.identity(type: "movie", id: "tt1234567")!
        let show = HomeProjection.identity(type: "series", id: "tt1234567")!
        precondition(movie != show)
        precondition(HomeProjection.identity(type: "series", id: "tt1234567:1:2") == nil)
        precondition(HomeProjection.identity(type: "tv", id: "tt1234567") == nil)
        let order = HomeProjection.suggestions(top: [movie, show], watched: [movie, nil, nil],
                                               watchedFirst: true, favourites: [show]).rows
        var encoded = ""
        let selected = HomeProjection.project(viewerEligible: true, tasteEnabled: true, excluded: [],
                                              rows: order, trial: true) { request in
            encoded = String(decoding: try! JSONSerialization.data(withJSONObject: request), as: UTF8.self)
            return nil
        }
        precondition(!encoded.contains("tt1234567") && !encoded.contains("series"))
        precondition(selected == [Selection(0, [0,1,2]), Selection(1, [1])])
        let forward = HomeProjection.suggestions(top: [movie, show], watched: [movie, nil, nil],
                                                 watchedFirst: false, favourites: [show]).rows
        precondition(project(true, true, [], forward, false, disabled)
            == [Selection(0, [1,0]), Selection(1, [1,2])])
        print("PASS Home permission, pin order, exclusions, unknown identities, stable taste and parity")
    }
}

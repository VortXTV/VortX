import Foundation

struct FocusedHero: Equatable {
    let id: String
    var type = "movie"
    var art = ""
}

/// One Home page with its own clock. Nothing here waits in real time.
@MainActor final class ReelPage {
    let clock = ManualTimer()
    let reel: HomeReel
    var lists: [[FocusedHero]]
    var title: FocusedHero? = .init(id: "seed")
    var log: [String] = []
    var prepared: [String] = []
    var trailers: [String: HomeReel.Trailer] = [:]
    var covered = false

    init(_ lists: [[String]]) {
        self.lists = lists.map { $0.map { FocusedHero(id: $0) } }
        reel = HomeReel(timer: clock.start)
        reel.titles = { [unowned self] in self.lists }
        reel.shown = { [unowned self] in title }
        reel.mayMove = { [unowned self] in !covered }
        reel.show = { [unowned self] in
            title = $0
            log.append($0.id)
        }
        reel.prepare = { [unowned self] in
            prepared.append($0.id)
            return trailers[$0.id] ?? .none
        }
    }

    func wait(_ seconds: Int) async {
        for _ in 0..<seconds {
            clock.advance(by: .seconds(1))
            await settle()
        }
    }

    func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// The trailer of the title on the page starts to move.
    func play() async {
        reel.trailerMoves(true)
        await settle()
    }
}

@main enum HomeReelTests {
    @MainActor static func pictures() async {
        let page = ReelPage([["w1", "w2"], ["r1"], ["c1", "c2", "c3"]])
        await page.wait(60)
        precondition(page.log.isEmpty && page.clock.pendingSleeps == 0, "a hidden Home does nothing")
        page.reel.setActive(true)
        await page.wait(19)
        precondition(page.log.isEmpty)
        await page.wait(1)
        precondition(page.log.count == 1, "another title after twenty seconds")
        await page.wait(100)
        precondition(page.log.count == 6 && Set(page.log).count == 6, "every title once before one comes back")
        precondition(Set(page.log.prefix(3).map { $0.prefix(1) }) == ["w", "r", "c"], "one title of each kind in turn")
        precondition(!page.reel.isRolling, "pictures do not fade the page")
        await page.wait(20)
        precondition(page.log.count == 7 && page.log[6] != page.log[5])

        await page.wait(15)
        page.title = .init(id: "card")
        page.reel.viewerMoved()
        await page.wait(19)
        precondition(page.log.count == 7, "a title the viewer chose stays for its full time")
        await page.wait(1)
        precondition(page.log.count == 8)

        page.covered = true
        await page.wait(60)
        precondition(page.log.count == 8, "nothing moves under a dialog")
        page.covered = false
        await page.wait(20)
        precondition(page.log.count == 9, "and it goes on afterwards")

        page.reel.setActive(false)
        await page.wait(60)
        precondition(page.log.count == 9 && page.clock.pendingSleeps == 0, "a page that is left keeps no clock")
        print("PASS twenty second pictures, each kind in turn, remote, dialogs and hidden pages")
    }

    @MainActor static func trailers() async {
        let page = ReelPage([["a", "b", "c", "d"]])
        for id in ["a", "b", "c", "d"] { page.trailers[id] = .whole }
        page.reel.setActive(true)
        await page.wait(3)
        await page.play()
        precondition(page.reel.isRolling && page.prepared.count == 1, "the next title is ready while this one plays")
        await page.wait(300)
        precondition(page.log.isEmpty, "a moving trailer keeps its title, however long it is")
        page.reel.trailerEnded(.finished)
        precondition(page.log == page.prepared && page.reel.isRolling, "the prepared title follows at once")
        page.reel.trailerMoves(false)
        await page.wait(4)
        precondition(page.log.count == 1)
        await page.play()

        page.reel.trailerMoves(false)
        await page.wait(8)
        page.reel.trailerMoves(true)
        await page.wait(60)
        precondition(page.log.count == 1 && page.reel.isRolling, "a pause to load keeps the title and the faded page")

        page.reel.trailerEnded(.finished)
        precondition(page.log.count == 2)
        await page.wait(11)
        precondition(page.log.count == 2)
        await page.wait(1)
        precondition(page.log.count == 3 && page.reel.isRolling, "a trailer that never comes does not hold the page")
        page.reel.trailerEnded(.unavailable)
        precondition(page.log.count == 4, "nor one that cannot play")
        await page.play()

        page.title = .init(id: "card")
        page.reel.viewerMoved()
        page.reel.trailerMoves(false)
        precondition(!page.reel.isRolling, "the remote takes the page back")
        await page.wait(19)
        precondition(page.log.count == 4)
        page.reel.viewerMoved()
        await page.play()
        page.reel.viewerMoved()
        await page.wait(60)
        precondition(page.log.count == 4, "a touch on the remote does not end the trailer that plays on")
        page.reel.trailerEnded(.finished)
        precondition(page.log.count == 5 && page.reel.isRolling)
        page.reel.setActive(false)
        precondition(!page.reel.isRolling)
        print("PASS whole trailers one after another, loading pauses, late and broken ones, remote")
    }

    @MainActor static func misses() async {
        let page = ReelPage([(0..<30).map(String.init)])
        page.reel.setActive(true)
        page.reel.trailerEnded(.unavailable)
        page.reel.trailerEnded(.finished)
        await page.wait(19)
        precondition(page.log.isEmpty, "a title without a trailer stays as a picture for its full time")
        await page.play()
        precondition(page.prepared.count >= HomeReel.misses, "look further while no title has a trailer")
        page.reel.trailerEnded(.finished)
        for _ in 0..<HomeReel.misses { page.reel.trailerEnded(.unavailable) }
        precondition(page.log.count == HomeReel.misses + 1 && page.reel.isRolling)
        page.reel.trailerEnded(.unavailable)
        precondition(page.log.count == HomeReel.misses + 1 && !page.reel.isRolling, "then the page comes back with its title")
        await page.wait(20)
        precondition(page.log.count == HomeReel.misses + 2)

        let choice = ReelPage([["n1", "n2", "s1", "w1"]])
        choice.trailers = ["s1": .short, "w1": .whole]
        choice.reel.setActive(true)
        await choice.play()
        choice.reel.trailerEnded(.finished)
        precondition(choice.log == ["w1"], "a whole trailer before a short one before none")
        print("PASS titles without a trailer, and the best one of a few")
    }

    @MainActor static func owners() async {
        let page = ReelPage([["a"]])
        page.reel.setActive(true)
        await page.play()
        precondition(page.prepared == ["a"])
        page.lists = [[.init(id: "b")]]
        page.reel.trailerEnded(.finished)
        precondition(page.log == ["b"], "a title that was hidden meanwhile is not shown")
        page.lists = []
        await page.wait(120)
        precondition(page.log == ["b"], "without titles the page stays as it is")

        let moved = ReelPage([["a"], ["b"]])
        moved.reel.setActive(true)
        await moved.play()
        let ready = moved.prepared[0]
        moved.lists = [[.init(id: "z")], [.init(id: ready, art: "new")]]
        moved.reel.trailerEnded(.finished)
        precondition(moved.title == .init(id: ready, art: "new"), "the title as the lists have it now, not as it was looked up")

        let night = ReelPage([(0..<9).map(String.init)])
        night.reel.setActive(true)
        for _ in 0..<50 {
            await night.play()
            if night.log.isEmpty { precondition(night.reel.keepsAwake, "early trailers keep the display awake") }
            await night.wait(90)
            night.reel.trailerEnded(.finished)
            await night.wait(2)
        }
        precondition(night.reel.isRolling && !night.reel.keepsAwake, "let tvOS sleep after an idle hour")
        precondition(night.log.count == 50, "keep changing titles as long as Home remains on screen")
        night.reel.viewerMoved()
        await night.wait(20)
        precondition(night.log.count == 51 && !night.reel.isRolling, "the remote restores ordinary rotation")
        await night.play()
        precondition(night.reel.keepsAwake, "a new interaction renews the awake interval")
        night.reel.setActive(false)
        precondition(!night.reel.keepsAwake && !night.reel.isRolling && night.clock.pendingSleeps == 0,
                     "leaving Home releases the screen and every timer")
        print("PASS current titles only, empty lists and an hour without the remote")
    }

    @MainActor static func kinds() {
        func kind(_ title: String, _ catalog: String = "x") -> HomeReel.Kind? { HomeReel.kind(title: title, catalog: catalog) }
        for name in ["Trending Movies", "Popular - Shows", "TMDB: Trending this week", "Hot right now"] {
            precondition(kind(name) == .trending, name)
        }
        for name in ["New Movies", "Latest Shows", "Recently added", "Now Playing", "NEW on TV"] { precondition(kind(name) == .new, name) }
        for name in ["Featured Movies", "Top Rated", "Newsroom", "Hotel shows", "Popularis"] { precondition(kind(name) == nil, name) }
        precondition(kind("Populaires", "top") == .trending && kind("Nouveautés", "year") == .new, "the id of the built-in lists")
        precondition(HomeReel.kind(title: "Tendances films", catalog: "x", localized: { $0 == "Trending" ? "Tendances" : $0 }) == .trending)
        print("PASS trending and new lists by name")
    }

    @MainActor static func main() async {
        kinds()
        await pictures()
        await trailers()
        await misses()
        await owners()
    }
}

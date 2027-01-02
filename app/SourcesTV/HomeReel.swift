import SwiftUI
import UIKit

/// Home moves on by itself while the remote rests: another title every twenty seconds. A moving trailer keeps its
/// title until it has ended, and the next title follows with its own. The remote takes the page back at any time.
@MainActor final class HomeReel: ObservableObject {
    enum End { case finished, unavailable }
    /// What a title can play: nothing, a clip that may be cut short, or its whole trailer.
    enum Trailer: Int { case none, short, whole }

    static let stay: Duration = .seconds(20)
    /// How long the faded page waits for the next trailer to move.
    static let patience: Duration = .seconds(12)
    /// The next title is looked up this long after the last change, or as soon as a trailer moves.
    static let lookAhead: Duration = .seconds(6)
    /// Titles without a trailer that may follow one another before the page comes back.
    static let misses = 5
    /// Nobody has touched the remote for this long, so the screen saver of the system may have the screen.
    static let rest: Duration = .seconds(60 * 60)

    /// One list for each kind of title: Continue Watching, what is trending and what is new.
    var titles: () -> [[FocusedHero]] = { [] }
    var shown: () -> FocusedHero? = { nil }
    var show: (FocusedHero) -> Void = { _ in }
    /// Loads what the next title needs.
    var prepare: (FocusedHero) async -> Trailer = { _ in .none }
    /// A dialog over Home keeps the page as it is.
    var mayMove: () -> Bool = { true }

    /// A trailer has moved and another one follows it. The page stays faded in between.
    @Published private(set) var isRolling = false
    @Published private(set) var keepsAwake = false

    private let timer: MainQueueTimer.Start
    private var active = false
    /// Off as well once nobody has touched the remote for an hour.
    private var running = false
    private var moving = false
    private var missed = 0
    private var turn = 0
    private var seen: Set<String> = []
    /// The best title found for the next turn.
    private var next: (hero: FocusedHero, trailer: Trailer)?
    /// Several titles were tried for it, because a trailer is to follow a trailer.
    private var searched = false
    private var step: DispatchWorkItem?
    private var ahead: DispatchWorkItem?
    private var resting: DispatchWorkItem?
    private var preparing: Task<Void, Never>?

    init(timer: @escaping MainQueueTimer.Start = MainQueueTimer.start) {
        self.timer = timer
    }

    func setActive(_ wanted: Bool) {
        guard active != wanted else { return }
        active = wanted
        if wanted { begin() } else { stop() }
    }

    /// The remote moved or another title took the page. It stays for its full time.
    func viewerMoved() {
        guard active else { return }
        begin()
    }

    func trailerMoves(_ now: Bool) {
        guard running, moving != now else { return }
        moving = now
        if now {
            missed = 0
            setRolling(true)
            step?.cancel()
            lookAhead()
        } else {
            // It may be buffering. The page waits a moment for it, as it does for the next trailer.
            arm()
        }
    }

    /// Only for the title on the page.
    func trailerEnded(_ end: End) {
        guard running else { return }
        let hasMoved = moving
        moving = false
        if end == .finished, hasMoved {
            setRolling(true)
            advance()
        } else if isRolling {
            miss()
        }
    }

    // MARK: The clock

    private func begin() {
        running = true
        missed = 0
        setRolling(false)
        resting?.cancel()
        resting = timer(Self.rest) { [weak self] in
            // Let tvOS put the screen to sleep without freezing a visible Home.
            self?.resting = nil
            self?.keepsAwake = false
        }
        if !moving { arm() }
    }

    private func stop() {
        for work in [step, ahead, resting] { work?.cancel() }
        step = nil
        ahead = nil
        resting = nil
        preparing?.cancel()
        preparing = nil
        next = nil
        searched = false
        running = false
        moving = false
        setRolling(false)
    }

    private func setRolling(_ now: Bool) {
        if isRolling != now { isRolling = now }
        let hold = now && resting != nil
        if keepsAwake != hold { keepsAwake = hold }
    }

    private func arm() {
        step?.cancel()
        step = timer(isRolling ? Self.patience : Self.stay) { [weak self] in
            guard let self, !self.moving else { return }
            if self.isRolling { self.miss() } else { self.advance() }
        }
        ahead?.cancel()
        ahead = timer(Self.lookAhead) { [weak self] in self?.lookAhead() }
    }

    private func miss() {
        missed += 1
        if missed > Self.misses { setRolling(false) }
        // The page comes back to the title it shows, which then stays for its full time.
        if isRolling { advance() } else { arm() }
    }

    private func advance() {
        guard mayMove(), let hero = take() else { return arm() }
        show(hero)
        arm()
    }

    // MARK: The next title

    private func key(_ hero: FocusedHero) -> String { hero.type + ":" + hero.id }

    /// A title that was hidden, removed or belongs to another viewer since it was chosen is not shown.
    private func take() -> FocusedHero? {
        let lists = titles()
        let ready = next.map { key($0.hero) }
        next = nil
        searched = false
        // As the lists have it now: its progress or its art may have changed meanwhile.
        if let ready, ready != shown().map(key), let hero = lists.joined().first(where: { key($0) == ready }) { return hero }
        return pick(from: lists)
    }

    enum Kind { case trending, new }

    /// What a catalogue holds, from the words on its row or the id the add-on gave it. The built-in catalogue calls
    /// its popular titles "top" and its new ones "year".
    static func kind(title: String, catalog: String, localized: (String) -> String = { $0 }) -> Kind? {
        func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let found = Set(words(title) + words(catalog))
        func names(_ terms: [String]) -> Bool {
            terms.contains { term in [term, localized(term)].contains { !words($0).isEmpty && found.isSuperset(of: words($0)) } }
        }
        if names(["New", "Latest", "Recent", "Recently", "Now Playing"]) || catalog == "year" { return .new }
        return names(["Trending", "Popular", "Hot"]) || catalog == "top" ? .trending : nil
    }

    /// One title of each list in turn, in no fixed order, and none twice before all have had their turn.
    private func pick(from lists: [[FocusedHero]]) -> FocusedHero? {
        let lists = lists.filter { !$0.isEmpty }
        let current = shown().map(key)
        for _ in 0..<2 {
            for offset in lists.indices {
                let index = (turn + offset) % lists.count
                let open = lists[index].filter { !seen.contains(key($0)) && key($0) != current }
                guard let hero = open.randomElement() else { continue }
                turn = index + 1
                seen.insert(key(hero))
                return hero
            }
            seen.removeAll()
        }
        return nil
    }

    private func lookAhead() {
        guard running, preparing == nil, next == nil || isRolling && !searched else { return }
        let lists = titles()
        preparing = Task { [weak self] in
            var tried: Set<String> = []
            for _ in 0..<Self.misses {
                // A short list comes round again.
                guard let self, let hero = self.pick(from: lists), tried.insert(self.key(hero)).inserted else { break }
                let trailer = await self.prepare(hero)
                guard !Task.isCancelled else { return }
                if self.next.map({ trailer.rawValue > $0.trailer.rawValue }) ?? true { self.next = (hero, trailer) }
                // Between pictures every title is as good as another.
                self.searched = trailer == .whole || self.isRolling
                if trailer == .whole || !self.isRolling { break }
            }
            self?.preparing = nil
        }
    }
}

extension TrailerAutoplay {
    /// The viewer's choices, for a lookup that runs before its preview is on the page.
    static func chosen(_ defaults: UserDefaults = .standard) -> TrailerAutoplay {
        TrailerAutoplay(order: defaults.string(forKey: "stremiox.trailerAutoplayOrder").flatMap(Order.init) ?? .any,
                        teasersOnly: defaults.bool(forKey: "stremiox.trailerAutoplayTeasersOnly"),
                        sound: defaults.object(forKey: "stremiox.trailerAutoplaySound") as? Bool ?? true)
    }
}

/// Runs the reel for as long as Home is what the viewer sees, and keeps the screen saver away while trailers follow
/// one another. It draws nothing.
struct HomeReelHost: ViewModifier {
    let reel: HomeReel
    let enabled: Bool
    let titles: () -> [[FocusedHero]]
    @EnvironmentObject private var presenter: PlayerPresenter
    @Environment(\.ambientShowing) private var ambientShowing
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage(VisualEffects.backdropKey) private var backdropChoice = VisualEffects.auto
    @State private var holdsIdle = false

    private var active: Bool {
        enabled && !ambientShowing && !voiceOver && presenter.request == nil
            && VisualEffects.backdrop(stored: backdropChoice, reduced: PerformanceMode.reduced) != .off
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: active, initial: true) { _, now in run(now) }
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                // Artwork and list updates also report focus while nobody touches the remote.
                guard let update = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                      !update.focusHeading.isEmpty else { return }
                reel.viewerMoved()
            }
            .onReceive(reel.$keepsAwake) { hold($0) }
            .onDisappear {
                run(false)
                hold(false)
            }
    }

    private func run(_ wanted: Bool) {
        // Held only while it runs, because the list belongs to the page that owns the reel.
        reel.titles = wanted ? titles : { [] }
        reel.setActive(wanted)
    }

    private func hold(_ wanted: Bool) {
        guard wanted != holdsIdle else { return }
        holdsIdle = wanted
        if wanted || !FullscreenPlaybackGate.shared.playerActive {
            UIApplication.shared.isIdleTimerDisabled = wanted
        }
    }
}

/// With the page faded, Select opens the title on the screen and not the card or button that still holds the remote.
struct HomeReelSelect: ViewModifier {
    @ObservedObject var focus: FocusedItemModel
    let open: (FocusedHero) -> Void
    @Environment(\.trailerChromeReceded) private var receded
    /// The press that brings the page back arrives before the tap it belongs to.
    @State private var faded = false

    func body(content: Content) -> some View {
        content
            .highPriorityGesture(TapGesture().onEnded {
                if let hero = focus.unheldHero { open(hero) }
            }, including: faded && focus.unheldHero != nil ? .gesture : .subviews)
            .task(id: receded) {
                if !receded { do { try await Task.sleep(for: .milliseconds(700)) } catch { return } }
                faded = receded
            }
    }
}

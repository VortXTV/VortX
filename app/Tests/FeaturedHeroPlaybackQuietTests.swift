// Executable behavior proof that the ambient featured hero stays still while a fullscreen player covers it.
//
//   scripts/test-featured-hero-playback-quiet.sh
//
// Compiles the REAL FeaturedHeroModel.swift and the REAL FullscreenPlaybackGate.swift with small value stubs
// for the catalog types the seed builders read. A manual Clock is injected into the model, so the 12 s rotation,
// the interaction resume and the seed debounce are stepped by the test and no case waits on wall time. Item ids
// carry no `tt` prefix and no meta add-on is configured, so enrichment finds no endpoint and nothing touches the
// network.

import Combine
import Foundation

// MARK: - Value stubs for the catalog types FeaturedHeroItem's seed builders read

enum CoreStream {
    struct Trailer: Decodable, Sendable {
        let ytId: String?
        let url: String?
    }
}

struct CoreDescriptor {
    let transportUrl: String
    let providesMeta: Bool
}

struct CoreMeta {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let description: String?
    let releaseInfo: String?
    let imdbRating: String?
    let genres: [String]?
}

struct CoreCWItem {
    let id: String
    let type: String
    let name: String
    let poster: String?
}

struct RailItem {
    let id: String
    let type: String
    let name: String
    let poster: String?
    let background: String?
    let description: String?
    let releaseInfo: String?
    let imdbRating: String?
    let genres: [String]?
}

enum PosterArtwork {
    static func metahubLogo(forID id: String) -> String? { nil }
}

enum TMDBClient {
    static var trailerLanguageBaseCode: String { "en" }
}

enum StremioServer {
    static var trailerResolverBase: String { "https://fixture.invalid" }
}

// MARK: - Manual clock

/// A `Clock` whose time only moves when the test calls `advance(by:)`. Sleepers resume in deadline order once
/// the clock passes them; a cancelled sleeper is removed and throws, exactly like `ContinuousClock`.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        let offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: UInt64
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []
    private var cancelledBeforeSleep: Set<UInt64> = []
    private var nextID: UInt64 = 0

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    /// Timers the model currently has armed on this clock.
    var pendingSleeps: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id: UInt64 = lock.withLock {
            nextID &+= 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                if cancelledBeforeSleep.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if deadline <= current {
                    lock.unlock()
                    continuation.resume()
                } else {
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            if let index = sleepers.firstIndex(where: { $0.id == id }) {
                let sleeper = sleepers.remove(at: index)
                lock.unlock()
                sleeper.continuation.resume(throwing: CancellationError())
            } else {
                cancelledBeforeSleep.insert(id)
                lock.unlock()
            }
        }
    }

    func advance(by duration: Duration) {
        lock.lock()
        current = current.advanced(by: duration)
        let now = current
        let due = sleepers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
        sleepers.removeAll { $0.deadline <= now }
        lock.unlock()
        for sleeper in due { sleeper.continuation.resume() }
    }
}

// MARK: - Cases

@MainActor
private final class PageCountRecorder {
    private(set) var values: [Int] = []
    private var subscription: AnyCancellable?
    init(_ model: FeaturedHeroModel) {
        subscription = model.$pageCount.dropFirst().sink { [weak self] value in
            MainActor.assumeIsolated { self?.values.append(value) }
        }
    }
    func reset() { values.removeAll() }
}

/// Unbuffered, so the passing steps before a failure stay visible when the runner aborts.
private func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

private func require(_ condition: Bool, _ message: String) {
    guard condition else { fatalError("FAIL: \(message)") }
    emit("ok: \(message)")
}

@main
@MainActor
private enum FeaturedHeroPlaybackQuietCases {
    static func item(_ id: String) -> FeaturedHeroItem {
        FeaturedHeroItem(id: id, type: "movie", name: id, poster: nil, backdrop: nil, logo: nil,
                         description: nil, releaseInfo: nil, runtime: nil, imdbRating: nil, genres: [],
                         trailerYouTubeID: nil, defaultVideoId: nil)
    }

    static func items(_ ids: String...) -> [FeaturedHeroItem] { ids.map(item) }

    /// Let sleepers the clock just resumed hop back to the main actor and finish their tick.
    static func settle() async {
        for _ in 0..<40 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
    }

    static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    static func main() async {
        let gate = FullscreenPlaybackGate.shared

        // Control: the injected clock drives the real rotation loop.
        let clock = ManualClock()
        let model = FeaturedHeroModel(clock: clock)
        let recorder = PageCountRecorder(model)
        model.seed(items("a", "b", "c"), reduceMotion: false)
        require(model.hero != nil && model.pageCount == 3, "seed fills the billboard with the three-item pool")
        require(await waitUntil { clock.pendingSleeps == 1 }, "rotation waits on the injected clock")
        let firstPage = model.page
        clock.advance(by: .seconds(12))
        require(await waitUntil { model.page != firstPage }, "control: one 12 s tick rotates the hero")

        // Audible previews hold the automatic carousel but leave deliberate paging alone.
        let previewPage = model.page
        model.setAudiblePreview(true)
        require(await waitUntil { clock.pendingSleeps == 1 }, "an audible preview shares the existing timer")
        for _ in 0..<3 {
            clock.advance(by: .seconds(12))
            await settle()
            require(model.page == previewPage, "a playing preview keeps its title through rotation")
        }
        model.setAudiblePreview(false)
        clock.advance(by: .seconds(12))
        require(await waitUntil { model.page != previewPage }, "the end of a preview releases the carousel")
        let userPage = model.page
        model.setAudiblePreview(true)
        model.step(by: 1)
        require(userPage != model.page, "an explicit swipe overrides the preview hold")
        // Leave the preview active to exercise retirement when the full-screen gate closes.

        // A fullscreen player covers the screen: no timer survives and no interval moves the hero.
        let player = UUID()
        gate.playerDidAppear(player)
        let frozenHero = model.hero?.id
        let frozenPage = model.page
        require(clock.pendingSleeps == 0, "no rotation timer stays armed while a player is up")
        // A tap that launches playback can land just after the gate closes (Continue Watching notes the
        // interaction): it must not arm the inactivity resume timer behind the player.
        model.noteInteraction()
        await settle()
        require(clock.pendingSleeps == 0, "an interaction under the player arms no resume timer")
        for _ in 0..<10 {
            clock.advance(by: .seconds(12))
            await settle()
        }
        require(model.hero?.id == frozenHero && model.page == frozenPage,
                "ten rotation intervals under the player never move the hero")

        // Screens keep offering pools while the player is up. They are held, not shuffled in or debounced.
        recorder.reset()
        model.seed(items("d", "e"), reduceMotion: false)
        model.seed(items("f", "g", "h", "i"), reduceMotion: false)
        model.seed(items("j", "k", "l"), reduceMotion: false)
        await settle()
        require(clock.pendingSleeps == 0, "seeds under the player arm no debounce or rotation timer")
        require(recorder.values.isEmpty && model.hero?.id == frozenHero,
                "seeds under the player never replace the frozen pool")

        // The player closes: only the newest held pool is applied, exactly once, then rotation resumes.
        gate.playerDidDisappear(player)
        require(await waitUntil { clock.pendingSleeps == 1 }, "close arms one debounced re-seed")
        clock.advance(by: .milliseconds(500))
        require(await waitUntil { recorder.values == [3] }, "close applies only the newest held pool, once")
        require(["j", "k", "l"].contains(model.hero?.id ?? ""), "the billboard shows the newest pool after close")
        require(await waitUntil { clock.pendingSleeps == 1 }, "rotation re-arms after close")
        let resumedPage = model.page
        clock.advance(by: .seconds(12))
        require(await waitUntil { model.page != resumedPage }, "rotation resumes on the injected clock after close")

        // Unchanged content across playback: close re-arms rotation without reshuffling or re-showing.
        let sameClock = ManualClock()
        let same = FeaturedHeroModel(clock: sameClock)
        let sameRecorder = PageCountRecorder(same)
        same.seed(items("m", "n", "o"), reduceMotion: false)
        require(await waitUntil { sameClock.pendingSleeps == 1 }, "unchanged-content model starts rotating")
        let shown = same.hero?.id
        sameRecorder.reset()
        let secondPlayer = UUID()
        gate.playerDidAppear(secondPlayer)
        require(sameClock.pendingSleeps == 0, "unchanged-content model freezes under the player")
        gate.playerDidDisappear(secondPlayer)
        require(same.hero?.id == shown && sameRecorder.values.isEmpty,
                "unchanged-content close keeps the visible hero and does not reshuffle the pool")
        require(await waitUntil { sameClock.pendingSleeps == 1 }, "unchanged-content close re-arms rotation at once")

        // A screen hidden (stopped) before playback stays stopped when the player closes.
        let hiddenClock = ManualClock()
        let hidden = FeaturedHeroModel(clock: hiddenClock)
        hidden.seed(items("p", "q"), reduceMotion: false)
        require(await waitUntil { hiddenClock.pendingSleeps == 1 }, "hidden-screen model starts rotating")
        hidden.stop()
        require(hiddenClock.pendingSleeps == 0, "stop retires the hidden screen's timer")
        let thirdPlayer = UUID()
        gate.playerDidAppear(thirdPlayer)
        gate.playerDidDisappear(thirdPlayer)
        await settle()
        require(hiddenClock.pendingSleeps == 0, "a screen hidden before playback does not wake on close")

        emit("ok: featured hero stays still under a fullscreen player and re-seeds once on close")
    }
}

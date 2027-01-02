import Foundation
import CoreGraphics

/// Presentation choices stay local. They never affect source selection, playback buffers or the main player.
struct BrowseRendering: Equatable, Sendable {
    static let lightKey = "vortx.effects.lightweight"
    static let ambientKey = "vortx.effects.ambient"
    static let delayKey = "vortx.effects.trailerDelay"
    static let framingKey = "vortx.effects.trailerFraming"
    static let focalKey = "vortx.effects.trailerFocal"

    let lightweight: Bool

    func decorates(choice: String, savingPower: Bool, accessible: Bool) -> Bool {
        !lightweight && !accessible && choice != "off" && (choice == "always" || !savingPower)
    }

    // Use stable variants across card widths and live window resizes.
    var posterPixels: Int { lightweight ? 480 : 900 }
    var landscapePixels: Int { lightweight ? 720 : 1280 }

    func heroPixels(_ requested: Int, display: Int = 0) -> Int {
        let limit = lightweight ? min(requested, 1280) : requested
        return display > 0 && display < 1280 ? min(display, limit) : limit
    }

    /// A recycled cell cancels this task before entering the loader. Cache peeks remain synchronous.
    @MainActor func readyForArtwork() async -> Bool {
        if lightweight {
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return false }
        }
        return !Task.isCancelled
    }
}

enum TrailerVisibility {
    static func includes(_ frame: CGRect, in window: CGRect?) -> Bool {
        guard !frame.isEmpty, frame.maxY > 0, frame.maxX > 0 else { return false }
        guard let window else { return true }
        return !frame.intersection(window).isEmpty
    }
}

struct TrailerTiming: Hashable, Sendable {
    private let seconds: Int?

    init(_ raw: String) {
        seconds = ["1", "3", "5", "10"].contains(raw) ? Int(raw) : nil
    }

    /// Home on TV runs its own live-focus debounce. All other surfaces wait in the resolver task.
    func beforeRequest(homeTV: Bool) -> Duration { .seconds(seconds ?? (homeTV ? 1 : 0)) }

    /// Auto lets a clip settle for a moment before it is shown. A custom wait is paid only once.
    func revealDelay(tv: Bool) -> TimeInterval { seconds == nil ? (tv ? 0.8 : 0.4) : 0 }
}

/// Short waits for remote focus. A suspended task needs a shared task thread to resume, even on the main actor,
/// and for the first minute after a launch those can all be busy, which made a 3 second wait take up to 8.
/// A main queue callback needs none, so keep the work in the action and do not await it.
@MainActor enum MainQueueTimer {
    /// Cancelling the item keeps the action from running.
    typealias Start = @MainActor (Duration, @escaping @MainActor () -> Void) -> DispatchWorkItem

    static func start(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { MainActor.assumeIsolated(action) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay / .seconds(1), execute: work)
        return work
    }
}

/// Which Home card holds the remote. An old cell's departure cannot clear the new cell.
/// A full-window preview temporarily owns focus while its original remote seat is underneath.
@MainActor final class TrailerFocus {
    struct Title: Equatable {
        let id: String
        let type: String
    }

    enum Seat: Equatable {
        /// The tab bar, a Home action or nothing yet. Only a title Home picked itself may preview.
        case resting
        case poster(Title)
        /// A private, tracker, live, server or title-only card. Nothing may preview.
        case withheld
    }

    var onChange: ((Seat) -> Void)?
    private var ticket: UUID?
    private var rowWithholds = false
    private(set) var held = false
    private(set) var seat = Seat.resting {
        didSet { if seat != oldValue { onChange?(seat) } }
    }

    var current: Title? {
        if case .poster(let title) = seat { title } else { nil }
    }

    /// A card that must not preview enters without a title.
    func enter(_ title: Title?) -> UUID {
        let next = UUID()
        ticket = next
        seat = title.map(Seat.poster) ?? .withheld
        return next
    }

    /// Some rows draw their own cards, so the row reports the remote for them. A poster outranks its row.
    func withhold(_ active: Bool) {
        rowWithholds = active
        vacate()
    }

    func owns(_ token: UUID, title: Title) -> Bool {
        ticket == token && current == title
    }

    func leave(_ token: UUID?) {
        guard let token, ticket == token else { return }
        ticket = nil
        vacate()
    }

    func hold() { held = true }

    func release() {
        held = false
        vacate()
    }

    private func vacate() {
        if ticket == nil, !held { seat = rowWithholds ? .withheld : .resting }
    }
}

struct TrailerFraming: Equatable, Sendable {
    let mode: String
    let focal: String

    /// The video plane is aspect-correct. Only the overflowing axis can pan.
    func frame(video: CGSize, viewport: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0, video.width.isFinite, video.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return CGRect(origin: .zero, size: viewport) }
        let x = viewport.width / video.width, y = viewport.height / video.height
        let fit = mode == "fit"
        let scale = fit ? min(x, y) : max(x, y) * (mode == "zoom" ? 1.2 : 1)
        let width = video.width * scale, height = video.height * scale
        let horizontal: CGFloat = fit ? 0.5 : focal == "left" ? 0 : focal == "right" ? 1 : 0.5
        let vertical: CGFloat = fit ? 0.5 : focal == "top" ? 0 : focal == "bottom" ? 1 : 0.5
        return CGRect(x: (viewport.width - width) * horizontal, y: (viewport.height - height) * vertical,
                      width: width, height: height)
    }
}

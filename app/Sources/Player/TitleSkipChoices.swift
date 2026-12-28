import Foundation
import CryptoKit

extension TitleSkipRules {
    // A suffix of the profile key inherits its sign-out, profile deletion and backup exclusions.
    fileprivate static func prefix(_ profile: UUID, owner: String) -> String {
        let scope = SHA256.hash(data: Data("\(owner)|\(profile.uuidString)".utf8))
        return AutoSkipKinds.introKey(profile) + ".titleChoices.v1." + Data(scope).base64EncodedString() + "."
    }

    @MainActor static func forget(profile: UUID, owner: String, in defaults: UserDefaults = .standard) {
        let prefix = prefix(profile, owner: owner)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Actions belong to the precise admitted run, even though another episode may read the same choice.
/// The player supplies its validated catalogue lookup, never its URL, filename, display title or playhead.
struct TitleSkipSlot<Load: Hashable & Sendable>: Equatable {
    let run: SkipLookupRequestOwner<Load>
    let profile: UUID
    let key: String
    var series: Bool { run.episode != nil }

    init?(run: SkipLookupRequestOwner<Load>?, profile: UUID?, owner: String?) {
        guard let run, let profile, let owner, !owner.isEmpty, owner.utf8.count <= 64,
              (1...604800).contains(run.durationSeconds), run.metaId.utf8.count <= 48 else { return nil }
        let anime = run.metaId.hasPrefix("mal:") || run.metaId.hasPrefix("kitsu:")
        if anime {
            let number = run.metaId.split(separator: ":", omittingEmptySubsequences: false)
            guard number.count == 2, (1...10).contains(number[1].utf8.count),
                  number[1].utf8.allSatisfy({ (48...57).contains($0) }),
                  let id = Int32(number[1]), id > 0, run.episode != nil, run.season == nil || run.season == 1 else { return nil }
        } else {
            guard TheIntroDBV4.supports(metaId: run.metaId), (run.season == nil) == (run.episode == nil) else { return nil }
        }
        if let season = run.season, !(0...1000).contains(season) { return nil }
        if let episode = run.episode, !(1...10000).contains(episode) { return nil }
        let type = run.episode == nil ? "movie" : "series"
        let digest = SHA256.hash(data: Data("\(owner)|\(profile.uuidString)|\(type)|\(run.metaId)".utf8))
        self.run = run
        self.profile = profile
        key = TitleSkipRules.prefix(profile, owner: owner) + Data(digest).base64EncodedString()
    }

    @MainActor func read(in defaults: UserDefaults = .standard) -> TitleSkipRules? {
        guard let saved = defaults.object(forKey: key) else { return TitleSkipRules() }
        guard let data = saved as? Data, data.count <= 1024 else { return nil }
        return try? JSONDecoder().decode(TitleSkipRules.self, from: data)
    }

    @MainActor func save(_ rules: TitleSkipRules, replacing old: TitleSkipRules?, current: Self?,
                         in defaults: UserDefaults = .standard) -> Bool {
        guard self == current, read(in: defaults) == old else { return false }
        if rules == TitleSkipRules() { defaults.removeObject(forKey: key) }
        else if old != nil, let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: key) }
        else { return false }
        return read(in: defaults) == rules
    }
}

/// Touch, keyboard and remote use the same explicit choices. Reviewing the menu never enables Auto.
enum TitleSkipMenu {
    enum Action: Equatable {
        case mode(SkipSegment.Kind, TitleSkipRules.Mode), button(SkipSegment.Kind), agreement, reset, skip(SkipSegment)

        func applying(to rules: TitleSkipRules) -> TitleSkipRules {
            var next = rules
            switch self {
            case .mode(let kind, let mode): next[kind].mode = mode
            case .button(let kind): next[kind].showButton.toggle()
            case .agreement: next.requireAgreement.toggle()
            case .reset: return TitleSkipRules()
            case .skip: break
            }
            return next
        }
    }

    struct Item {
        let id: String
        let label: String
        var detail = ""
        var selected = false
        var action: Action?
    }

    static let title = String(localized: "Skip preferences")
    static let unavailable = Item(id: "skip.unavailable", label: String(localized: "Reopen skip preferences for the current video."))
    static let failed = Item(id: "skip.failed", label: String(localized: "Couldn’t save skip preferences. Try again."))
    static let reset = Item(id: "skip.reset", label: String(localized: "Reset this title"), action: .reset)
    static let damaged = Item(id: "skip.damaged", label: String(localized: "Saved choices are unreadable. Reset this title to continue."))

    private static func clock(_ time: Double) -> String {
        let total = Int(time)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func preview(_ span: SkipSegment, timeline: SkipTimeline, pending: Bool, strict: Bool) -> String {
        let times = "\(clock(span.start))–\(clock(span.end))"
        let status: String
        if pending { status = String(localized: "Checking timings") }
        else {
            switch timeline.evidence(for: span) {
            case .confirmed: status = String(localized: "Timings agree")
            case .single: status = strict ? String(localized: "One source · manual only") : String(localized: "One source")
            case .conflict: status = String(localized: "Timings disagree · manual only")
            case .unsupported: status = String(localized: "Unverified · manual only")
            }
        }
        return "\(times) · \(status)"
    }

    static func items(series: Bool, kinds: AutoSkipKinds, delay: Double, timeline: SkipTimeline,
                      pending: Bool, manual: SkipSegment?) -> [Item] {
        var rows = [Item(id: "skip.scope", label: series
            ? String(localized: "This series · this profile and device")
            : String(localized: "This film · this profile and device"))]
        if let manual {
            rows.append(Item(id: "skip.now.\(manual.kind.rawValue)", label: manual.skipNowLabel,
                             detail: clock(manual.end), action: .skip(manual)))
        }
        rows.append(Item(id: "skip.agreement", label: String(localized: "Require agreement"),
                         detail: kinds.title.requireAgreement ? String(localized: "On") : String(localized: "Off"),
                         action: .agreement))
        rows.append(Item(id: "skip.explanation", label: String(localized: "Auto needs a chapter and an exact match within 2s when required.")))
        rows.append(Item(id: "skip.cancel", label: String(localized: "Hiding a button keeps the countdown and Cancel available.")))
        for kind in [SkipSegment.Kind.intro, .recap, .credits] {
            let key = "skip.\(kind.rawValue)"
            let title: String
            let button: String
            switch kind {
            case .intro: title = String(localized: "Intro"); button = String(localized: "Show intro button")
            case .recap: title = String(localized: "Recap"); button = String(localized: "Show recap button")
            case .credits: title = String(localized: "Credits"); button = String(localized: "Show credits button")
            case .preview: continue
            }
            let choice = kinds.title[kind]
            let spans = timeline.segments.filter { $0.kind == kind }
            if spans.isEmpty {
                let status = pending ? String(localized: "Checking timings") : String(localized: "No timing for this video")
                rows.append(Item(id: key + ".timing", label: "\(title) · \(status)"))
            }
            for (i, span) in spans.enumerated() {
                let status = preview(span, timeline: timeline, pending: pending, strict: kinds.title.requireAgreement)
                rows.append(Item(id: key + ".timing.\(i)", label: "\(title) · \(status)"))
            }
            let inherited = (kind == .credits || (kind == .intro ? kinds.intro : kinds.recap)) && delay > 0
            for mode in TitleSkipRules.Mode.allCases {
                let text: String
                switch mode {
                case .inherit: text = inherited ? String(localized: "Use default · Auto") : String(localized: "Use default · Ask")
                case .automatic:
                    let seconds = delay > 0 ? Int(delay) : AutoSkipSettings.defaultDelaySeconds
                    text = String(localized: "Auto after \(seconds)s")
                case .ask: text = String(localized: "Ask")
                case .never: text = String(localized: "Never")
                }
                rows.append(Item(id: key + "." + mode.rawValue, label: "\(title) · \(text)",
                                 selected: mode == choice.mode, action: .mode(kind, mode)))
            }
            if choice.mode != .never {
                rows.append(Item(id: key + ".button", label: button,
                                 detail: choice.showButton ? String(localized: "On") : String(localized: "Off"),
                                 action: .button(kind)))
            }
        }
        if kinds.title != TitleSkipRules() { rows.append(reset) }
        return rows
    }
}

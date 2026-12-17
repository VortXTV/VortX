import Combine
import CoreFoundation
import CryptoKit
import Foundation

/// History-based suggestions have separate local consent from the device's shared row layout.
@MainActor final class HomeTaste: ObservableObject {
    static let shared = HomeTaste()
    @Published private(set) var revision = 0
    private var cached: (input: HomeProjection.Suggestions, trial: Bool, result: [HomeProjection.Selection])?

    private var observations = Set<AnyCancellable>()

    private init() {
        // A short picker, key or visibility change can begin and end within one view update.
        // Retire the old grant synchronously, even when the final value is unchanged.
        func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
            publisher.dropFirst().sink { [weak self] _ in self?.revision &+= 1 }.store(in: &observations)
        }
        let profiles = ProfileStore.shared
        observe(profiles.$activeID.removeDuplicates())
        observe(profiles.$pickedThisLaunch)
        // A second adult can open the cold-launch picker without changing the selected ID.
        struct Member: Equatable {
            let id: UUID
            let isKids: Bool
        }
        observe(profiles.$profiles.map { $0.map { Member(id: $0.id, isKids: $0.isKids) } }.removeDuplicates())
        observe(HomeRailPreferences.shared.$hidden.map {
            $0.intersection([HomeRail.topPicks.rawValue, HomeRail.becauseYouWatched.rawValue])
        }.removeDuplicates())
        observe(ApiKeys.shared.$tmdb.map { SHA256.hash(data: Data($0.utf8)) }.removeDuplicates())
    }

    struct Viewer: Equatable {
        fileprivate let profile: UUID
        fileprivate let target: PlaybackMutationTarget
        fileprivate let key: String
    }

    struct Permit: Equatable {
        fileprivate let viewer: Viewer
        fileprivate let revision: Int
        fileprivate let rail: HomeRail

        @MainActor func current() -> Bool {
            HomeTaste.shared.permit(rail, profile: viewer.profile) == self
        }
    }

    var viewer: Viewer? {
        let profiles = ProfileStore.shared
        guard !profiles.needsPicker, let profile = profiles.active, !profile.isKids,
              !ProfileStore.activeIsKids() else { return nil }
        let target = PlaybackMutationTarget.capture(core: .shared)
        guard case .native(let binding?) = target, binding.profileID == profile.id,
              target.stillOwnsCurrentContext(core: .shared), !binding.credential.namespace.isEmpty else { return nil }
        let name = binding.credential.namespace + "/" + profile.id.uuidString
        let hash = Data(SHA256.hash(data: Data(name.utf8))).base64EncodedString()
        return Viewer(profile: profile.id, target: target, key: "vortx.local.homeTaste.v1." + hash)
    }

    func enabled(_ viewer: Viewer) -> Bool {
        guard self.viewer == viewer, let value = UserDefaults.standard.object(forKey: viewer.key) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    func setEnabled(_ on: Bool, for viewer: Viewer) {
        guard self.viewer == viewer else { return }
        if on { UserDefaults.standard.set(true, forKey: viewer.key) }
        else { UserDefaults.standard.removeObject(forKey: viewer.key) }
        cached = nil
        revision &+= 1
    }

    func permit(_ rail: HomeRail, profile: UUID?) -> Permit? {
        guard !HomeRailPreferences.shared.isHidden(rail), let viewer, viewer.profile == profile,
              enabled(viewer) else { return nil }
        return Permit(viewer: viewer, revision: revision, rail: rail)
    }

    struct Visible {
        var top: [MetaPreview] = []
        var watched: CuratedCollection?
    }

    /// Compare only loaded, visible pins. The source rows remain intact when a pin is hidden or removed.
    func visible(top: [MetaPreview], watched: CuratedCollection?, interests: [MetaPreview],
                 editorial: [CuratedCollection] = [], order: [HomeRail]) -> Visible {
        let top = HomeRailPreferences.shared.isHidden(.topPicks) ? [] : top
        let watched = HomeRailPreferences.shared.isHidden(.becauseYouWatched) ? nil : watched
        guard !top.isEmpty || watched?.items.isEmpty == false, let viewer, enabled(viewer) else { return Visible() }
        let watchedFirst = order.first { $0 == .topPicks || $0 == .becauseYouWatched } == .becauseYouWatched
        func key(_ preview: MetaPreview) -> String? { HomeProjection.identity(type: preview.type, id: preview.id) }
        var pinned = Set<String>()
        if order.contains(.forYou), !HomeRailPreferences.shared.isHidden(.forYou) {
            pinned.formUnion(interests.lazy.compactMap(key))
        }
        if order.contains(.editorialCollections), !HomeRailPreferences.shared.isHidden(.editorialCollections) {
            for collection in editorial { pinned.formUnion(collection.items.lazy.compactMap(key)) }
        }
        let input = HomeProjection.suggestions(top: top.map(key), watched: watched?.items.map(key) ?? [],
                                               watchedFirst: watchedFirst, pinned: pinned)
        // Local ranking only. The runtime must return the exact host selection or the host wins.
        let trial = RemoteConfig.snapshot.isFeatureOn("homeProjection", default: true)
        if cached?.input != input || cached?.trial != trial {
            let grant = revision
            let result = HomeProjection.project(viewerEligible: true, tasteEnabled: true,
                                                excluded: input.excluded, rows: input.rows, trial: trial, query: Self.query)
            guard grant == revision, enabled(viewer) else { return Visible() }
            cached = (input, trial, result)
        }
        var visible = Visible()
        for row in cached?.result ?? [] {
            if row.slot == (watchedFirst ? 1 : 0) {
                visible.top = row.items.map { top[$0] }
            } else if let watched {
                // The first card is the one tied to the named seed. An earlier row may have taken it.
                let title = row.items.contains(0) ? watched.title : String(localized: "Because You Watched")
                visible.watched = CuratedCollection(id: watched.id, title: title,
                                                    items: row.items.map { watched.items[$0] })
            }
        }
        return visible
    }

    nonisolated static func query(_ input: [String: Any]) -> [HomeProjection.Selection]? {
        guard let data = SourcePolicy.resolve(action: "homeProjection", input: input)?["result"] else { return nil }
        return try? decode(data)
    }

    nonisolated static func decode(_ data: Data) throws -> [HomeProjection.Selection] {
        typealias JSON = OwnerHistoryExactJSON
        func slot(_ bytes: Data) throws -> Int {
            let text = String(decoding: bytes, as: UTF8.self)
            guard let number = UInt32(text), String(number) == text else { throw JSON.Failure.missing }
            return Int(number)
        }
        let result = try JSON.Object(data)
        guard result.fields.count == 1 else { throw JSON.Failure.missing }
        return try JSON.array(result.required("rows")).map { value in
            let row = try JSON.Object(value)
            guard row.fields.count == 2 else { throw JSON.Failure.missing }
            return try HomeProjection.Selection(slot(row.required("slot")), JSON.array(row.required("items")).map(slot))
        }
    }
}

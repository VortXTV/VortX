import Combine
import Foundation

// Compiled by scripts/test-for-you-model.sh as main.swift beside the real ForYouRowsModel.swift,
// ForYouInterests.swift and ForYouDiscover.swift, with a recording TMDB fake in place of TMDBClient.

enum TMDBClient {
    @MainActor static var calls: [String] = []
    @MainActor static var empty = false
    @MainActor static func ruleTitles(movieQuery: String?, tvQuery: String?, limit: Int = 20) async -> [MetaPreview] {
        calls.append("rule:\(movieQuery ?? "-")|\(tvQuery ?? "-")")
        await Task.yield()
        return empty ? [] : (1...5).map { MetaPreview(id: "tt\(calls.count)\($0)", type: "movie", name: "T\($0)", poster: nil, posterShape: nil, popularity: nil) }
    }
    @MainActor static func personTopTitles(id: Int, limit: Int = 20) async -> [MetaPreview] {
        calls.append("person:\(id)")
        await Task.yield()
        return empty ? [] : (1...3).map { MetaPreview(id: "tp\(id)\($0)", type: "movie", name: "P\($0)", poster: nil, posterShape: nil, popularity: nil) }
    }
}

var failures = 0
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    checks += 1
    if !condition() { failures += 1; print("FAIL line \(line): \(message)") }
}

@MainActor func settle(_ model: ForYouRowsModel) async {
    for _ in 0..<200 { await Task.yield() }
    try? await Task.sleep(nanoseconds: 20_000_000)
    for _ in 0..<200 { await Task.yield() }
}

@MainActor func run() async {
    let profile = UUID()
    let interests = ForYouInterests(genres: ["scifi"], people: [ForYouPerson(id: 7, name: "Someone")], decided: true)
    var pinnedRules = SmartCollectionRules()
    pinnedRules.genres = ["drama"]
    pinnedRules.hideWatched = true
    let pinned = SmartCollection.make(name: "Weekend dramas", rules: pinnedRules, home: true)
    let libraryOnly = SmartCollection.make(name: "Library only", rules: SmartCollectionRules(), home: false)
    let model = ForYouRowsModel()

    let homeReadNow = Date()
    model.refresh(profileID: profile, interests: interests, collections: [pinned, libraryOnly], owned: [], watched: [], enabled: true, now: homeReadNow)
    await settle(model)
    expect(model.interestRows.map(\.id) == ["forYou.genre.scifi", "forYou.person.7"], "interest rows follow the plan order")
    expect(model.interestRows.first?.eyebrow == "From your interests", "the reason is shown")
    expect(model.collectionRows.map(\.title) == ["Weekend dramas"], "only collections pinned to Home become rows")
    let fetched = TMDBClient.calls.count
    expect(fetched == 3, "two interest rows and one pinned collection are fetched")

    let visibleInterests = model.interestRows.flatMap(\.items)
    expect(model.currentInterestItems(profileID: profile, interests: interests, now: homeReadNow) == visibleInterests,
           "Home action accepts only the current profile/query rows")
    expect(model.currentInterestItems(profileID: UUID(), interests: interests, now: homeReadNow).isEmpty,
           "Home action cannot borrow a previous profile's rows before observer refresh")
    expect(model.currentInterestItems(profileID: profile, interests: ForYouInterests(genres: ["drama"]), now: homeReadNow).isEmpty,
           "Home action rejects rows from replaced interest choices")
    expect(model.currentInterestItems(profileID: profile, interests: interests, now: homeReadNow.addingTimeInterval(86_400)).isEmpty,
           "Home action rejects stale date-bounded recommendations")
    expect(TMDBClient.calls.count == fetched, "Home ownership checks never start a recommendation fetch")

    // The Top Shelf hand-off is given the rows by its caller and answers only for the inputs they were made for.
    let shelfRows = model.interestRows
    expect(model.interestRowItems(from: shelfRows, profileID: profile, interests: interests, now: homeReadNow)
               == shelfRows.map(\.items), "the shelf hand-off returns the rows it is given, one list per row")
    expect(model.interestRowItems(from: shelfRows, profileID: UUID(), interests: interests, now: homeReadNow).isEmpty,
           "the shelf hand-off gives nothing for another profile")
    expect(model.interestRowItems(from: shelfRows, profileID: nil, interests: interests, now: homeReadNow).isEmpty,
           "the shelf hand-off gives nothing without a profile")
    expect(model.interestRowItems(from: shelfRows, profileID: profile, interests: ForYouInterests(genres: ["drama"]),
                                  now: homeReadNow).isEmpty,
           "the shelf hand-off gives nothing for changed interests")
    expect(model.interestRowItems(from: shelfRows, profileID: profile, interests: interests,
                                  now: homeReadNow.addingTimeInterval(86_400)).isEmpty,
           "the shelf hand-off gives nothing on another day")
    let handedIn = [ForYouRowsModel.Row(id: "forYou.handed", eyebrow: "", title: "", items: [shelfRows[0].items[0]])]
    expect(model.interestRowItems(from: handedIn, profileID: profile, interests: interests, now: homeReadNow)
               == [[shelfRows[0].items[0]]],
           "the shelf hand-off reads the rows it is given, never the model's own")
    expect(TMDBClient.calls.count == fetched, "the shelf hand-off never starts a recommendation fetch")

    let firstScifi = model.interestRows[0].items[0].id
    let firstDrama = model.collectionRows[0].items[0].id
    model.refresh(profileID: profile, interests: interests, collections: [pinned, libraryOnly],
                  owned: [firstScifi], watched: [firstDrama], enabled: true)
    await settle(model)
    expect(TMDBClient.calls.count == fetched, "ownership and watched changes re-filter without refetching")
    expect(!model.interestRows[0].items.contains { $0.id == firstScifi }, "owned titles leave interest rows")
    expect(!model.collectionRows[0].items.contains { $0.id == firstDrama }, "hide watched applies to the pinned row")

    var renamed = pinned
    renamed.name = "Renamed"
    model.refresh(profileID: profile, interests: interests, collections: [renamed], owned: [], watched: [], enabled: true)
    await settle(model)
    expect(TMDBClient.calls.count == fetched, "renaming a collection reuses its results")
    expect(model.collectionRows.map(\.title) == ["Renamed"], "the new name shows")

    model.refresh(profileID: profile, interests: interests, collections: [], owned: [], watched: [], enabled: false)
    expect(model.interestRows.isEmpty && model.collectionRows.isEmpty, "disabled clears every row at once")
    expect(model.currentInterestItems(profileID: profile, interests: interests, now: homeReadNow).isEmpty,
           "Home action cannot retain disabled recommendation rows")

    TMDBClient.empty = true
    let other = UUID()
    model.refresh(profileID: other, interests: interests, collections: [], owned: [], watched: [], enabled: true)
    await settle(model)
    let afterEmpty = TMDBClient.calls.count
    expect(model.interestRows.isEmpty, "an empty fetch shows no rows")
    TMDBClient.empty = false
    model.refresh(profileID: other, interests: interests, collections: [], owned: [], watched: [], enabled: true)
    await settle(model)
    expect(TMDBClient.calls.count == afterEmpty + 2, "an all-empty fetch is retried on the next refresh")
    expect(model.interestRows.count == 2, "the retry fills the rows")

    let collectionModel = ForYouRowsModel()
    let dayOne = ISO8601DateFormatter().date(from: "2026-10-16T12:00:00Z")!
    let dayTwo = dayOne.addingTimeInterval(24 * 60 * 60)
    TMDBClient.empty = true
    collectionModel.refresh(profileID: other, interests: nil, collections: [pinned], owned: [], watched: [], enabled: true, now: dayOne)
    await settle(collectionModel)
    let failedCollectionCalls = TMDBClient.calls.count
    expect(collectionModel.collectionRows.isEmpty, "an empty collection fetch shows no row")
    TMDBClient.empty = false
    collectionModel.refresh(profileID: other, interests: nil, collections: [pinned], owned: [], watched: [], enabled: true, now: dayOne)
    await settle(collectionModel)
    expect(TMDBClient.calls.count == failedCollectionCalls + 1, "same-key collection refresh retries an empty fetch")
    expect(collectionModel.collectionRows.count == 1, "collection retry publishes a recovered row")
    let successfulCollectionCalls = TMDBClient.calls.count
    collectionModel.refresh(profileID: other, interests: nil, collections: [renamed], owned: [], watched: [], enabled: true, now: dayOne)
    await settle(collectionModel)
    expect(TMDBClient.calls.count == successfulCollectionCalls, "same-day rename retains the successful collection cache")
    let agingModel = ForYouRowsModel()
    agingModel.refresh(profileID: other, interests: nil, collections: [pinned], owned: [], watched: [], enabled: true, now: dayOne)
    await settle(agingModel)
    let firstDayCalls = TMDBClient.calls.count
    agingModel.refresh(profileID: other, interests: nil, collections: [pinned], owned: [], watched: [], enabled: true, now: dayTwo)
    await settle(agingModel)
    expect(TMDBClient.calls.count == firstDayCalls + 1, "a new day refetches a collection's date-bounded query")

    // Rows land one at a time, and the published projection delivers each value before the model stores it.
    // The hand-off is given the delivered value, so the final delivery hands over the final rows. Reading the
    // model back inside the same delivery is one value behind, which is why the rows are passed in.
    let landing = ForYouRowsModel()
    let landingNow = Date()
    var handedOver: [[[MetaPreview]]] = []
    var readBack: [[[MetaPreview]]] = []
    let delivery = landing.$interestRows.dropFirst().sink { (rows: [ForYouRowsModel.Row]) in
        handedOver.append(landing.interestRowItems(from: rows, profileID: profile, interests: interests, now: landingNow))
        readBack.append(landing.interestRows.map(\.items))
    }
    landing.refresh(profileID: profile, interests: interests, collections: [], owned: [], watched: [], enabled: true,
                    now: landingNow)
    await settle(landing)
    let finalRows = landing.interestRows.map(\.items)
    expect(finalRows.count == 2, "both interest rows land")
    expect(handedOver.count == 2, "each landed row is delivered once")
    expect(handedOver.last == finalRows, "the final delivery hands the final rows to the shelf")
    expect(readBack.last != finalRows, "reading the model inside a delivery is one value behind")
    delivery.cancel()

    print("for-you rows model: \(checks) checks, \(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

Task { @MainActor in await run() }
dispatchMain()

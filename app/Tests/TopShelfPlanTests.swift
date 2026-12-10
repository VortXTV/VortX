// TopShelfPlanTests: a standalone, runnable verification of the app-side Top Shelf rules in
// `SourcesShared/TopShelfPlan.swift`: the gate that decides what a profile may put on the Apple TV Home
// screen, the default of the recommended setting, the PIN opt-in marker, the rule for wiping wide art and
// the selection of recommended titles, including the list that is the same for every viewer.
//
// Like app/Tests/TopShelfSnapshotTests.swift this compiles the REAL sources beside it, so there is no second
// copy of a rule to drift out of step. The plan file names types of the snapshot contract, so both are
// compiled together. Run it with:
//
//     mkdir -p app/build/top-shelf-plan-tests
//     swiftc -strict-concurrency=complete -warnings-as-errors \
//         app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
//         app/Tests/TopShelfPlanTests.swift -o app/build/top-shelf-plan-tests/top-shelf-plan
//     (cd app/build/top-shelf-plan-tests && ./top-shelf-plan)
//
// Every rule under test is a function of its arguments alone. The fixtures touch no App Group, no file, no
// preference and no network, a group is named only by its class, and every title, id and address is made up.

import Foundation

@main
@MainActor
enum TopShelfPlanTests {

    static var failures = 0
    static var checks = 0

    static func check(_ condition: Bool, _ what: String) {
        checks += 1
        if condition {
            print("  ok    \(what)")
        } else {
            failures += 1
            print("  FAIL  \(what)")
        }
    }

    static func section(_ title: String) { print("\n\(title)") }

    static func main() {

typealias Group = TopShelfSnapshot.AppGroupSource
typealias Scope = TopShelfPlan.RecommendationScope

/// The gate for one profile state. The defaults describe an ordinary profile with both settings on, so each
/// check names only what it changes.
func gate(continueWatching: Bool = true, recommended: Bool = true, pin: Bool = false, optIn: Bool = false,
          kids: Bool = false, group: Group) -> TopShelfPlan.Gate {
    TopShelfPlan.gate(TopShelfPlan.GateInput(showContinueWatching: continueWatching, showRecommended: recommended,
                                             profileHasPIN: pin, pinOptInOn: optIn, isKids: kids, group: group))
}

/// Whether a gate shows the Continue Watching part and has exactly this recommendation scope.
func shows(_ gate: TopShelfPlan.Gate, continueWatching: Bool, _ scope: Scope) -> Bool {
    gate.continueWatching == continueWatching && gate.recommendations == scope
}

let privateGroups: [Group] = [.canonical, .dedicated]
let everyGroup: [Group] = [.canonical, .dedicated, .signer, .none]
let usableGroups: [Group] = [.canonical, .dedicated, .signer]

// MARK: Gate, the table of who may show what

section("gate: an ordinary profile")

check(shows(gate(group: .canonical), continueWatching: true, .all) && !gate(group: .canonical).isClosed,
      "the canonical group shows Continue Watching and every recommendation source")
check(shows(gate(group: .dedicated), continueWatching: true, .all) && !gate(group: .dedicated).isClosed,
      "a dedicated group shows Continue Watching and every recommendation source")
check(shows(gate(group: .signer), continueWatching: true, .common) && !gate(group: .signer).isClosed,
      "a signer group shows Continue Watching and the common list, the same conditions that give all elsewhere")
check(everyGroup.allSatisfy { group in
          [true, false].allSatisfy { cw in [true, false].allSatisfy { rec in [true, false].allSatisfy { pin in
              [true, false].allSatisfy { optIn in [true, false].allSatisfy { kids in
                  gate(continueWatching: cw, recommended: rec, pin: pin, optIn: optIn, kids: kids,
                       group: group).recommendations != .all || privateGroups.contains(group)
              } }
          } } }
      },
      "no combination of settings gives a signer group, or no group, every recommendation source")

section("gate: a Kids profile")

check(usableGroups.allSatisfy { shows(gate(kids: true, group: $0), continueWatching: true, .none) },
      "a Kids profile shows its own Continue Watching and no recommendations, on every group")
check(usableGroups.allSatisfy { !gate(kids: true, group: $0).isClosed },
      "a Kids profile with Continue Watching shown is not a closed gate")
check(usableGroups.allSatisfy { gate(continueWatching: false, kids: true, group: $0).isClosed },
      "a Kids profile with Continue Watching hidden has nothing to show and is closed")

section("gate: a profile with a PIN")

check(everyGroup.allSatisfy { group in
          let locked = gate(pin: true, optIn: false, group: group)
          return shows(locked, continueWatching: false, .none) && locked.isClosed
      },
      "a PIN with the opt-in off closes everything, on every group")
check(shows(gate(pin: true, optIn: true, group: .canonical), continueWatching: true, .all)
        && shows(gate(pin: true, optIn: true, group: .dedicated), continueWatching: true, .all),
      "a PIN with the opt-in on is an ordinary profile on a canonical or dedicated group")
check(shows(gate(pin: true, optIn: true, group: .signer), continueWatching: true, .common),
      "a PIN with the opt-in on gets the common list on a signer group")
check(usableGroups.allSatisfy { gate(pin: true, optIn: false, kids: true, group: $0).isClosed },
      "a Kids profile with a PIN and no opt-in is closed as well")
check(usableGroups.allSatisfy { shows(gate(pin: true, optIn: true, kids: true, group: $0), continueWatching: true, .none) },
      "a Kids profile with a PIN and the opt-in on still shows no recommendations")
check(everyGroup.allSatisfy { gate(pin: false, optIn: true, group: $0) == gate(pin: false, optIn: false, group: $0) },
      "an opt-in left behind on a profile that has no PIN changes nothing")

section("gate: the two show settings")

check(shows(gate(continueWatching: false, group: .canonical), continueWatching: false, .all)
        && shows(gate(continueWatching: false, group: .dedicated), continueWatching: false, .all)
        && shows(gate(continueWatching: false, group: .signer), continueWatching: false, .common),
      "Continue Watching hidden leaves the recommended part to its own setting")
check(usableGroups.allSatisfy { !gate(continueWatching: false, group: $0).isClosed },
      "Continue Watching hidden with recommendations shown is not a closed gate")
check(usableGroups.allSatisfy { shows(gate(recommended: false, group: $0), continueWatching: true, .none) },
      "Recommended hidden leaves Continue Watching unaffected and gives no recommendations")
check(everyGroup.allSatisfy { gate(continueWatching: false, recommended: false, group: $0).isClosed },
      "both settings hidden is a closed gate")

section("gate: a signer group still refuses what every group refuses")

check(shows(gate(kids: true, group: .signer), continueWatching: true, .none),
      "Kids gives none on a signer group")
check(shows(gate(pin: true, optIn: false, group: .signer), continueWatching: false, .none),
      "a PIN without the opt-in gives none on a signer group")
check(shows(gate(recommended: false, group: .signer), continueWatching: true, .none),
      "the recommended setting off gives none on a signer group")

section("gate: no group")

check([true, false].allSatisfy { cw in [true, false].allSatisfy { rec in [true, false].allSatisfy { pin in
          [true, false].allSatisfy { optIn in [true, false].allSatisfy { kids in
              let none = gate(continueWatching: cw, recommended: rec, pin: pin, optIn: optIn, kids: kids, group: .none)
              return none.isClosed && shows(none, continueWatching: false, .none)
          } }
      } } },
      "without a group the gate is closed whatever the profile and the settings say")

section("gate: what closed means")

var combinations = 0
var consistent = true
for group in everyGroup {
    for cw in [true, false] { for rec in [true, false] { for pin in [true, false] {
        for optIn in [true, false] { for kids in [true, false] {
            combinations += 1
            let result = gate(continueWatching: cw, recommended: rec, pin: pin, optIn: optIn, kids: kids, group: group)
            let locked = pin && !optIn
            let expectedScope: Scope
            if group == .none || locked || !rec || kids {
                expectedScope = .none
            } else {
                expectedScope = group == .signer ? .common : .all
            }
            let expectedContinue = cw && group != .none && !locked
            consistent = consistent && result.continueWatching == expectedContinue
                && result.recommendations == expectedScope
                && result.isClosed == (!expectedContinue && expectedScope == .none)
        } }
    } } }
}
check(combinations == 128 && consistent,
      "all 128 combinations of the six inputs match the table, and closed means exactly that both parts are off")
check(TopShelfPlan.Gate(continueWatching: false, recommendations: .none).isClosed
        && !TopShelfPlan.Gate(continueWatching: true, recommendations: .none).isClosed
        && !TopShelfPlan.Gate(continueWatching: false, recommendations: .common).isClosed
        && !TopShelfPlan.Gate(continueWatching: false, recommendations: .all).isClosed,
      "a gate with either part on is not closed")

// MARK: Default of the recommended setting

section("effectiveShowRecommended: a viewer who chose Hide stays hidden")

check(TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: false) == false,
      "Continue Watching stored as Hide with the new setting unset gives Hide")
check(TopShelfPlan.persistsDerivedHide(stored: nil, showContinueWatchingStored: false),
      "that derived Hide asks to be stored once")
check(usableGroups.allSatisfy { group in
          gate(continueWatching: false,
               recommended: TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: false),
               group: group).isClosed
      },
      "and the gate it feeds is closed, so the shelf stays the static banner after the update")
check(TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: nil) == true
        && !TopShelfPlan.persistsDerivedHide(stored: nil, showContinueWatchingStored: nil),
      "both unset gives Show and stores nothing")
check(TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: true) == true
        && !TopShelfPlan.persistsDerivedHide(stored: nil, showContinueWatchingStored: true),
      "Continue Watching stored as Show with the new setting unset gives Show and stores nothing")
check(TopShelfPlan.effectiveShowRecommended(stored: true, showContinueWatchingStored: false) == true
        && !TopShelfPlan.persistsDerivedHide(stored: true, showContinueWatchingStored: false),
      "a stored Show wins over a stored Hide of the other setting")
check(TopShelfPlan.effectiveShowRecommended(stored: false, showContinueWatchingStored: true) == false
        && TopShelfPlan.effectiveShowRecommended(stored: false, showContinueWatchingStored: nil) == false
        && TopShelfPlan.effectiveShowRecommended(stored: false, showContinueWatchingStored: false) == false,
      "a stored Hide is Hide whatever the other setting says")
check([Bool?.some(true), Bool?.some(false)].allSatisfy { stored in
          [Bool?.none, Bool?.some(true), Bool?.some(false)].allSatisfy { other in
              !TopShelfPlan.persistsDerivedHide(stored: stored, showContinueWatchingStored: other)
                  && TopShelfPlan.effectiveShowRecommended(stored: stored, showContinueWatchingStored: other) == stored
          }
      },
      "a stored value is returned as it is and is never stored again")
check(TopShelfPlan.effectiveShowRecommended(stored: TopShelfPlan.effectiveShowRecommended(stored: nil, showContinueWatchingStored: false),
                                            showContinueWatchingStored: true) == false,
      "once the derived Hide is stored, showing Continue Watching again does not flip it")

// MARK: PIN opt-in marker

section("pinOptInMarker: a one-way digest of the salt, the profile and its PIN")

let ownerProfile = "00000000-0000-0000-0000-00000000A11C"
let otherProfile = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
let storedPIN = "sha256:5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8"
let changedPIN = "sha256:8d969eef6ecad3c29a3a629280e686cf0c3f5d5a86aff3ca12020c923adc6c92"
let salt = "c2FsdC1mb3ItdGhpcy1pbnN0YWxs"
let marker = TopShelfPlan.pinOptInMarker(profileID: ownerProfile, pin: storedPIN, salt: salt)

check(marker == TopShelfPlan.pinOptInMarker(profileID: ownerProfile, pin: storedPIN, salt: salt),
      "the same salt, profile and PIN always give the same marker")
check(marker == "0536a240a363d29acb3250bae7d151dc33260958cf944c6d47244369929d9348",
      "the marker for a fixed input is a fixed value, so its form cannot drift between builds")
check(marker.utf8.count == 64 && marker.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) },
      "the marker is 64 lower-case hexadecimal characters")
check(!marker.contains(storedPIN) && !marker.contains(ownerProfile) && !marker.contains(salt)
        && !marker.lowercased().contains(storedPIN.dropFirst(7).prefix(16)),
      "the marker carries neither the PIN, the profile id nor the salt as text")
check(TopShelfPlan.pinOptInMarker(profileID: ownerProfile, pin: "1234", salt: salt)
        != TopShelfPlan.pinOptInMarker(profileID: ownerProfile, pin: "1235", salt: salt),
      "two PINs that differ in one digit give different markers")
check(TopShelfPlan.pinOptInMarker(profileID: "ab", pin: "c", salt: salt)
        != TopShelfPlan.pinOptInMarker(profileID: "a", pin: "bc", salt: salt)
        && TopShelfPlan.pinOptInMarker(profileID: "b", pin: "c", salt: "sa")
        != TopShelfPlan.pinOptInMarker(profileID: "ab", pin: "c", salt: "s")
        && TopShelfPlan.pinOptInMarker(profileID: "a", pin: "", salt: "b")
        != TopShelfPlan.pinOptInMarker(profileID: "", pin: "a", salt: "b"),
      "moving characters from one part to its neighbour changes the marker")

section("pinOptInIsOn: the opt-in counts only under the PIN it was given for")

check(TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: salt),
      "the marker for the current PIN reads on")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: nil, salt: salt)
        && !TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: "", salt: salt),
      "a PIN that was removed reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: changedPIN, salt: salt),
      "a PIN that was changed reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: TopShelfPlan.pinOptInMarker(profileID: ownerProfile, pin: changedPIN, salt: salt),
                                 profileID: ownerProfile, pin: storedPIN, salt: salt),
      "another account's profile with the same id and a different PIN reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: otherProfile, pin: storedPIN, salt: salt),
      "another profile with the same PIN reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: salt + "x"),
      "a different salt reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: nil)
        && !TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: ""),
      "a missing salt reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: nil, profileID: ownerProfile, pin: storedPIN, salt: salt)
        && !TopShelfPlan.pinOptInIsOn(storedMarker: "", profileID: ownerProfile, pin: storedPIN, salt: salt),
      "a missing marker reads off")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: "true", profileID: ownerProfile, pin: storedPIN, salt: salt)
        && !TopShelfPlan.pinOptInIsOn(storedMarker: marker.uppercased(), profileID: ownerProfile, pin: storedPIN, salt: salt)
        && !TopShelfPlan.pinOptInIsOn(storedMarker: String(marker.dropLast()), profileID: ownerProfile, pin: storedPIN, salt: salt),
      "a stored value that is not exactly the marker reads off, so a plain flag cannot stand in for it")
check(!TopShelfPlan.pinOptInIsOn(storedMarker: TopShelfPlan.pinOptInMarker(profileID: "", pin: storedPIN, salt: salt),
                                 profileID: "", pin: storedPIN, salt: salt),
      "an empty profile id never reads on")
check(TopShelfPlan.gate(TopShelfPlan.GateInput(
          showContinueWatching: true, showRecommended: true, profileHasPIN: true,
          pinOptInOn: TopShelfPlan.pinOptInIsOn(storedMarker: marker, profileID: ownerProfile, pin: changedPIN, salt: salt),
          isKids: false, group: .canonical)).isClosed,
      "a gate fed an opt-in given under an earlier PIN is closed")

// MARK: Wiping the wide folder

section("wipesWideFolder: which empty publication wipes the wide art")

let everyReason: [TopShelfPlan.EmptyReason] = [.gateClosed, .staleIntent, .nothingToShow, .authBoundary, .explicitClear]

check(everyReason.allSatisfy { TopShelfPlan.wipesWideFolder(onEmpty: $0, group: .signer) },
      "every reason wipes on a signer group, where other apps can read the folder")
check(privateGroups.allSatisfy { !TopShelfPlan.wipesWideFolder(onEmpty: .staleIntent, group: $0) },
      "a selection that is momentarily not current keeps the files on a canonical or dedicated group")
check(privateGroups.allSatisfy { group in
          everyReason.filter { $0 != .staleIntent }.allSatisfy { TopShelfPlan.wipesWideFolder(onEmpty: $0, group: group) }
      },
      "every other reason wipes on a canonical or dedicated group")
check(everyReason.allSatisfy { TopShelfPlan.wipesWideFolder(onEmpty: $0, group: .none) },
      "without a group nothing is kept either")
check(everyReason.map(\.rawValue) == ["gateClosed", "staleIntent", "nothingToShow", "authBoundary", "explicitClear"],
      "the reasons are the five closed words a log line may carry")

// MARK: Recommended titles, fixtures

typealias Candidate = TopShelfPlan.RecommendationCandidate
typealias Source = TopShelfPlan.RecommendationSource
typealias Selection = (source: Source?, items: [Candidate])
typealias Row = TopShelfSnapshot.Item

/// A poster address a candidate brings with it. Scope common must never let one through.
func art(_ id: String) -> String { "https://posters.example/\(id).jpg" }

func make(_ id: String, _ type: String, _ title: String, poster: String?, background: String? = nil,
          summary: String? = nil, genre: String? = nil, release: String? = nil) -> Candidate {
    Candidate(id: id, type: type, title: title, poster: poster, background: background, summary: summary,
              genre: genre, releaseInfo: release)
}

func film(_ id: String, release: String? = nil) -> Candidate {
    make(id, "movie", "Film \(id)", poster: art(id), release: release)
}

func show(_ id: String, release: String? = nil) -> Candidate {
    make(id, "series", "Series \(id)", poster: art(id), release: release)
}

func inProgress(_ id: String, _ type: String) -> Row {
    Row(id: id, type: type, title: "In progress \(id)", poster: art(id), progress: 0.4)
}

/// One selection. The defaults are a viewer with nothing in progress and nothing watched, both sources
/// allowed, in 2026, so each check names only what it changes.
func pick(forYou: [Candidate] = [], catalogs: [Candidate] = [], scope: Scope, forYouAllowed: Bool = true,
          catalogsAllowed: Bool = true, continueWatching: [Row] = [], watched: Set<String> = [],
          year: Int = 2026) -> Selection {
    TopShelfPlan.select(forYou: forYou, catalogs: catalogs, scope: scope, forYouAllowed: forYouAllowed,
                        catalogsAllowed: catalogsAllowed, excluding: continueWatching, watchedIDs: watched,
                        currentYear: year)
}

func ids(_ selection: Selection) -> [String] { selection.items.map(\.id) }

func isNothing(_ selection: Selection) -> Bool { selection.source == nil && selection.items.isEmpty }

/// Everything a selection returned, as bytes: the source word, then the titles as JSON with sorted keys.
func encoded(_ selection: Selection) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let titles = (try? encoder.encode(selection.items)) ?? Data()
    return Data((selection.source?.rawValue ?? "none").utf8) + Data([0x0A]) + titles
}

func text(_ selection: Selection) -> String { String(decoding: encoded(selection), as: UTF8.self) }

// MARK: Recommended titles, the two orders

section("roundRobin: one title from each row in turn")

let a1 = film("tt0000101"), a2 = film("tt0000102"), a3 = film("tt0000103")
let b1 = show("tt0000201")
let c1 = film("tt0000301"), c2 = show("tt0000302")

check(TopShelfPlan.roundRobin([[a1, a2, a3], [b1], [c1, c2]]) == [a1, b1, c1, a2, c2, a3],
      "the first title of each row in row order, then the second of each, and so on")
check(TopShelfPlan.roundRobin([[], [b1], [], [c1, c2]]) == [b1, c1, c2],
      "an empty row is passed over")
check(TopShelfPlan.roundRobin([]).isEmpty && TopShelfPlan.roundRobin([[], []]).isEmpty,
      "no rows, or only empty rows, give nothing")
check(TopShelfPlan.roundRobin([[a1, a2, a3]]) == [a1, a2, a3],
      "one row comes back in its own order")
check(TopShelfPlan.roundRobin([[a1, a1], [a1]]) == [a1, a1, a1],
      "it only orders: a repeated title is left for the selection to drop")

section("interleave: film, series, film")

let f1 = film("tt0001001"), f2 = film("tt0001002"), f3 = film("tt0001003")
let s1 = show("tt0002001"), s2 = show("tt0002002"), s3 = show("tt0002003")

check(TopShelfPlan.interleave(films: [f1, f2, f3], series: [s1, s2, s3]) == [f1, s1, f2, s2, f3, s3],
      "a film first, then a series, and so on")
check(TopShelfPlan.interleave(films: [f1, f2, f3], series: [s1]) == [f1, s1, f2, f3],
      "when the series run out the films continue")
check(TopShelfPlan.interleave(films: [f1], series: [s1, s2, s3]) == [f1, s1, s2, s3],
      "when the films run out the series continue")
check(TopShelfPlan.interleave(films: [], series: [s1, s2]) == [s1, s2]
        && TopShelfPlan.interleave(films: [f1], series: []) == [f1]
        && TopShelfPlan.interleave(films: [], series: []).isEmpty,
      "one empty list gives the other, and two give nothing")

// MARK: Recommended titles, scope all

section("select, scope all: For You first, the built-in catalog second, never both")

let interests = [film("tt1000001"), show("tt1000002"), film("tt1000003")]
let builtIn = [film("tt2000001"), show("tt2000002"), film("tt2000003"), show("tt2000004")]

let preferred = pick(forYou: interests, catalogs: builtIn, scope: .all)
check(preferred.source == .forYou && preferred.items == interests,
      "For You wins when it has titles, is allowed and the scope is all")
let short = pick(forYou: Array(interests.prefix(1)), catalogs: builtIn, scope: .all)
check(short.source == .forYou && short.items == Array(interests.prefix(1)),
      "a short For You list is not topped up from the catalog")
let notAllowed = pick(forYou: interests, catalogs: builtIn, scope: .all, forYouAllowed: false)
check(notAllowed.source == .catalogs && notAllowed.items == builtIn,
      "For You not allowed falls to the catalog")
let noInterests = pick(forYou: [], catalogs: builtIn, scope: .all)
check(noInterests.source == .catalogs && noInterests.items == builtIn,
      "an empty For You falls to the catalog")
let allInProgress = pick(forYou: interests, catalogs: builtIn, scope: .all,
                         continueWatching: interests.map { inProgress($0.id, $0.type) })
check(allInProgress.source == .catalogs && allInProgress.items == builtIn,
      "a For You list that the filters empty falls to the catalog")
check(isNothing(pick(forYou: [], catalogs: builtIn, scope: .all, catalogsAllowed: false)),
      "the catalog not allowed and nothing from For You gives no recommended part")
check(pick(forYou: interests, catalogs: builtIn, scope: .all, catalogsAllowed: false).source == .forYou,
      "the catalog not allowed does not stop For You")
check(isNothing(pick(forYou: interests, catalogs: builtIn, scope: .all, forYouAllowed: false, catalogsAllowed: false)),
      "neither source allowed gives nothing")
check(isNothing(pick(scope: .all)),
      "nothing in hand gives nothing and names no source")

section("select, scope none")

check([true, false].allSatisfy { forYouAllowed in
          [true, false].allSatisfy { catalogsAllowed in
              isNothing(pick(forYou: interests, catalogs: builtIn, scope: .none, forYouAllowed: forYouAllowed,
                             catalogsAllowed: catalogsAllowed))
          }
      },
      "scope none returns nothing from either list, whatever is allowed")

section("select, scope all: what is dropped")

/// Whether scope all keeps this one candidate exactly as given, asked through each source in turn.
func kept(_ candidate: Candidate, continueWatching: [Row] = [], watched: Set<String> = [], year: Int = 2026) -> Bool {
    pick(forYou: [candidate], scope: .all, continueWatching: continueWatching, watched: watched, year: year).items == [candidate]
        && pick(catalogs: [candidate], scope: .all, continueWatching: continueWatching, watched: watched, year: year).items == [candidate]
}

/// Whether scope all drops this one candidate, asked through each source in turn.
func dropped(_ candidate: Candidate, continueWatching: [Row] = [], watched: Set<String> = [], year: Int = 2026) -> Bool {
    isNothing(pick(forYou: [candidate], scope: .all, continueWatching: continueWatching, watched: watched, year: year))
        && isNothing(pick(catalogs: [candidate], scope: .all, continueWatching: continueWatching, watched: watched, year: year))
}

let plain = film("tt3000001")

check(kept(plain),
      "an ordinary title is kept, by either source")
check(dropped(plain, continueWatching: [inProgress("tt3000001", "movie")]),
      "a title in the Continue Watching part is dropped")
check(kept(plain, continueWatching: [inProgress("tt3000001", "series"), inProgress("tt3000002", "movie")]),
      "Continue Watching excludes by type and id together")
check(dropped(plain, watched: ["tt3000001"]) && kept(plain, watched: ["tt3000002"]),
      "a watched id is dropped")
check(["http://posters.example/a.jpg", "", "posters.example/a.jpg", "file:///posters/a.jpg", "https://",
       "ftp://posters.example/a.jpg"].allSatisfy { dropped(make("tt3000001", "movie", "Film", poster: $0)) }
        && dropped(make("tt3000001", "movie", "Film", poster: nil)),
      "a poster that is not https, or is missing, drops the title")
check(["tv", "channel", "Movie", "SERIES", "other", ""].allSatisfy {
          dropped(make("tt3000001", $0, "Live", poster: art("tt3000001")))
      },
      "a live type, and any type that is not exactly movie or series, is dropped")
check(dropped(make("tt3000001", "movie", "", poster: art("tt3000001")))
        && dropped(make("tt3000001", "movie", " \n\t", poster: art("tt3000001"))),
      "an empty title is dropped")
check(dropped(make("", "movie", "No id", poster: art("x")))
        && dropped(make("  ", "movie", "Blank id", poster: art("x")))
        && dropped(make(String(repeating: "7", count: 257), "movie", "Long id", poster: art("x"))),
      "an id that is empty, or that no link can carry, is dropped")
check(dropped(film("tt3000001", release: "2027")) && kept(film("tt3000001", release: "2026"))
        && kept(film("tt3000001", release: "1999")) && kept(film("tt3000001", release: nil)),
      "a release year later than the current year is dropped")
check(["2027-", "2027-2029", "2027\u{2013}2029", "2027\u{2013}", "2027\u{2014}2030", "2027\u{2014}", "2027 (announced)",
       "2027/2028", "  2027  ", "2027-05-01"].allSatisfy { dropped(film("tt3000001", release: $0)) },
      "a year range that starts later is dropped, whichever dash it is written with")
check(["2025\u{2013}2027", "2026\u{2013}", "2026\u{2014}2028", "2026-2031", "20270", "2027th", "Coming 2027", "27", ""]
          .allSatisfy { kept(film("tt3000001", release: $0)) },
      "a range counts from its first year, and text that does not start with a year is kept")
check(kept(film("tt3000001", release: "2027"), year: 2027) && dropped(film("tt3000001", release: "2027"), year: 2026),
      "the year compared against is the one passed in")

let twice = pick(forYou: [make("tt3000001", "movie", "First", poster: art("first")), film("tt3000002"),
                          make("tt3000001", "movie", "Second", poster: art("second"))], scope: .all)
check(ids(twice) == ["tt3000001", "tt3000002"] && twice.items.first?.title == "First",
      "a repeated type and id is dropped and the first one stays")
check(ids(pick(catalogs: [film("tt3000001"), show("tt3000001")], scope: .all)) == ["tt3000001", "tt3000001"],
      "a film and a series that share an id are two titles")
check(kept(make("tt3000001", "movie", "Bare", poster: art("bare"))),
      "a title whose summary, genre and background are all nil is kept")
check(kept(make("tt3000001", "series", "Rich", poster: art("rich"), background: "https://posters.example/wide.jpg",
                summary: "A summary.", genre: "Drama", release: "2019\u{2013}2021")),
      "a kept title comes back exactly as it was given, its own poster included")

section("select, scope all: the cap of eight")

let good = (1...9).map { film("tt40000" + String($0)) }
let bad = [make("tt4100001", "tv", "Live", poster: art("live")),
           make("tt4100002", "movie", "", poster: art("untitled")),
           make("tt4100003", "movie", "Plain http", poster: "http://posters.example/plain.jpg"),
           film("tt4100004", release: "2031"),
           film("tt4100005"),
           good[0]]
// One bad row ahead of each of the first six good titles. The fifth bad row is the watched one, and the
// sixth repeats the first good title, which by then has already been taken.
var mixed: [Candidate] = []
for (index, title) in good.enumerated() {
    if index < bad.count { mixed.append(bad[index]) }
    mixed.append(title)
}

check(pick(forYou: mixed, scope: .all, watched: ["tt4100005"]).items == Array(good.prefix(8))
        && pick(catalogs: mixed, scope: .all, watched: ["tt4100005"]).items == Array(good.prefix(8)),
      "a bad row does not displace a good one before the cap of eight")
check(pick(forYou: good, scope: .all).items == Array(good.prefix(8)) && TopShelfSnapshot.maxRecommended == 8,
      "nine good titles give the first eight, in order")

// MARK: Recommended titles, scope common

section("select, scope common: built from the catalog record alone")

let record = [
    make("tt5000001", "movie", "Common Film", poster: "https://addon.example/own/poster-1.jpg",
         background: "https://addon.example/own/wide-1.jpg", summary: "Public summary one.", genre: "Drama",
         release: "2019"),
    make("tt5000002", "series", "Common Series", poster: "https://addon.example/own/poster-2.jpg",
         background: "https://addon.example/own/wide-2.jpg", summary: "Public summary two.", genre: "Mystery",
         release: "2021\u{2013}"),
    make("tt5000003", "movie", "Common Film Two", poster: nil),
    make("tt5000004", "series", "Common Series Two", poster: "http://addon.example/own/poster-4.jpg"),
]
let common = pick(forYou: interests, catalogs: record, scope: .common)

check(common.source == .catalogs && ids(common) == record.map(\.id),
      "the source is the built-in catalog and the order is the catalog's")
check(common.items.allSatisfy { $0.poster != nil && $0.poster == TopShelfPlan.commonPoster(forID: $0.id) }
        && common.items.first?.poster == "https://images.metahub.space/poster/medium/tt5000001/img",
      "every poster is the address derived from the title's id")
check(!common.items.isEmpty && !text(common).contains("addon.example") && !text(common).contains("own/"),
      "a candidate's own poster string never appears in the output")
check(!common.items.isEmpty && common.items.allSatisfy { $0.background == nil },
      "a candidate's own background is not carried either")
check(ids(common).contains("tt5000003") && ids(common).contains("tt5000004"),
      "a title with no poster of its own, or with one that is not https, is still listed")
check(common.items.map(\.title) == record.map(\.title) && common.items.map(\.type) == record.map(\.type)
        && common.items.map(\.summary) == record.map(\.summary) && common.items.map(\.genre) == record.map(\.genre)
        && common.items.map(\.releaseInfo) == record.map(\.releaseInfo),
      "the title, type, summary, genre and release text of the catalog record are carried")

section("select, scope common: For You is never used")

check(!common.items.isEmpty && encoded(common) == encoded(pick(forYou: [], catalogs: record, scope: .common))
        && interests.allSatisfy { !ids(common).contains($0.id) },
      "For You is ignored even when it has titles and is allowed")
check(isNothing(pick(forYou: interests, catalogs: [], scope: .common)),
      "with nothing from the catalog the list is empty: it never falls to For You")
check(encoded(pick(forYou: interests, catalogs: record, scope: .common, forYouAllowed: false)) == encoded(common),
      "whether For You is allowed changes nothing")
check(isNothing(pick(forYou: interests, catalogs: record, scope: .common, catalogsAllowed: false)),
      "a hidden catalog rail gives no common list, and For You does not stand in for it")

section("select, scope common: nothing about this viewer changes a byte")

let watchedSets: [Set<String>] = [[], ["tt5000001", "tt5000003"]]
let continueParts: [[Row]] = [[], [inProgress("tt5000002", "series"), inProgress("tt5000001", "movie")]]
let forYouLists: [[Candidate]] = [[], [film("tt5000003"), show("tt9000001")]]

func output(_ scope: Scope, watched: Int = 0, part: Int = 0, list: Int = 0) -> Data {
    encoded(pick(forYou: forYouLists[list], catalogs: record, scope: scope, continueWatching: continueParts[part],
                 watched: watchedSets[watched]))
}

let reference = output(.common)
check(!common.items.isEmpty && reference == encoded(common),
      "the reference output is the common list above")
check(output(.common, watched: 1) == reference,
      "two different watched sets give byte-identical output")
check(output(.common, part: 1) == reference,
      "two different Continue Watching parts give byte-identical output")
check(output(.common, list: 1) == reference,
      "two different For You lists give byte-identical output")
check((0...1).allSatisfy { watched in (0...1).allSatisfy { part in (0...1).allSatisfy { list in
          output(.common, watched: watched, part: part, list: list) == reference
      } } },
      "all eight combinations of the three give that one output")
check(output(.all, watched: 1) != output(.all) && output(.all, part: 1) != output(.all)
        && output(.all, list: 1) != output(.all),
      "each of those differences does change what scope all returns, so the comparison is not empty")
check(ids(pick(catalogs: record, scope: .common, watched: Set(record.map(\.id)))) == record.map(\.id),
      "a title the viewer has watched stays in the common list")
check(ids(pick(catalogs: record, scope: .common, continueWatching: record.map { inProgress($0.id, $0.type) })) == record.map(\.id),
      "a title the viewer is part-way through stays in the common list")

section("select, scope common: the filters that do not depend on the viewer")

func commonKeeps(_ candidate: Candidate, year: Int = 2026) -> Bool {
    ids(pick(catalogs: [candidate], scope: .common, year: year)) == [candidate.id]
}

func commonDrops(_ candidate: Candidate, year: Int = 2026) -> Bool {
    isNothing(pick(catalogs: [candidate], scope: .common, year: year))
}

check(commonKeeps(film("tt5100001")),
      "an ordinary catalog title is kept")
check(["tmdb:1396", "kitsu:42", "imdb0111161", "0111161", "xtt0111161"].allSatisfy {
          commonDrops(make($0, "movie", "Other id", poster: art("other")))
      },
      "a candidate whose id lacks the tt prefix is dropped")
check(["tt", "ttabc", "tt0111161:1:2", "TT0111161", "tt 0111161", "tt0111161/../x", "tt0111161?x=1", " tt0111161"]
          .allSatisfy { commonDrops(make($0, "movie", "Odd id", poster: art("odd"))) },
      "an id that is not tt followed by digits alone is dropped, so the derived address is always well formed")
check(commonDrops(make("tt" + String(repeating: "7", count: 255), "movie", "Long id", poster: art("long"))),
      "an id that no link can carry is dropped")
check(["tv", "channel", "Movie", ""].allSatisfy { commonDrops(make("tt5100001", $0, "Live", poster: art("live"))) },
      "a type that is not movie or series is dropped")
check(commonDrops(make("tt5100001", "movie", "", poster: art("untitled")))
        && commonDrops(make("tt5100001", "series", "  ", poster: art("untitled"))),
      "an empty title is dropped")
check(commonDrops(film("tt5100001", release: "2027")) && commonDrops(film("tt5100001", release: "2027\u{2013}2029"))
        && commonKeeps(film("tt5100001", release: "2026")) && commonKeeps(film("tt5100001", release: "2027"), year: 2027),
      "a release year later than the current year is dropped")

let commonTwice = pick(catalogs: [make("tt5100001", "movie", "First", poster: nil), show("tt5100001"),
                                  make("tt5100001", "movie", "Second", poster: nil)], scope: .common)
check(commonTwice.items.map(\.title) == ["First", "Series tt5100001"],
      "a repeated type and id is dropped and the first one stays")

let commonGood = (1...9).map { show("tt52000" + String($0)) }
var commonMixed: [Candidate] = [make("tmdb:52", "series", "Other id", poster: art("other")),
                                make("tt5210001", "tv", "Live", poster: art("live"))]
commonMixed += commonGood
check(pick(catalogs: commonMixed, scope: .common).items.map(\.id) == commonGood.prefix(8).map(\.id),
      "a bad row does not displace a good one before the cap of eight")

section("commonPoster: the poster address derived from a public id")

check(TopShelfPlan.commonPoster(forID: "tt0111161") == "https://images.metahub.space/poster/medium/tt0111161/img",
      "an id of the public form gives the address built from it")
check(["", "tt", "tmdb:1396", "kitsu:42", "TT0111161", "tt01x", " tt0111161", "tt0111161 ", "tt0111161/img"]
          .allSatisfy { TopShelfPlan.commonPoster(forID: $0) == nil },
      "any other id gives none")

let derivedPoster = TopShelfPlan.commonPoster(forID: "tt0111161")
let commonRow = Row(id: "tt0111161", type: "movie", title: "Common", poster: derivedPoster, progress: 0)
check(derivedPoster != nil
        && TopShelfSnapshot.displayable(commonRow, artworkDirectory: nil, wideDirectory: nil)?.poster == derivedPoster,
      "the reader accepts the derived address as a poster")

section("gate and select together")

/// What a profile with this gate would be recommended, from one fixed pair of lists and one fixed history.
func recommended(_ gate: TopShelfPlan.Gate) -> Selection {
    pick(forYou: interests, catalogs: record, scope: gate.recommendations,
         continueWatching: [inProgress("tt5000002", "series")], watched: ["tt5000001"])
}

check(encoded(recommended(gate(group: .signer))) == reference,
      "a signer group's gate leads to the common list, untouched by the history")
check(recommended(gate(group: .canonical)).source == .forYou && recommended(gate(group: .dedicated)).source == .forYou,
      "a canonical or dedicated group's gate leads to For You")
check(isNothing(recommended(gate(kids: true, group: .signer)))
        && isNothing(recommended(gate(pin: true, optIn: false, group: .signer)))
        && isNothing(recommended(gate(recommended: false, group: .signer))),
      "Kids, a PIN without the opt-in and the setting off give no recommended titles on a signer group")
check(isNothing(recommended(TopShelfPlan.Gate(continueWatching: false, recommendations: .none))),
      "a closed gate selects nothing")

section("recommended titles: the stored form")

check(Source.forYou.rawValue == "forYou" && Source.catalogs.rawValue == "catalogs",
      "the two sources are closed words")
let stored = (try? JSONEncoder().encode(record)) ?? Data()
check(!stored.isEmpty && (try? JSONDecoder().decode([Candidate].self, from: stored)) == record,
      "candidates survive encoding and decoding unchanged, nil fields included")

// MARK: Result

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

    }
}

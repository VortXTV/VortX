// TopShelfPlanTests: a standalone, runnable verification of the app-side Top Shelf rules in
// `SourcesShared/TopShelfPlan.swift`: the gate that decides what a profile may put on the Apple TV Home
// screen, the default of the recommended setting, the PIN opt-in marker and the rule for wiping wide art.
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
// preference and no network, and a group is named only by its class.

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

// MARK: Result

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

    }
}

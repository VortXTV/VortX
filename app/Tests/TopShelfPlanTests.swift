// TopShelfPlanTests: a standalone, runnable verification of the app-side Top Shelf rules in
// `SourcesShared/TopShelfPlan.swift`: the gate that decides what a profile may put on the Apple TV Home
// screen, the default of the recommended setting, the PIN opt-in marker, the rule for wiping wide art, the
// selection of recommended titles, including the list that is the same for every viewer, the rules of the
// wide-art pass (which addresses a slot may ask, which image is accepted, what is remembered as failed and
// when the pass starts again), the layout and composition of a publication, the recommendations that are
// retained between launches, and what the app does with a link from the shelf. It also verifies
// `SourcesTV/TopShelfRecommendationStore.swift`, the one file those recommendations are kept in.
//
// Like app/Tests/TopShelfSnapshotTests.swift this compiles the REAL sources beside it, so there is no second
// copy of a rule to drift out of step. The plan file names types of the snapshot contract and the store
// names types of the plan, so the three are compiled together. Run it with:
//
//     mkdir -p app/build/top-shelf-plan-tests
//     swiftc -strict-concurrency=complete -warnings-as-errors \
//         app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
//         app/SourcesTV/TopShelfRecommendationStore.swift \
//         app/Tests/TopShelfPlanTests.swift -o app/build/top-shelf-plan-tests/top-shelf-plan
//     (cd app/build/top-shelf-plan-tests && ./top-shelf-plan)
//
// Every rule of the plan is a function of its arguments alone: no check reads the clock, a preference or the
// network, a group is named only by its class, and every title, id and profile id is made up. No fixture
// touches an App Group or the app's real cache folder. The two sections that use the disk, one that writes
// a publication and reads it back and one that exercises the store, each work in a disposable folder under
// the system temporary directory and remove it, so a run leaves nothing behind.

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

section("Top Shelf settings, storage and profile visibility")
func settingsIssue(source: String = "signedXML", decision: String = "selected", cw: Bool = true,
                   rec: Bool = true, kids: Bool = false, pin: Bool = false, optedIn: Bool = false) -> String? {
    let input = TopShelfPlan.GateInput(showContinueWatching: cw, showRecommended: rec,
                                       profileHasPIN: pin, pinOptInOn: optedIn, isKids: kids,
                                       group: decision == "selected" ? .canonical : .none)
    return TopShelfPlan.settingsIssue(input, source: source, decision: decision)
}
check(settingsIssue() == nil && settingsIssue(source: "metadataDERUnsupported") == nil,
      "usable metadata fallback is not labelled as a signature failure")
check(settingsIssue(source: "signedMalformed", decision: "noCandidate")?.contains("signing") == true,
      "an unreadable signature explains the signing step")
check(settingsIssue(source: "signedEmpty", decision: "noCandidate")?.contains("App Group") == true,
      "an empty claim asks for one shared group")
check(settingsIssue(decision: "containerDenied") != settingsIssue(decision: "noCandidate"),
      "unavailable storage differs from a missing group")
check(settingsIssue(cw: false, rec: false)?.contains("Hide") == true,
      "hidden rows cannot be mistaken for a failed installation")
check(settingsIssue(kids: true) == nil && settingsIssue(cw: false, kids: true)?.contains("Kids") == true,
      "Kids can show their permitted Continue Watching row but no recommendations")
check(settingsIssue(pin: true)?.contains("PIN") == true && settingsIssue(pin: true, optedIn: true) == nil,
      "the current PIN opt-in gates status as well as publication")
let currentID = TopShelfSnapshot.PublicationID()
let priorID = TopShelfSnapshot.PublicationID()
for output in [TopShelfSnapshot.ProviderOutput.rows, .spotlight, .empty, .unavailable] {
    let receipt = TopShelfSnapshot.ProviderReceipt(output: output, publicationID: currentID)
    let match = TopShelfPlan.settingsPublication(.ready, last: receipt, written: currentID, read: currentID)
    check(match.contains("read this update") && !match.contains("displayed"),
          "only the current response confirms a read, never display")
    let previous = TopShelfPlan.settingsPublication(.ready, last: receipt, written: priorID, read: priorID)
    check(previous.contains("different") && !previous.contains("read this update"),
          "past extension output cannot confirm a current read")
    check(TopShelfPlan.settingsPublication(.empty, last: receipt) == TopShelfPlan.settingsPublication(.empty, last: nil),
          "an empty snapshot cannot inherit an earlier extension receipt")
}
let oldReader = TopShelfSnapshot.ProviderReceipt(output: .rows, publicationID: nil)
check(TopShelfPlan.settingsPublication(.ready, last: oldReader).contains("Earlier shelf format"),
      "a retained legacy snapshot never invents a matching response")
check(TopShelfPlan.settingsPublication(.ready, last: oldReader, written: currentID, read: currentID).contains("didn’t identify"),
      "an older extension response remains unattributed")
check(TopShelfPlan.settingsPublication(.ready, last: nil, written: currentID, read: currentID).contains("No recent"),
      "writing a snapshot cannot prove an extension response")
for (output, message) in [(TopShelfSnapshot.ProviderOutput.fileUnavailable, "open"),
                          (.invalidSnapshot, "invalid"), (.unavailable, "unavailable")] {
    let last = TopShelfSnapshot.ProviderReceipt(output: output, publicationID: nil)
    let explanation = TopShelfPlan.settingsPublication(.ready, last: last, written: currentID, read: currentID)
    check(explanation.contains(message) && !explanation.contains("read this update"),
          "a failed extension read explains its last result without confirming the new update")
}
check(settingsIssue(decision: "noCandidate")?.contains("Enable") == false,
      "the status explains the missing group without assuming a signing tool has a toggle")
let rejectedTitles = TopShelfSnapshot.ProviderReceipt(output: .noUsableTitles, publicationID: currentID)
check(TopShelfPlan.settingsPublication(.ready, last: rejectedTitles, written: currentID, read: currentID)
        .contains("no usable titles"),
      "a readable file with no valid actions differs from a deliberately empty publication")
check(TopShelfPlan.settingsPublication(.invalidPayload, last: oldReader).contains("read"),
      "a past response cannot cover a current read failure")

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

section("only private, enabled and unfiltered shelves may stage an automatic preview")

func permitsPreview(group: Group = .canonical, cw: Bool = true, rec: Bool = true, pin: Bool = false,
                    optedIn: Bool = false, kids: Bool = false, autoplay: Bool = true, savesData: Bool = false,
                    systemAllows: Bool = true, filtered: Bool = false) -> Bool {
    let input = TopShelfPlan.GateInput(showContinueWatching: cw, showRecommended: rec, profileHasPIN: pin,
                                      pinOptInOn: optedIn, isKids: kids, group: group)
    return TopShelfPlan.permitsPreview(input, autoplay: autoplay, savesData: savesData,
                                       systemAllows: systemAllows, requiresSelection: filtered)
}
check(permitsPreview() && permitsPreview(group: .dedicated, cw: false) && permitsPreview(rec: false),
      "each permitted part of a private shelf can carry its own preview")
check(!permitsPreview(group: .signer) && !permitsPreview(group: .none) && !permitsPreview(cw: false, rec: false),
      "shared signers, missing containers and hidden rows never stage a clip")
check(!permitsPreview(pin: true) && permitsPreview(pin: true, optedIn: true) &&
      !permitsPreview(pin: true, optedIn: true, kids: true) && !permitsPreview(kids: true),
      "the current PIN opt-in is required and never overrides a Kids restriction")
check(!permitsPreview(autoplay: false) && !permitsPreview(savesData: true) &&
      !permitsPreview(systemAllows: false) && !permitsPreview(filtered: true),
      "manual trailers, Save Data, accessibility and selection filters each suppress preview playback")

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

section("pinOptInIsStale: an opt-in that no longer counts is removed, so the same PIN set again does not wake it")

check(!TopShelfPlan.pinOptInIsStale(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: salt),
      "the marker of the current PIN is kept")
check(TopShelfPlan.pinOptInIsStale(storedMarker: marker, profileID: ownerProfile, pin: nil, salt: salt)
        && TopShelfPlan.pinOptInIsStale(storedMarker: marker, profileID: ownerProfile, pin: "", salt: salt),
      "the marker of a PIN that was removed is removed")
check(TopShelfPlan.pinOptInIsStale(storedMarker: marker, profileID: ownerProfile, pin: changedPIN, salt: salt),
      "the marker of a PIN that was changed is removed")
check(TopShelfPlan.pinOptInIsStale(storedMarker: "true", profileID: ownerProfile, pin: storedPIN, salt: salt)
        && TopShelfPlan.pinOptInIsStale(storedMarker: marker, profileID: ownerProfile, pin: storedPIN, salt: nil),
      "a stored value that is not the marker, or one with no salt to check it by, is removed")
// The order a viewer can take: choose Show under a PIN, remove the PIN, set the same digits again.
var storedOptIn: String? = marker
var currentPIN: String? = storedPIN
func sweep() {
    if let stored = storedOptIn,
       TopShelfPlan.pinOptInIsStale(storedMarker: stored, profileID: ownerProfile, pin: currentPIN, salt: salt) {
        storedOptIn = nil
    }
}
func gateIsClosed() -> Bool {
    TopShelfPlan.gate(TopShelfPlan.GateInput(
        showContinueWatching: true, showRecommended: true, profileHasPIN: currentPIN?.isEmpty == false,
        pinOptInOn: TopShelfPlan.pinOptInIsOn(storedMarker: storedOptIn, profileID: ownerProfile, pin: currentPIN,
                                              salt: salt),
        isKids: false, group: .canonical)).isClosed
}
sweep()
check(!gateIsClosed() && storedOptIn == marker, "a profile that chose Show under its PIN is shown")
currentPIN = nil
sweep()
check(storedOptIn == nil, "removing the PIN removes the choice")
currentPIN = storedPIN
sweep()
check(gateIsClosed(), "a PIN removed and then set again with the same digits hides the profile until it chooses again")
storedOptIn = marker
currentPIN = changedPIN
sweep()
currentPIN = storedPIN
sweep()
check(storedOptIn == nil && gateIsClosed(), "a PIN changed and then changed back hides the profile until it chooses again")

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

section("sheltersWideArt and returnsWideArt: whose pictures may wait, and who gets them back")

check(TopShelfPlan.sheltersWideArt(onEmpty: .staleIntent, group: .signer),
      "on a signer group pictures wait while the selection is momentarily not current")
check((everyReason + [.historyUnavailable]).filter { $0 != .staleIntent }.allSatisfy {
          !TopShelfPlan.sheltersWideArt(onEmpty: $0, group: .signer)
      },
      "no other reason keeps a picture")
check((privateGroups + [.none]).allSatisfy { group in
          (everyReason + [.historyUnavailable]).allSatisfy { !TopShelfPlan.sheltersWideArt(onEmpty: $0, group: group) }
      },
      "on any other group nothing moves")

func holder(_ profile: String = "p1", _ account: String = "1:a", watching: Bool = true, pin: Bool = false,
            optIn: Bool = false, kids: Bool = false) -> TopShelfPlan.WideHolder {
    .init(profileID: profile, account: account,
          gate: .init(showContinueWatching: watching, showRecommended: false, profileHasPIN: pin, pinOptInOn: optIn,
                      isKids: kids, group: .signer))
}
check(TopShelfPlan.returnsWideArt(keptFor: holder(), to: holder()), "the same profile, account and gate get their pictures back")
check([holder("p2"), holder("p1", "1:b"), holder("p1", "2:a"), holder(watching: false), holder(pin: true),
       holder(pin: true, optIn: true), holder(kids: true)].allSatisfy {
          !TopShelfPlan.returnsWideArt(keptFor: holder(), to: $0) && !TopShelfPlan.returnsWideArt(keptFor: $0, to: holder())
      },
      "another profile, account, stay in an account, PIN, Kids state or choice gets nothing, in either direction")
check(!TopShelfPlan.returnsWideArt(keptFor: holder(pin: true), to: holder(pin: true)), "a closed gate gets nothing, even its own")
check(!TopShelfPlan.returnsWideArt(keptFor: nil, to: holder()), "pictures of an unknown holder return to nobody")

section("widePassWait: what a picture pass waits for")

func wait(player: Bool = false, preview: Bool = false, away: Bool = false, merge: Bool = false) -> String? {
    TopShelfPlan.widePassWait(playerOpen: player, previewMoving: preview, inBackground: away, mergePending: merge)?.rawValue
}
check(wait() == nil && wait(away: true) == nil, "with nothing in the way the pass runs, in front and on the way out")
check(wait(player: true) == "player" && wait(preview: true) == "preview" && wait(merge: true) == "merge",
      "a full player, a moving preview and a pending merge each hold it")
check(wait(player: true, preview: true, away: true) == nil, "a player or preview nobody sees any more does not hold it")
check(wait(player: true, away: true, merge: true) == "merge" && wait(away: true, merge: true) == "merge",
      "a pending merge holds it in the background too")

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
          year: Int = 2026, day: Int? = nil) -> Selection {
    TopShelfPlan.select(forYou: forYou, catalogs: catalogs, scope: scope, forYouAllowed: forYouAllowed,
                        catalogsAllowed: catalogsAllowed, excluding: continueWatching, watchedIDs: watched,
                        currentYear: year, spotlightDay: day)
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

section("spotlight pools rotate only eligible titles")
let recentMovies = (1...65).map { film("tt" + String(5100000 + $0)) }
let popularShows = (1...65).map { show("tt" + String(5200000 + $0)) }
let catalogMix = TopShelfPlan.interleave(films: recentMovies, series: popularShows)
let sentinelFilm = film("tt7010000")
let todayPool = pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .all, day: 42)
let tomorrowPool = pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .all, day: 43)
check(todayPool.source == .catalogs && todayPool.items.count == 16 && todayPool.items.filter { $0.type == "series" }.count == 8
    && todayPool.items != tomorrowPool.items && todayPool.items == pick(catalogs: catalogMix, scope: .all, day: 42).items
    && todayPool.items.allSatisfy { catalogMix.prefix(100).contains($0) }, "rotate within a stable, mixed daily pool of 100")
check(pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .all).items == [sentinelFilm]
    && pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .all, catalogsAllowed: false, day: 42).items == [sentinelFilm]
    && pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .none, day: 42).items.isEmpty,
      "classic preference, hidden rails and closed gates remain intact")
let firstSeen = Set(todayPool.items.map(\.id))
let afterExclusion = pick(catalogs: catalogMix, scope: .all, watched: firstSeen, day: 42)
let commonPool = pick(catalogs: catalogMix, scope: .common, day: 42)
check(afterExclusion.items.count == 16 && firstSeen.isDisjoint(with: afterExclusion.items.map(\.id))
    && commonPool.items == pick(forYou: [sentinelFilm], catalogs: catalogMix, scope: .common, watched: firstSeen, day: 42).items
    && commonPool.items.allSatisfy { $0.background == nil && $0.poster == TopShelfPlan.commonPoster(forID: $0.id) },
      "personal exclusions apply before the cap and signer recommendations never use viewer state or supplied art")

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

// MARK: Wide art, the addresses a slot may ask

section("wideCandidates: the addresses one slot may ask for its wide image")

typealias Slot = TopShelfPlan.WideSlot
typealias Fetch = TopShelfPlan.WideFetchEnd
typealias Outcome = TopShelfPlan.WideOutcome

let derivedWide = "https://images.metahub.space/background/big/tt0111161/img"
let hintWide = "https://route.example/t/p/w1280/hint.jpg"
let suppliedWide = "https://addon.example/own/wide.jpg"
let ownPoster = "https://posters.example/tt0111161.jpg"
let everyScope: [Scope] = [.none, .common, .all]
let everySlotSource: [Source?] = [nil, .forYou, .catalogs]

/// The addresses of one slot. The defaults are a slot that was handed every kind of address, so each check
/// names only what it changes. A nil source is a Continue Watching slot.
func wide(_ source: Source?, _ scope: Scope, derived: String? = derivedWide, hint: String? = hintWide,
          supplied: String? = suppliedWide, poster: String? = ownPoster) -> [String] {
    TopShelfPlan.wideCandidates(source: source, scope: scope, derived: derived, routeHint: hint, supplied: supplied,
                                poster: poster)
}

check(everyScope.allSatisfy { wide(nil, $0) == [derivedWide, suppliedWide] },
      "a Continue Watching slot asks the id-derived address, then the supplied one, whatever the scope")
check(wide(.catalogs, .all) == [derivedWide, suppliedWide],
      "a built-in catalog slot asks the id-derived address, then the supplied one")
check(wide(.forYou, .all) == [hintWide, suppliedWide],
      "a For You slot asks the address that came with the title, then the supplied one")
check(everyScope.allSatisfy { scope in
          [String?.none, hintWide].allSatisfy { hint in
              [String?.none, suppliedWide].allSatisfy { supplied in
                  !wide(.forYou, scope, hint: hint, supplied: supplied).contains(derivedWide)
              }
          }
      } && wide(.forYou, .all, hint: nil, supplied: nil).isEmpty,
      "a For You slot never lists the derived address, even when it has no other")
check(wide(nil, .all, hint: "https://route.example/only-hint.jpg", supplied: nil) == [derivedWide]
        && wide(.catalogs, .all, hint: "https://route.example/only-hint.jpg", supplied: nil) == [derivedWide],
      "the address that came on the For You route is asked for a For You slot only")

section("wideCandidates: the common scope asks the id-derived address alone")

check(wide(.catalogs, .common) == [derivedWide],
      "in the common scope a recommended slot asks the id-derived address and nothing else")
check(wide(.catalogs, .common, derived: nil).isEmpty,
      "it has no second candidate: without a derived address it asks nothing")
check([String?.none, hintWide, "https://route.example/other.jpg"].allSatisfy { hint in
          [String?.none, suppliedWide, "https://focus.example/hero.jpg"].allSatisfy { supplied in
              [String?.none, ownPoster, "https://addon.example/own/poster.jpg"].allSatisfy { poster in
                  wide(.catalogs, .common, hint: hint, supplied: supplied, poster: poster) == [derivedWide]
              }
          }
      },
      "what came with the title, or from the viewer's own focus, never changes the addresses of the common scope")
check(wide(.forYou, .common).isEmpty,
      "For You has no slot in the common scope, so a slot named that way asks nothing")
check(wide(.forYou, .none).isEmpty && wide(.catalogs, .none).isEmpty,
      "with no recommended part a recommended slot asks nothing")

section("wideCandidates: https only, never the poster, at most two")

check(wide(nil, .all, derived: "http://images.example/wide.jpg", supplied: "file:///wide/a.jpg").isEmpty
        && wide(.forYou, .all, hint: "ftp://route.example/a.jpg", supplied: "route.example/a.jpg").isEmpty
        && wide(.catalogs, .all, derived: "https://", supplied: "").isEmpty
        && wide(.catalogs, .common, derived: "http://images.example/wide.jpg").isEmpty,
      "an address that is not https with a host is never asked")
check(wide(nil, .all, derived: "http://images.example/wide.jpg") == [suppliedWide]
        && wide(.forYou, .all, hint: nil) == [suppliedWide],
      "a refused or missing address does not cost the slot its other one")
check(wide(nil, .all, supplied: ownPoster) == [derivedWide]
        && wide(.catalogs, .all, derived: ownPoster) == [suppliedWide]
        && wide(.forYou, .all, hint: ownPoster, supplied: ownPoster).isEmpty
        && wide(.catalogs, .common, derived: ownPoster).isEmpty,
      "the poster is never asked as wide art")
check(wide(nil, .all, poster: nil) == [derivedWide, suppliedWide],
      "a title with no poster keeps both of its addresses")
check(wide(nil, .all, supplied: derivedWide) == [derivedWide] && wide(.forYou, .all, supplied: hintWide) == [hintWide],
      "an address given twice is asked once")

var candidateBoundsHold = true
var candidateLists = 0
for source in everySlotSource {
    for scope in everyScope {
        for derived in [String?.none, derivedWide, ownPoster, "http://plain.example/a.jpg"] {
            for hint in [String?.none, hintWide, derivedWide] {
                for supplied in [String?.none, suppliedWide, hintWide, ownPoster] {
                    candidateLists += 1
                    let listed = wide(source, scope, derived: derived, hint: hint, supplied: supplied)
                    if listed.count > 2 || Set(listed).count != listed.count || listed.contains(ownPoster)
                        || !listed.allSatisfy({ $0.hasPrefix("https://") }) {
                        candidateBoundsHold = false
                    }
                }
            }
        }
    }
}
check(candidateBoundsHold && candidateLists == 432,
      "no slot of any part and scope lists more than two addresses, an address twice, the poster or a plain http address")

let slotOfOne = Slot(id: "tt0111161", type: "movie", kind: .continueWatching, candidates: [derivedWide])
check(slotOfOne == Slot(id: "tt0111161", type: "movie", kind: .continueWatching, candidates: [derivedWide])
        && slotOfOne != Slot(id: "tt0111161", type: "series", kind: .continueWatching, candidates: [derivedWide])
        && slotOfOne != Slot(id: "tt0111161", type: "movie", kind: .recommended, candidates: [derivedWide])
        && slotOfOne != Slot(id: "tt0111161", type: "movie", kind: .continueWatching, candidates: [suppliedWide]),
      "a slot is its title, the part it belongs to and its addresses in order")

// MARK: Wide art, how a fetch and a slot ended

section("entersFailedList: only a refusal is remembered")

let everyEnd: [Fetch] = [.accepted, .refusedStatus, .refusedType, .refusedShape, .refusedSize, .transportError,
                         .cancelled, .budgetEnded, .notReached]
let refusals: [Fetch] = [.refusedStatus, .refusedType, .refusedShape, .refusedSize]

check(everyEnd.filter { TopShelfPlan.entersFailedList($0) } == refusals,
      "of the nine ways a fetch can end, only the four refusals enter the failed list")
check(!TopShelfPlan.entersFailedList(.transportError),
      "a transport error does not enter the failed list")
check(!TopShelfPlan.entersFailedList(.cancelled),
      "a cancellation does not enter it")
check(TopShelfPlan.entersFailedList(.refusedStatus),
      "a refused status does")
check(!TopShelfPlan.entersFailedList(.budgetEnded) && !TopShelfPlan.entersFailedList(.notReached)
        && !TopShelfPlan.entersFailedList(.accepted),
      "a slot the pass ran out of time for, one it never reached and a stored image do not enter it")

section("wideOutcome: one slot ends stored, rejected or undecided")

check(TopShelfPlan.wideOutcome([.accepted]) == .stored
        && TopShelfPlan.wideOutcome([.refusedShape, .accepted]) == .stored
        && TopShelfPlan.wideOutcome([.transportError, .accepted]) == .stored,
      "a slot with an accepted image is stored, whatever its other address did")
check(refusals.allSatisfy { TopShelfPlan.wideOutcome([$0]) == .rejected }
        && TopShelfPlan.wideOutcome([.refusedStatus, .refusedShape]) == .rejected,
      "a slot whose every address was refused is rejected")
check(TopShelfPlan.wideOutcome([.refusedShape, .transportError]) == .undecided
        && TopShelfPlan.wideOutcome([.transportError, .refusedShape]) == .undecided,
      "a slot whose candidates ended refused and transport error is undecided")
check([Fetch.transportError, .cancelled, .budgetEnded, .notReached].allSatisfy { TopShelfPlan.wideOutcome([$0]) == .undecided },
      "a transport error, a cancellation, the end of the budget and a slot never reached are each undecided")
check(TopShelfPlan.wideOutcome([]) == .rejected,
      "a slot with no address left to ask is decided: asking again would change nothing")

var outcomesHold = true
for first in everyEnd {
    for second in everyEnd {
        let expected: Outcome
        if first == .accepted || second == .accepted {
            expected = .stored
        } else if refusals.contains(first) && refusals.contains(second) {
            expected = .rejected
        } else {
            expected = .undecided
        }
        if TopShelfPlan.wideOutcome([first, second]) != expected { outcomesHold = false }
    }
}
check(outcomesHold,
      "over all 81 pairs of ends: stored with any accepted image, rejected only when both were refused, else undecided")
check([Outcome.stored, .rejected, .undecided].map(\.rawValue) == ["stored", "rejected", "undecided"],
      "the three outcomes are closed words")

section("acceptsWideArtwork: a real landscape image of a usable size")

let byteCap = TopShelfPlan.maxWideSourceBytes

func accepts(status: Int = 200, type: String? = "image/jpeg", bytes: Int = 300_000, _ width: Int, _ height: Int) -> Bool {
    TopShelfPlan.acceptsWideArtwork(statusCode: status, mimeType: type, byteCount: bytes, pixelWidth: width,
                                    pixelHeight: height)
}

func ending(status: Int = 200, type: String? = "image/jpeg", bytes: Int = 300_000, _ width: Int = 1920,
            _ height: Int = 1080) -> Fetch {
    TopShelfPlan.wideFetchEnd(statusCode: status, mimeType: type, byteCount: bytes, pixelWidth: width,
                              pixelHeight: height)
}

check(accepts(1920, 1080),
      "a 1920 by 1080 image is accepted")
check(!accepts(600, 900),
      "a 600 by 900 image is refused")
check(!accepts(1000, 562),
      "a 1000 by 562 image is refused: the shape is right and it is too small")
check(byteCap == 8 * 1024 * 1024 && !accepts(bytes: byteCap + 1, 1920, 1080) && accepts(bytes: byteCap, 1920, 1080),
      "over the byte cap of 8 MiB is refused")
check(["text/html", "application/json", "application/octet-stream", "", "imagejpeg"].allSatisfy { !accepts(type: $0, 1920, 1080) }
        && !accepts(type: nil, 1920, 1080),
      "a non image type, or no type, is refused")
check(["image/jpeg", "image/png", "image/webp", "IMAGE/JPEG"].allSatisfy { accepts(type: $0, 1920, 1080) },
      "any image type is accepted, however it is capitalised")
check([199, 300, 301, 304, 404, 500, 0, -1].allSatisfy { !accepts(status: $0, 1920, 1080) }
        && [200, 201, 299].allSatisfy { accepts(status: $0, 1920, 1080) },
      "a status outside 2xx is refused")
check(TopShelfPlan.minWidePixelWidth == 1280 && accepts(1280, 720) && !accepts(1279, 720),
      "the image must be at least 1280 pixels wide")
check(accepts(1600, 1000) && !accepts(1599, 1000) && accepts(1900, 1000) && !accepts(1901, 1000),
      "the width is between 1.6 and 1.9 times the height, both ends included")
check(accepts(3840, 2160) && accepts(4000, 2250) && !accepts(2560, 1080) && !accepts(1920, 1280) && !accepts(1080, 1920),
      "a larger 16:9 image is accepted; an ultrawide, a 3:2 and a portrait one are refused")
check(!accepts(1920, 0) && !accepts(0, 0) && !accepts(-1920, -1080) && !accepts(1920, -1080)
        && !accepts(bytes: 0, 1920, 1080) && !accepts(bytes: -1, 1920, 1080),
      "an image with no size, or a response with no bytes, is refused")

check(ending() == .accepted && ending(status: 404) == .refusedStatus && ending(type: "text/html") == .refusedType
        && ending(bytes: byteCap + 1) == .refusedSize && ending(600, 900) == .refusedShape
        && ending(1000, 562) == .refusedShape,
      "a refused response ends as the refusal of the rule it broke")
check(ending(status: 404, type: "text/html", bytes: byteCap + 1, 600, 900) == .refusedStatus
        && ending(type: "text/html", bytes: byteCap + 1, 600, 900) == .refusedType
        && ending(bytes: byteCap + 1, 600, 900) == .refusedSize
        && ending(bytes: 0) == .refusedType,
      "the first rule broken names the refusal: status, then type, then size, then shape")

var endsAgree = true
for status in [200, 204, 302, 404] {
    for type in [String?.none, "image/png", "text/plain"] {
        for bytes in [0, 1, byteCap, byteCap + 1] {
            for size in [(1920, 1080), (1280, 720), (600, 900), (1000, 562), (0, 0)] {
                let end = ending(status: status, type: type, bytes: bytes, size.0, size.1)
                let accepted = accepts(status: status, type: type, bytes: bytes, size.0, size.1)
                if accepted != (end == .accepted) || (!accepted && !refusals.contains(end)) { endsAgree = false }
            }
        }
    }
}
check(endsAgree,
      "a response is accepted exactly when it ends accepted, and every other response ends as one of the four refusals")

// MARK: Wide art, when the pass starts again

section("requiresWidePassRestart: when the wide images are fetched again")

// The same fixtures as the presentation table of TopShelfSnapshotTests: in-progress titles are numbered
// from 1 and recommended titles from 101, the number is also the title, and a title whose number is in
// `bare` has no wide art.
func slotItem(_ number: Int, type: String = "movie", wide: Bool = true, progress: Double = 0) -> Row {
    Row(id: "tt\(9_000_000 + number)", type: type, title: String(number),
        poster: "https://fixture.invalid/poster/\(number).jpg", progress: progress,
        wide: wide ? "file:///fixture/top-shelf-wide/\(number).jpg" : nil)
}

func watching(_ count: Int, bare: Set<Int> = []) -> [Row] {
    (0..<count).map { slotItem(1 + $0, wide: !bare.contains(1 + $0), progress: 0.5) }
}

func picks(_ count: Int, bare: Set<Int> = []) -> [Row] {
    (0..<count).map { slotItem(101 + $0, type: $0.isMultiple(of: 2) ? "movie" : "series", wide: !bare.contains(101 + $0)) }
}

/// The slots of one publication, built the way the writer builds them: one for each slot of the spotlight
/// order, each with the addresses `wideCandidates` allows it.
func slots(_ continueWatching: [Row], _ recommended: [Row], source: Source = .catalogs, scope: Scope = .all) -> [Slot] {
    TopShelfSnapshot.spotlightOrder(continueWatching: continueWatching, recommended: recommended).map { entry in
        Slot(id: entry.item.id, type: entry.item.type, kind: entry.kind,
             candidates: TopShelfPlan.wideCandidates(
                source: entry.kind == .recommended ? source : nil, scope: scope,
                derived: "https://images.metahub.space/background/big/\(entry.item.id)/img",
                routeHint: nil, supplied: nil, poster: entry.item.poster))
    }
}

/// One restart question. The defaults are a pass that ended long ago, for files that are all still on disk.
func restarts(previous: [Slot]?, current: [Slot], outcomes: [Outcome], filesPresent: Bool = true,
              running: Bool = false, since: TimeInterval? = 3_600, ignoreCooldown: Bool = false) -> Bool {
    TopShelfPlan.requiresWidePassRestart(previous: previous, current: current, outcomes: outcomes,
                                         storedFilesPresent: filesPresent, passRunning: running,
                                         secondsSinceLastPassEnded: since, ignoreCooldown: ignoreCooldown)
}

let tenSlots = slots(watching(4), picks(6))
let settled: [Outcome] = [.stored, .rejected, .stored, .stored, .rejected, .stored, .stored, .rejected, .stored, .stored]
let manyWaits: [TimeInterval?] = [nil, -5, 0, 1, 59, 60, 61, 3_600, 86_400]

check(tenSlots.count == 10 && tenSlots.prefix(4).allSatisfy { $0.kind == .continueWatching }
        && tenSlots.allSatisfy { $0.candidates.count == 1 } && TopShelfPlan.widePassRetryCooldown == 60,
      "the fixture is ten slots, in-progress titles first, and the cooldown is 60 seconds")
check(restarts(previous: nil, current: tenSlots, outcomes: [], since: nil),
      "the first slot list starts a pass")
check(manyWaits.allSatisfy { wait in
          [true, false].allSatisfy { ignore in
              !restarts(previous: tenSlots, current: tenSlots, outcomes: settled, since: wait, ignoreCooldown: ignore)
          }
      },
      "the same slots with every slot stored or rejected never start a pass, however long ago the last one ended")

// A pass that ran out of time after its third slot: the fourth was cut off by the budget and the rest were
// never reached.
let budgetEnded: [Outcome] = [
    TopShelfPlan.wideOutcome([.accepted]), TopShelfPlan.wideOutcome([.refusedShape]), TopShelfPlan.wideOutcome([.accepted]),
    TopShelfPlan.wideOutcome([.budgetEnded]),
] + Array(repeating: TopShelfPlan.wideOutcome([.notReached]), count: 6)

check(budgetEnded[3] == .undecided && budgetEnded[4] == .undecided
        && restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 61)
        && restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 60),
      "a pass ended by budget with slot 4 unvisited restarts after the cooldown")
check(restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 1, ignoreCooldown: true)
        && restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 0, ignoreCooldown: true),
      "and at once when the cooldown is ignored, as it is when the app becomes active")
check(!restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 1)
        && !restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 59)
        && !restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: 0),
      "and does not restart inside the cooldown")
check(restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: nil)
        && restarts(previous: tenSlots, current: tenSlots, outcomes: budgetEnded, since: -5),
      "an undecided slot is retried when no pass has ended yet, or when the clock has moved back past the last end")
check(restarts(previous: tenSlots, current: tenSlots, outcomes: Array(settled.prefix(7)), since: 61)
        && !restarts(previous: tenSlots, current: tenSlots, outcomes: Array(settled.prefix(7)), since: 10)
        && restarts(previous: tenSlots, current: tenSlots, outcomes: [], since: 61),
      "a slot the last pass left no outcome for counts as undecided")

check(manyWaits.allSatisfy { wait in
          [true, false].allSatisfy { ignore in
              [true, false].allSatisfy { files in
                  [settled, budgetEnded, []].allSatisfy { outcomes in
                      !restarts(previous: tenSlots, current: tenSlots, outcomes: outcomes, filesPresent: files,
                                running: true, since: wait, ignoreCooldown: ignore)
                  }
              }
          }
      },
      "a running pass for the same slots never restarts")
check(restarts(previous: tenSlots, current: slots(watching(5), picks(5)), outcomes: [], running: true, since: nil),
      "a running pass for other slots is restarted for the new ones")

// Twenty publications in which only the progress of an in-progress title moves.
var progressOnlyHolds = true
for step in 1...20 {
    let moved = watching(4).enumerated().map { (index, row) in
        index == step % 4 ? row.replacingProgress(Double(step) / 21) : row
    }
    let current = slots(moved, picks(6))
    if moved == watching(4) || current != tenSlots { progressOnlyHolds = false }
    for wait in manyWaits {
        for ignore in [true, false] where restarts(previous: tenSlots, current: current, outcomes: settled, since: wait,
                                                   ignoreCooldown: ignore) {
            progressOnlyHolds = false
        }
    }
}
check(progressOnlyHolds,
      "twenty progress-only changes with every slot stored or rejected never restart")

let reordered = [tenSlots[1], tenSlots[0]] + tenSlots.dropFirst(2)
let readdressed = [Slot(id: tenSlots[0].id, type: tenSlots[0].type, kind: tenSlots[0].kind, candidates: [suppliedWide])]
    + tenSlots.dropFirst()
check(restarts(previous: tenSlots, current: reordered, outcomes: settled, since: 1),
      "a changed slot order does")
check(restarts(previous: tenSlots, current: readdressed, outcomes: settled, since: 1)
        && restarts(previous: tenSlots, current: Array(tenSlots.dropLast()), outcomes: settled, since: 1)
        && restarts(previous: Array(tenSlots.dropLast()), current: tenSlots, outcomes: Array(settled.dropLast()), since: 1)
        && restarts(previous: tenSlots, current: slots(watching(4), picks(6), source: .forYou), outcomes: settled, since: 1),
      "a changed address, a slot fewer, a slot more and another source each do, without waiting for the cooldown")
check(restarts(previous: tenSlots, current: tenSlots, outcomes: settled, filesPresent: false, since: 1),
      "a file missing after a cache purge does")
check(manyWaits.allSatisfy { wait in
          [true, false].allSatisfy { running in
              [true, false].allSatisfy { files in
                  !restarts(previous: tenSlots, current: [], outcomes: settled, filesPresent: files, running: running,
                            since: wait, ignoreCooldown: true)
                      && !restarts(previous: nil, current: [], outcomes: [], filesPresent: files, running: running,
                                   since: wait, ignoreCooldown: true)
              }
          }
      },
      "with no slots there is nothing to fetch, so no pass starts")

// MARK: Layout

section("layout: a spotlight only when the extension would show one")

typealias Layout = TopShelfSnapshot.Layout
typealias Reason = TopShelfPlan.LayoutReason
typealias Shelf = TopShelfSnapshot.Content

func shelf(_ continueWatching: [Row], _ recommended: [Row], _ layout: Layout = .rows) -> Shelf {
    Shelf(items: continueWatching, recommended: recommended, layout: layout, labels: nil)
}

/// One layout decision. The defaults are the viewer's default: spotlight asked for, the remote switch on,
/// local history, no slot still waiting.
func decide(_ continueWatching: [Row], _ recommended: [Row], requested: Layout = .spotlight, remote: Bool = true,
            local: Bool = true, undecided: Bool = false) -> (layout: Layout, reason: Reason) {
    TopShelfPlan.layout(requested: requested, remoteSpotlightOn: remote, continueWatchingIsLocal: local,
                        content: shelf(continueWatching, recommended), anySlotUndecided: undecided)
}

/// What the extension decides for one content. It hands `presentation(for:)` the two parts, the layout and
/// the labels of the file it read, and a wide value that reaches it names a stored image.
func extensionShows(_ content: Shelf) -> TopShelfSnapshot.Presentation {
    TopShelfSnapshot.presentation(for: TopShelfSnapshot.ReadResult(
        status: .ready, items: content.items, recommended: content.recommended, layout: content.layout,
        labels: content.labels))
}

func isSpotlight(_ presentation: TopShelfSnapshot.Presentation) -> Bool {
    if case .spotlight = presentation { return true }
    return false
}

func isRows(_ presentation: TopShelfSnapshot.Presentation) -> Bool {
    if case .rows = presentation { return true }
    return false
}

// The shapes of the presentation table of TopShelfSnapshotTests, with the reason each one is given.
let shelves: [(name: String, continueWatching: [Row], recommended: [Row], layout: Layout, reason: Reason)] = [
    ("ten wide items are a spotlight", watching(4), picks(6), .spotlight, .spotlight),
    ("eight in progress and eight recommended are a spotlight", watching(8), picks(8), .spotlight, .spotlight),
    ("three in progress and two recommended are a spotlight", watching(3), picks(2), .spotlight, .spotlight),
    ("eight in progress and no recommended are a spotlight", watching(8), [], .spotlight, .spotlight),
    ("in-progress titles that take more slots are a spotlight", watching(8), picks(3), .spotlight, .spotlight),
    ("exactly three wide slots are a spotlight", watching(2), picks(1), .spotlight, .spotlight),
    ("no in-progress titles and four wide recommended are a spotlight", [], picks(4), .spotlight, .spotlight),
    ("a recommended title without wide art does not stop a spotlight",
     watching(4), picks(6, bare: [103]), .spotlight, .spotlight),
    ("a skipped recommended title outside the first slot does not stop a spotlight",
     watching(4), picks(8, bare: [101]), .spotlight, .spotlight),
    ("an in-progress title outside the slots needs no wide art",
     watching(8, bare: [5, 6, 7, 8]), picks(8), .spotlight, .spotlight),
    ("in-progress titles alone are a spotlight when no recommended title has wide art",
     watching(4), picks(6, bare: Set(101...106)), .spotlight, .spotlight),
    ("one resume image fills the shelf", watching(1), [], .spotlight, .spotlight),
    ("two wide items share the carousel", watching(1), picks(1), .spotlight, .spotlight),
    ("when only two recommended titles have art they can still fill the shelf",
     [], picks(5, bare: [102, 104, 105]), .spotlight, .spotlight),
    ("one missing Continue Watching slot still leaves a spotlight", watching(4, bare: [2]), picks(6), .spotlight, .spotlight),
    ("one in-progress title without wide art is rows however many recommended titles have it",
     watching(1, bare: [1]), picks(8), .rows, .noWideForContinue),
    ("nothing to show is rows, and the reason says empty", [], [], .rows, .empty),
]

for row in shelves {
    let decided = decide(row.continueWatching, row.recommended)
    check(decided.layout == row.layout && decided.reason == row.reason,
          row.name + (decided.layout == row.layout && decided.reason == row.reason
                        ? "" : " (got \(decided.layout.rawValue), \(decided.reason.rawValue))"))
}

section("layout: what forces rows, and the word that says why")

let tenWide = (continueWatching: watching(4), recommended: picks(6))

check(decide(tenWide.continueWatching, tenWide.recommended, requested: .rows) == (.rows, .viewerChoice),
      "the viewer's choice of rows gives rows with reason viewerChoice")
check(decide(tenWide.continueWatching, tenWide.recommended, remote: false) == (.rows, .remoteOff),
      "the remote switch off forces rows with reason remoteOff")
check(decide(tenWide.continueWatching, tenWide.recommended, local: false) == (.rows, .serviceSource),
      "a service source forces rows with reason serviceSource")
check(decide([], picks(4), local: false) == (.spotlight, .spotlight),
      "with no Continue Watching part there is no service row, so recommended titles alone may be a spotlight")
check(decide(tenWide.continueWatching, tenWide.recommended, requested: .rows, remote: false, local: false) == (.rows, .viewerChoice)
        && decide(tenWide.continueWatching, tenWide.recommended, remote: false, local: false) == (.rows, .remoteOff),
      "when several things force rows the reason is the first of: the viewer's choice, the remote switch, the service source")
check([Layout.spotlight, .rows].allSatisfy { requested in
          [true, false].allSatisfy { remote in
              [true, false].allSatisfy { local in
                  [true, false].allSatisfy { undecided in
                      decide([], [], requested: requested, remote: remote, local: local, undecided: undecided) == (.rows, .empty)
                  }
              }
          }
      },
      "nothing to show is always rows with reason empty")
check(decide(watching(1, bare: [1]), picks(6), undecided: true) == (.rows, .widePending),
      "do not hide all resume titles just to show recommendations while their art is pending")
check(decide([], picks(1, bare: [101]), undecided: true) == (.rows, .widePending)
        && decide([], picks(1, bare: [101]), undecided: false) == (.rows, .belowMinimum),
      "too few wide images while a slot is still undecided is widePending, and belowMinimum once every slot is decided")
check(decide(tenWide.continueWatching, picks(6, bare: [106]), undecided: true) == (.spotlight, .spotlight),
      "a slot still undecided does not take away a spotlight that the stored images already allow")
check(decide(tenWide.continueWatching, tenWide.recommended, requested: .rows, undecided: true) == (.rows, .viewerChoice)
        && decide(tenWide.continueWatching, tenWide.recommended, remote: false, undecided: true) == (.rows, .remoteOff)
        && decide(tenWide.continueWatching, tenWide.recommended, local: false, undecided: true) == (.rows, .serviceSource),
      "an undecided slot never replaces the reason of a shelf that is rows by rule")
check([Reason.spotlight, .viewerChoice, .remoteOff, .serviceSource, .noWideForContinue, .belowMinimum, .widePending, .empty]
          .map(\.rawValue) == ["spotlight", "viewerChoice", "remoteOff", "serviceSource", "noWideForContinue", "belowMinimum",
                               "widePending", "empty"],
      "the reasons are the eight closed words a log line may carry")

section("layout agrees with TopShelfSnapshot.presentation(for:) on the same content")

for row in shelves {
    let decided = decide(row.continueWatching, row.recommended)
    let asked = extensionShows(shelf(row.continueWatching, row.recommended, .spotlight))
    let written = extensionShows(shelf(row.continueWatching, row.recommended, decided.layout))
    check((decided.layout == .spotlight) == isSpotlight(asked) && isSpotlight(written) == (decided.layout == .spotlight)
            && (written == .none) == (decided.reason == .empty),
          "the extension agrees: " + row.name)
}

// Every size of the two parts up to nine, with five ways of leaving titles without wide art in each part.
let barePatterns: [(Int) -> Bool] = [{ _ in false }, { $0 == 0 }, { $0 % 2 == 1 }, { $0 >= 4 }, { _ in true }]
var layoutAgrees = true
var reasonsHold = true
var forcedRowsHold = true
var sweptShelves = 0
for inProgress in 0...9 {
    for recommendedCount in 0...9 {
        for bareInProgress in barePatterns {
            for bareRecommended in barePatterns {
                sweptShelves += 1
                let first = (0..<inProgress).map { slotItem(1 + $0, wide: !bareInProgress($0), progress: 0.5) }
                let second = (0..<recommendedCount).map { slotItem(101 + $0, wide: !bareRecommended($0)) }
                let asked = extensionShows(shelf(first, second, .spotlight))
                let slotWithoutWide = TopShelfSnapshot.spotlightOrder(continueWatching: first, recommended: second)
                    .contains { $0.kind == .continueWatching && $0.item.wide == nil }
                for undecided in [false, true] {
                    let decided = decide(first, second, undecided: undecided)
                    let written = extensionShows(shelf(first, second, decided.layout))
                    if (decided.layout == .spotlight) != isSpotlight(asked) { layoutAgrees = false }
                    if isSpotlight(written) != (decided.layout == .spotlight) { layoutAgrees = false }
                    if (decided.reason == .spotlight) != (decided.layout == .spotlight) { reasonsHold = false }
                    if (decided.reason == .empty) != (written == .none) { reasonsHold = false }
                    if isRows(written) {
                        let expected: Reason = undecided ? .widePending : (slotWithoutWide ? .noWideForContinue : .belowMinimum)
                        if decided.reason != expected { reasonsHold = false }
                    }
                }
                for forced in [decide(first, second, requested: .rows), decide(first, second, remote: false),
                               decide(first, second, local: false)] {
                    let stillSpotlight = forced.layout == .spotlight
                    // A service source only forces rows when there is a Continue Watching row to protect.
                    if stillSpotlight && !(first.isEmpty && forced.reason == .spotlight) { forcedRowsHold = false }
                    if isSpotlight(extensionShows(shelf(first, second, forced.layout))) != stillSpotlight { forcedRowsHold = false }
                }
            }
        }
    }
}
check(sweptShelves == 2_500 && layoutAgrees,
      "over 2,500 shelves the app asks for a spotlight exactly when the extension shows one for the same content")
check(reasonsHold,
      "over the same shelves the reason is spotlight only for a spotlight, empty only for nothing, and otherwise names what is missing")
check(forcedRowsHold,
      "over the same shelves the viewer's choice, the remote switch and a service row never leave a spotlight")

// MARK: Compose

section("compose: the content of one publication")

let shelfLabels = TopShelfSnapshot.Labels(continueWatching: "Weiterschauen", recommended: "Empfohlen")

func composed(_ continueWatching: [Row], _ recommended: [Row], requested: Layout = .spotlight, remote: Bool = true,
              local: Bool = true, undecided: Bool = false) -> (content: Shelf, reason: Reason) {
    TopShelfPlan.compose(continueWatching: continueWatching, recommended: recommended, labels: shelfLabels,
                         requested: requested, remoteSpotlightOn: remote, continueWatchingIsLocal: local,
                         anySlotUndecided: undecided)
}

let composedTen = composed(watching(4), picks(6))
check(composedTen.content == Shelf(items: watching(4), recommended: picks(6), layout: .spotlight, labels: shelfLabels)
        && composedTen.reason == .spotlight,
      "both parts as given, the section titles, and the layout the rules decide")

var composeFollowsLayout = true
for row in shelves {
    for requested in [Layout.spotlight, .rows] {
        for remote in [true, false] {
            for local in [true, false] {
                for undecided in [true, false] {
                    let whole = composed(row.continueWatching, row.recommended, requested: requested, remote: remote,
                                         local: local, undecided: undecided)
                    let decided = decide(row.continueWatching, row.recommended, requested: requested, remote: remote,
                                         local: local, undecided: undecided)
                    if whole.content.layout != decided.layout || whole.reason != decided.reason
                        || whole.content.items != row.continueWatching || whole.content.recommended != row.recommended {
                        composeFollowsLayout = false
                    }
                    if isSpotlight(extensionShows(whole.content)) != (whole.reason == .spotlight) { composeFollowsLayout = false }
                }
            }
        }
    }
}
check(composeFollowsLayout,
      "for every shelf and every setting the layout and the reason are those of layout, and the extension shows a spotlight exactly then")

let composedNine = composed(watching(9), picks(9))
check(composedNine.content.items == watching(8) && composedNine.content.recommended == picks(9)
        && TopShelfSnapshot.maxItems == 8 && TopShelfSnapshot.maxRecommended == 8,
      "a spotlight keeps the ninth recommendation as well as eight resume titles")
// A ninth in-progress title is cut. Here it repeats the third recommended title, so with it five recommended
// titles would count as four, a sixth in-progress title would take a slot, and that one has no wide image.
let withNinth = composed(watching(8, bare: [6]) + [slotItem(103, progress: 0.5)], picks(5))
check(withNinth.content.items == watching(8, bare: [6]) && withNinth.content.layout == .spotlight
        && withNinth.reason == .spotlight && isSpotlight(extensionShows(withNinth.content)),
      "the layout is decided on the titles that are written, not on one that was cut")

// Only the progress or the poster of an in-progress title differs, as in a progress-only merge or when a
// stored poster replaces a remote one.
var recommendedIsStable = true
for step in 1...20 {
    let moved = watching(4).enumerated().map { (index, row) in
        index == step % 4 ? row.replacingProgress(Double(step) / 21) : row
    }
    let again = composed(moved, picks(6))
    if again.content.recommended != composedTen.content.recommended || again.content.layout != .spotlight
        || again.reason != .spotlight || again.content.items != moved {
        recommendedIsStable = false
    }
}
for poster in [String?.none, "file:///fixture/top-shelf-artwork/1.webp", "https://fixture.invalid/poster/other.jpg"] {
    let replaced = [watching(4)[0].replacingPoster(poster)] + watching(4).dropFirst()
    let again = composed(replaced, picks(6))
    if again.content.recommended != composedTen.content.recommended || again.content.layout != composedTen.content.layout
        || again.content.items != replaced {
        recommendedIsStable = false
    }
}
check(recommendedIsStable,
      "compose returns the same recommended part when only progress or a poster of a Continue Watching item differs")

let alsoInProgress = [slotItem(1), slotItem(101), slotItem(102, type: "series")]
let overlapping = composed(watching(2), alsoInProgress)
check(overlapping.content.recommended == alsoInProgress,
      "a recommended title that is also in progress is written as given: compose filters nothing, selection does")
if case let .spotlight(entries) = extensionShows(overlapping.content) {
    check(entries.map(\.item.title) == ["1", "2", "101", "102"],
          "and the extension shows that title once, as the row the viewer can resume")
} else {
    check(false, "and the extension shows that title once, as the row the viewer can resume")
}

let composedNothing = composed([], [])
check(composedNothing.content == Shelf(items: [], recommended: [], layout: .rows, labels: nil) && composedNothing.reason == .empty
        && composed([], [], requested: .rows, remote: false, local: false, undecided: true).content == composedNothing.content,
      "nothing to show composes to the content of a cleared shelf: no titles, the rows layout and no section titles")
check(composed(watching(1), []).content.labels == shelfLabels && composed([], picks(1)).content.labels == shelfLabels,
      "a content with a title in either part carries the section titles")

section("compose, written and read back: the extension shows what the app decided")

/// A disposable folder under the system temporary directory, so a run creates nothing beside the sources.
func disposableDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("vortx-top-shelf-plan-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func onDisk(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

do {
    let container = try disposableDirectory("compose")
    defer { try? FileManager.default.removeItem(at: container) }
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    try FileManager.default.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
    // The contract never decodes an image, so a few bytes that start like a JPEG stand in for one.
    let jpegBytes = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10])

    func wideFile(_ row: Row) -> URL? {
        TopShelfSnapshot.wideArtworkURL(for: "https://images.fixture.invalid/background/\(row.type)/\(row.id)", in: wideDirectory)
    }
    /// The row as the writer decorates it: it names its wide file only while that file is on disk.
    func decorated(_ row: Row) -> Row {
        guard let file = wideFile(row), onDisk(file) else { return row.replacingWide(nil) }
        return row.replacingWide(file.absoluteString)
    }
    func published(_ continueWatching: [Row], _ recommended: [Row], undecided: Bool = false)
        -> (reason: Reason, result: TopShelfSnapshot.WriteResult) {
        let whole = composed(continueWatching.map(decorated), recommended.map(decorated), undecided: undecided)
        return (whole.reason, TopShelfSnapshot.writeResult(whole.content, inContainer: container))
    }
    func shown() -> TopShelfSnapshot.Presentation {
        TopShelfSnapshot.presentation(for: TopShelfSnapshot.readResult(inContainer: container))
    }

    check(TopShelfSnapshot.writeResult([], inContainer: container) == .written
            && TopShelfSnapshot.writeResult(composedNothing.content, inContainer: container) == .unchanged
            && shown() == .none,
          "an empty composition written over a cleared shelf changes nothing")

    let waiting = published(watching(4), picks(6), undecided: true)
    check(waiting.reason == .widePending && waiting.result == .written && isRows(shown()),
          "before any wide image is stored the titles publish as rows, and the reason says the images are pending")

    for row in watching(4) + picks(6) {
        guard let file = wideFile(row) else { throw CocoaError(.fileNoSuchFile) }
        try jpegBytes.write(to: file)
    }
    let ready = published(watching(4), picks(6))
    check(ready.reason == .spotlight && ready.result == .written,
          "once every slot has a stored image the same titles publish as a spotlight")
    if case let .spotlight(entries) = shown() {
        check(entries.map(\.item.title) == (Array(1...4) + Array(101...106)).map { String($0) },
              "and the extension shows all ten, in-progress titles first")
    } else {
        check(false, "and the extension shows all ten, in-progress titles first")
    }
    check(published(watching(4), picks(6)).result == .unchanged,
          "publishing the same titles again writes nothing")

    let moved = [watching(4)[0].replacingProgress(0.9)] + watching(4).dropFirst()
    let progressed = published(moved, picks(6))
    check(progressed.reason == .spotlight && progressed.result == .written && isSpotlight(shown()),
          "a change of progress alone is written and stays a spotlight")

    guard let purgedFile = wideFile(watching(4)[1]) else { throw CocoaError(.fileNoSuchFile) }
    try FileManager.default.removeItem(at: purgedFile)
    check(isSpotlight(shown()),
          "purging one in-progress image leaves the remaining spotlight intact")
    let purged = published(moved, picks(6))
    check(purged.reason == .spotlight && purged.result == .written && isSpotlight(shown()),
          "and the next app publication keeps the spotlight")
} catch {
    check(false, "disposable compose fixture failed: \(error)")
}

// MARK: Retained recommendations

section("resolve: the raw lists one publication selects from")

typealias Retained = TopShelfPlan.RetainedRecommendations
typealias Fresh = TopShelfPlan.Freshness
typealias Lists = (forYou: [Candidate], catalogs: [Candidate], save: Retained?)

let oneDay: TimeInterval = 24 * 60 * 60
let sevenDays: TimeInterval = 7 * oneDay
// The moment every resolution below happens at unless it says otherwise. No check reads the clock. The
// fraction of a second is there so that the stored form is seen to keep it.
let today = Date(timeIntervalSince1970: 1_796_947_200.25)
let viewer = "5F0C2B9E-3A51-4D0B-9C1E-0123456789AB"
let otherViewer = "A4D1E7C2-77F0-4B6A-8E55-BA9876543210"

let keptInterests = [film("tt3000001"), show("tt3000002"), film("tt3000003")]
let keptBuiltIn = [film("tt4000001"), show("tt4000002"), film("tt4000003")]
let freshInterests = [show("tt3100001"), film("tt3100002")]
let freshBuiltIn = [film("tt4100001"), show("tt4100002")]

/// A retained copy that was saved `age` seconds before `today`. The defaults are a day-old copy for `viewer`
/// that holds a list from each source.
func retainedCopy(for profile: String = viewer, age: TimeInterval = oneDay, forYou: [Candidate] = keptInterests,
                  catalogs: [Candidate] = keptBuiltIn) -> Retained {
    Retained(profileID: profile, savedAt: today.addingTimeInterval(-age), forYou: forYou, catalogs: catalogs)
}

/// One resolution. The defaults are the active profile `viewer`, at `today`, with neither source answered yet.
func resolved(forYou: Fresh = .pending, catalogs: Fresh = .pending, retained: Retained?, profile: String = viewer,
              at now: Date = today) -> Lists {
    TopShelfPlan.resolve(forYou: forYou, catalogs: catalogs, retained: retained, profileID: profile, now: now)
}

func isEmptyHanded(_ lists: Lists) -> Bool { lists.forYou.isEmpty && lists.catalogs.isEmpty && lists.save == nil }

let fromCopy = resolved(retained: retainedCopy())
check(fromCopy.forYou == keptInterests && fromCopy.catalogs == keptBuiltIn && fromCopy.save == nil,
      "with neither source answered yet both lists come from the retained copy, and nothing new is saved")
check(isEmptyHanded(resolved(retained: nil)),
      "with no retained copy a pending source gives nothing")
check(isEmptyHanded(resolved(retained: retainedCopy(for: otherViewer))),
      "a retained copy for another profile is ignored")
check(isEmptyHanded(resolved(retained: retainedCopy(for: viewer.lowercased())))
        && isEmptyHanded(resolved(retained: retainedCopy(for: viewer + " ")))
        && isEmptyHanded(resolved(retained: retainedCopy(for: "")))
        && isEmptyHanded(resolved(retained: retainedCopy(for: ""), profile: "")),
      "the profile id has to match exactly, and no profile at all matches no copy")
check(isEmptyHanded(resolved(retained: retainedCopy(age: sevenDays + 1)))
        && isEmptyHanded(resolved(retained: retainedCopy(age: 30 * oneDay))),
      "a retained copy older than seven days is ignored")
check(resolved(retained: retainedCopy(age: sevenDays)).forYou == keptInterests
        && resolved(retained: retainedCopy(age: 0)).catalogs == keptBuiltIn
        && TopShelfPlan.retentionLifetime == sevenDays,
      "a copy that is exactly seven days old, or was saved this instant, is still used")
check(isEmptyHanded(resolved(retained: retainedCopy(age: -1)))
        && isEmptyHanded(resolved(retained: retainedCopy(age: -sevenDays))),
      "a copy dated after now is ignored: its age cannot be known")

let catalogsAnswered = resolved(catalogs: .answered(freshBuiltIn), retained: retainedCopy())
let forYouAnswered = resolved(forYou: .answered(freshInterests), retained: retainedCopy())
check(catalogsAnswered.forYou == keptInterests && catalogsAnswered.catalogs == freshBuiltIn
        && forYouAnswered.forYou == freshInterests && forYouAnswered.catalogs == keptBuiltIn,
      "a pending source uses its retained list and an answered source beside it uses its answer")
let bothAnswered = resolved(forYou: .answered(freshInterests), catalogs: .answered(freshBuiltIn), retained: retainedCopy())
check(bothAnswered.forYou == freshInterests && bothAnswered.catalogs == freshBuiltIn,
      "when both sources have answered, nothing of the retained copy is used")
check(resolved(forYou: .answered(freshInterests), retained: retainedCopy(for: otherViewer)).catalogs.isEmpty
        && resolved(catalogs: .answered(freshBuiltIn), retained: retainedCopy(age: sevenDays + 1)).forYou.isEmpty,
      "an answer does not make another profile's copy, or an expired one, usable for the source beside it")

let cleared = resolved(forYou: .answered([]), retained: retainedCopy())
check(cleared.forYou.isEmpty && cleared.catalogs == keptBuiltIn
        && cleared.save?.forYou == [] && cleared.save?.catalogs == keptBuiltIn,
      "a source that answered with nothing clears its list, and the list beside it is kept")
let clearedBoth = resolved(forYou: .answered([]), catalogs: .answered([]), retained: retainedCopy())
check(clearedBoth.forYou.isEmpty && clearedBoth.catalogs.isEmpty
        && clearedBoth.save == Retained(profileID: viewer, savedAt: today, forYou: [], catalogs: []),
      "two sources that answered with nothing leave an empty copy")

section("resolve: an answered source asks to save")

let firstAnswer = resolved(forYou: .answered(freshInterests), retained: nil)
check(firstAnswer.save == Retained(profileID: viewer, savedAt: today, forYou: freshInterests, catalogs: []),
      "an answered source asks to save: the copy names the profile, the moment and the raw answer")
check(resolved(catalogs: .answered(freshBuiltIn), retained: nil).save
        == Retained(profileID: viewer, savedAt: today, forYou: [], catalogs: freshBuiltIn)
        && bothAnswered.save == Retained(profileID: viewer, savedAt: today, forYou: freshInterests, catalogs: freshBuiltIn),
      "either source alone asks to save, and two answers are saved together")
check(resolved(forYou: .answered(freshInterests), retained: retainedCopy(for: otherViewer)).save
        == Retained(profileID: viewer, savedAt: today, forYou: freshInterests, catalogs: []),
      "the copy that replaces another profile's carries nothing of it")
check(resolved(retained: retainedCopy()).save == nil && resolved(retained: retainedCopy(age: 30 * oneDay)).save == nil
        && resolved(retained: retainedCopy(age: 3 * oneDay, forYou: [], catalogs: [])).save == nil,
      "with neither source answered there is nothing to save, whatever the retained copy is")

let unfiltered = [
    film("tt3200001"), film("tt3200001"), make("tt3200002", "movie", "No poster", poster: nil),
    film("tt3200003", release: "2099"), make("other:77", "series", "Another catalogue", poster: "http://plain.example/p.jpg"),
]
let rawAnswer = resolved(forYou: .answered(unfiltered), retained: nil)
check(rawAnswer.forYou == unfiltered && rawAnswer.save?.forYou == unfiltered,
      "what is used and what is saved is the raw answer: resolve drops nothing, because it decides nothing")

let thirty = (1...30).map { film("tt33000\($0 < 10 ? "0" : "")\($0)") }
let longAnswer = resolved(forYou: .answered(thirty), catalogs: .answered(thirty), retained: nil)
check(TopShelfPlan.maxRetainedCandidates == 24 && longAnswer.forYou == thirty && longAnswer.catalogs == thirty
        && longAnswer.save?.forYou == Array(thirty.prefix(24)) && longAnswer.save?.catalogs == Array(thirty.prefix(24)),
      "an answer is used whole, and at most 24 candidates of each list are saved")
let longCopy = resolved(retained: retainedCopy(forYou: thirty, catalogs: thirty))
check(longCopy.forYou == Array(thirty.prefix(24)) && longCopy.catalogs == Array(thirty.prefix(24)),
      "a retained list that holds more than that is read up to its 24th candidate")

let nobody = resolved(forYou: .answered(freshInterests), catalogs: .answered(freshBuiltIn), retained: retainedCopy(), profile: "")
check(nobody.forYou == freshInterests && nobody.catalogs == freshBuiltIn && nobody.save == nil,
      "with no active profile an answer is still handed on, and nothing is saved under an empty name")

section("resolve: a retained list never outlives seven days")

let carried = resolved(catalogs: .answered(freshBuiltIn), retained: retainedCopy(age: 3 * oneDay))
check(carried.save == Retained(profileID: viewer, savedAt: today.addingTimeInterval(-3 * oneDay), forYou: keptInterests,
                               catalogs: freshBuiltIn),
      "a copy that carries a retained list for a pending source keeps that list's date")
check(resolved(catalogs: .answered(freshBuiltIn), retained: retainedCopy(age: 3 * oneDay, forYou: [])).save?.savedAt == today
        && resolved(catalogs: .answered(freshBuiltIn), retained: retainedCopy(age: sevenDays + 1)).save?.savedAt == today,
      "a copy that carries nothing old is dated now")

// For You answers once and then never again, while the built-in catalog answers on every later day.
var held: Retained? = resolved(forYou: .answered(keptInterests), catalogs: .answered(keptBuiltIn), retained: nil).save
var daysWithInterests: [Int] = []
for dayNumber in 1...12 {
    let later = today.addingTimeInterval(Double(dayNumber) * oneDay)
    let answer = dayNumber.isMultiple(of: 2) ? freshBuiltIn : keptBuiltIn
    let lists = resolved(catalogs: .answered(answer), retained: held, at: later)
    if !lists.forYou.isEmpty { daysWithInterests.append(dayNumber) }
    if let save = lists.save { held = save }
}
check(daysWithInterests == Array(1...7),
      "a For You list carried beside a catalog that answers every day is used for seven days and no longer")
check(held?.forYou == [] && held?.catalogs == freshBuiltIn && held?.savedAt == today.addingTimeInterval(12 * oneDay),
      "and after that the copy holds the catalog's last answer alone, dated when it was given")

section("resolve: nothing is saved when nothing changed")

func sameAnswers(over copy: Retained) -> Lists {
    resolved(forYou: .answered(keptInterests), catalogs: .answered(keptBuiltIn), retained: copy)
}

check(sameAnswers(over: retainedCopy(age: 3_600)).save == nil
        && sameAnswers(over: retainedCopy(age: 3_600)).forYou == keptInterests,
      "the same two answers as the copy saved an hour ago are used and not saved again")
check(sameAnswers(over: retainedCopy(age: oneDay - 1)).save == nil
        && sameAnswers(over: retainedCopy(age: oneDay)).save
            == Retained(profileID: viewer, savedAt: today, forYou: keptInterests, catalogs: keptBuiltIn)
        && TopShelfPlan.retentionRefreshInterval == oneDay,
      "once the copy is a day old the same answers are saved again, so it does not expire while they keep arriving")
check(resolved(forYou: .answered(keptInterests), retained: retainedCopy(age: 3 * oneDay)).save == nil,
      "an answer equal to its retained list, beside a carried list, changes nothing and is not saved")
let reversedInterests = Array(keptInterests.reversed())
check(resolved(forYou: .answered(reversedInterests), catalogs: .answered(keptBuiltIn), retained: retainedCopy(age: 60)).save
        == Retained(profileID: viewer, savedAt: today, forYou: reversedInterests, catalogs: keptBuiltIn),
      "the same titles in another order are another answer, and are saved")

var savesOverTwenty = 0
var latest: Retained? = nil
for second in 1...20 {
    let lists = resolved(forYou: .answered(freshInterests), catalogs: .answered(freshBuiltIn), retained: latest,
                         at: today.addingTimeInterval(Double(second)))
    if let save = lists.save {
        savesOverTwenty += 1
        latest = save
    }
}
check(savesOverTwenty == 1 && latest == Retained(profileID: viewer, savedAt: today.addingTimeInterval(1),
                                                 forYou: freshInterests, catalogs: freshBuiltIn),
      "twenty publications with the same answers save once")

section("currentOffer: an offer counts only for the profile it was made for")

func isPending(_ freshness: Fresh) -> Bool {
    if case .pending = freshness { return true }
    return false
}

func answer(_ freshness: Fresh) -> [Candidate]? {
    if case let .answered(list) = freshness { return list }
    return nil
}

check(answer(TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: viewer, activeProfileID: viewer)) == freshInterests
        && answer(TopShelfPlan.currentOffer(.answered([]), madeFor: viewer, activeProfileID: viewer)) == [],
      "an offer made for the active profile is handed on as it is, an empty one included")
check(isPending(TopShelfPlan.currentOffer(.pending, madeFor: viewer, activeProfileID: viewer)),
      "an offer that has not answered stays pending")
check(isPending(TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: otherViewer, activeProfileID: viewer))
        && isPending(TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: nil, activeProfileID: viewer))
        && isPending(TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: viewer, activeProfileID: ""))
        && isPending(TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: "", activeProfileID: ""))
        && isPending(TopShelfPlan.currentOffer(.answered([]), madeFor: otherViewer, activeProfileID: viewer)),
      "an offer made for another profile, for no profile, or while no profile is active counts as not answered")

let offerAfterSwitch = TopShelfPlan.currentOffer(.answered(freshInterests), madeFor: otherViewer, activeProfileID: viewer)
let afterSwitch = resolved(forYou: offerAfterSwitch, retained: retainedCopy())
check(afterSwitch.forYou == keptInterests && afterSwitch.save == nil
        && isEmptyHanded(resolved(forYou: offerAfterSwitch, retained: nil))
        && isEmptyHanded(resolved(forYou: offerAfterSwitch, retained: retainedCopy(for: otherViewer))),
      "so titles offered for one profile are never used for another, and are never saved under its name")
let emptyOfferAfterSwitch = TopShelfPlan.currentOffer(.answered([]), madeFor: otherViewer, activeProfileID: viewer)
check(resolved(forYou: emptyOfferAfterSwitch, retained: retainedCopy()).forYou == keptInterests,
      "and another profile's empty offer does not clear this profile's retained list")

section("resolve then select: a retained list is filtered again on every use")

/// The recommended titles of one publication, built the way the writer builds them: `resolve` chooses the raw
/// lists and `select` decides what may be shown. Nothing reaches the shelf from `resolve` any other way.
func chosen(forYou: Fresh = .pending, catalogs: Fresh = .pending, retained: Retained?, scope: Scope,
            forYouAllowed: Bool = true, catalogsAllowed: Bool = true, continueWatching: [Row] = [],
            watched: Set<String> = []) -> Selection {
    let lists = resolved(forYou: forYou, catalogs: catalogs, retained: retained)
    return pick(forYou: lists.forYou, catalogs: lists.catalogs, scope: scope, forYouAllowed: forYouAllowed,
                catalogsAllowed: catalogsAllowed, continueWatching: continueWatching, watched: watched)
}

let fromRetained = chosen(retained: retainedCopy(), scope: .all)
check(fromRetained.source == .forYou && fromRetained.items == keptInterests,
      "with every rule open a retained For You list is selected like a fresh one")
check(isNothing(chosen(retained: retainedCopy(), scope: .none)),
      "a retained For You copy with scope none gives nothing")
let withoutForYou = chosen(retained: retainedCopy(), scope: .all, forYouAllowed: false)
check(withoutForYou.source == .catalogs && withoutForYou.items == keptBuiltIn
        && keptInterests.allSatisfy { !ids(withoutForYou).contains($0.id) },
      "with For You not allowed it gives nothing from For You")
check(isNothing(chosen(retained: retainedCopy(), scope: .all, forYouAllowed: false, catalogsAllowed: false))
        && isNothing(chosen(retained: retainedCopy(catalogs: []), scope: .all, forYouAllowed: false)),
      "and nothing at all when the catalog is hidden too, or has nothing retained")
let sinceWatched = chosen(retained: retainedCopy(), scope: .all, continueWatching: [inProgress("tt3000001", "movie")],
                          watched: ["tt3000002"])
check(sinceWatched.source == .forYou && ids(sinceWatched) == ["tt3000003"],
      "a retained title that has since entered Continue Watching, or the watched set, is dropped")
check(ids(chosen(retained: retainedCopy(), scope: .all, continueWatching: [inProgress("tt3000001", "movie")]))
        == ["tt3000002", "tt3000003"]
        && ids(chosen(retained: retainedCopy(), scope: .all, watched: ["tt3000002"])) == ["tt3000001", "tt3000003"],
      "each of the two alone drops its own title")
let everyRetainedTitleSeen = chosen(retained: retainedCopy(catalogs: []), scope: .all,
                                    continueWatching: [inProgress("tt3000001", "movie")],
                                    watched: ["tt3000002", "tt3000003"])
check(isNothing(everyRetainedTitleSeen),
      "a retained list whose every title is now in progress or watched gives nothing")
check(isNothing(chosen(retained: retainedCopy(), scope: gate(kids: true, group: .canonical).recommendations))
        && isNothing(chosen(retained: retainedCopy(), scope: gate(pin: true, optIn: false, group: .canonical).recommendations))
        && isNothing(chosen(retained: retainedCopy(), scope: gate(recommended: false, group: .canonical).recommendations)),
      "a copy retained while the profile was ordinary gives nothing once it is Kids, has a PIN without the opt-in or hides the setting")

section("resolve then select, scope common: a retained For You list is never read")

let commonCopies = [
    retainedCopy(forYou: [], catalogs: record),
    retainedCopy(forYou: keptInterests, catalogs: record),
    retainedCopy(forYou: [film("tt5000003"), show("tt9000001")], catalogs: record),
]
check(commonCopies.allSatisfy { encoded(chosen(retained: $0, scope: .common)) == reference },
      "three retained copies that differ only in their For You list give the byte-identical common list")
check(encoded(chosen(forYou: .answered(keptInterests), retained: retainedCopy(forYou: freshInterests, catalogs: record),
                     scope: .common)) == reference
        && encoded(chosen(catalogs: .answered(record), retained: retainedCopy(), scope: .common)) == reference,
      "so does a fresh For You answer over a retained catalog, and a fresh catalog answer beside a retained For You list")
check(isNothing(chosen(retained: retainedCopy(catalogs: []), scope: .common))
        && isNothing(chosen(forYou: .answered(keptInterests), catalogs: .answered([]),
                            retained: retainedCopy(catalogs: record), scope: .common)),
      "with no catalog list the common scope shows nothing, however much of For You was retained or answered")
check(isNothing(chosen(retained: retainedCopy(for: otherViewer, catalogs: record), scope: .common)),
      "another profile's retained catalog list is not used for the common list")
check(encoded(chosen(retained: retainedCopy(catalogs: record), scope: gate(group: .signer).recommendations)) == reference
        && chosen(retained: retainedCopy(catalogs: record), scope: gate(group: .canonical).recommendations).source == .forYou,
      "a signer group's gate over a retained copy leads to the common list, where another group's leads to For You")

// MARK: Retained recommendations, the file

section("TopShelfRecommendationStore: one file in a folder of the app's own")

typealias Store = TopShelfRecommendationStore

do {
    let root = try disposableDirectory("retained")
    defer { try? FileManager.default.removeItem(at: root) }
    // The folder the store is pointed at. It does not exist yet.
    let folder = root.appendingPathComponent("Caches", isDirectory: true)
    let file = folder.appendingPathComponent(Store.fileName, isDirectory: false)
    func everything() -> [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []).sorted() }
    let oneFile = ["Caches", "Caches/" + Store.fileName]

    check(Store.load(inDirectory: folder) == nil && everything().isEmpty,
          "a folder that does not exist yet reads as nothing, and reading creates nothing")
    check(Store.clear(inDirectory: folder) && everything().isEmpty,
          "clearing when there is nothing to clear succeeds and creates nothing")

    let copy = Retained(profileID: viewer, savedAt: today, forYou: record + keptInterests, catalogs: keptBuiltIn)
    check(Store.save(copy, inDirectory: folder) && Store.load(inDirectory: folder) == copy,
          "a saved copy reads back equal: the profile, the moment to the fraction of a second, both lists, every nil field")
    check(everything() == oneFile && Store.fileName == "top-shelf-recommendations.json",
          "saving creates the folder when it is missing and leaves exactly one file in it, under the store's one name")
    let replacement = Retained(profileID: otherViewer, savedAt: today.addingTimeInterval(60), forYou: [], catalogs: freshBuiltIn)
    check(Store.save(replacement, inDirectory: folder) && Store.load(inDirectory: folder) == replacement
            && everything() == oneFile,
          "a second save replaces the first: one profile's copy at a time, and still one file")
    check(Store.clear(inDirectory: folder) && Store.load(inDirectory: folder) == nil && everything() == ["Caches"],
          "clear removes the file and nothing else")

    let junk = Data("{\"profileID\": 7".utf8)
    try junk.write(to: file)
    check(Store.load(inDirectory: folder) == nil && (try? Data(contentsOf: file)) == junk,
          "a file that is not a copy reads as nothing and is left as it was")
    var otherShapesRefused = true
    for text in ["", "[]", "null", "{}", "{\"profileID\":\"p\",\"forYou\":[],\"catalogs\":[]}",
                 "{\"profileID\":\"p\",\"savedAt\":\"yesterday\",\"forYou\":[],\"catalogs\":[]}",
                 "{\"profileID\":\"p\",\"savedAt\":1,\"forYou\":[{\"id\":\"tt1\"}],\"catalogs\":[]}"] {
        try Data(text.utf8).write(to: file)
        if Store.load(inDirectory: folder) != nil { otherShapesRefused = false }
    }
    check(otherShapesRefused,
          "an empty file, another JSON value, a copy without its date and a candidate without its fields read as nothing")
    check(Store.save(copy, inDirectory: folder) && Store.load(inDirectory: folder) == copy && everything() == oneFile,
          "and the next save replaces what was there")

    // The same valid copy, followed by spaces up to the bound and then one byte past it. A JSON reader takes
    // both, so only the bound tells them apart.
    let written = try Data(contentsOf: file)
    try (written + Data(repeating: 0x20, count: Store.maxFileBytes - written.count)).write(to: file)
    let atBound = Store.load(inDirectory: folder)
    try (written + Data(repeating: 0x20, count: Store.maxFileBytes + 1 - written.count)).write(to: file)
    let pastBound = Store.load(inDirectory: folder)
    check(Store.maxFileBytes == 1024 * 1024 && atBound == copy && pastBound == nil,
          "a file larger than the bound of 1 MiB is not read at all")

    let heavy = Retained(profileID: viewer, savedAt: today, forYou: [
        make("tt6000001", "movie", "Heavy", poster: nil, summary: String(repeating: "s", count: Store.maxFileBytes)),
    ], catalogs: [])
    check(Store.save(copy, inDirectory: folder) && !Store.save(heavy, inDirectory: folder)
            && Store.load(inDirectory: folder) == copy && everything() == oneFile,
          "a copy too large to store is not written, and the earlier copy stays as it was")

    let blocked = root.appendingPathComponent("not-a-folder", isDirectory: false)
    try Data("x".utf8).write(to: blocked)
    check(!Store.save(copy, inDirectory: blocked) && Store.load(inDirectory: blocked) == nil
            && (try? Data(contentsOf: blocked)) == Data("x".utf8) && everything() == oneFile + ["not-a-folder"],
          "a save that cannot be written says so and changes nothing")
    try FileManager.default.removeItem(at: blocked)

    // The same valid copy under another name, and a link to it where the store's file would be.
    let elsewhere = root.appendingPathComponent("elsewhere.json", isDirectory: false)
    try written.write(to: elsewhere)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
    check(Store.load(inDirectory: folder) == nil,
          "a link at the file's place is not followed")
    check(Store.clear(inDirectory: folder) && everything() == ["Caches", "elsewhere.json"]
            && (try? Data(contentsOf: elsewhere)) == written,
          "and clear removes the link, not what it points at")
    try FileManager.default.removeItem(at: elsewhere)

    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
    check(Store.load(inDirectory: folder) == nil && Store.clear(inDirectory: folder) && everything() == ["Caches"],
          "a folder at the file's place reads as nothing, and clear removes it")

    // One launch whose sources answer, then one that is left before they do.
    let firstLaunch = resolved(forYou: .answered(keptInterests), catalogs: .answered(record),
                               retained: Store.load(inDirectory: folder))
    if let save = firstLaunch.save { Store.save(save, inDirectory: folder) }
    let nextDay = today.addingTimeInterval(oneDay)
    let secondLaunch = resolved(retained: Store.load(inDirectory: folder), at: nextDay)
    check(firstLaunch.save != nil && secondLaunch.forYou == keptInterests && secondLaunch.catalogs == record
            && secondLaunch.save == nil,
          "what one launch asked to save is what the next launch resolves from before its sources answer")
    let shown = pick(forYou: secondLaunch.forYou, catalogs: secondLaunch.catalogs, scope: .all,
                     continueWatching: [inProgress("tt3000002", "series")])
    let shownToAll = pick(forYou: secondLaunch.forYou, catalogs: secondLaunch.catalogs, scope: .common,
                          continueWatching: [inProgress("tt3000002", "series")])
    check(ids(shown) == ["tt3000001", "tt3000003"] && encoded(shownToAll) == reference,
          "and what was read from the file is selected like any other list: filtered for scope all, the common list for scope common")
    check(Store.clear(inDirectory: folder) && isEmptyHanded(resolved(retained: Store.load(inDirectory: folder), at: nextDay)),
          "after a clear the next launch has nothing to resolve from")
} catch {
    check(false, "disposable store fixture failed: \(error)")
}

// MARK: Links from the shelf

typealias LinkAction = TopShelfPlan.LinkAction

/// The decision for one parked link. The defaults describe an ordinary profile whose selection has loaded, a
/// title the app itself published as recommended and trailers switched on, so each check names only what it
/// changes.
func routeLink(_ requested: LinkAction, kids: Bool = false, loaded: Bool = true, inContinueWatching: Bool = false,
               published: Bool = true, trailers: Bool = true) -> TopShelfPlan.LinkDecision {
    TopShelfPlan.linkDecision(requested: requested, isKids: kids, selectionLoaded: loaded,
                              isInContinueWatching: inContinueWatching, isPublishedRecommendation: published,
                              trailersEnabled: trailers)
}

let everyLinkAction: [LinkAction] = [.open, .trailer]
let everyLinkFlag = [true, false]

section("linkDecision: an ordinary profile")

check(routeLink(.trailer) == .present(.trailer),
      "a trailer link for a title the app published as recommended runs the trailer on the title page")
check(routeLink(.trailer, published: false) == .present(.open),
      "a trailer link for a title the app did not publish as recommended only opens the title page")
check(routeLink(.trailer, trailers: false) == .present(.open),
      "with trailers switched off remotely a trailer link only opens the title page")
check(routeLink(.trailer, published: false, trailers: false) == .present(.open),
      "and with both against it, the title page only")
check(everyLinkFlag.allSatisfy { published in everyLinkFlag.allSatisfy { trailers in
          routeLink(.open, published: published, trailers: trailers) == .present(.open)
      } },
      "an open link opens the title page whatever the list and the switch say")
check(everyLinkAction.allSatisfy { action in everyLinkFlag.allSatisfy { inContinueWatching in
          routeLink(action, loaded: false, inContinueWatching: inContinueWatching)
              == routeLink(action, inContinueWatching: inContinueWatching)
      } } && routeLink(.open, loaded: false) == .present(.open),
      "an ordinary profile presents without waiting for its selection, and an open link opens")

section("linkDecision: a Kids profile")

check(everyLinkAction.allSatisfy { action in everyLinkFlag.allSatisfy { inContinueWatching in
          routeLink(action, kids: true, loaded: false, inContinueWatching: inContinueWatching) == .hold
      } },
      "any link on a Kids profile whose selection has not loaded is held")
check(everyLinkAction.allSatisfy { action in everyLinkFlag.allSatisfy { published in
          routeLink(action, kids: true, inContinueWatching: false, published: published) == .drop
      } },
      "any link on a Kids profile for a title outside its Continue Watching is dropped, a published recommendation included")
check(everyLinkAction.allSatisfy { routeLink($0, kids: true, inContinueWatching: true) == .present(.open) },
      "inside its Continue Watching the title page opens, even when a trailer was asked for")
check(everyLinkFlag.allSatisfy { trailers in
          routeLink(.trailer, kids: true, inContinueWatching: true, trailers: trailers) != .present(.trailer)
      },
      "a link never runs a trailer for a Kids profile")
check(everyLinkAction.map(\.rawValue) == ["open", "trailer"],
      "the two actions are named after the link's two hosts")

// MARK: Result

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

    }
}

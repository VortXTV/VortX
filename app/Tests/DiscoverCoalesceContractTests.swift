// Run bash scripts/test-apple-discover-coalesce.sh. The script inserts the production model
// declarations and the Discover portions of capture, detached preparation and publication.
// Only receipt admission, the surrounding UI and unrelated effects are simulated here.
import Foundation

// PRODUCTION_MODELS

// This harness exercises publication identity with no station restrictions.
private enum LiveStationPrivacy { static let membership = false }
private extension CoreDiscover {
    func excludingUnboundLive(_ restricted: Bool) -> Self {
        precondition(!restricted)
        return self
    }
}

private func member(_ source: String, _ signature: String) -> String {
    guard let start = source.range(of: signature),
          let end = source.range(of: "\n    }", range: start.upperBound..<source.endIndex) else { return "" }
    return String(source[start.lowerBound..<end.lowerBound])
}

private func containsInOrder(_ text: String, _ needles: [String]) -> Bool {
    var cursor = text.startIndex
    for needle in needles {
        guard let match = text.range(of: needle, range: cursor..<text.endIndex) else { return false }
        cursor = match.upperBound
    }
    return true
}

@main
private final class DiscoverCoalesceContractTests {
    private enum VortxNativeCoreFacade {
        struct ChangeReceipt: Sendable { let values: [String: VortxJSON] }
    }
    // PRODUCTION_TYPES
    private struct Sample { let discover: NativeLegacyDiscoverSample? }

    private var discoverPageInFlight = false
    private var publishes = 0
    private var discover: CoreDiscover? { didSet { publishes += 1 } }
    private var searchLoaded = false
    private var ranges = 0
    private var localRefreshes = 0
    private func refreshLocalMatches() { localRefreshes += 1 }
    private var addonNamesCache: String?
    private func loadSearchRange() { ranges += 1 }
    private func replayOwnedMetadataAfterIdentityChange() {}
    private func selectDiscover(_ request: CoreRequest) { fatalError("Unexpected automatic selection") }
    private func nativeLegacyReceiptIsCurrent(_ receipt: VortxNativeCoreFacade.ChangeReceipt,
                                               origin: Bool, field: String) -> Bool {
        origin && receipt.values[field] != nil
    }

    private typealias Packet = (work: NativeLegacyWork, sample: Sample)
    private func capture(_ value: VortxJSON, fields fieldSet: Set<String> = ["discover"],
                         current origin: Bool = true) -> Packet {
        let receipt = VortxNativeCoreFacade.ChangeReceipt(values: ["discover": value, "ctx": .object([:])])
        let rebuildCW = false
        // CAPTURE
        return (work, Self.prepare(work))
    }

    private static func prepare(_ work: NativeLegacyWork) -> Sample {
        let values = work.receipt.values
        // PREPARE
        return Sample(discover: discover)
    }

    private func publish(_ packet: Packet, current origin: Bool = true) {
        let (work, sample) = packet
        let receipt = work.receipt
        // PUBLISH
    }

    private static func fixture(selected: Bool = true, item: String = "tt1", loading: Bool = false,
                                generation: String = "first") throws -> VortxJSON {
        let request = #"{"base":"https://addon.invalid/manifest.json","path":{"resource":"catalog","type":"movie","id":"top","extra":[]}}"#
        let content = loading ? #"{"type":"Loading"}"# : #"{"type":"Ready","content":[{"id":"\#(item)","type":"movie","name":"One"}]}"#
        let json = #"""
        {"selectable":{"types":[{"type":"movie","selected":\#(selected),"request":\#(request)}],
                       "catalogs":[],"extra":[],"next_page":null},
         "catalog":[{"pageGeneration":"\#(generation)","request":\#(request),"content":\#(content)}]}
        """#
        return try JSONDecoder().decode(VortxJSON.self, from: Data(json.utf8))
    }

    static func main() throws {
        var failures = 0
        func expect(_ condition: Bool, _ message: String) {
            if !condition { failures += 1 }
            print(condition ? "PASS " : "FAIL ", message)
        }

        let base = try fixture()
        let selected = try fixture(selected: false)
        let changed = try fixture(item: "tt2")
        let host = DiscoverCoalesceContractTests()
        expect(host.capture(base, fields: ["library"]).sample.discover == nil,
               "a receipt carrying Discover must also announce its field")
        let first = host.capture(base)
        let concurrent = host.capture(try fixture())
        host.publish(first, current: false)
        expect(host.publishes == 0 && host.discoverPublishedFingerprint == nil,
               "a stale receipt cannot publish or poison the next comparison")
        host.publish(first)
        expect(host.publishes == 1 && host.discover?.items.map(\.id) == ["tt1"]
               && host.discover?.selectable.types.first?.selected == true, "the real board decoder publishes the first item")
        host.publish(concurrent)
        expect(host.publishes == 1, "two workers captured before either completed still publish once")
        var redundantSamples = 0
        for index in 0..<64 {
            let next = index.isMultiple(of: 2) ? base : try fixture()
            let repeatPacket = host.capture(next)
            if repeatPacket.sample.discover != nil { redundantSamples += 1 }
            host.publish(repeatPacket)
        }
        expect(redundantSamples == 0 && host.publishes == 1,
               "repeated and independently rebuilt equal receipts skip decoding and publishing (\(redundantSamples) redundant samples)")
        let beforeSelection = host.publishes
        host.publish(host.capture(selected))
        expect(host.publishes == beforeSelection + 1 && host.discover?.selectable.types.first?.selected == false,
               "changing only a selectable flag republishes")
        let beforeReturn = host.publishes
        host.publish(host.capture(selected))
        host.publish(host.capture(base))
        expect(host.publishes == beforeReturn + 1 && host.discover?.selectable.types.first?.selected == true,
               "only transitions publish, including a return to the original selection")
        let beforeItem = host.publishes
        host.publish(host.capture(changed))
        expect(host.publishes == beforeItem + 1 && host.discover?.items.map(\.id) == ["tt2"],
               "changing only a catalog item republishes")

        host.discoverPageInFlight = true
        let beforeSettle = host.publishes
        let settle = host.capture(changed)
        host.publish(settle)
        expect(host.publishes == beforeSettle + 1 && !host.discoverPageInFlight,
               "an identical final page still publishes and retires the pending request")
        let afterSettle = host.publishes
        host.publish(settle)
        expect(host.publishes == afterSettle, "a queued duplicate settle checks current pagination at publication")
        host.discoverPageInFlight = true
        host.publish(host.capture(try fixture(loading: true)))
        expect(host.discoverPageInFlight && host.discover?.isLoadingPage == true,
               "a loading page keeps its in-flight guard")
        host.publish(host.capture(base), current: false)
        expect(host.discoverPageInFlight && host.discover?.isLoadingPage == true, "a stale settle cannot release pagination")
        host.publish(host.capture(base))
        expect(!host.discoverPageInFlight && host.discover?.items.map(\.id) == ["tt1"], "the current settle releases pagination")

        let sameItems = host.capture(try fixture(generation: "second"))
        host.publish(sameItems)
        expect(host.discover?.pageGeneration == "second", "a new page identity publishes even with unchanged titles")
        let earlier = host.capture(selected)
        let later = host.capture(changed)
        host.publish(earlier)
        host.publish(later)
        expect(host.discover?.items.map(\.id) == ["tt2"], "a distinct current result can follow an intervening publication")

        _ = host.capture(base, fields: ["ctx"])
        expect(host.ranges == 0 && host.localRefreshes == 1, "a current context refreshes local matches without a remote search")
        host.searchLoaded = true
        _ = host.capture(base, fields: ["board"])
        _ = host.capture(base, fields: ["ctx"], current: false)
        expect(host.ranges == 0 && host.localRefreshes == 1, "unrelated or retired contexts cannot restart an active search")
        _ = host.capture(base, fields: ["ctx"])
        expect(host.ranges == 1 && host.localRefreshes == 2, "a current context replans the active search exactly once")

        let bridge = try String(contentsOfFile: "app/SourcesShared/CoreBridge.swift", encoding: .utf8)
        let admission = member(bridge, "private func admitNativeLegacyChange(")
        let worker = member(bridge, "private static func prepareNativeLegacySample(")
        let publish = member(bridge, "private func publishNativeLegacySample(")
        expect(containsInOrder(admission, [
            "nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: $0)",
            "NativeLegacyWork(receipt: receipt, fields: fieldSet,",
            "discoverFingerprint: discoverPublishedFingerprint", "discoverPageInFlight: discoverPageInFlight",
            "self?.publishNativeLegacySample(sample, work: work, origin: origin,",
            "Task.detached(", "Self.prepareNativeLegacySample(work)", "await publish(sample)"
        ]), "an admitted receipt and its guard state reach the worker and the same publisher")
        expect(containsInOrder(worker, ["let values = work.receipt.values", "let value = values[\"discover\"]",
            "work.discoverPageInFlight || value != work.discoverFingerprint?.source",
            "let data = try? JSONEncoder().encode(value)", "JSONDecoder().decode(CoreDiscover.self, from: data)"])
            && !worker.contains("stateData("), "the worker compares the receipt before encoding or decoding it")
        expect(containsInOrder(publish, ["guard nativeCallbackOriginIsCurrent(origin)", "if let next = sample.discover,",
            "nativeLegacyReceiptIsCurrent(receipt, origin: origin, field: \"discover\")",
            "discoverPublishedFingerprint = next.fingerprint", "discover = next.value"]),
            "source and field admission precede publication")
        for clear in ["private func clearUserState(", "private func clearNativePublishedState("] {
            expect(containsInOrder(member(bridge, clear), ["discoverPublishedFingerprint = nil", "discover = nil"]),
                   "\(clear) resets suppression before clearing the board")
        }
        let search = member(bridge, "func search(_ query: String) {")
        let range = member(bridge, "private func loadSearchRange() {")
        expect(bridge.contains("private var searchLoaded = false"), "search starts inactive")
        expect(containsInOrder(range, [#""action": "LoadRange""#, #""start": 0"#,
            #""end": Self.searchLoadRangeEnd"#, #"field: "search""#]), "the shared range covers the planned search indexes")
        let unload = member(bridge, "private func unloadSearchIfNeeded() {")
        expect(containsInOrder(search, [
            "guard trimmed.count >= 2 else {", "searchLoaded = false", "unloadSearchIfNeeded()", "return",
            "guard let reader = SearchReader(self)", "startTitleSearch(trimmed, token: token, reader: reader)"
        ]) && containsInOrder(unload, [
            "guard !searchUnloadIssued,", #"dispatch(action: ["action": "Unload"], field: "search") else { return }"#,
            "searchUnloadIssued = true"
        ]), "clearing unloads the query once and submitting requires a viewer")
        let start = member(bridge, "private func startTitleSearch(")
        let retry = member(bridge, "private func markInterruptedSearch(")
        expect(containsInOrder(start, [
            "searchPublication.accepts(token)", "reader.isCurrent(in: self)",
            #"searchLoaded = dispatch(action: ["action": "Load","#, #"field: "search")"#,
            "if searchLoaded {", "searchUnloadIssued = false", "loadSearchRange()", "else { markInterruptedSearch(token) }"
        ]) && range.contains("markInterruptedSearch(token)") && containsInOrder(retry, [
            "searchPublication.accepts(token)", "searchLoaded = false", "titleSearchRetry = searchPublication.activeQuery != nil", "searchIsLoading = false"
        ]), "a rejected load or range settles with retry and only accepted loads request a range")
        if failures > 0 { print("\(failures) FAILURE(S)"); exit(1) }
        print("ALL PASS")
    }
}

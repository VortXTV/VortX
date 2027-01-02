// Standalone source contract for the control-path coalescing fixes.
//
//   swiftc -o /tmp/control-coalescing-contract \
//     app/Tests/ControlCoalescingContractTests.swift && \
//     /tmp/control-coalescing-contract
//
// The app has no unit-test bundle. These assertions pin the production seams that prevent a
// settings burst, same-owner library load, or typed-search burst from creating repeated work,
// while retaining explicit refreshes and the existing publication fences.

import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() { print("PASS  \(message)") }
    else { failures += 1; print("FAIL  \(message)") }
}

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func source(_ relativePath: String) -> String {
    let url = repositoryRoot.appendingPathComponent(relativePath)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func member(_ source: String, _ signature: String, _ end: String) -> String {
    guard let start = source.range(of: signature),
          let finish = source.range(of: end, range: start.upperBound..<source.endIndex) else { return "" }
    return String(source[start.lowerBound..<finish.lowerBound])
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
private enum ControlCoalescingContractTests {
    static func main() {
        let recorder = source("SourcesShared/SettingsChangeRecorder.swift")
        let bridge = source("SourcesShared/CoreBridge.swift")
        let loadLibrary = member(bridge, "func loadLibrary() {", "    /// Dispatch `loadLibrary()`")
        let selectLibrary = member(bridge, "func selectLibrary(_ request: CoreLibraryRequest)", "    /// The last catalog index")
        let search = member(bridge, "func search(_ query: String) {", "    /// An admitted Load may finish decoding")
        let prepare = member(bridge, "func prepareSearch(_ query: String)", "    /// Fetch the planned search catalogs")
        let unload = member(bridge, "private func unloadSearchIfNeeded()", "    /// Respond before debounce")
        let history = member(bridge, "private func publishNativeLegacyHistory(", "    /// Source-owned activation")

        expect(!recorder.isEmpty && recorder.contains("@State private var pendingLogTask: Task<Void, Never>?"),
               "settings: one cancellable task owns the pending log pass")
        expect(containsInOrder(recorder, [
            "pendingLogTask?.cancel()",
            "pendingLogTask = Task { @MainActor in",
            "Task.sleep(for: .milliseconds(75))",
            "SettingsChangeLog.logChanges()"
        ]), "settings: notification bursts debounce before one main-thread snapshot")
        expect(recorder.contains(".onDisappear") && recorder.contains("pendingLogTask = nil"),
               "settings: the delayed pass is cancelled when the screen leaves")

        expect(loadLibrary.contains("struct LibraryLoadIdentity") == false
               && loadLibrary.contains("let identity = LibraryLoadIdentity("),
               "library: the default request captures its owner identity")
        expect(containsInOrder(loadLibrary, [
            "pending.owner == identity",
            "now - pending.started < .milliseconds(350) { return }",
            "libraryLoadInFlight = (identity, now)",
            "let started = dispatch(",
            "guard started else {",
            "if library == nil, let (receipt, origin) = retained"
        ]), "library: only a short same-owner burst coalesces, even a missing receipt permits retry")
        expect(containsInOrder(selectLibrary, [
            "libraryLoadInFlight = nil",
            "dispatch(action: [\"action\": \"Load\""
        ]), "library: changed explicit sort/type refreshes are not coalesced")
        expect(containsInOrder(history, [
            "if let inFlight = libraryLoadInFlight?.owner",
            "inFlight.installation == origin.installation",
            "libraryLoadInFlight = nil",
            "library = value?.excludingUnboundLive"
        ]), "library: only the matching accepted receipt completes the latch")

        expect(containsInOrder(unload, [
            "guard !searchUnloadIssued",
            "dispatch(action: [\"action\": \"Unload\"], field: \"search\")",
            "searchUnloadIssued = true"
        ]), "search: one helper admits at most one Unload per retirement window")
        expect(containsInOrder(prepare, ["searchLoaded = false", "unloadSearchIfNeeded()"]),
               "search: typed changes still clear UI state and retire once")
        expect(containsInOrder(search, [
            "guard trimmed.count >= 2 else {",
            "self.unloadSearchIfNeeded()",
            "return",
            "guard let reader = SearchReader(self)"
        ]), "search: explicit clear remains an engine Unload path")
        expect(containsInOrder(search, [
            "if searchLoaded {",
            "searchUnloadIssued = false",
            "loadSearchRange()"
        ]), "search: an accepted new Load opens the next retirement window")
        expect(bridge.contains("libraryLoadInFlight = nil\n        searchLoaded = false; searchUnloadIssued = false"),
               "profile boundary: native clear resets both in-flight latches")

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}

import Foundation

/// Keeps the wide pictures of a shared group in the app's own storage while the selection is not current.
///
/// Other apps of the same signer can read the shared folder, and a file name there identifies a title, so every
/// empty publication empties that folder at once. A sign-in or an account merge publishes empty for a moment and then
/// shows the same titles again. For that one case the files move here, out of reach of the other apps, and return
/// only to the holder they were published for. Everything else empties this place too.
///
/// Whose files these are is known in memory only. A new process therefore never returns what an earlier one kept.
struct TopShelfWideShelter {
    /// How the last pass left its slots, so pictures that return are not fetched again. `slots` is nil when a pass
    /// was cut short.
    struct PassRecord: Equatable {
        let slots: [TopShelfPlan.WideSlot]?
        let outcomes: [TopShelfPlan.WideOutcome]
        let ended: Date?
        let refused: [String: Date]
    }

    /// A folder of the app's own, laid out like a group container so the same folder functions serve both.
    let home: URL
    private(set) var holder: TopShelfPlan.WideHolder?
    private var record: PassRecord?

    /// Starts empty: a crash, an update or a sign-out can leave files that belong to nobody this process knows.
    init(home: URL) {
        self.home = home
        empty()
    }

    mutating func empty() {
        holder = nil
        record = nil
        TopShelfSnapshot.clearWideArtworkCache(inContainer: home)
    }

    /// Moves the shared folder here with only `files`, for `holder`. The shared folder is gone afterwards, also
    /// when the move fails; then nothing is kept.
    mutating func take(_ files: Set<URL>, from shared: URL, for holder: TopShelfPlan.WideHolder, record: PassRecord) {
        empty()
        guard TopShelfSnapshot.moveWideArtwork(keeping: files, from: shared, to: home) else { return }
        self.holder = holder
        self.record = record
    }

    /// Moves back only `files`, only to the holder they were kept for. Nothing stays here, whatever the answer:
    /// nil says that no picture returned.
    mutating func giveBack(_ files: Set<URL>, to current: TopShelfPlan.WideHolder, into shared: URL) -> PassRecord? {
        defer { empty() }
        guard TopShelfPlan.returnsWideArt(keptFor: holder, to: current),
              TopShelfSnapshot.moveWideArtwork(keeping: files, from: home, to: shared) else { return nil }
        return record
    }
}

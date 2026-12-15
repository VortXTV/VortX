import Foundation

/// The app's one handoff summary. The player arms it at an end-of-episode auto-advance and binds the next
/// episode's issued load; the mpv controller marks that load's loadfile, START_FILE, FILE_LOADED and audio.
enum BingeHandoff {
    static let recorder = BingeHandoffRecorder<PlayerLoadToken>(
        label: { $0.diagnosticLabel },
        emit: { DiagnosticsLog.log("binge", $0) }
    )
}

import Foundation

/// Quitting the Mac app while a title plays (Cmd+Q) never runs the player's close path, and the quit
/// flush only writes progress on this Mac. Other devices therefore resumed from a stale position until
/// the Mac app was opened again.
///
/// AppKit termination is already deferred (`.terminateLater`) until the streaming server has stopped.
/// While it waits, progress that is held (a playing player) or pending is uploaded. That upload may hold
/// the quit for at most `uploadBound`, and only the server result decides the reply: a slow, failed or
/// offline upload never cancels the quit, and what it did not send stays queued for the next launch.
enum MacQuitUploadPolicy {
    static let uploadBound: TimeInterval = 3

    static func uploadIsDue(signedIn: Bool, pendingPush: Bool, playbackHeld: Bool) -> Bool {
        signedIn && (pendingPush || playbackHeld)
    }

    /// One quit request. Each event returns the reply to give AppKit now, or nil to keep waiting.
    /// The reply is given once.
    struct Gate: Equatable {
        /// An upload was due and has neither finished nor run out of time.
        private(set) var awaitsUpload: Bool
        private var serverStopped: Bool?
        private var replied = false

        init(uploadDue: Bool) { awaitsUpload = uploadDue }

        mutating func serverDidStop(_ stopped: Bool) -> Bool? {
            if serverStopped == nil { serverStopped = stopped }
            return reply()
        }

        /// The upload finished (sent, refused or failed) or `uploadBound` passed, whichever is first.
        mutating func uploadDidSettle() -> Bool? {
            awaitsUpload = false
            return reply()
        }

        private mutating func reply() -> Bool? {
            guard !replied, let stopped = serverStopped else { return nil }
            // A server that did not stop cancels the quit at once: the app stays open and the upload
            // carries on like any other.
            guard !stopped || !awaitsUpload else { return nil }
            replied = true
            return stopped
        }
    }
}

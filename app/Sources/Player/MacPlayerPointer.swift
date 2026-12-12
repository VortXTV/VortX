#if os(macOS)
import AppKit

/// When the player's auto-hidden chrome may take the pointer with it: only while the pointer rests over
/// the app's own frontmost window. A sheet, a popover or panel, an open menu, a drag, another window
/// under the pointer or another app in front all keep it on screen.
enum MacPlayerPointerPolicy {
    struct Scene: Equatable {
        /// This app is frontmost.
        var appIsActive: Bool
        /// A menu or a drag is running its own event loop.
        var isTrackingMenuOrDrag: Bool
        /// The frontmost window under the pointer belongs to this app.
        var pointerIsOverAppWindow: Bool
        /// That window is the key and main window, so no sheet, popover or panel holds the keyboard.
        var pointerWindowIsKeyAndMain: Bool
        /// That window presents a sheet.
        var pointerWindowHasSheet: Bool
    }

    static func hidesWithChrome(_ scene: Scene) -> Bool {
        scene.appIsActive && !scene.isTrackingMenuOrDrag && scene.pointerIsOverAppWindow
            && scene.pointerWindowIsKeyAndMain && !scene.pointerWindowHasSheet
    }
}

@MainActor
enum MacPlayerPointer {
    /// Called once when the chrome auto-hides. AppKit shows the pointer again on its next move, and that
    /// move also reveals the chrome, so there is nothing to undo.
    static func hideWithChrome() {
        guard MacPlayerPointerPolicy.hidesWithChrome(currentScene()) else { return }
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    private static func currentScene() -> MacPlayerPointerPolicy.Scene {
        // The player fills the app window, so the frontmost window under the pointer is either that
        // window or something covering it. Windows of other apps do not resolve here.
        let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        let window = NSApp.window(withWindowNumber: number)
        return MacPlayerPointerPolicy.Scene(
            appIsActive: NSApp.isActive,
            isTrackingMenuOrDrag: RunLoop.current.currentMode == .eventTracking,
            pointerIsOverAppWindow: window != nil,
            pointerWindowIsKeyAndMain: window?.isKeyWindow == true && window?.isMainWindow == true,
            pointerWindowHasSheet: window?.attachedSheet != nil)
    }
}
#endif

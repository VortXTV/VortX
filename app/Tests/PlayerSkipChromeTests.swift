import Foundation

@main
enum PlayerSkipChromeTests {
    static func main() {
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            precondition(condition, label)
            checks += 1
        }
        for visible in [false, true] {
            check(PlayerSkipChromePolicy.showsPrompt(controlsVisible: visible, sharesChrome: true),
                  "Mac manual Skip survives pointer chrome reveal")
            check(PlayerSkipChromePolicy.showsPrompt(controlsVisible: visible, sharesChrome: false) == !visible,
                  "Touch prompt visibility unchanged")
        }
        for height in [0.0, 160, 280, 420] {
            check(PlayerSkipChromePolicy.bottomPadding(controlsVisible: true, sharesChrome: true,
                                                       chromeHeight: height) == max(40, height + 12),
                  "Mac prompt clears actual timeline, editor and toolbar height")
            check(PlayerSkipChromePolicy.bottomPadding(controlsVisible: false, sharesChrome: true,
                                                       chromeHeight: height) == 40,
                  "Hidden chrome returns Skip to watching position")
            check(PlayerSkipChromePolicy.bottomPadding(controlsVisible: true, sharesChrome: false,
                                                       chromeHeight: height) == 40,
                  "Touch layout unchanged")
        }
        for invalid in [Double.nan, .infinity, -.infinity] {
            check(PlayerSkipChromePolicy.bottomPadding(controlsVisible: true, sharesChrome: true,
                                                       chromeHeight: invalid) == 40,
                  "Invalid measurement does not corrupt layout")
        }
        // The pointer leaves with the auto-hidden chrome in exactly one scene: this app in front, no menu or
        // drag loop, and the pointer resting over the app's key and main window with no sheet on it.
        let flags = [false, true]
        var hidingScenes = 0
        for active in flags { for tracking in flags { for overApp in flags { for keyAndMain in flags { for sheet in flags {
            let scene = MacPlayerPointerPolicy.Scene(
                appIsActive: active, isTrackingMenuOrDrag: tracking, pointerIsOverAppWindow: overApp,
                pointerWindowIsKeyAndMain: keyAndMain, pointerWindowHasSheet: sheet)
            let expected = active && !tracking && overApp && keyAndMain && !sheet
            check(MacPlayerPointerPolicy.hidesWithChrome(scene) == expected, "pointer scene \(scene)")
            if expected { hidingScenes += 1 }
        } } } } }
        check(hidingScenes == 1, "only the unobstructed player window hides the pointer")
        let watching = MacPlayerPointerPolicy.Scene(
            appIsActive: true, isTrackingMenuOrDrag: false, pointerIsOverAppWindow: true,
            pointerWindowIsKeyAndMain: true, pointerWindowHasSheet: false)
        var sheetUp = watching; sheetUp.pointerWindowHasSheet = true
        var menuOpen = watching; menuOpen.isTrackingMenuOrDrag = true
        var panelKey = watching; panelKey.pointerWindowIsKeyAndMain = false
        var elsewhere = watching; elsewhere.pointerIsOverAppWindow = false
        var background = watching; background.appIsActive = false
        check(MacPlayerPointerPolicy.hidesWithChrome(watching), "watching hides the pointer with the chrome")
        for (scene, label) in [(sheetUp, "a sheet"), (menuOpen, "an open menu"), (panelKey, "a popover or panel"),
                               (elsewhere, "another window under the pointer"), (background, "another app in front")] {
            check(!MacPlayerPointerPolicy.hidesWithChrome(scene), "\(label) keeps the pointer visible")
        }
        print("PASS PlayerSkipChromePolicy and MacPlayerPointerPolicy: \(checks) checks")
    }
}

#if canImport(GameController)
import Combine
import Foundation
import GameController

/// Reads the connected game controllers for the player and Settings. Remotes, keyboards and mice are not game
/// controllers here, as in GameControllerInput.
@MainActor
enum PlayerControllerPad {
    /// Whether a game controller's Menu (Start) or Options (Select) button is held right now. Apple TV reads this
    /// only while the controller switch is on, to drop the remote press tvOS also makes of it.
    static func menuButtonDown() -> Bool {
        GCController.controllers().contains { controller in
            guard let pad = gamepad(controller) else { return false }
            return pad.buttonMenu.isPressed || pad.buttonOptions?.isPressed == true
        }
    }

    /// The look of the controller in use, or nil when no game controller is connected.
    static func connectedFamily() -> ControllerGlyphFamily? {
        let pads = [GCController.current].compactMap { $0 } + GCController.controllers()
        for controller in pads where gamepad(controller) != nil {
            if let family = ControllerGlyphFamily(appleProductCategory: controller.productCategory) { return family }
        }
        return nil
    }

    /// Fires when a controller connects or disconnects, so Settings can name the right buttons.
    static var changes: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: .GCControllerDidConnect)
            .merge(with: NotificationCenter.default.publisher(for: .GCControllerDidDisconnect))
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    private static func gamepad(_ controller: GCController) -> GCExtendedGamepad? {
        guard ControllerGlyphFamily(appleProductCategory: controller.productCategory) != nil else { return nil }
        return controller.extendedGamepad
    }
}
#endif

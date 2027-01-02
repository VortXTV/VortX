import Foundation

@main enum PlayerBrowseBottomInsetPolicyTests {
    static func main() throws {
        typealias Policy = PlayerBrowseBottomInsetPolicy
        // Portrait and landscape Home Indicator heights are both preserved.
        precondition(Policy.additionalInset(cover: 34, controls: 0) == 34)
        precondition(Policy.additionalInset(cover: 21, controls: 0) == 21)
        // A control tree that already respects some or all of the safe area is never double-padded.
        precondition(Policy.additionalInset(cover: 34, controls: 34) == 0)
        precondition(Policy.additionalInset(cover: 34, controls: 12) == 22)
        // Home-indicator-free devices and Mac's zero-default environment need no adjustment.
        precondition(Policy.additionalInset(cover: 0, controls: 0) == 0)
        precondition(Policy.additionalInset(cover: 0, controls: 12) == 0)
        precondition(Policy.additionalInset(cover: .nan, controls: 0) == 0)
        precondition(Policy.additionalInset(cover: 34, controls: .infinity) == 0)

        let player = try String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        let controls = player.components(separatedBy: "private var controls: some View {")[1]
            .components(separatedBy: "    /// Cache selected-media labels")[0]
        precondition(controls.contains("playerCoverBottomSafeArea"))
        precondition(controls.contains("viewport.safeAreaInsets.bottom"))
        precondition(controls.contains("PlayerBrowseBottomInsetPolicy.additionalInset("))
        precondition(controls.contains("Browse episodes and similar titles"))

        let presentation = try String(contentsOfFile: "app/SourcesiOS/PlatformModifiers.swift", encoding: .utf8)
        let cover = presentation.components(separatedBy: "func platformFullScreenPlayerCover")[1]
            .components(separatedBy: "/// Like `platformFullScreenCover(isPresented:)")[0]
        precondition(cover.contains("GeometryReader { viewport in"))
        precondition(cover.contains("viewport.safeAreaInsets.bottom"))
        precondition(cover.contains("\\.playerCoverBottomSafeArea"))
        print("PASS player Browse bottom safe-area policy and presentation wiring")
    }
}

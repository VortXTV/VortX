import Foundation

enum PlayerBrowseBottomInsetPolicy {
    static func additionalInset(cover: CGFloat, controls: CGFloat) -> CGFloat {
        guard cover.isFinite, controls.isFinite else { return 0 }
        return max(0, cover - controls)
    }
}

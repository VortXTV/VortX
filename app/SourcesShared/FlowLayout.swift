import SwiftUI

/// A left-to-right layout that wraps onto a new line when a row runs out of width. The hero action rows
/// use it so a chip that doesn't fit the (now hard-width-capped) hero moves to the next line, instead of
/// being compressed into a vertical sliver ("Tr / ail / er"). Each child is measured and placed at its
/// natural size, so labels never wrap. iOS 16+ Layout protocol (the deployment target).
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    /// Source badges can contain arbitrarily long add-on names. Ordinary action flows keep their
    /// historical intrinsic-width behavior; this opt-in lets a single oversized badge truncate safely.
    var constrainOversizedItems = false

    private func itemSize(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let natural = subview.sizeThatFits(.unspecified)
        guard constrainOversizedItems, natural.width > maxWidth else { return natural }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        arrangement(width: proposal.width ?? .infinity, subviews: subviews)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        _ = arrangement(width: bounds.width, subviews: subviews, origin: bounds.origin)
    }

    // Both passes wrap in local coordinates. Subtracting the window origin from a
    // fractional right edge can otherwise put an exact-fit badge on an unmeasured line.
    private func arrangement(width maxWidth: CGFloat, subviews: Subviews, origin: CGPoint? = nil) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let sz = itemSize(s, maxWidth: maxWidth)
            if x > 0, x + sz.width > maxWidth { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            if let origin {
                s.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading, proposal: ProposedViewSize(sz))
            }
            widest = max(widest, x + sz.width)
            x += sz.width + spacing
            rowHeight = max(rowHeight, sz.height)
        }
        return CGSize(width: min(widest.rounded(.up), maxWidth), height: y + rowHeight)
    }
}

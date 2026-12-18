import SwiftUI

/// A read-only leaf at the existing metadata anchor. It adds no controls, focus targets or timers.
struct PlaybackMetadataPills: View {
    let pills: [PlaybackMetadataPill]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(pills) { pill in
                HStack(spacing: 4) {
                    Image(systemName: pill.systemImage).accessibilityHidden(true)
                    Text(pill.text).lineLimit(1)
                }
                .padding(.horizontal, 7).padding(.vertical, 3)
                .vortxGlassInk()
                .vortxGlass(in: RoundedRectangle(cornerRadius: 6), fillAlpha: VortXGlass.badgeFillAlpha,
                            shadow: .flat, role: .badge)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pill.accessibilityLabel)
            }
        }
        .allowsHitTesting(false)
    }
}

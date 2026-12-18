"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { test } = require("node:test");
const root = path.resolve(__dirname, "..");
const read = file => fs.readFileSync(path.join(root, file), "utf8");
const glass = read("app/SourcesShared/GlassStyle.swift");
const manager = read("app/SourcesShared/ThemeManager.swift");
const player = read("app/Sources/PlayerScreen.swift");
const tv = read("app/SourcesTV/TVPlayerView.swift");
function section(source, from, to) {
    const start = source.indexOf(from);
    const end = source.indexOf(to, start + from.length);
    assert(start >= 0 && end > start, `missing source section: ${from}`);
    return source.slice(start, end);
}

test("large bottom scrims are one policy with existing accessibility and reduced-effects fallbacks", () => {
    const policy = section(glass, "enum VortXPlayerChromePolicy", "/// The actual large video backplate");
    for (const value of [
        "case .touch: return 0.75",
        "case .desktop: return 0.38",
        "case .television: return 0.90",
        "guard requiresContrast else { return 0 }",
        "reduceTransparency || highContrast || !glassEnabled"
    ]) assert(policy.includes(value), `central scrim contract: ${value}`);
    assert(player.includes("VortXPlayerBackdrop(platform: .touch)"));
    assert(player.includes("VortXPlayerBackdrop(platform: .desktop)"));
    assert(tv.includes(".background(VortXPlayerBackdrop(platform: .television))"));
    const backdrop = section(glass, "struct VortXPlayerBackdrop:", "private struct VortXPlayerBottomBackplateModifier:");
    for (const value of ["@Environment(\\.accessibilityReduceTransparency)",
        "@Environment(\\.colorSchemeContrast)", "VisualEffects.glass(stored: glassChoice, reduced: false)",
        ".allowsHitTesting(false)", ".accessibilityHidden(true)"])
        assert(backdrop.includes(value), `backdrop contract: ${value}`);
    assert(glass.includes('if reducedForAuto && glassChoice != "on" { return .tint }'),
        "Auto Reduced keeps the transparent tint without live blur on every platform");
    assert(backdrop.includes("if requiresContrast {"),
        "normal TV playback creates no gradient behind controls");
    assert(!backdrop.includes("glassEffect") && !backdrop.includes("Material"),
        "thinner TV gradient must not add backdrop material work");
});

test("time-label protection hugs actual text before fixed widths, leaving the timeline uncovered", () => {
    // Both layouts show the cycling label leaf; it protects the label and its credits line, and the clock under
    // the top bar keeps the same protection.
    const timeline = section(player, "private struct PlayerBottomTimeline:", "/// Delayed, local erasure");
    const cycling = section(player, "private struct PlayerCyclingTimeLabel: View", "private struct PlayerClockReadout: View");
    assert.equal((timeline.match(/PlayerCyclingTimeLabel\(clock: clock, readout: readout\)/g) || []).length, 2,
        "touch and desktop branches show the cycling time label");
    assert.equal((cycling.match(/vortxPlayerTimeLabelProtection/g) || []).length, 2,
        "the cycling label and its credits line keep the protection");
    const clockReadout = section(player, "private struct PlayerClockReadout: View", "private struct PlayerHoldSpeedPill: View");
    assert(clockReadout.includes(".vortxPlayerTimeLabelProtection()"), "the clock keeps the protection");
    const clockLabel = section(player, "private struct PlayerTimeLabel:", "private struct PlayerClockSlider:");
    assert(clockLabel.includes('.vortxPlayerTimeLabelProtection()\n            .opacity(!showWhenPositive'),
        "LIVE zero-time opacity must hide the text and its protection together");
    const tvTimeline = section(tv, "private var trickplayControls:", "private func trickplayStatusBubble(");
    // The elapsed time stays in the row; the cycling label and its credits line live in their own leaf.
    const tvLabel = section(tv, "private struct TVPlayerTimeLabel: View", "private struct TVPlayerClock: View");
    assert.equal((tvTimeline.match(/vortxPlayerTimeLabelProtection/g) || []).length, 1);
    assert.equal((tvLabel.match(/vortxPlayerTimeLabelProtection/g) || []).length, 2,
        "TV cycling label and its credits line keep the protection");
    assert(tvTimeline.includes("TVPlayerTimeLabel("), "TV timeline renders the cycling label leaf");
    assert(tvTimeline.includes('.vortxPlayerTimeLabelProtection()\n                        .frame(width: sideWidth, alignment: .leading)'),
        "TV elapsed-time protection must hug text before its fixed layout width");
    assert(!tvTimeline.includes('.vortxPlayerTimeLabelProtection()\n                .frame(maxHeight: .infinity'),
        "do not paint the entire timeline or expanding preview row");
    const protection = section(glass, "private struct VortXPlayerTimeLabelProtectionModifier:", "enum VortXGlass {");
    assert(protection.includes("content.background {"));
    assert(protection.includes(".padding(.horizontal, -6).padding(.vertical, -2)"));
    assert(protection.includes(".allowsHitTesting(false)"));
    assert(protection.includes("VisualEffects.glass(stored: glassChoice, reduced: false)"));
    const [contrast, normal] = protection.split("} else {");
    const fallback = contrast.match(/if requiresContrast \{\s*content\.background \{\s*RoundedRectangle\([^\n]*\)\s*\.fill\(Color\.(black)\)\s*\.padding/);
    assert(fallback, "contrast mode keeps an opaque black backing");
    assert.doesNotMatch(contrast, /\.opacity\(/);
    // Bound only the SDR fallback tokens. Shadows over video require a render check.
    const luminance = { black: 0, white: 1 };
    assert((luminance.white + 0.05) / (luminance[fallback[1]] + 0.05) >= 4.5);
    assert.match(normal, /content\s*\.shadow\(color: \.black\.opacity\(0\.95\), radius: 1\)\s*\.shadow\(color: \.black\.opacity\(0\.80\), radius: 2, y: 1\)/,
        "normal mode needs both the tight outline and the offset shadow");
    assert.doesNotMatch(normal, /background|RoundedRectangle|\.fill\(/,
        "the ordinary clock has no rectangular backing or dark capsule");
});

test("desktop keeps the grouped backplate only for contrast and preserves control geometry", () => {
    const layout = section(player, "private struct PlayerBottomBarLayout:", "/// Pinch is a mode change");
    assert(layout.includes(".vortxPlayerBottomBackplate()"));
    for (const geometry of ["VStack(spacing: 10)", "VStack(spacing: 14)",
        ".padding(.horizontal, 16).padding(.bottom, 12)",
        ".padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 12)",
        ".padding(.horizontal, 16).padding(.bottom, 16)"])
        assert(layout.includes(geometry), `retained bottom geometry: ${geometry}`);
    const plate = section(glass, "private struct VortXPlayerBottomBackplateModifier:", "extension View {");
    assert.match(plate, /if requiresContrast \{\s*content\.modifier\(VortXGlassModifier\([\s\S]*\} else \{\s*content\s*\}/);
    for (const value of ["RoundedRectangle(cornerRadius: 22, style: .continuous)",
        "highlightTop: 0.14, shadow: .bar", "forceOpaque: requiresContrast", "tone: .scrim"])
        assert(plate.includes(value), `backplate contract: ${value}`);
});

test("the player uses a brighter profile fill on selected actions and retains the focus rim", () => {
    assert(manager.includes('accentID = UserDefaults.standard.string(forKey: Self.accentKey) ?? "vortx"'));
    assert(manager.includes('var playerGlassUsesCrimson: Bool { imported == nil && accentID == "crimson" }'));
    const tint = section(manager, "var playerGlassAccent: Color {", "/// Ink that sits ON the accent fill");
    assert(tint.includes("if let imported { return imported.playerAccent }"));
    assert(tint.indexOf("return imported.playerAccent") < tint.indexOf("return playerGlassUsesCrimson ?"));
    assert(manager.includes("playerGlassUsesCrimson ? themeRGB(0.706, 0.075, 0.208) : accent"));
    assert(manager.includes('AccentOption(id: "vortx",   label: "VortX",   base: themeRGB(0.851, 0.467, 0.024)'));
    assert(manager.includes('AccentOption(id: "crimson", label: "Crimson", base: themeRGB(0.886, 0.310, 0.357)'));
    assert(read("app/SourcesShared/Theme.swift").includes("static let danger = rgb(0.871, 0.282, 0.337)"));
    const surface = section(player, "private struct PlayerControlSurfaceModifier", "private struct PlayerControlButton:");
    assert(surface.includes("@Environment(\\.hasGlassAncestor)"));
    assert.match(surface, /if opaque \{\s*shape\.fill\(neutral\)\s*\} else if onGlass \|\| [^{]+\{\s*shape\.fill\(tint\)/);
    assert(surface.includes("let selected = active && isEnabled && !opaque"));
    assert(surface.includes("selected ? VortXGlass.selectedFace(Theme.Palette.accent)"));
    assert(surface.includes("Theme.Palette.accent.opacity(VortXGlass.playerControlTint)"));
    assert(surface.includes("active && isEnabled ? Theme.Palette.playerGlassAccent : Color.white"));
    assert(surface.includes("isEnabled ? .white : .white.opacity"));
    assert.doesNotMatch(surface, /controlTintAlpha|controlVeilAlpha|shape\.fill\(Theme.Palette/);
});

test("clear glass tints only the background and keeps the toolbar split around the centre", () => {
    const helper = section(glass, "static func liquidGlass<", "static func solidFace");
    assert.match(helper, /content\.background\s*\{/);
    assert.match(helper, /\.clear\.interactive\(\) : \.clear/);
    assert.doesNotMatch(helper, /\.regular|\.tint\(/);
    assert.equal(helper.split(".overlay { shape.fill(tint ?? fill()) }").length, 2);
    assert(glass.includes("static let normalTint = 0.10"));
    const transport = section(player, "private struct PlayerTouchTransport:", "/// One provider refresh");
    assert.match(transport, /alignment: \.leading[\s\S]*Button\(action: toggle\)[\s\S]*alignment: \.trailing/);
    const row = section(player, "private struct PlayerTransportToolbar:", "private struct PlayerBottomBarLayout:");
    assert(row.includes("Self.buttonGap(width:") && row.includes("Spacer(minLength: gap)"));
    assert(row.includes("controls.dropFirst(inline)") && row.includes("More playback controls"));
});

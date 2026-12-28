"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { test } = require("node:test");
const path = require("node:path");
const source = fs.readFileSync(path.join(__dirname, "../app/Sources/PlayerScreen.swift"), "utf8");

const glassSource = fs.readFileSync(path.join(__dirname, "../app/SourcesShared/GlassStyle.swift"), "utf8");

function section(from, to, input = source) {
    const start = input.indexOf(from);
    const end = input.indexOf(to, start);
    assert(start >= 0 && end > start, `missing source section: ${from}`);
    return input.slice(start, end);
}

function assertCurrentPlayerGlass(player, glass) {
    const surface = section("private struct PlayerControlSurfaceModifier", "private struct PlayerControlButton:", player);
    for (const contract of [
        "@Environment(\\.accessibilityReduceTransparency)", "@Environment(\\.colorSchemeContrast)",
        "@Environment(\\.isEnabled)", "reduceTransparencyOverride ?? systemReduceTransparency",
        "contrastOverride ?? systemContrast", ".vortxGlassInk(!selected)",
        "shape.strokeBorder(border,", ".allowsHitTesting(false)", ".contentShape(shape)",
        "VortXPlayerChromePolicy.requiresContrast(", "reduceTransparency: reduceTransparency, highContrast: contrast == .increased",
        "glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false)",
        "if opaque {", "shape.fill(neutral)", "Color(.sRGB, white: 0.08, opacity: 1)",
        "isEnabled ? .white : .white.opacity",
        "VortXGlass.liquidGlass(Color.clear, in: shape, interactive: isEnabled, tint: tint)",
        "shape.fill(.ultraThinMaterial).opacity(VortXGlass.frostOpacity)",
        "active && isEnabled ? Theme.Palette.playerGlassAccent : Color.white"
    ]) assert(surface.includes(contract), "current player surface contract: " + contract);
    assert(surface.includes("selected ? Theme.Palette.onAccent : foreground"), "selected glyphs adapt to the filled face");
    assert(!surface.includes("return Theme.Palette.accent"), "transport cannot become a solid accent disc");
    assert(!surface.includes("shadow(color: Theme.Palette.accent"), "no accent-colored outer shadow");
    assert.doesNotMatch(surface, /controlVeilAlpha|controlTintAlpha|shape\.fill\(Theme\.Palette/);

    const policy = section("enum VortXPlayerChromePolicy", "/// The actual large video backplate", glass);
    assert(policy.includes("reduceTransparency || highContrast || !glassEnabled"));
    const plate = section("private struct VortXPlayerBottomBackplateModifier:", "extension View {", glass);
    for (const contract of [
        "reduceTransparency: reduceTransparency, highContrast: contrast == .increased",
        "glassEnabled: VisualEffects.glass(stored: glassChoice, reduced: false)",
        "shape: RoundedRectangle(cornerRadius: 22, style: .continuous)",
        "highlightTop: 0.14, shadow: .bar", "forceOpaque: requiresContrast",
        "VortXPlayerChromePolicy.backplateFillAlpha(requiresContrast: requiresContrast)",
        "VortXPlayerChromePolicy.backplateMaterialOpacity(requiresContrast: requiresContrast)", "tone: .scrim"
    ]) assert(plate.includes(contract), "shared backplate contract: " + contract);
    const shared = section("private struct VortXGlassModifier", "private struct SolidRim", glass);
    assert(shared.includes("reduceTransparency: reduceTransparency || forceOpaque"));
    const solid = section("if resolved == .solid", "SolidRim(shape:", shared);
    assert(solid.includes("shape.fill(VortXGlass.solidFace(opaqueTVFill))"));
    assert(!solid.includes("materialOpacity") && !solid.includes("VortXGlass.fill("));
    assert(shared.includes("shape.fill(.ultraThinMaterial).opacity(min(materialOpacity, VortXGlass.frostOpacity))"));

    const layout = section("private struct PlayerBottomBarLayout:", "/// Pinch is a mode change", player);
    for (const contract of ["VStack(spacing: 10)", "VStack(spacing: 14)",
        ".padding(.horizontal, 16).padding(.bottom, 12)",
        ".padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 12)",
        ".vortxPlayerBottomBackplate()", ".padding(.horizontal, 16).padding(.bottom, 16)"])
        assert(layout.includes(contract), "retained bottom geometry: " + contract);
    assert(player.includes("VortXPlayerBackdrop(platform: .touch)"));
    assert(player.includes("VortXPlayerBackdrop(platform: .desktop)"));
    assert(player.includes(".onPreferenceChange(PlayerBottomBarHeightKey.self) { bottomChromeHeight = $0 }"));
    assert(player.includes("chromeHeight: Double(bottomChromeHeight)"));
}

test("the entire bottom bar terminates metadata at concrete rendering boundaries", () => {
    const bottom = source.slice(source.indexOf("private var bottomBar: PlayerBottomBarLayout"),
        source.indexOf("private var bottomTimeline:"));
    assert(bottom.includes("PlayerBottomBarLayout("));
    assert(!bottom.includes("VStack("));
    const layout = section("private struct PlayerBottomBarLayout:", "/// Pinch is a mode change");
    for (const leaf of ["PlayerLiveIndicator", "PlayerBottomTimeline", "PlayerSkipEditorLayout?", "PlayerTransportToolbar"]) {
        assert(layout.includes(leaf), `outer boundary: ${leaf}`);
    }
    assert(!layout.includes("-> some View"));
    const timeline = source.slice(source.indexOf("private struct PlayerBottomTimeline:"),
        source.indexOf("private struct PlayerSkipEditorSection:"));
    assert(timeline.includes("let track: (CGSize) -> PlayerSeekTimelineTrack"));
    assert(timeline.includes("GeometryReader { geo in track(geo.size) }"));
    const factory = source.slice(source.indexOf("private var bottomTimeline:"),
        source.indexOf("private var bottomSkipEditor:"));
    assert(factory.includes("PlayerSeekTimelineTrack("));
    assert(!factory.includes("PlayerClockSlider("));
    assert(!factory.includes(".overlay"));
    for (const binding of ["clock: timePosClock", "scrubbing: $scrubbing", "scrubTarget: $scrubTarget",
        "chapterFractions: chapterFractions", "skipSegments: skipSegments",
        // Hover, the buffered edge and preview frames reach the timeline as observed leaf objects, not values.
        "hover: seekHoverPreview", "buffer: bufferClock", "thumbnails: scrubThumbnails"]) {
        assert(factory.includes(binding), `retained timeline input: ${binding}`);
    }
    assert.match(factory, /issueSeek\(to: target, reason: "scrub"\)\s+reportSeek\(currentTime\)\s+publishWatchPartyControl\("seek", position: currentTime\)/,
        "report and share the accepted scrub position even if resume clamped the request");
    for (const operation of ["issueSeek(to: target, reason: \"scrub\")",
        "scrubThumbnails.clear()", "scheduleHide()", "trickplayBubbleOffset(sliderWidth: width)"]) {
        assert(factory.includes(operation), `retained transport/preview operation: ${operation}`);
    }
});

test("toolbar and editor do not expose repeated opaque button or editor-section types", () => {
    assert(source.includes("action: @escaping () -> Void) -> PlayerControlButton"));
    const toolbar = source.slice(source.indexOf("private struct PlayerTransportToolbar:"),
        source.indexOf("private struct PlayerLiveIndicator:"));
    // Ten fixed and optional controls plus separate Watch Party and active chat slots.
    assert.equal((toolbar.match(/: PlayerControlButton/g) || []).length, 12);
    assert(toolbar.includes("let partyChat: PlayerControlButton?"), "Only an active chat gets a sidebar toggle");
    assert(toolbar.includes("let watchParty: PlayerControlButton?"), "Watch Party stays an optional nominal control");
    const editor = source.slice(source.indexOf("private struct PlayerSkipEditorLayout:"),
        source.indexOf("private struct PlayerBottomBarLayout:"));
    assert.equal((editor.match(/let \w+: \(\) -> AnyView/g) || []).length, 3);
    assert.equal((editor.match(/PlayerSkipEditorSection\(content:/g) || []).length, 6,
        "both iOS scrolling and desktop editor rows retain three nominal sections");
    for (const name of ["skipDBEditTypeControls", "skipDBEditTimeControls", "skipDBEditActions", "skipDBTimeControl"]) {
        assert(new RegExp(`private func ${name}\\([^\\n]*\\) -> AnyView`).test(source), `${name} must bound its own subtree`);
    }
    assert(source.includes("guard showSkipDBEdit, let meta = curMeta else { return nil }"));
});

test("executable probe extracts production factories and editor bodies with actual glass styling", () => {
    const runner = fs.readFileSync(path.join(__dirname, "../scripts/test-apple-player-timeline.sh"), "utf8");
    for (const productionInput of ["private var skipEditorTimelineValues:", "private func skipDBEditBar(",
        "private var touchOptionsActions:", "app/SourcesShared/SeekBarStyle.swift", "app/SourcesShared/SkipEditPolicy.swift",
        "app/SourcesShared/GlassStyle.swift", "app/SourcesShared/Theme.swift", "app/SourcesShared/ThemeManager.swift",
        "app/SourcesShared/ValueChangeObservation.swift"]) {
        assert(runner.includes(productionInput), `runtime probe must compile ${productionInput}`);
    }
});

test("player-glass regression compiles actual prepared source and renders accessibility and selection states", () => {
    const runner = fs.readFileSync(path.join(__dirname, "../scripts/test-apple-player-accent-controls.sh"), "utf8");
    const prepare = fs.readFileSync(path.join(__dirname, "../scripts/prepare-player-accent-controls.cjs"), "utf8");
    const harness = fs.readFileSync(path.join(__dirname, "../app/Tests/PlayerAccentControlsReduceTransparencyTests.swift"), "utf8");
    assert(runner.includes('node scripts/prepare-player-accent-controls.cjs "$accent_test_dir"'));
    assert(runner.includes("xcrun swiftc -Onone -j 1 -num-threads 1"));
    for (const productionInput of ["PlayerControlReduceTransparencyOverrideKey",
        "app/Tests/PlayerAccentControlsReduceTransparencyTests.swift", "private struct PlayerControlSurfaceModifier",
        "private struct PlayerControlButton:", "app/SourcesShared/GlassStyle.swift", "const playerGlass = glass;",
        "const modifier = production.slice(start, end);", "playerGlassFixture,\n  modifier,\n  harness,"]) {
        assert(prepare.includes(productionInput), "accent preparation must compile " + productionInput);
    }
    for (const runtimeProbe of ["NSHostingView", "cacheDisplay(in: host.bounds, to: bitmap)",
        "dark.alpha >= 0.98 && bright.alpha >= 0.98", "ink edge must clear 4.5:1 over white",
        "selected rim cue", "disabled controls must dim their white glyph",
        ".environment(\\.playerControlReduceTransparencyOverride, reduceTransparency)",
        ".environment(\\.playerControlContrastOverride, contrast)", "assertOpaqueInvariant(increasedOffDark",
        "assertOpaqueInvariant(reducedOffDark"]) {
        assert(harness.includes(runtimeProbe), "accent probe must render " + runtimeProbe);
    }
});

test("touch seek renders the stored style with a real adjustable 44pt interaction surface", () => {
    const styled = source.slice(source.indexOf("private struct PlayerStyledSeekSlider:"),
        source.indexOf("private struct PlayerBufferedBand:"));
    for (const behavior of ["@ObservedObject var clock", "@AppStorage(SeekBarStyle.storageKey)",
        "SeekBarTrack(style: selectedStyle", ".frame(height: 44)", "DragGesture(minimumDistance: 0)",
        ".accessibilityAdjustableAction", "onEditingChanged(true)", "onEditingChanged(false)",
        "PlayerSeekInteractionPolicy.animates(requested: animated, scrubbing: scrubbing, reduceMotion: reduceMotion)"]) {
        assert(styled.includes(behavior), `missing real seek behavior: ${behavior}`);
    }
    const surface = source.slice(source.indexOf("private struct PlayerSeekSliderSurface:"),
        source.indexOf("private struct PlayerChapterMarkers:"));
    assert(surface.includes("#if os(iOS) || os(macOS)\n        PlayerStyledSeekSlider("),
        "both touch and desktop use the actual stored-style seek surface");
    assert(surface.includes("#else\n        PlayerClockSlider("), "other platforms retain native seek behavior");
    for (const contract of [".onContinuousHover { phase in", "guard !scrubbing else { return }",
        "onHoverPreviewChanged(Double(ratio))", "onHoverPreviewChanged(nil)",
        "onScrubChanged: onScrubChanged, onEditingChanged: onEditingChanged"]) {
        assert(surface.includes(contract), "retained shared seek/desktop-hover behavior: " + contract);
    }
});

test("pinch owns its multi-touch cycle without also delivering a tap", () => {
    const interaction = source.slice(source.indexOf("private struct PlayerVideoInteractionSurface:"),
        source.indexOf("private struct PlayerSizeModeFeedback:"));
    for (const contract of ["UIViewRepresentable", "view.isMultipleTouchEnabled = true",
        "UITapGestureRecognizer", "tap.numberOfTouchesRequired = 1", "UIPinchGestureRecognizer",
        "coordinator.pinch?.isEnabled = pinchEnabled && !locked", "coordinator.ownership.invalidate()",
        "ownership.consumeTap(tapCycle)", "pinchCycle = ownership.claimPinch()",
        "guard attached, pinchEnabled, !locked, let pinchCycle,",
        "ownership.consumePinch(pinchCycle)", "zoom.update(recognizer.scale, for: owner)",
        "updateZoom(recognizer, commit: false)", "updateZoom(recognizer, commit: true)",
        "onPinch(owner, scale, false)", "onPinch(before.owner, before.scale, true)"]) {
        assert(interaction.includes(contract), "retained actual touch ownership: " + contract);
    }
    const ownership = section("private struct PlayerVideoTouchPolicy<", "\n}\n");
    // Neither a completed hold nor a swipe may also toggle the controls.
    assert(ownership.includes("expectedCycle == cycle, !multiTouchOwned, !holdOwned, !swipeOwned, !tapDelivered"));
    assert(ownership.includes("expectedCycle == cycle, multiTouchOwned, !pinchDelivered"));
    const enabled = source.slice(source.indexOf("private var touchPinchEnabled:"),
        source.indexOf("private func applyVideoSize("));
    for (const guard of ["!isLocked", "panel == nil", "!touchOptionsVisible", "!showExternalChooser", "!showShare", "!loadFailed", "!scrubbing"]) {
        assert(enabled.includes(guard));
    }
    const apply = source.slice(source.indexOf("private func applyVideoSize("),
        source.indexOf("private func restartFromBeginning("));
    assert(apply.includes("coordinator.player?.setPictureZoom(1)"));
    assert(enabled.includes("pictureZoomOwner == owner"));
    assert(enabled.includes("pictureInputOwner == owner.token"));
    assert(enabled.includes("!av.isPictureInPictureActive") && enabled.includes("!av.player.isExternalPlaybackActive"));
    assert(!enabled.includes("applyVideoSize(mode)"));
    assert(apply.includes("videoSize = mode"));
    assert(apply.includes("coordinator.player?.setVideoSize(mode)"));
    assert(!apply.includes("scaleEffect") && !apply.includes("load("));
});

test("decorative layers preserve order, identities and non-interactive hit testing", () => {
    const track = source.slice(source.indexOf("private struct PlayerSeekTimelineTrack:"),
        source.indexOf("/// One provider refresh"));
    assert(track.indexOf("PlayerSeekSliderSurface(") < track.indexOf("PlayerSkipTimelineBands("));
    assert(track.indexOf("PlayerSkipTimelineBands(") < track.indexOf("PlayerEditedSegmentMarkers("));
    assert(track.indexOf("PlayerEditedSegmentMarkers(") < track.indexOf(".overlay(alignment: .bottomLeading)"));
    assert(source.includes("ForEach(fractions, id: \\.self)"));
    assert(source.includes("ForEach(segments) { segment in"));
    assert(source.includes("private struct PlayerChapterMarkers: View"));
    assert(source.includes("private struct PlayerEditedSegmentMarkers: View"));
    for (const [name, next] of [
        ["PlayerChapterMarkers", "PlayerSkipTimelineBands"],
        ["PlayerSkipTimelineBands", "PlayerEditedSegmentMarkers"],
        ["PlayerEditedSegmentMarkers", "PlayerSeekTimelineTrack"]
    ]) {
        const layer = source.slice(source.indexOf(`private struct ${name}:`), source.indexOf(`private struct ${next}:`));
        assert(layer.includes(".allowsHitTesting(false)"), `${name} must not intercept slider input`);
    }
});

test("player controls retain clear glass and a profile rim, white glyphs and shared opaque accessibility fallbacks", () => {
    assertCurrentPlayerGlass(source, glassSource);

    const controls = [
        ["toolbar control", section("private struct PlayerControlButton:", "private struct PlayerTransportToolbar:")],
        ["touch icon", section("private struct PlayerTouchIconButton:", "private struct PlayerTouchAspectButton:")],
        ["touch aspect", section("private struct PlayerTouchAspectButton:", "private struct PlayerTouchOptionAction:")],
        ["touch transport", section("private struct PlayerTouchTransport:", "/// One provider refresh")],
        ["legacy center", section("private var legacyCenterTransport:", "/// The seek-step setting")],
        ["legacy seek", section("private func seekButton(", "private var skipEditorTimelineValues:")],
        ["legacy top icon", section("private func iconButton(", "#if os(iOS) || os(macOS)")],
        ["PiP", section("private struct AVPlayerPictureInPictureButton<", "// MARK: - Skip intro / outro")]
    ];
    for (const [name, body] of controls) {
        assert(body.includes(".buttonStyle(.plain)"), `${name} must explicitly use plain button style`);
        assert(body.includes("playerControlSurface"), `${name} must use the player shape surface`);
    }
    const primaryFaces = [
        section("private struct PlayerTouchTransport:", "/// One provider refresh"),
        section("private var legacyCenterTransport:", "/// The seek-step setting")
    ];
    for (const body of primaryFaces) {
        assert(body.includes("playerControlSurface(in: Circle(), prominent: true)"),
            "play/pause must retain the player-owned prominent glass surface");
    }

    const panelClose = section("private func selectionSheet(_ p: Panel)", "@ViewBuilder private func panelRow");
    const panelRows = section("@ViewBuilder private func panelRow", "/// Rows for a panel");
    assert(panelClose.includes(".buttonStyle(.plain)"), "selection-panel close must not inherit AppKit chrome");
    assert(panelRows.includes(".buttonStyle(.plain)"), "selection-panel rows must not inherit AppKit chrome");
    assert(source.includes("struct AirPlayRoutePickerButton: View"), "native AirPlay wrapper remains present");
    assert(source.includes('.playerControlSurface(in: Circle())\n            .accessibilityLabel(video ? "AirPlay video and audio" : "AirPlay audio")')
        && source.includes("AirPlayPickerRepresentable(video: video)")
        && source.includes("let v = AVRoutePickerView()") && source.includes("v.prioritizesVideoDevices = video")
        && source.includes("uiView.prioritizesVideoDevices = video"),
        "AirPlay wrapper keeps the player glass surface without replacing AVRoutePickerView");
    assert(source.includes("private struct AVPlayerPictureInPictureButton<Controller: PlayerPictureInPictureControlling>: View")
        && source.includes("extension AVPlayerEngineController: PlayerPictureInPictureControlling")
        && source.includes("extension AetherPictureInPicture: PlayerPictureInPictureControlling"),
        "native and Aether PiP use the same AVKit-capability wrapper");
});


test("glass contracts reject missing accessibility, shaped glass, ink protection and layout wiring", () => {
    const mutations = [
        ["Reduce Transparency", source.replaceAll("reduceTransparency: reduceTransparency,", "reduceTransparency: false,"), glassSource],
        ["increased contrast", source.replaceAll("highContrast: contrast == .increased", "highContrast: false"), glassSource],
        ["disabled controls", source.replace("active && isEnabled ? Theme.Palette.playerGlassAccent", "active ? Theme.Palette.playerGlassAccent"), glassSource],
        ["shape", source.replace("VortXGlass.liquidGlass(Color.clear, in: shape", "VortXGlass.liquidGlass(Color.clear, in: Rectangle()"), glassSource],
        ["ink protection", source.replaceAll(".vortxGlassInk(!selected)", ""), glassSource],
        ["opaque shared face", source, glassSource.replace("forceOpaque: requiresContrast", "forceOpaque: false")],
        ["opaque material opacity", source, glassSource.replace("shape.fill(VortXGlass.solidFace(opaqueTVFill))",
            "shape.fill(VortXGlass.solidFace(opaqueTVFill)).opacity(materialOpacity)")],
        ["translucent opaque face", source, glassSource.replace("shape.fill(VortXGlass.solidFace(opaqueTVFill))",
            "shape.fill(VortXGlass.fill(fillAlpha, tone: tone))")],
        ["scrim tone", source, glassSource.replace("tone: .scrim))", "tone: .lift))")],
        ["backplate real caller", source.replace(".vortxPlayerBottomBackplate()", ".removedBackplateFixture()"), glassSource],
        ["bottom geometry", source.replace(".padding(.horizontal, 16).padding(.bottom, 16)", ".padding(.bottom, 999)"), glassSource],
        ["skip/chrome measurement", source.replace(".onPreferenceChange(PlayerBottomBarHeightKey.self) { bottomChromeHeight = $0 }",
            ".onPreferenceChange(PlayerBottomBarHeightKey.self) { _ in }"), glassSource]
    ];
    for (const [name, mutatedPlayer, mutatedGlass] of mutations) {
        assert(mutatedPlayer !== source || mutatedGlass !== glassSource, "negative control must mutate " + name);
        assert.throws(() => assertCurrentPlayerGlass(mutatedPlayer, mutatedGlass), undefined,
            "current contracts must reject removal of " + name);
    }
});

test("native AV item replacement and visible system captions retire picture zoom", () => {
    const av = fs.readFileSync(path.join(__dirname, "../app/Sources/Player/AVPlayerEngine.swift"), "utf8");
    const advance = section("private func advanceContributionItemGeneration()", "private func replaceContributionPlayerItem", av);
    assert(advance.includes("setPictureZoom(1)"));
    const zoom = section("var pictureZoomAllowed:", "private func syncSubtitleVideoInset(", av);
    assert(zoom.includes("zoomLegibleGeneration == itemGeneration"));
    assert(zoom.includes("item.currentMediaSelection.selectedMediaOption(in: group) == nil"));
    assert(zoom.includes("scale == 1 || pictureZoomAllowed"));
    const selected = section("private func handleMediaSelectionDidChange(", "externalSubtitleSettlement", av);
    assert(selected.includes("retireZoomForCaptionSelection()"));
    const requested = section("private func selectNativeSubtitle(", "let revision = subtitleSelectionRevision", av);
    assert(requested.includes("if requested != nil { retireZoomForCaptionSelection() }"));
    assert(source.includes("av.pictureZoomAllowed"));
    assert(source.includes("captionRevision: av?.zoomCaptionRevision"));
});

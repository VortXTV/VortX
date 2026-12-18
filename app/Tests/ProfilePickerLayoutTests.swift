import Foundation

@main
enum ProfilePickerLayoutTests {
    static func main() throws {
        for width: CGFloat in [280, 320, 375, 393, 430, 600, 768, 834, 1024, 1440, 1920] {
            for largeText in [false, true] {
                let layout = ProfilePickerLayout(width: width, largeText: largeText)
                let occupied = layout.avatarSide * CGFloat(layout.columns)
                    + layout.spacing * CGFloat(layout.columns - 1) + layout.horizontalInset * 2 + 16
                precondition(occupied <= min(width, 1100) + 0.01, "Avatar grid overflow at \(width)")
                precondition(layout.avatarSide >= 44, "Avatar hit area too small at \(width)")
                for count in 0...13 {
                    let rows = layout.rows(itemCount: count)
                    precondition(rows.flatMap { Array($0) } == Array(0..<count), "Every avatar occurs once")
                    precondition(rows.allSatisfy { !$0.isEmpty && $0.count <= layout.columns }, "No empty grid tracks")
                    if let row = rows.last {
                        let rowWidth = CGFloat(row.count) * layout.avatarSide + CGFloat(row.count - 1) * layout.spacing
                        precondition(rowWidth <= occupied, "Last populated row fits without phantom columns")
                    }
                }
            }
        }
        precondition(ProfilePickerLayout(width: 393, largeText: false).columns == 3)
        precondition(ProfilePickerLayout(width: 393, largeText: true).columns == 2)
        precondition(ProfilePickerLayout(width: 393, largeText: false, isPhone: true).isPhone,
                     "Phone picker retains its established placement policy")
        precondition(!ProfilePickerLayout(width: 834, largeText: false, isPhone: false).isPhone,
                     "iPad/TV/Mac picker selects the centered placement policy")
        for width: CGFloat in [700, 960, 1024, 1200, 1280, 1440, 1920, 3840] {
            for largeText in [false, true] {
                let tv = ProfilePickerLayout(width: width, largeText: largeText, isTV: true)
                let occupied = tv.avatarSide * CGFloat(tv.columns)
                    + tv.spacing * CGFloat(tv.columns - 1) + tv.horizontalInset * 2 + 16
                precondition(occupied <= min(width, tv.contentMaxWidth) + 0.01, "TV avatars overflow at \(width)")
                precondition(tv.avatarSide >= 140, "TV avatars must remain readable at viewing distance")
                precondition(tv.nameTextSize == 28 && tv.headingTextSize == 50 && tv.movieTextSize == 34)
                precondition(!tv.isPhone, "TV composition remains centered")
                for count in 0...13 {
                    precondition(tv.rows(itemCount: count).flatMap { Array($0) } == Array(0..<count))
                }
            }
        }
        let tv = ProfilePickerLayout(width: 1920, largeText: false, isTV: true)
        precondition(tv.columns == 5 && tv.avatarSide == 216 && tv.contentMaxWidth == 1440)
        precondition(ProfilePickerLayout(width: 1920, largeText: true, isTV: true).columns == 4)
        let phone = ProfilePickerLayout(width: 393, largeText: false, isPhone: true)
        precondition(phone.nameTextSize == 18 && phone.headingTextSize == 25 && phone.contentMaxWidth == 1100,
                     "TV polish must not change the established phone metrics")
        let source = try String(contentsOfFile: "app/SourcesShared/ProfilesView.swift", encoding: .utf8)
        let editor = source.components(separatedBy: "struct ProfileEditorView: View {").last!
        precondition(editor.contains("if isLocked {\n            lockedPanel\n        } else {\n            ScrollView {"),
                     "A locked profile must replace the form instead of covering live fields")
        precondition(editor.contains("if layout == .field {") && editor.contains("row(\"PIN\", layout: .field)"),
                     "TV Name and PIN fields need a bounded width outside the horizontal action row")
        precondition(editor.contains("Theme.Palette.canvas.ignoresSafeArea()"),
                     "The editor must cover the presenting page, including safe areas")
        precondition(editor.contains("row(\"Name\", layout: .field)")
                     && editor.contains("case .field:")
                     && editor.contains(".frame(maxWidth: .infinity, minHeight: 44)"),
                     "Name must receive the form width outside the horizontal scroller")
        precondition(editor.contains("row(\"Avatar\", layout: .avatars)")
                     && editor.components(separatedBy: "LazyVGrid(columns:").count >= 3
                     && editor.contains("ProfileAccentPicker(selection: $draft.accentID)"),
                     "Avatar and accent choices must wrap and remain bound to the draft")
        let picker = source.components(separatedBy: "/// Centered 4-digit gate")[0]
        precondition(picker.contains("LazyVGrid(columns:"))
        precondition(picker.contains("layout.rows(itemCount:"), "Large devices center actual populated avatar rows")
        precondition(picker.contains("pinIsForEditing = isEditing"))
        let pick = picker.components(separatedBy: "private func pick(_ profile: UserProfile)")[1]
            .components(separatedBy: "private func resumeDeferredSelection()")[0]
        let pin = pick.components(separatedBy: "if profile.hasPin {")[1]
            .components(separatedBy: "else if isEditing")[0]
        precondition(pin.contains("pinTarget = profile"))
        precondition(pin.contains("pinCredential = CredentialScopeRegistry.shared.capture()"),
                     "A PIN prompt retains the credential generation it was opened under")
        precondition(picker.contains(".disabled(manualPINPending || pinTarget != nil || profileAction.isRunning)"))
        precondition(!picker.contains("nativeUnsupportedSettings"))
        precondition(!picker.contains("Reconnect the owner's Stremio account"))
        precondition(picker.contains("if !nativeSync.isSignedIn"))
        let controls = try String(contentsOfFile: "app/SourcesShared/ProfilePickerAccountControls.swift", encoding: .utf8)
        precondition(accountAccessWiringHolds(picker: picker, controls: controls),
                     "Separate Sign in/out must reach Account help outside the busy grid, retaining PIN and captured diagnostics")
        let unsafePickers = [
            picker.replacingOccurrences(of: "ProfilePickerAccountControls(", with: "RetiredAccountControls("),
            picker.replacingOccurrences(of: "onSignIn: {\n                                    openAccountHelp()", with: "onSignIn: {\n                                    retiredAccountHelp()"),
            picker.replacingOccurrences(of: "accountHelpNeeded = true", with: "accountHelpNeeded = false"),
            picker.replacingOccurrences(of: "accountHelpDiagnosticGrant = diagnosticGrant()", with: "accountHelpDiagnosticGrant = nil"),
            picker.replacingOccurrences(of: ".safeAreaInset(edge: .bottom)", with: ".retiredSafeAreaInset(edge: .bottom)"),
        ]
        for mutation in unsafePickers {
            precondition(mutation != picker && !accountAccessWiringHolds(picker: mutation, controls: controls),
                         "Disconnected or unfenced account controls must fail the source contract")
        }
        precondition(!accountAccessWiringHolds(picker: picker,
            controls: controls.replacingOccurrences(of: "Button(sync.isSignedIn ? \"Sign out\" : \"Sign in\")", with: "RetiredButton()")))
        precondition(picker.contains(".disabled(!nativeSync.isSignedIn || nativeSync.accountReconnectRequired)"),
                     "Signed-out and reconnect-required pickers keep every profile tile disabled")
        precondition(picker.contains("isPhone: profilePickerIsPhone"))
        precondition(picker.contains("isTV: profilePickerIsTV"))
        precondition(picker.contains(".frame(maxWidth: layout.contentMaxWidth)"))
        precondition(picker.components(separatedBy: ".frame(width: side, alignment: .top)").count - 1 == 2,
                     "Actual tile labels keep populated rows centered without phantom expanding tracks")
        precondition(picker.contains("Spacer(minLength: max(40, geometry.size.height * 0.34)"))
        precondition(picker.contains(".padding(.bottom, layout.isPhone ? 32 : 0)"))
        precondition(picker.contains("alignment: layout.isPhone ? .bottom : .center"))
        let lockedEditor = source.components(separatedBy: "private var lockedPanel: some View")[1]
            .components(separatedBy: "private var canSave: Bool")[0]
        precondition(lockedEditor.contains("ViewThatFits(in: .horizontal)"))
        precondition(lockedEditor.contains(".accessibilityHidden(switchPinPrompt)"))
        precondition(lockedEditor.contains("admission: admission, finishPicker: false"))
        let pinGate = source.components(separatedBy: "struct PinGateOverlay: View {").last!
            .components(separatedBy: "/// Create or edit a profile:")[0]
        precondition(pinGate.contains("Theme.Palette.canvas.ignoresSafeArea()")
                     && pinGate.contains(".profileEditorField()")
                     && editor.components(separatedBy: ".profileEditorField()").count == 4
                     && editor.contains(".vortxGlassField(in:")
                     && editor.contains("VStack(alignment: .leading, spacing: Theme.Space.xs) { editorActions }"),
                     "PIN, name and avatar need readable fields and room for actions on narrow screens")
        let glass = try String(contentsOfFile: "app/SourcesShared/GlassStyle.swift", encoding: .utf8)
        let field = glass.components(separatedBy: "struct VortXDialogField: View {").last!
            .components(separatedBy: "\n}")[0]
        precondition(pinGate.contains("text: $input, secure: true") && editor.contains("text: $pinText, secure: true")
                     && field.contains("SecureField(title, text: $text, prompt: prompt)")
                     && field.contains(".focused($focused)") && field.contains("focused ? .black : .white")
                     && field.contains("Text(title).foregroundColor(ink)") && field.contains(".foregroundStyle(ink)"),
                     "TV keyboard focus brightens the field. Give its prompt and value dark ink and keep both PINs secure")
        let gate = editor.components(separatedBy: "private var editorSurface: some View {").last!
            .components(separatedBy: "private var canDeleteProfile: Bool")[0]
        precondition(gate.contains("if isLocked {\n            lockedPanel\n        } else {\n            ScrollView {")
                     && !gate.contains("if isLocked { lockedPanel }"),
                     "The lock must replace the form so its controls cannot show or receive focus")
        precondition(lockedEditor.contains("Theme.Palette.canvas.ignoresSafeArea()")
                     && !lockedEditor.contains(".vortxGlassPanel(")
                     && lockedEditor.contains("if original.hasPin { switchPinPrompt = true } else { commitSwitch() }")
                     && lockedEditor.contains(".disabled(switchPinPrompt || profileAction.isRunning)"),
                     "Keep PIN and switch controls isolated over the active theme")
        precondition(source.contains(".accessibilityHidden(isLocked)"))
        let artwork = picker.components(separatedBy: "private final class ProfilePickerArtwork")[1]
            .components(separatedBy: "private struct ProfileAvatarTile")[0]
        precondition(artwork.contains("AddonClient.cinemeta"))
        precondition(!artwork.contains("CoreBridge") && !artwork.contains("ProfileStore"))
        let loadArtwork = artwork.components(separatedBy: "func load() async {")[1]
            .components(separatedBy: "func startRotation(reduceMotion:")[0]
        precondition(loadArtwork.range(of: "if movie != nil { return }")!.lowerBound <
                     loadArtwork.range(of: "await catalogRequest.value")!.lowerBound,
                     "warm public artwork must not wait for a fresh catalog")
        let initialArtwork = artwork.components(separatedBy: "private func showInitialCandidate() async {")[1]
            .components(separatedBy: "private func prewarmNext(after")[0]
        precondition(initialArtwork.contains("for index in decoded + cold"),
                     "decoded public art must precede a shuffled network candidate")
        precondition(artwork.contains("candidates = Self.readPublicSeed()"))
        precondition(artwork.contains(".cachesDirectory, in: .userDomainMask"))
        precondition(artwork.contains("size <= publicSeedByteLimit"))
        precondition(artwork.contains("seed.movies.count <= candidateLimit"))
        precondition(artwork.contains("url.user == nil, url.password == nil"))
        precondition(artwork.contains("url.query == nil, url.fragment == nil"))
        precondition(artwork.contains("age >= -60, age <= publicSeedLifetime"))
        let publicMovie = picker.components(separatedBy: "private struct ProfilePickerMovie:")[1]
            .components(separatedBy: "private struct ProfilePickerBackdrop: View")[0]
        precondition(publicMovie.contains("var firstPaintArtworkURLs: [String]"))
        precondition(publicMovie.contains("ArtworkFallbackPolicy.candidates([poster, background])"),
                     "the first public image must not sit behind a slow large backdrop")
        let backdropSource = picker.components(separatedBy: "private struct ProfilePickerBackdrop: View")[1]
            .components(separatedBy: "private final class ProfilePickerArtwork")[0]
        precondition(backdropSource.contains("if let cached = synchronousCache"))
        precondition(backdropSource.contains("movie.firstPaintArtworkURLs"))
        precondition(artwork.contains("guard movie == nil, !Task.isCancelled else { return }"))
        precondition(artwork.contains("prewarmNext(after: index)"))
        precondition(artwork.contains("PosterImageLoader.cached(url, maxPixel: Self.artworkMaxPixel)"))
        precondition(artwork.contains("readyIDs.remove(candidate.id)"))
        precondition(artwork.contains("#if os(tvOS)\n        return CGFloat(HeroArtworkQualityPolicy.fullHDLongEdge)"),
                     "TV picker has a bounded full-HD decode, not the mobile cap")
        precondition(artwork.contains("return CGFloat(HeroArtworkQualityPolicy.mobileLongEdge)"))
        precondition(artwork.contains("rotationIntervalNanoseconds: UInt64 = 5_000_000_000"))
        let backdrop = picker.components(separatedBy: "private struct ProfilePickerBackdrop: View")[1]
            .components(separatedBy: "private final class ProfilePickerArtwork")[0]
        precondition(backdrop.contains(".transition(.opacity)"))
        precondition(backdrop.contains(".easeInOut(duration: 0.8)"))
        precondition(artwork.components(separatedBy: "guard rotationToken == token, !Task.isCancelled else { return }").count - 1 >= 2,
                     "rotation rechecks generation after prewarm and each candidate load")
        print("PASS profile picker: phone/tablet/Mac/TV grid bounds, large text, scope-bound PIN, PIN-preserving Edit, public-only artwork and transient preparation status")
    }

    private static func accountAccessWiringHolds(picker: String, controls: String) -> Bool {
        let inset = ".safeAreaInset(edge: .bottom)"
        let access = "ProfilePickerAccountControls("
        let start = "    private func openAccountHelp() {"
        let end = "    private func focusDiagnosticRecovery() {"
        guard picker.components(separatedBy: inset).count == 2,
              picker.components(separatedBy: access).count == 2,
              picker.components(separatedBy: start).count == 2,
              picker.components(separatedBy: end).count == 2,
              let grid = picker.range(of: ".disabled(manualPINPending || pinTarget != nil || profileAction.isRunning)"),
              let insetRange = picker.range(of: inset), let controlRange = picker.range(of: access),
              grid.lowerBound < insetRange.lowerBound, insetRange.lowerBound < controlRange.lowerBound,
              let helpStart = picker.range(of: start), let helpEnd = picker.range(of: end),
              helpStart.upperBound < helpEnd.lowerBound else { return false }
        let help = String(picker[helpStart.upperBound..<helpEnd.lowerBound])
        let accountInset = String(picker[insetRange.upperBound..<helpStart.lowerBound])
        return accountInset.contains("onSignIn: {\n                                    openAccountHelp()")
            && accountInset.contains(".disabled(manualPINPending || pinTarget != nil)")
            && accountInset.contains(".accessibilityHidden(manualPINPending || pinTarget != nil)")
            && help.contains("deferredSelection.cancel()")
            && help.contains("accountHelpAllowsDiagnostics = pinTarget == nil")
            && help.contains("accountHelpDiagnosticCredential = CredentialScopeRegistry.shared.capture()")
            && help.contains("accountHelpDiagnosticGrant = diagnosticGrant()")
            && help.contains("accountHelpNeeded = true")
            && controls.contains("Button(sync.isSignedIn ? \"Sign out\" : \"Sign in\")")
            && controls.contains("} else { onSignIn() }")
    }
}

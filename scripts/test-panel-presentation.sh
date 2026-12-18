#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p app/build
fixture_dir="app/build/panel-presentation.$$.${RANDOM}"
mkdir "$fixture_dir"

# Compile the exact production viewport and typography components in an isolated ImageRenderer fixture.
# Only palette glue is inert; no app lifecycle, accounts, profiles, engine, or provider code is loaded.
node --input-type=module - "$fixture_dir" <<'NODE'
import {readFileSync, writeFileSync} from 'node:fs';
const dir = process.argv[2];
const read = path => readFileSync(path, 'utf8');
function block(text, start) {
  const begin = text.indexOf(start);
  if (begin < 0) throw new Error(`Missing production declaration: ${start}`);
  const brace = text.indexOf('{', begin);
  let depth = 1, end = brace + 1;
  for (; depth && end < text.length; end++) {
    if (text[end] === '{') depth++;
    if (text[end] === '}') depth--;
  }
  if (depth) throw new Error(`Unterminated production declaration: ${start}`);
  return text.slice(begin, end);
}
const theme = read('app/SourcesShared/Theme.swift');
const addons = read('app/SourcesShared/AddonsView.swift');
const settings = read('app/SourcesiOS/iOSSettingsView.swift');
const palette = ['enum Palette', 'enum Space', 'enum Radius', 'enum Typography']
  .map(start => block(theme, start)).join('\n');
const addonColumn = block(addons, 'private struct AddonPanelScrollContainer<')
  .replace('private struct ', 'struct ');
const addonSurface = block(addons, 'private struct AddonSurfaceModifier:')
  .replace('private struct ', 'struct ');
const addonView = block(addons, 'struct AddonsView: View {');
const addonBody = block(addonView, 'var body: some View {');
const signedOut = block(addonBody, 'if !(account.isSignedIn || vortxSync.isSignedIn)');
if (!/Button\s*\{\s*showSignIn = true\s*\}\s*label:\s*\{\s*Label\("Sign In",/.test(signedOut) ||
    signedOut.includes('installSection') || !addonBody.includes('if profiles.activeSharesMainAddons')) {
  throw new Error('The signed-out Add-ons panel needs a sign-in action, without install controls');
}
// A successful sign-in replaces the hint before the recovery acknowledgement can be dismissed.
const presentations = addonBody.slice(addonBody.indexOf('.background(Theme.Palette.canvas'));
if (!/#if os\(tvOS\)\s*\.fullScreenCover\(isPresented: \$showSignIn\)\s*\{\s*LoginView\(account: account\)\.vortxDialogSurface\(\)\s*\}\s*#else\s*\.sheet\(isPresented: \$showSignIn\)\s*\{\s*iOSSignInView\(\)\.vortxDialogSurface\(\)\s*\}\s*#endif/.test(presentations)) {
  throw new Error('The shared panel must host the existing sign-in flow outside its signed-out content');
}
const settingsTypography = block(settings, 'private struct MacSettingsTypography:')
  .replace('private struct ', 'struct ');
const macShell = block(settings, 'private var macSettingsShell: some View {');
if (!/AddonPanelScrollContainer\(maxContentWidth:\s*usesWideAddonLayout\s*\?\s*1120\s*:\s*\.infinity\)/.test(addonBody) ||
    (addonBody.match(/AddonPanelScrollContainer\(/g) || []).length !== 1) {
  throw new Error('AddonsView body is not using the extracted production viewport/column component');
}
if ((macShell.match(/Form\s*\{/g) || []).length !== 1 ||
    (macShell.match(/modifier\(MacSettingsTypography\(\)\)/g) || []).length !== 1) {
  throw new Error('Mac Settings typography modifier is not attached to the real Form body');
}
writeFileSync(`${dir}/ProductionPanelPresentation.swift`, `import SwiftUI
final class ThemeManager: ObservableObject, @unchecked Sendable {
  static let shared = ThemeManager()
  let imported: Bool? = nil
  let textScale = 1.0
  var effectiveTextScale: Double { textScale }
  let accent = Color(.sRGB, red: 0.851, green: 0.467, blue: 0.024)
  let accentBright = Color(.sRGB, red: 0.961, green: 0.620, blue: 0.043)
  var playerGlassAccent: Color { accent }
  let playerGlassUsesCrimson = false
  let onAccent = Color(.sRGB, red: 0.059, green: 0.051, blue: 0.039)
  let canvas = Color.black
  let surface1 = Color(.sRGB, red: 0.055, green: 0.055, blue: 0.057)
  let surface2 = Color(.sRGB, red: 0.094, green: 0.094, blue: 0.098)
  let surface3 = Color(.sRGB, red: 0.141, green: 0.141, blue: 0.149)
  let hairline = Color(.sRGB, red: 0.196, green: 0.196, blue: 0.204)
  let glassVeil = Color(.sRGB, red: 0.265, green: 0.265, blue: 0.265)
}
enum Theme { ${palette} }
${block(theme, '@propertyWrapper\nstruct GlassDeviceTier: DynamicProperty')}
${addonColumn}
${addonSurface}
${settingsTypography}
`);
NODE

xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    "$fixture_dir/ProductionPanelPresentation.swift" app/SourcesShared/GlassStyle.swift app/SourcesShared/VisualEffects.swift \
    app/Tests/PanelPresentationTests.swift -o "$fixture_dir/panel-presentation"
"$fixture_dir/panel-presentation" "$PWD/$fixture_dir"
printf '%s\n' "Retained panel presentation receipt: $fixture_dir"

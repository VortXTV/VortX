const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const cp = require('node:child_process');
const repo = path.resolve(__dirname, '..');
fs.mkdirSync(path.join(repo,'app/build'), {recursive:true});
const out = fs.mkdtempSync(path.join(repo,'app/build/profile-glass-controls.'));
const allowed = path.join(repo, 'app', 'build') + path.sep;
if (!out.startsWith(allowed)) throw new Error('Output must stay under exact worktree app/build');
const read = relative => fs.readFileSync(path.join(repo, relative), 'utf8');
function block(source, marker) {
  const begin = source.indexOf(marker);
  if (begin < 0) throw new Error(`Missing declaration ${marker}`);
  let cursor = source.indexOf('{', begin), depth = 0, quoted = false, escaped = false, line = false, comment = 0;
  for (; cursor < source.length; cursor++) {
    const a = source[cursor], b = source[cursor + 1];
    if (line) { if (a === '\n') line = false; continue; }
    if (comment) { if (a === '/' && b === '*') { comment++; cursor++; } else if (a === '*' && b === '/') { comment--; cursor++; } continue; }
    if (quoted) { if (escaped) escaped = false; else if (a === '\\') escaped = true; else if (a === '"') quoted = false; continue; }
    if (a === '/' && b === '/') { line = true; cursor++; continue; }
    if (a === '/' && b === '*') { comment++; cursor++; continue; }
    if (a === '"') { quoted = true; continue; }
    if (a === '{') depth++;
    if (a === '}' && --depth === 0) return source.slice(begin, cursor + 1);
  }
  throw new Error(`Unterminated declaration ${marker}`);
}
// Failure text must read over a white frame even with the lightest possible profile.
const failureSurface = block(read('app/SourcesShared/GlassStyle.swift'), 'func vortxPlaybackFailurePanel(');
const shade = Number(failureSurface.match(/Color\.black\.opacity\(([\d.]+)\)/)?.[1]);
const wash = Number(read('app/SourcesShared/GlassStyle.swift').match(/static let normalTint = ([\d.]+)/)?.[1]);
const backdrop = 1 - shade * (1 - wash);
const minContrast = 1.05 / (((backdrop + 0.055) / 1.055) ** 2.4 + 0.05);
if (!(minContrast >= 4.5) || !failureSurface.includes('Theme.Palette.accent.opacity(VortXGlass.normalTint)')) {
  throw Error('The failure panel needs a readable profile-tinted backing');
}
for (const file of ['app/Sources/PlayerScreen.swift', 'app/SourcesTV/TVPlayerView.swift']) {
  const modal = block(read(file), 'private var loadErrorOverlay: some View');
  if (!modal.includes('.vortxPlaybackFailurePanel(') || !modal.includes('.foregroundStyle(.white)')) {
    throw Error('Missing player failure panel in ' + file);
  }
}
const manager = read('app/SourcesShared/ThemeManager.swift');
const root = read('app/SourcesiOS/iOSRootView.swift');
const accents = manager.slice(manager.indexOf('nonisolated static let accents: [AccentOption] = ['), manager.indexOf('\n    private var option:'));
if ((accents.match(/AccentOption\(id:/g) || []).length !== 9) throw new Error('Nine current source accents required');
const shellAdopted = root.includes('struct CinemaCompactNavigationShell<');
if(!shellAdopted) throw Error('Shipping shared shell missing');
const shell = block(root, 'struct CinemaCompactNavigationShell<');
// Exercise the production palette and its ink calculation without reading defaults.
const appearance = manager.slice(manager.indexOf('    struct LocalAppearance {'), manager.indexOf('    @Published var accentID:'));
const members = manager.slice(manager.indexOf('    private var option:'), manager.lastIndexOf('}'));
const detail = read('app/SourcesiOS/iOSDetailView.swift');
const badges = read('app/SourcesShared/SourceRowBadges.swift');
const generated = `import SwiftUI\nimport AppKit\n
${block(manager, 'private func themeRGB(')}
${block(manager, 'struct AccentOption:')}
// Inert RAM-only ObservableObject palette compatibility; actual production color members follow.
@MainActor final class ThemeManager: ObservableObject {
  static let shared = ThemeManager()
  @Published var accentID = "vortx"
  @Published var oled = true
  let textScale = 1.0
  ${appearance}
  ${accents}
  ${members}
}
${block(root, 'private enum CinemaCompactBottomInsetKey:')}
${block(root, 'extension EnvironmentValues {')}
${shell}
${block(badges, 'private struct SourceBadgeHighlightedKey:')}
extension EnvironmentValues {
  ${block(badges, 'var sourceBadgeHighlighted: Bool')}
}
${block(detail, 'private struct iOSSourceRowFocusStyle:').replace(/^private /, '')}
${block(detail, 'private struct iOSSourceRowFocusContent:')}
${block(root, 'struct CinemaTabBarChrome<')}
${block(root, 'struct CinemaCompactTabLabel:')}
${block(read('app/Sources/PlayerScreen.swift'), 'private struct PlayerUpNextCard:').replace(/^private /, '')}
`;
fs.writeFileSync(path.join(out, 'ProductionControls.swift'), generated);
// Compile the whole Theme with the same collaborators as the glass-tier gate.
// This includes GlassDeviceTier and its real preference and accessibility readers.
const swiftInputs = [
  'app/SourcesShared/GlassStyle.swift', 'app/SourcesShared/ChipButtonStyle.swift', 'app/SourcesShared/Theme.swift',
  'app/SourcesShared/VisualEffects.swift', 'app/SourcesShared/ReducedMotion.swift', 'app/Sources/Player/PerformanceMode.swift',
  'app/Tests/ProfileGlassControlRenderingTests.swift'
];
const files = [...swiftInputs, 'app/Sources/PlayerScreen.swift', 'app/SourcesiOS/iOSDetailView.swift', 'app/SourcesShared/SourceRowBadges.swift', 'app/SourcesShared/ThemeManager.swift', 'app/SourcesiOS/iOSRootView.swift'];
const hashes = Object.fromEntries(files.map(file => [file, crypto.createHash('sha256').update(read(file)).digest('hex')]));
fs.writeFileSync(path.join(out, 'profile-controls-extraction.json'), JSON.stringify({
  sourceHead:cp.execFileSync('git',['-C',repo,'rev-parse','HEAD'],{encoding:'utf8'}).trim(), hashes,
  shellOrigin:shellAdopted?'shipping production declaration':'generated proposal pending integration',
  note:'Production Theme, GlassStyle and ChipButtonStyle compiled as files with extracted root components and a RAM-only ObservableObject palette. Public underscored SDK accessibility setters are fixture-only. No device/native navigation receipt.'
},null,2)+'\n');
process.stdout.write(`Profile glass fixture: ${out}\n`);

const args = ['swiftc', '-j', '1', '-Onone', '-parse-as-library', '-swift-version', '6', '-strict-concurrency=complete',
  path.join(out, 'ProductionControls.swift'), ...swiftInputs.map(file => path.join(repo, file)), '-o', path.join(out, 'fixture')];
const built=cp.spawnSync('xcrun',args,{encoding:'utf8'});fs.writeFileSync(path.join(out,'compiler.log'),(built.stdout??'')+(built.stderr??''));
if(built.status!==0){process.stderr.write(built.stderr??'');process.exit(1);}
const run=cp.spawnSync(path.join(out,'fixture'),[repo,out],{encoding:'utf8'});fs.writeFileSync(path.join(out,'runtime.log'),(run.stdout??'')+(run.stderr??''));
const sourceUnchanged=files.every(f=>crypto.createHash('sha256').update(read(f)).digest('hex')===hashes[f]);
fs.writeFileSync(path.join(out,'result-receipt.json'),JSON.stringify({compilerExit:built.status,runtimeExit:run.status,sourceUnchanged,passed:run.status===0&&sourceUnchanged},null,2)+'\n');
process.stdout.write(run.stdout??'');process.stderr.write(run.stderr??'');if(run.status!==0||!sourceUnchanged)process.exit(1);


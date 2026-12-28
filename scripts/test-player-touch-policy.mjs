// Preparation/source contracts only. No compiler, app, device, or playback is invoked.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {spawnSync} from 'node:child_process';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
fs.mkdirSync(path.join(repo,'app/build'),{recursive:true});
const directory = fs.mkdtempSync(path.join(repo,'app/build/player-touch-policy.'));
const target = path.join(repo,'app/Sources/PlayerScreen.swift');
const text = fs.readFileSync(target, 'utf8');
function block(source, marker) {
  const start = source.indexOf(marker);
  if (start < 0) throw new Error('Missing production declaration: ' + marker);
  const open = source.indexOf('{', start);
  let depth = 1, end = open + 1;
  // This declaration has no string/comment brace literals; reject ambiguous extraction below.
  for (; end < source.length && depth; end++) {
    if (source[end] === '{') depth++;
    if (source[end] === '}') depth--;
  }
  if (depth) throw new Error('Unbalanced declaration');
  return source.slice(start, end);
}
const mpv = fs.readFileSync(path.join(repo, 'app/Sources/Player/MPVMetalViewController.swift'), 'utf8');
const mockVolume = `
private typealias PlayerLoadToken = Int
private final class FakeVolumeEngine {
    var activeLoadToken: Int? = 8
    var mpv: Int? = 1
    var macVolumeBoost: Int?
    var soundCeiling = 120
    var exclusiveSoundOutput = false
    var volume = 100.0
    var simulateBadRead = false
    var badRead: String?
    var startMuted = false
    var muted = false
    var bitstream = ""
    var accepted = true
    var writes: [String] = []
    func callbackLoadToken(requiresLoadedFile: Bool) -> Int? { activeLoadToken }
    func getDouble(_ key: String) -> Double { key == "volume" ? volume : 120 }
    func getInt(_ key: String) -> Int { 2 }
    func getString(_ key: String) -> String? {
        switch key {
        case "volume": return simulateBadRead ? badRead : String(volume)
        case "audio-out-params/format": return "float"
        case "audio-spdif": return bitstream
        case "mute": return muted ? "yes" : "no"
        default: return nil
        }
    }
    func setFlag(_ key: String, _ value: Bool) { precondition(key == "mute"); muted = value }
    func mpv_set_property_string(_ handle: Int, _ name: String, _ value: String) -> Int {
        precondition(name == "volume"); writes.append(value)
        if !accepted { return -1 }
        volume = Double(value)!
        return 0
    }
    ${block(mpv, 'var macVolumeLevels:')}
    ${block(mpv, 'func macVolumeChoices(')}
    ${block(mpv, 'func setMacVolumeLevel(')}
    @discardableResult
    ${block(mpv, 'private func resetMacVolumeBoost(')}
}`;
const policy = [
  mockVolume,
  block(text, 'private struct PlayerVideoTouchPolicy<'),
  block(text, 'private enum PlayerPictureAdjustment'),
  block(text, 'private struct PlayerBrightnessLease'),
  block(text, 'private struct PlayerMomentaryKey'),
  block(mpv, 'private enum MacVolumeHeadroom'),
].join('\n');
for (const line of ['allowedScrollTypesMask = .all', 'swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]',
  'ownership.claimSwipe()', 'recognizer.state == .ended', 'cancelAdjustment()', 'PlayerPictureAdjustment.pointerStep',
  'UIApplication.willResignActiveNotification', 'IOSPlaybackIdleTimer.restoreBrightness', '.keyDown, .keyUp',
  'NSWindow.didResignKeyNotification', 'NSApplication.didResignActiveNotification', 'momentary.release(',
  'beginHoldSpeed()', 'endHoldSpeed()', 'controller.setMacVolumeLevel(']) {
  if (!text.includes(line)) throw Error('Missing gesture route: '+line);
}
for (const marker of ['func invalidateLoadToken()', 'private func loadFile(', 'func setAudioOutputMode(', 'func setMuted(']) {
  if (!block(mpv, marker).includes('resetMacVolumeBoost()')) throw Error('Missing boost retirement at '+marker);
}
const menu = block(text, 'private var macVolumeRows:');
if (menu.split('controller.macVolumeChoices(playerVolume: playerVolume, muted: playerMuted)').length !== 3) {
  throw Error('Menu and activation must recheck actual boost choices');
}
const boost = block(mpv, 'func setMacVolumeLevel(');
for (const line of ['macVolumeLevels', 'requiresLoadedFile: true', 'mpv_set_property_string', 'getDouble("volume")']) {
  if (!boost.includes(line)) throw Error('Missing boost check: '+line);
}
const settings = fs.readFileSync(path.join(repo, 'app/SourcesiOS/iOSSettingsView.swift'), 'utf8');
for (const body of [text, settings]) {
  if (!body.includes('@AppStorage("vortx.player.verticalSwipes") private var verticalSwipes = false')) throw Error('Missing opt-in');
}
if (text.includes('MPVolumeView') || text.includes('setSystemVolume')) throw Error('Swipe must stay inside player volume');
if (target.endsWith('PlayerScreen.swift')) {
  const view = block(text, '@MainActor private struct PlayerVideoInteractionSurface: UIViewRepresentable');
  for (const required of [
    'tap.numberOfTapsRequired = 1', 'tap.numberOfTouchesRequired = 1',
    'recognizer.cancelsTouchesInView = false', 'recognizer.delaysTouchesBegan = false',
    'recognizer.delaysTouchesEnded = false', 'view.isMultipleTouchEnabled = true',
    'coordinator.pinch?.isEnabled = pinchEnabled && !locked',
    'coordinator.onTap = onTap', 'coordinator.onPinch = onPinch',
    'ownership.consumeTap(tapCycle)', 'ownership.consumePinch(pinchCycle)',
    'ownership.invalidate()', 'view.activate = nil',
  ]) if (!view.includes(required)) throw new Error('Missing interaction contract: ' + required);
  if (view.includes('require(toFail:') || view.includes('.exclusively(')) {
    throw new Error('Tap regained a pinch-failure dependency');
  }
}
const fixture = fs.readFileSync(path.join(repo,'app/Tests/PlayerVideoTouchPolicyTests.swift'), 'utf8');
fs.writeFileSync(path.join(directory, 'ExtractedTouchFixture.swift'), policy + '\n\n' + fixture);
const sha256 = value => crypto.createHash('sha256').update(value).digest('hex');
fs.writeFileSync(path.join(directory, 'extraction-receipt.json'), JSON.stringify({
  source: path.resolve(target), sourceSHA256: sha256(text), policySHA256: sha256(policy),
  fixtureSHA256: sha256(fixture), integratedProduction: target.endsWith('PlayerScreen.swift'),
  compiled: false, limitations: 'Policy/event delivery and source wiring, not UIKit synthesized-touch recognition or device performance',
  compiler: ['xcrun', 'swiftc', '-swift-version', '6', '-strict-concurrency=complete', '-warnings-as-errors',
    '-parse-as-library', path.join(directory, 'ExtractedTouchFixture.swift'), '-o', path.join(directory, 'touch-policy-fixture')]
}, null, 2) + '\n');
console.log('Prepared only: ' + directory);

const receipt = JSON.parse(fs.readFileSync(path.join(directory,'extraction-receipt.json'),'utf8'));
const result=spawnSync(receipt.compiler[0],receipt.compiler.slice(1),{encoding:'utf8'});
fs.writeFileSync(path.join(directory,'compiler.log'),(result.stdout??'')+(result.stderr??''));
if(result.status!==0){process.stderr.write(result.stderr??'');process.exit(1);}
const run=spawnSync(path.join(directory,'touch-policy-fixture'),[],{encoding:'utf8'});
fs.writeFileSync(path.join(directory,'runtime.log'),(run.stdout??'')+(run.stderr??''));
const sourceUnchanged=sha256(fs.readFileSync(target,'utf8'))===receipt.sourceSHA256;
fs.writeFileSync(path.join(directory,'result-receipt.json'),JSON.stringify({compilerExit:result.status,runtimeExit:run.status,sourceUnchanged,passed:run.status===0&&sourceUnchanged},null,2)+'\n');
process.stdout.write(run.stdout??'');if(run.status!==0||!sourceUnchanged)process.exit(1);


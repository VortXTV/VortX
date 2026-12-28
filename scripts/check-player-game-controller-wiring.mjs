#!/usr/bin/env node
// Source contract for game controllers in the Apple players (scripts/test-player-game-controller.sh). Reads the
// players, Settings and SettingsBackup as text; no compiler, app, device, controller or network.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };

/** The declaration that starts at `signature`, up to its matching closing brace (strings and comments skipped). */
function declaration(source, signature) {
  const start = source.indexOf(signature);
  if (start < 0) { failures.push(`missing: ${signature}`); return ''; }
  if (source.indexOf(signature, start + signature.length) >= 0) { failures.push(`not unique: ${signature}`); return ''; }
  let depth = 0, open = false, state = 'code', escaped = false;
  for (let i = start; i < source.length; i++) {
    const c = source[i], n = source[i + 1];
    if (state === 'line') { if (c === '\n') state = 'code'; continue; }
    if (state === 'block') { if (c === '*' && n === '/') { state = 'code'; i++; } continue; }
    if (state === 'string') { if (escaped) escaped = false; else if (c === '\\') escaped = true; else if (c === '"') state = 'code'; continue; }
    if (c === '/' && n === '/') { state = 'line'; i++; continue; }
    if (c === '/' && n === '*') { state = 'block'; i++; continue; }
    if (c === '"') { state = 'string'; continue; }
    if (c === '{') { depth++; open = true; }
    if (c === '}' && open && --depth === 0) return source.slice(start, i + 1);
  }
  failures.push(`unterminated: ${signature}`);
  return '';
}

// Apple TV: one controller input for the player's lifetime; the focus engine keeps A, B and the D-pad, so the
// player only hears the other buttons, routed to the commands the keyboard and the remote already run. A pad's
// Menu or Options press that tvOS also sends as a remote press is acted on once.
const tv = read('app/SourcesTV/TVPlayerView.swift');
check(tv.includes('@State private var gameController = GameControllerInput(context: .player)'), 'TV: the player owns one controller input');
check(tv.includes('@State private var controllerEcho = PlayerControllerRemoteEchoGate()'), 'TV: the player keeps the remote echo gate');
const tvScene = declaration(tv, 'private var playerSceneWithLifecycle: some View {');
const tvAppear = tvScene.slice(tvScene.indexOf('.onAppear {'));
check(tvAppear.includes('startGameController()'), 'TV: the controller starts when the player appears');
check(declaration(tv, 'private func handlePlayerDisappear() {').includes('stopGameController()'),
  'TV: the controller stops when the player disappears');
const tvStart = declaration(tv, 'private func startGameController() {');
check(tvStart.includes('gameController.onAction = { handleControllerAction($0) }') && tvStart.includes('gameController.start()'),
  'TV: presses reach the player while it is shown');
const tvStop = declaration(tv, 'private func stopGameController() {');
check(tvStop.includes('gameController.stop()') && tvStop.includes('gameController.onAction = nil'), 'TV: stopping lets go of the player');
const tvAction = declaration(tv, 'private func handleControllerAction(_ event: ControllerInputEvent) {');
check(tvAction.includes('guard !leftPlayback, !showWatchParty'), 'TV: nothing acts after leaving or over Watch Party');
check(tvAction.includes('PlayerControllerCommand.command(for: event, on: .appleTV)'), 'TV: the shared command table on Apple TV');
check(tvAction.includes('controllerEcho.admitsPadAction(event.button, now: now)'), 'TV: Start or Select after their remote copy acts once');
check(tvAction.includes('handlePlayerKeyboardAction(action, isRepeat: event.isRepeat)'), 'TV: keyboard commands run with their own checks');
check(tvAction.includes('seekStepSeconds * Double(steps)'), 'TV: triggers skip by the viewer\'s skip step');
check(tvAction.includes('if controlsHidden { hiddenSeek(delta) } else { seek(delta) }'), 'TV: a hidden bar skips with the time pill, like the remote');
check(tvAction.includes('acceptsPlayerCommand()'), 'TV: a skip waits for the same moments as the keyboard');
const tvShoulder = declaration(tv, 'private func controllerShoulder(_ direction: ControllerShoulder.Direction, isRepeat: Bool) {');
check(tvShoulder.includes('ControllerShoulder.resolve(') && tvShoulder.includes('issueSeek(to: seconds, reason: "chapter")'),
  'TV: shoulders move between chapters like the Chapters panel');
check(tvShoulder.includes('.previousEpisode : .nextEpisode') && tvShoulder.includes('downloadedPlayback == nil'),
  'TV: shoulders change episode through the keyboard command');
const tvPanel = declaration(tv, 'private func controllerPanel(_ target: PlayerControllerPanel) {');
check(tvPanel.includes('acceptsPlayerCommand(withPanel: true)') && tvPanel.includes('PlayerControllerPanels.step(for: target'),
  'TV: X and Y move between their own panels');
for (const call of ['openPanel(.subtitles)', 'openPanel(.audio)', 'openPanel(.sources)', 'stepBackPanel()']) {
  check(tvPanel.includes(call), `TV: panel buttons can ${call}`);
}
check(tvPanel.includes('timingLinePicker == nil') && tvPanel.includes('subtitleTiming.earTool == nil'),
  'TV: never over the timing tools');
const press = declaration(tv, 'onPress: { press in');
const stale = press.indexOf('guard press != .select || displayedEnd == visibleEpisodeEnd else { return }');
check(stale >= 0 && press.indexOf('handleRemotePress(press)') > stale && !press.includes('handlePress('),
  'TV: stale selections are discarded before remote presses pass the echo gate');
const tvRemote = declaration(tv, 'private func handleRemotePress(_ type: UIPress.PressType) {');
check(tvRemote.includes('controllerEcho.admitsRemotePress(') && tvRemote.includes('PlayerControllerPad.menuButtonDown')
  && tvRemote.includes('controllerEnabled: gameController.isEnabled') && tvRemote.includes('handlePress(type)'),
  'TV: only a pad\'s copy is dropped, and only while the switch is on');
check(tv.includes('onAccessibilityEscape: { handlePress(.menu) }'), 'TV: the VoiceOver escape is unchanged');
const tvKeyboard = declaration(tv, 'private func handlePlayerKeyboardAction(_ action: PlayerKeyboardAction, isRepeat: Bool) -> Bool {');
check(tvKeyboard.includes('guard acceptsPlayerCommand() else { return false }'), 'TV: the keyboard and the controller share one check');
const tvAccepts = declaration(tv, 'private func acceptsPlayerCommand(withPanel: Bool = false) -> Bool {');
for (const part of ['hasStartedPlaying', '!loadFailed', '!refinding', '(withPanel || !showOptions)', '!showStreamQR', '!stillWatching',
  '!scrubbing', '!switchingEpisode', 'pendingAdvance == nil', 'supersededAdvance == nil', '!hasUncommittedIssuedMedia',
  'coordinator.player?.activeLoadToken != nil']) {
  check(tvAccepts.includes(part), `TV: the shared check keeps ${part}`);
}
const catcher = declaration(tv, 'override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {');
check(/case \.select, \.menu, \.playPause:\s*onPress\?\(press\.type\)/.test(catcher), 'TV: the Siri Remote catcher is unchanged');

// iPhone, iPad and Mac: A, B and the D-pad are the player's own; Still watching answers to A or Start only.
const phone = read('app/Sources/PlayerScreen.swift');
check(phone.includes('@State private var gameController = GameControllerInput(context: .player)'), 'iOS and Mac: the player owns one controller input');
check((phone.match(/(?<!func )startGameController\(\)/g) || []).length === 1 && (phone.match(/(?<!func )stopGameController\(\)/g) || []).length === 1,
  'iOS and Mac: started once and stopped once');
const phoneStart = declaration(phone, 'private func startGameController() {');
check(phoneStart.includes('gameController.onAction = { handleControllerAction($0) }') && phoneStart.includes('gameController.start()'),
  'iOS and Mac: presses reach the player while it is shown');
const phoneStop = declaration(phone, 'private func stopGameController() {');
check(phoneStop.includes('gameController.stop()') && phoneStop.includes('gameController.onAction = nil'), 'iOS and Mac: stopping lets go');
const phoneAppear = phone.indexOf('refreshAutoSkipSettings()\n            #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER\n            if privatePlayback == nil { googleCast.attach() }');
const phoneStartOffset = phone.indexOf('startGameController()', phoneAppear) - phoneAppear;
check(phoneAppear > 0 && phoneStartOffset > 0 && phoneStartOffset < 400,
  'iOS and Mac: the controller starts with the player');
const phoneDisappear = phone.indexOf('if privatePlayback == nil { googleCast.detach() }');
const phoneStopOffset = phone.indexOf('stopGameController()', phoneDisappear) - phoneDisappear;
check(phoneDisappear > 0 && phoneStopOffset > 0 && phoneStopOffset < 200,
  'iOS and Mac: the controller stops with the player');
const phoneAction = declaration(phone, 'private func handleControllerAction(_ event: ControllerInputEvent) {');
check(phoneAction.includes('guard keyboardPresentationAvailable'), 'iOS and Mac: nothing acts over a sheet or after leaving');
check(phoneAction.includes('PlayerControllerCommand.command(for: event, on: .apple)'), 'iOS and Mac: the shared command table');
check(/if stillWatchingPrompt \{[\s\S]*?command\.keepsWatching[\s\S]*?continueStillWatching\(\)[\s\S]*?return/.test(phoneAction),
  'iOS and Mac: A or Start keeps watching, nothing else answers');
check(phoneAction.includes('handlePlayerKeyboardAction(action, event.isRepeat)'), 'iOS and Mac: keyboard commands keep their checks');
check(phoneAction.includes('seekBy(seekStepSeconds * Double(steps))') && phoneAction.includes('acceptsPlayerCommand()'),
  'iOS and Mac: triggers skip by the viewer\'s skip step at the same moments as the keyboard');
const phoneShoulder = declaration(phone, 'private func controllerShoulder(_ direction: ControllerShoulder.Direction, isRepeat: Bool) -> Bool {');
check(phoneShoulder.includes('ControllerShoulder.resolve(') && phoneShoulder.includes('issueSeek(to: seconds, reason: "chapter")')
  && phoneShoulder.includes('.previousEpisode : .nextEpisode') && phoneShoulder.includes('!castOwnsPlayback'),
  'iOS and Mac: shoulders move between chapters or episodes, never while casting');
const phonePanel = declaration(phone, 'private func controllerPanel(_ target: PlayerControllerPanel) -> Bool {');
check(phonePanel.includes('acceptsPlayerCommand(withPanel: true)') && phonePanel.includes('PlayerControllerPanels.step(for: target')
  && phonePanel.includes('!castOwnsPlayback'), 'iOS and Mac: X, Y and Select move between their own panels');
for (const call of ['openPanel(.subtitles)', 'openPanel(.audio)', 'openPanel(.sources)', 'openPanel(.info)', 'stepBackPanel()']) {
  check(phonePanel.includes(call), `iOS and Mac: panel buttons can ${call}`);
}
check(/private var acceptsPlayerKeyboardTransport: Bool \{\s*acceptsPlayerCommand\(\)\s*\}/.test(phone),
  'iOS and Mac: the keyboard and the controller share one check');
const phonePresentation = declaration(phone, 'private var keyboardPresentationAvailable: Bool {');
const tvEditor = declaration(tv, 'private var playerEditorPresented: Bool {');
for (const editor of ['seasonSubtitles.review', 'readingPanel', 'sceneCareEditor']) {
  check(phonePresentation.includes(editor + ' == nil') && tvEditor.includes(editor + ' != nil'),
    'Editors own input while ' + editor + ' is presented');
}
for (const handler of [tvAction, tvKeyboard, tvAccepts, declaration(tv, 'private func handlePress(_ type: UIPress.PressType) {'),
  declaration(tv, 'private var remoteAccessibilityItems: [RemoteCatcher.AccessibilityItem] {')]) {
  check(handler.includes('!playerEditorPresented'), 'TV ignores pending inputs behind a subtitle or scene editor');
}
check(/onSwipe: \{ if [^{}]*!playerEditorPresented/.test(tv), 'TV ignores a queued swipe when an editor opens');
const phoneAccepts = declaration(phone, 'private func acceptsPlayerCommand(withPanel: Bool = false) -> Bool {');
for (const part of ['keyboardPresentationAvailable', 'hasStartedPlaying', '!isLocked', '!loadFailed', '(withPanel || panel == nil)',
  '!touchOptionsVisible', '!skipEditActive', '!stillWatchingPrompt', '!scrubbing', '!editingVolume', '!switchingEpisode',
  'pendingAdvance == nil', 'supersededAdvance == nil', '!hasUncommittedIssuedMedia', 'coordinator.player?.activeLoadToken != nil']) {
  check(phoneAccepts.includes(part), `iOS and Mac: the shared check keeps ${part}`);
}

for (const [name, source] of [['TV', tv], ['iOS and Mac', phone]]) {
  const back = declaration(source, 'private func stepBackPanel() {');
  check(back.includes('panelHistory.parent(of:') && back.includes('owner: panelOwner') &&
    back.includes('openPanel(previous.page') && back.includes('previous.row'), name + ': Back reopens the live parent at the invoking row');
  check(source.includes('panelHistory.show(') && source.includes('invokingPanelRow =') &&
    source.includes('panelHistory.reset()'), name + ': only row actions add ancestors and dismissal retires them');
}
check(/case \.menu:\s*stepBackPanel\(\)/.test(tv) && tv.includes('onAccessibilityEscape: { handlePress(.menu) }'),
  'TV: Menu and accessibility escape share the same single-step path');
check(phone.includes('if panel != nil { stepBackPanel() }') && phone.includes('.accessibilityAction(.escape)') &&
  phone.includes('Button { stepBackPanel() }') && phone.includes('subtitleTiming.closeTool(.line)'),
  'iOS and Mac: keyboard, accessibility and on-screen Back share the single-step path');

check(phone.includes('Row(id: "timing." + row.rawValue') &&
  phone.includes('suspendPanel(.ear, row: "timing." + row.rawValue)') &&
  phone.includes('returningPanelRow = "timing." + SubtitleTimingRow.line.rawValue'),
  'iOS and Mac: timing tools restore the same row IDs rendered in the list');
check(phone.includes('panelHistory.show(.touchOptions, from: nil') && phone.includes('returnToTouchOptions(previous.row)') &&
  phone.includes('if restore { returnFromDialog(.watchParty) }') && phone.includes('onDismiss: closeWatchPartyPanel'),
  'touch: Watch Party waits for sheet dismissal before returning to the active options popover');
for (const [name, source] of [['TV', tv], ['iOS and Mac', phone]]) {
  check(source.includes('case .quality where panelHistory.parent(') && source.includes('?.page == .sources: return .sources'),
    name + ': controller Y only treats Quality as Sources when nested there');
  check(source.includes('returnFromDialog(.ear)') && source.includes('returnFromDialog(.problem)') &&
    source.includes('panelHistory.invalidate(unless:'), name + ': tool and report Back require current playback');
}

const browser = read('app/SourcesShared/PlayerBrowserView.swift');
check(phone.includes('onBack: browserBack') && browser.includes('if let onBack') &&
  browser.includes('menu?.id == snapshot.id') && browser.includes('Button(action: close)'),
  'touch: episode browsing offers one Back without reusing Close or invalidation');
check(tv.includes('.onChange(of: panelKind, initial: true)') && tv.includes('handlesExitCommand: false'),
  'TV: returning from QR restores the invoking scroll position and the remote owns Menu once');
for (const [name, source] of [['TV', tv], ['iOS and Mac', phone]]) {
  const back = declaration(source, 'private func stepBackPanel() {');
  check(back.includes('!subtitleTiming.ratioChoices().isEmpty') && back.includes('subtitleTiming.perform(.ratio)') &&
    back.includes('SubtitleTimingRow.ratio.rawValue'), name + ': Back collapses timing ratios at the original row');
}

// Settings: one device-local switch under the shared key, on every Apple settings screen, with the pad's own names.
for (const [file, platform] of [['app/SourcesTV/SettingsView.swift', '.appleTV'], ['app/SourcesiOS/iOSSettingsView.swift', '.apple']]) {
  const settings = read(file);
  check(settings.includes('@AppStorage(ControllerActionTable.settingKey) private var controllerEnabled = ControllerActionTable.settingDefault'),
    `${file}: the switch uses the shared key and default`);
  check(settings.includes('PlayerControllerCopy.toggleLabel'), `${file}: the switch is called Use a game controller`);
  check(settings.includes(`PlayerControllerCopy.description(family: controllerFamily, platform: ${platform})`),
    `${file}: the description names the buttons of the pad in use`);
  check(settings.includes(`.accessibilityLabel(PlayerControllerCopy.description(family: controllerFamily, platform: ${platform}, spoken: true))`),
    `${file}: VoiceOver reads the spoken button names`);
}
const iosSettings = read('app/SourcesiOS/iOSSettingsView.swift');
check(iosSettings.includes('Toggle(PlayerControllerCopy.toggleLabel, isOn: $controllerEnabled)'), 'iOS and Mac: a switch');
check(/case \.playback: return \[[^\]]*\] \+ PlayerControllerCopy\.searchTerms/.test(iosSettings),
  'iOS and Mac: Settings search finds the switch');
const backup = read('app/SourcesShared/SettingsBackup.swift');
const local = declaration(backup, 'static let deviceLocalKeys: Set<String> = [');
check(local.includes('"vortx.input.controllerEnabled"') || backup.includes('"vortx.input.controllerEnabled",'),
  'the switch stays on this device');

// Outside playback only a visible browse root or the dedicated destination sheet takes the pad.
const shell = read('app/SourcesiOS/iOSRootView.swift');
const menuPath = 'app/SourcesiOS/ControllerMenu.swift';
const menu = fs.existsSync(path.join(root, menuPath)) ? read(menuPath) : '';
check(shell.includes('@AppStorage(ControllerActionTable.settingKey) private var controllerEnabled = ControllerActionTable.settingDefault')
  && shell.includes('.sheet(isPresented: $controllerMenuOpen)') && shell.includes('ControllerDestinationMenu('),
  'Apple navigation: the opt-in shell presents a real menu');
const available = declaration(shell, 'private var controllerMenuAllowed: Bool {');
for (const gate of ['controllerEnabled', 'launchReady', 'shellVisible', '!playbackGate.playerActive', '!profiles.needsPicker',
  'quickViewPresenter.presentation == nil', 'updates.prompt == nil', '!showSeedingNag', '!macSearchPresented', '!macSearchFocused']) {
  check(available.includes(gate), 'Apple menu gate: ' + gate);
}
const select = declaration(shell, 'private func chooseControllerTab(_ id: Int) {');
check(select.includes('controllerMenuOpen') && select.includes('controllerMenuAllowed') &&
  select.includes('controllerTabs.contains') && select.includes('selectTab(') && !select.includes('play('),
  'Apple menu: only an eligible destination can use the existing tab router');
check((shell.match(/\.controllerMenuShortcut\(when:/g) || []).length === 3 &&
  shell.includes('!showSignIn && !showCustomizeHome') && shell.includes('randomLibraryPreview == nil') &&
  shell.includes('!showFilters && !showTogether && draws.route == nil && !controllerSearchFocused && searchQuery.isEmpty'),
  'Apple menu: only unblocked Home, Library and Discover roots offer shortcuts');
for (const part of ['GameControllerInput(context: .browse)', 'input.start()', 'input.stop()', 'input.onAction = nil',
  'window.isKeyWindow', 'window.attachedSheet == nil', 'presentedViewController', 'isDescendant(of:',
  'ControllerMenuStep.opens', 'ControllerMenuStep.next', 'proxy.scrollTo', '.accessibilityAction(.escape)',
  'vortx.browseControllerActivity']) {
  check(menu.includes(part), 'Apple menu: ' + part);
}
check(!menu.includes('GCController.') && !menu.includes('dispatchPlayer'), 'Apple menu leaves raw ownership and media to their existing hosts');
const front = declaration(menu, 'private var isFrontmost: Bool {');
check(menu.includes('NSMenu.didBeginTrackingNotification') && menu.includes('NSMenu.didEndTrackingNotification')
  && front.includes('!menuTracking') && front.includes('window.firstResponder is NSText')
  && front.includes('window.firstResponder is NSTextField'),
  'Apple menu: a native Mac context menu or field owns input even when the key window does not change');
check(front.includes('!editing(front)') && front.includes('!covered(top)')
  && menu.includes('view.isFirstResponder && view is UIKeyInput') && menu.includes('controller.children.contains'),
  'Apple menu: an active iOS editor or child presentation does not leak controller input to a tab');
const padHub = read('app/SourcesShared/GameControllerInput.swift');
check(padHub.includes('owners.stop(input)?.resumeBrowseInput()') &&
  padHub.includes('menuSticks.handoff(GCController.controllers()') &&
  padHub.includes('menuSticks.admits(source, x: x, y: y)'),
  'Apple menu: handoff, including owner restoration, waits for a held stick to return to neutral per controller');

if (failures.length) {
  for (const failure of failures) console.log(`FAIL  ${failure}`);
  process.exit(1);
}
console.log('PASS  game controller wiring: Apple TV, iPhone, iPad and Mac players and Settings, iPhone, iPad and Mac navigation');

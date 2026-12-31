#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/app/build/account-authentication-lifecycle"
mkdir -p "$build_dir"
python3 - "$build_dir" <<'PY'
import hashlib, json, pathlib, re, sys
root=pathlib.Path.cwd()
out=pathlib.Path(sys.argv[1])
paths={
    'settings':'app/SourcesShared/SyncSettingsView.swift',
    'profiles':'app/SourcesShared/ProfilesView.swift',
    'touch':'app/SourcesiOS/iOSSignInView.swift',
    'manager':'app/SourcesShared/VortXSyncManager.swift',
    'bridge':'app/SourcesShared/CoreBridge.swift',
    'tvroot':'app/SourcesTV/RootTabView.swift',
    'tvsettings':'app/SourcesTV/SettingsView.swift',
    'touchsettings':'app/SourcesiOS/iOSSettingsView.swift',
    'touchroot':'app/SourcesiOS/iOSRootView.swift',
}
sources={key:(root/path).read_text() for key,path in paths.items()}
def method(key, marker):
    text=sources[key]
    assert text.count(marker)==1, (key,marker)
    start=text.index(marker)
    end=text.index('\n    }\n',start)+len('\n    }')
    return text[start:end]
extracts={
    'PRODUCTION_SUBMIT':method('settings','    private func submit() {'),
    'PRODUCTION_HANDLE':method('settings','    private func handle(_ result: VortXSyncManager.AuthResult, attempt: UUID) {'),
    'PRODUCTION_COMPLETE':method('settings','    private func completeAuthentication(acknowledgingCode: Bool = false) {'),
    'PRODUCTION_SYNC_NOW':method('settings','    private func syncNow() {'),
    'PRODUCTION_RESOLVE_CONFLICT':method('settings','    private func resolveConflict(_ decision: AccountActionLease,'),
    'PRODUCTION_REVIEW_CONFLICT':method('settings','    private func reviewConflict(_ decision: AccountActionLease) {'),
    'PRODUCTION_CANCEL_CONFLICT':method('settings','    private func cancelConflict(_ decision: AccountActionLease) {'),
    'PRODUCTION_OPEN_QR':method('settings','    private func openQR() {'),
    'PRODUCTION_COMPLETE_QR':method('settings','    private func completeQR(attempt: UUID) {'),
    'PRODUCTION_CANCEL_QR':method('settings','    private func cancelQR(attempt: UUID) {'),
    'PRODUCTION_RECOVERY_DISMISS':method('profiles','    private func dismissIfAllowed() {'),
    'PRODUCTION_TOUCH_DISMISS':method('touch','    private func dismissIfAllowed() {'),
    'PRODUCTION_TV_ROOT_BINDING':method('tvroot','    private var pickerPresented: Binding<Bool> {'),
    'PRODUCTION_TOUCH_ROOT_BINDING':method('touchroot','    private var pickerPresented: Binding<Bool> {'),
}
owed='    private var pickerOwed: Bool {'
assert sources['touchroot'].count(owed)==1
extracts['PRODUCTION_TOUCH_ROOT_OWED']=next(line for line in sources['touchroot'].splitlines() if line.startswith(owed))
scope_start='.onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in\n'
settings=sources['settings']; assert settings.count(scope_start)==1
scope=settings.index(scope_start)+len(scope_start)
extracts['PRODUCTION_SCOPE_RESET']=settings[scope:settings.index('\n        }',scope)]
manager=sources['manager']
start='        // Issue UI ownership before returning across the await boundary.'
end='        // Reconciliation is decided by the UI after sign-in'
assert manager.count(start)==manager.count(end)==1
extracts['PRODUCTION_MANAGER_RECEIPT']=manager[manager.index(start):manager.index(end)]
template=(root/'app/Tests/AccountAuthenticationLifecycleTests.swift').read_text()
for name, body in extracts.items():
    marker='/* '+name+' */'
    assert template.count(marker)==1
    template=template.replace(('        ' if name=='PRODUCTION_MANAGER_RECEIPT' else '    ')+marker,body) if name!='PRODUCTION_SCOPE_RESET' else template.replace(marker,body)
assert '/* PRODUCTION_' not in template
(out/'ActualAuthenticationActions.swift').write_text(template)
manifest={'sourceSHA256':{paths[key]:hashlib.sha256(text.encode()).hexdigest() for key,text in sources.items()},
          'extractedSHA256':{key:hashlib.sha256(value.encode()).hexdigest() for key,value in extracts.items()},
          'normalizations':0}
# Wiring assertions complement executable methods; they do not stand in for lifecycle checks.
settings=sources['settings']; profiles=sources['profiles']; touch=sources['touch']
assert settings.count('if diagnosticExportIsAllowed { DiagnosticLogExportButton(grant: exportGrant, recoveryOnly: recoveryDiagnosticsOnly) }')==2
assert 'diagnosticGrant: diagnosticGrant' in profiles
assert 'accountHelpDiagnosticGrant = diagnosticGrant()' in profiles
assert 'if let diagnosticGrant { return diagnosticGrant }' in settings
assert settings.index('if let code = authentication.recoveryCodeForCurrentOwner') < settings.index('else if sync.isSignedIn')
assert 'newRecoveryCode' not in settings
assert 'diagnosticCredential.map { CredentialScopeRegistry.shared.isCurrent($0) }' in settings
assert 'accountHelpAllowsDiagnostics = pinTarget == nil' in profiles
assert 'accountHelpDiagnosticCredential = CredentialScopeRegistry.shared.capture()' in profiles
assert 'accountHelpAllowsDiagnostics = false\n            accountHelpDiagnosticCredential = nil' in profiles
assert 'var allowsDiagnosticExport = true' in profiles # existing unlocked-profile callers retain default
assert 'authentication: authentication)' in profiles
assert 'authentication: vortxAuthentication)' in touch
assert '.interactiveDismissDisabled(authentication.blocksDismissal)' in profiles
assert '.interactiveDismissDisabled(vortxAuthentication.blocksDismissal)' in touch
assert '.navigationBarBackButtonHidden(authentication.blocksDismissal)' in settings
assert 'onValueChange(of: vortxSync.isSignedIn)' not in touch
assert '.onValueChange(of: account.isSignedIn)' in touch
assert 'guard !showVortXEmail, !vortxAuthentication.blocksDismissal,' in touch
assert 'core.signedInWithLegacyAuthKey()' in touch
assert 'VortXAccountJoinerView(onSignedIn:' in touch
assert sources['tvroot'].count('ProfilePickerView(authentication: profileAuthentication, pickerPresentation: profiles.pickerPresentation())')==1
assert sources['touchroot'].count('ProfilePickerView(authentication: profileAuthentication, pickerPresentation: profiles.pickerPresentation())')==2
assert 'authentication: accountAuthentication)' in profiles
assert 'accountAuthentication.credentialDidChange()' in profiles
assert '.sheet(item: $qrPresentation)' in settings
assert '.onDisappear { cancelQR(attempt: presentation.id) }' in settings
assert 'resolveConflict(decision) { await sync.mergeBoth() }' in settings
assert 'let reconnect = sync.accountSignInAgainRequired' in settings
assert 'sync.backupUploadReconnectRequired' in settings
assert 'resolveConflict(decision) { await sync.useAccountData()' in settings
assert 'Button("Not now", role: .cancel) { cancelConflict(decision) }' in settings
assert 'Button("Review sync conflict") { reviewConflict(decision) }' in settings
# A warning must pre-empt a historic success, and only a deliberate action opens pairing.
for key in ['tvsettings','touchsettings']:
    status=method(key,'    @ViewBuilder private var backupStatus: some View {')
    assert status.index('if let warning = vortxSync.syncWarningMessage') < status.index('vortxSync.hasCompletedFirstSync')
    assert 'SyncSettingsView()' in status and 'Sign in again' in status
    assert sources[key].count('vortxSync.syncWarningMessage') == 2
shell=method('tvroot','    private var canOfferSyncSignIn: Bool {')
for gate in ['launchReady','presenter.request == nil','scenePhase == .active','selection == 0',
             '!navigation.homeHasDestination','!navigation.hasDestination(tab: 0)','!shellCovered','updates.prompt == nil',
             '!showSeedingNag','!homeTrailerExpanded']:
    assert gate in shell, gate
root=sources['tvroot']
notice=root[root.index('private struct TVSyncSignInNotice: View {'):root.index('struct RootTabView: View {')]
assert 'TVSyncSignInNotice(available: { canOfferSyncSignIn }, reservesShell: $showReconnectNotice)' in root
assert 'syncNoticeViewer' not in root and 'presentedFor' not in notice and 'vortxGlassStrip' not in notice
assert 'Color.clear.frame(width: 0, height: 0)' in notice
assert 'homeTrailerMoving' not in shell, 'a silent preview must not prevent a sign-in offer'
assert re.search(r'if viewer != nil \|\| pendingSignIn != nil\s*\{\s*AmbientActivityProbe\(onActivity: interacted\)', notice), \
    "a press must reach the waiter even with no playback binding"
assert '!update.focusHeading.isEmpty' in notice, "focus restoration is not viewer input"
assert 'UIFocusSystem.didUpdateNotification' in notice and 'update.previouslyFocusedItem !== update.nextFocusedItem' in notice
assert '.task(id: quiet)' in notice and 'await waitForQuietHome(quiet)' in notice
assert '.onAppear { sheetAppeared = true }' in notice
for gate in ['!playback.playerActive','!profiles.needsPicker','profiles.pickerPresentation().pinChallenge == nil',
             'profiles.nativeProfileError == nil','core.isUnrestrictedActiveAdult(target)','root.presentedViewController == nil',
             'eligibleViewer == quiet.viewer','sync.shouldPresentSyncSignInNotice','eligibleViewer == request.viewer', 'core.nativeNavigationTargetIsCurrent(request.owner)']:
    assert gate in notice, gate
for forbidden in ['.username','.email','DiagnosticsLog','VXProbe','sync.token','profiles.active?.name','\\(']:
    assert forbidden not in notice, forbidden
assert notice.count('reservesShell = true') == 1 and notice.index('queueSignIn(for: quiet.viewer, owner: owner)') < notice.index('.sheet(isPresented: $presentingNotice')
wait = notice.split("private func waitForQuietHome(", 1)[1].split("private func queueSignIn(", 1)[0]
assert wait.index("let owner = core.captureNativeNavigationTarget()") < wait.index("try await Task.sleep")
assert "core.nativeNavigationTargetIsCurrent(owner)" in wait and ".native(nil)" in wait
assert '.task(id: pendingSignIn?.id)' in notice and 'await presentSignIn(request)' in notice
assert '.onChange(of: available())' in notice and 'if !ready { pendingSignIn = nil }' in notice
assert '.onChange(of: presentingNotice && sheet == nil)' in notice and 'if retired { retireSignIn() }' in notice
assert 'available()' not in notice[notice.index('private var retainedSheet'):notice.index('private func answerSignIn')]
assert 'let viewer = reservesShell ? nil : eligibleViewer ?? temporarilyHiddenViewer' in notice
assert 'lastEligibleViewer = quiet?.viewer' in notice and 'return lastEligibleViewer' in notice
assert 'case .native(nil)' in notice.split('private var temporarilyHiddenViewer:',1)[1].split('var body:',1)[0]
assert 'if case .native(nil) = target' in notice and 'core.isUnrestrictedActiveAdult(target)' in notice
assert 'let sheet = retainedSheet' in notice and 'guard let request = signInSheet' in notice
sheet=notice[notice.index('.sheet(isPresented: $presentingNotice'):]
assert sheet.index('if pairing {') < sheet.index('VortXAccountJoinerView(onSignedIn:') < sheet.index('} else {')
assert sheet.index('Button("Sign in again")') < sheet.index('Button("Not now")')
for action in ['.onExitCommand', 'Button("Cancel") { pairing = false }', 'beginPairing(sheet)',
               'Button("Not now") { answerSignIn(sheet) }', '.prefersDefaultFocus(true, in: noticeFocus)',
               '.focusScope(noticeFocus)']:
    assert action in sheet, action
assert '.sheet(isPresented: $presentingNotice, onDismiss: finishSignIn)' in notice and notice.count('sync.dismissSyncSignInNotice()') == 1
assert 'sync.dismissSyncSignInNotice()' not in notice[notice.index('.task(id: quiet)'):notice.index('.sheet(isPresented: $presentingNotice')]
assert notice.count('reservesShell = false') == 1 and 'showReconnectNotice = false' not in root.replace('@State private var showReconnectNotice = false', '')
fixture=(pathlib.Path.cwd()/'app/Tests/TVSyncSignInNoticeTests.swift').read_text()
for label,key,marker in [
    ('FIFO_SETTLEMENT','bridge','    @MainActor func settleSyncSignInViewer('),
    ('REQUEST','tvroot','    private struct Request {'),
    ('QUIET','tvroot','    private struct QuietHome: Equatable {'),
    ('INPUT','tvroot','    private func interacted() {'),
    ('WAIT','tvroot','    private func waitForQuietHome('),
    ('RETIRE','tvroot','    private func retireSignIn() {'),
    ('QUEUE','tvroot','    private func queueSignIn('),
    ('PRESENT','tvroot','    private func presentSignIn('),
    ('BEGIN_PAIRING','tvroot','    private func beginPairing('),
    ('YIELD_SCREEN','tvroot','    private var mustYieldScreen: Bool {'),
    ('KEEP','tvroot','    private func keepsSheet('),
    ('ANSWER','tvroot','    private func answerSignIn('),
    ('FINISH','tvroot','    private func finishSignIn() {'),
    ('UPDATE','tvroot','    private func presentUpdateIfReady('),
]:
    needle='    /* '+label+' */'
    assert fixture.count(needle)==1
    declaration=method(key,marker)
    manifest['extractedSHA256']['TV_SYNC_'+label]=hashlib.sha256(declaration.encode()).hexdigest()
    fixture=fixture.replace(needle,declaration)
retry='        .onChange(of: canOfferSyncSignIn && !showReconnectNotice) { _, ready in\n'
assert root.count(retry)==1
body=root.split(retry)[1].split('\n        }',1)[0]
manifest['extractedSHA256']['TV_SYNC_RETRY']=hashlib.sha256((retry+body).encode()).hexdigest()
fixture=fixture.replace('    /* RETRY */','    func retryUpdateAfterSignIn() {\n        let ready = canOfferSyncSignIn && !showReconnectNotice\n'+body+'\n    }')
(out/'ActualTVSyncSignInNotice.swift').write_text(fixture)
(out/'extraction.json').write_text(json.dumps(manifest,indent=2)+'\n')
print('PASS suppressed upload notice stays inside an unlocked adult Home with a deliberate pairing action')
print('PASS auth route diagnostics, code priority, shared parent state and distinct QR/Stremio wiring')
PY
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library app/SourcesShared/AccountAuthenticationPresentation.swift \
  "$build_dir/ActualAuthenticationActions.swift" -o "$build_dir/checks"
"$build_dir/checks"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library "$build_dir/ActualTVSyncSignInNotice.swift" -o "$build_dir/tv-sync-notice"
"$build_dir/tv-sync-notice"

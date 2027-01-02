#!/usr/bin/env bash
# Actual maintained controller and diagnostic admission, disposable file/account collaborators.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import hashlib,json,pathlib,subprocess
root=pathlib.Path.cwd()
out=root/'app/build/profile-picker-tools'
out.mkdir(parents=True,exist_ok=True)
for source, token in [('Sources/PlayerScreen.swift','playbackGateToken'),('SourcesTV/TVPlayerView.swift','progressUploadHoldToken')]:
    host=(root/'app'/source).read_text()
    for event in ('begin', 'load', 'started', 'failed', 'closed'):
        assert f'RecentPlayback.shared.record(.{event}, screen: {token})' in host, f'{source} missing {event} checkpoint'
    # Swapping a physical engine bypasses the in-place decoder load function.
    for newEngine in ('avEngineFailed = true', 'aetherEngineFailed = true', 'aetherLatch = true', 'aetherLatch = toAether'):
        assert host.count(newEngine) == 1
        # Only these synchronous latch assignments may separate the checkpoint from the mount.
        prefix = host.split(newEngine)[0].rstrip().splitlines()
        if newEngine == 'aetherEngineFailed = true':
            assert prefix.pop().strip() == 'manualEngineAVPlayer = tryNative'
        if newEngine != 'avEngineFailed = true':
            assert prefix.pop().strip() == 'automaticAether = false'
        assert prefix[-1].strip() == f'if privatePlayback == nil {{ RecentPlayback.shared.record(.load, screen: {token}) }}', f'{source} {newEngine} missing remount'
summary=(root/'app/SourcesShared/RecentPlayback.swift').read_text()
assert 'DiagnosticsLog' not in summary and 'UserDefaults' not in summary
subprocess.run(['nice','-n','15','swiftc','-swift-version','6','-strict-concurrency=complete',
                '-warnings-as-errors','-parse-as-library','app/SourcesShared/RecentPlayback.swift',
                'app/Tests/RecentPlaybackTests.swift','-o',str(out/'recent')],check=True,timeout=90)
subprocess.run([str(out/'recent'),str(out)],check=True,timeout=30)
sources=['app/SourcesShared/ProfilePickerToolsTransferPolicy.swift',
         'app/SourcesShared/ProfilePickerToolsTVTransfer.swift',
         'app/SourcesShared/ProfilePickerToolsAccess.swift',
         'app/SourcesShared/ProfilePickerToolsController.swift',
         'app/Tests/ProfilePickerToolsLifecycleTests.swift']
(out/'source-sha256.json').write_text(json.dumps({p:hashlib.sha256((root/p).read_bytes()).hexdigest() for p in sources},indent=2)+'\n')
# One compiler, complete concurrency checking, bounded wall time. No copied controller implementation.
compile=['nice','-n','15','swiftc','-swift-version','6','-strict-concurrency=complete',
         '-warnings-as-errors','-j','1','-num-threads','1','-parse-as-library',*sources,
         '-o',str(out/'checks')]
subprocess.run(compile,check=True,timeout=90)
subprocess.run(['nice','-n','15',str(out/'checks')],check=True,timeout=45)
# UI seams complement actual scheduled model tests and retained channel/auth policy suites.
view=(root/'app/SourcesShared/ProfilePickerToolsView.swift').read_text()
profiles=(root/'app/SourcesShared/ProfilesView.swift').read_text()
settings=(root/'app/SourcesShared/SyncSettingsView.swift').read_text()
export=(root/'app/SourcesShared/DiagnosticLogExportButton.swift').read_text()
assert view.index('RecentPlaybackSection(route: route)') < view.index('accountFileActions')
assert 'route.diagnostics.permitsExport' in view and 'route.permitsPlaybackSummary' in view
section=view[view.index('private struct RecentPlaybackSection'):view.index('private struct ProfilePickerToolsFilePicker')]
assert '@ObservedObject private var roster = ProfileStore.shared' in section
assert '@ObservedObject private var sync = VortXSyncManager.shared' in section
assert 'guard !Task.isCancelled, route.permitsPlaybackSummary else' in section.split('await RecentPlayback.shared.read()')[1]
assert 'profile-tools-recent-playback' in view and 'profile-tools-clear-playback' in view
assert '.fileImporter(isPresented:' in view and 'allowsMultipleSelection: false' in view
assert '[.folder] : [.json, .data]' in view and 'completion(request, result)' in view
assert 'ProfilePickerToolsFilePicker(request: request)' in view and '.id(request.id)' in view
assert 'onCancellation: { completion(request, .success([])) }' in view
assert 'func documentPickerWasCancelled' in view
assert 'scroll.scrollTo("profile-tools-feedback", anchor: .center)' in view
for focus in ('retryInput', 'retryOutput', 'verify', 'finish'):
    assert f'focused = .{focus}' in view
ios = (root/'app/SourcesiOS/iOSRootView.swift').read_text()
tv = (root/'app/SourcesTV/RootTabView.swift').read_text()
assert ios.count('.modifier(ProfilePickerRecoveryOffer(profiles: profiles,') == 2
assert tv.count('.modifier(ProfilePickerRecoveryOffer(profiles: profiles,') == 1
assert 'offeredFor != original' in profiles and 'if !profiles.needsPicker { profiles.requestPicker() }' in profiles
assert 'Button("Back") { close() }' in view and '.interactiveDismissDisabled(true)' in view
assert '.onDisappear { controller.cancel() }' not in view
assert 'profileAction.cancel(preservingFailure: toolsRoute != nil || accountHelpNeeded)' in profiles
assert 'accountHelpDiagnosticGrant = diagnosticGrant()' in profiles
assert settings.count('DiagnosticLogExportButton(grant: exportGrant, recoveryOnly: recoveryDiagnosticsOnly)') == 2
assert 'ShareLink(item: PreProfileDiagnosticLogTransfer(grant: grant, recoveryOnly: sharesRecoveryOnly)' in export
staging=export[export.index('FileRepresentation(exportedContentType: .plainText)'):export.index('\n#else\n@MainActor',export.index('FileRepresentation(exportedContentType: .plainText)'))]
assert staging.count('try await require(transfer.grant)') == 3
assert staging.index('try await require(transfer.grant)') < staging.index('VXDiagExport.exportBody()')
assert staging.rindex('try await require(transfer.grant)') < staging.index('return SentTransferredFile(destination)')
assert 'VortXSyncManager' not in export and 'Keychain.shared' not in export
print('PASS Tools file picker, route lifetime and async diagnostic grant staging seams')
PY

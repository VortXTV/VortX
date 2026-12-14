#!/usr/bin/env bash
# Direct NZB indexers (Apple): the Newznab request builder, parser and Keychain store checks
# (app/Tests/NZBIndexerClientTests.swift), and the Test button's caps request, one-item search, classification
# and wording replayed against the shared fixture scripts/fixtures/nzb-indexer-test-v1.json (the Android unit
# tests replay the same file). Then the shared indexer editor and the test are typechecked for iPhone and iPad,
# Apple TV, Apple TV Lite (VORTX_NO_EMBEDDED_SERVER) and Mac. No app build, outside network, indexer or saved app data;
# the build directory is removed again when the script ends. The transport checks talk only to a server this
# script's check binary starts on 127.0.0.1.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work_dir=$(mktemp -d "$PWD/app/build/nzb-indexer-client.XXXXXX")
cleanup() {
  rm -rf "$work_dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
common_flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -module-cache-path "$work_dir/module-cache")

# Runs a check binary for at most check_limit seconds (perl's alarm survives the exec): a hang ends with a named
# FAIL line and a non-zero exit instead of a stuck runner.
check_limit=120
run_check() {
  local name=$1 status=0
  shift
  perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$check_limit" "$@" || status=$?
  if [ "$status" -eq 142 ]; then printf 'FAIL: %s did not finish within %s s\n' "$name" "$check_limit"; fi
  return "$status"
}

client_sources=(app/Tests/NZBIndexerClientTestStubs.swift app/SourcesShared/NZBIndexerModels.swift
  app/SourcesShared/NZBIndexerClient.swift app/SourcesShared/NZBIndexerConnectionTest.swift)

# The real automatic search and the mounted settings page must retain the original viewer.
bridge=app/SourcesShared/CoreBridge.swift
client=app/SourcesShared/NZBIndexerClient.swift
settings=app/SourcesShared/NZBIndexerSettingsView.swift
grep -qF 'let activityScope = NZBIndexerActivity.permits(scope) ? scope : nil' "$bridge" &&
  grep -qF 'scope: activityScope, revision: document.revision, isCurrent:' "$bridge" &&
  grep -qF 'if let scope, outcome.didSearch {' "$client" &&
  grep -qF 'results: outcome.releases.count, isCurrent: isCurrent' "$client" &&
  grep -qF 'if let scope, !(error is CancellationError), (error as? URLError)?.code != .cancelled,' "$client" &&
  grep -qF '(error as? Failure) != .invalidRequest' "$client" &&
  grep -qF 'results: nil, isCurrent: isCurrent' "$client" &&
  grep -qF '@ObservedObject private var profiles = ProfileStore.shared' "$settings" &&
  grep -qF '@ObservedObject private var account = VortXSyncManager.shared' "$settings" &&
  grep -qF 'let activityByID = activity.snapshot(scope: scope, revision: document.revision)' "$settings" &&
  grep -qF 'if let counts = activityByID[indexer.id]' "$settings" ||
  { echo 'FAIL: missing automatic indexer activity wiring' >&2; exit 1; }

printf '%s\n' 'NZB indexer client: request builder, parser and secure store'
nice -n 15 xcrun swiftc "${common_flags[@]}" -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
  "${client_sources[@]}" app/Tests/NZBIndexerClientTests.swift -o "$work_dir/client"
run_check 'the indexer client checks' "$work_dir/client"

printf '%s\n' 'NZB indexer Test button: caps, one-item search, classification and wording (shared fixture)'
nice -n 15 xcrun swiftc "${common_flags[@]}" -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
  "${client_sources[@]}" app/Tests/NZBIndexerConnectionTestChecks.swift -o "$work_dir/connection"
run_check 'the indexer Test button checks' "$work_dir/connection" scripts/fixtures/nzb-indexer-test-v1.json

printf '%s\n' 'NZB indexer Test button: the live transport against a loopback server on 127.0.0.1'
nice -n 15 xcrun swiftc "${common_flags[@]}" -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
  "${client_sources[@]}" app/Tests/NZBIndexerTestSessionChecks.swift -o "$work_dir/session"
run_check 'the indexer transport checks' "$work_dir/session"

# The editor offers the test, decides the key through NZBIndexerConnectionTest.start (the fixture's keyChoices:
# the saved key only for a blank field on the saved site, and only for the account and profile on screen), and
# cancels a running test when the editor closes.
editor=app/SourcesShared/NZBIndexerSettingsView.swift
for needle in 'NZBIndexerConnectionTest.start(' 'profileCurrent: NZBIndexerStore.isCurrent(scope, revision: revision)' \
  'savedKey: { NZBIndexerStore.apiKey(for: config.id, scope: scope, expectedRevision: revision) }' \
  'NZBIndexerConnectionTest.run(endpoint: address, apiKey: key, isCurrent:' '.onDisappear { testTask?.cancel() }' \
  'NZBIndexerStore.isCurrent(scope, revision: revision) && draft == draftRevision' \
  'NZBIndexerConnectionTest.buttonTitle' 'NZBIndexerConnectionTest.spokenSummary(report)'; do
  if ! grep -qF -- "$needle" "$editor"; then printf 'FAIL: the indexer editor is missing: %s\n' "$needle" >&2; exit 1; fi
done
printf '%s\n' 'PASS: the indexer editor runs the test, picks the key the shared rule allows and cancels on close'

# The editor's real view tree on Mac (the type SwiftUI builds for its body, not the source text): the Test
# section and its result row sit inside the editor's Form.
printf '%s\n' 'NZB indexer editor: the Test section is inside the Form'
nice -n 15 xcrun swiftc "${common_flags[@]}" -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
  "${client_sources[@]}" app/Tests/NZBIndexerSettingsViewStubs.swift app/SourcesShared/NZBIndexerSettingsView.swift \
  app/Tests/NZBIndexerSettingsViewChecks.swift -o "$work_dir/editor"
run_check 'the indexer editor checks' "$work_dir/editor"

# The editor itself, with only CoreBridge stood in. Each platform the app ships the editor on, at its floor.
typecheck() {
  local label=$1 sdk=$2 target=$3
  shift 3
  printf 'Typecheck the indexer editor for %s\n' "$label"
  nice -n 15 xcrun swiftc -typecheck "${common_flags[@]}" -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "$@" \
    "${client_sources[@]}" app/Tests/NZBIndexerSettingsViewStubs.swift app/SourcesShared/NZBIndexerSettingsView.swift
}
typecheck 'iPhone and iPad' iphoneos arm64-apple-ios16.0
typecheck 'Apple TV' appletvos arm64-apple-tvos18.0
typecheck 'Apple TV Lite' appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
typecheck 'Mac' macosx "$host_arch-apple-macosx14.0"
printf '%s\n' 'PASS: the indexer editor typechecks on every Apple platform'

# Xcode 26.6 rejects an untyped closure on the far side of a ternary or nil-coalescing operator.
if grep -nE '\? nil : \{|\?\? \{' app/SourcesShared/NZBIndexerClient.swift app/SourcesShared/NZBIndexerConnectionTest.swift \
  app/SourcesShared/NZBIndexerSettingsView.swift; then
  echo 'FAIL: untyped closure after ? nil : or ??' >&2; exit 1
fi
printf '%s\n' 'PASS: no untyped closures after a ternary or nil-coalescing operator'

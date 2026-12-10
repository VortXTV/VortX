#!/usr/bin/env bash
# Native session suite with the current owner-history closure (the composition used by
# scripts/test-native-foreground-sync.sh). `--metadata-merge-admission` runs only the
# episode-page admission case: a same-owner sync merge in flight must not drop the one-shot
# MetaDetails Load. With no argument the whole session suite runs, including the detail fanout.
# Needs the engine xcframework under app/Vendor (headers plus libvortx_ffi.a). Output is
# removed on success and retained under app/build on failure.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/native-watched-swift-inputs.sh
source scripts/native-owner-history-fixture-inputs.sh
engine=app/Vendor/VortxEngine.xcframework/macos-arm64
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/native-metadata-admission.XXXXXX")
sed -n '1,/^\/\/\/ The profile roster and the active selection\./{ /^\/\/\/ The profile roster and the active selection\./!p; }' \
  app/SourcesShared/Profiles.swift > "$out/UserProfile.swift"
{
  printf '%s\n' 'import Foundation'
  sed -n '/^struct ProfileDiscoveryPreferences: /,/^}$/p' app/SourcesShared/ProfileDiscoveryPreferences.swift
} > "$out/Discovery.swift"
node test/xperience-harness-inputs.cjs --owner-history-carriers "$out" > /dev/null
node scripts/extract-subtitle-proof-hosts.cjs "$PWD" bridge-shell "$out/NativeSubtitleProofHosts.swift" > "$out/proof.json"
inputs=(
  "${native_owner_history_fixture_swift_inputs[@]}" "$out/OwnerHistoryFixtureCarriers.swift"
  "$out/NativeSubtitleProofHosts.swift"
  app/SourcesShared/VortxNativeRuntime.swift app/SourcesShared/VortxResourceBridge.swift
  app/SourcesShared/VortxResourceProjection.swift app/SourcesShared/LibraryGenreFacts.swift
  app/SourcesShared/VortxNativeBootstrapArchive.swift app/SourcesShared/VortxNativeHostPreferences.swift
  "${native_watched_swift_inputs[@]}"
  app/SourcesShared/VortxNativeSession.swift app/SourcesShared/VortxNativeCoreFacade.swift
  app/SourcesShared/VortxNativePreviouslyWatched.swift app/SourcesShared/ProfileAddonPreferences.swift
  app/SourcesShared/VortxProfileOverlayWitness.swift app/SourcesShared/VortxNativeProfileEditHost.swift
  "$out/UserProfile.swift" "$out/Discovery.swift"
  app/Tests/VortxNativeSessionTests.swift
)
unique=()
for input in "${inputs[@]}"; do
  seen=0
  for kept in "${unique[@]+"${unique[@]}"}"; do [[ "$input" == "$kept" ]] && { seen=1; break; }; done
  [[ $seen -eq 0 ]] && unique+=("$input")
done
nice -n 15 xcrun swiftc -j 2 -I "$engine/Headers/vortx" -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "${unique[@]}" "$engine/libvortx_ffi.a" -framework Security -framework SystemConfiguration -o "$out/native-session"
nice -n 15 "$out/native-session" "$out" "$@"
rm -rf "$out"

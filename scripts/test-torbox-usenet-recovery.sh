#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
usenet_recovery_dir=$(mktemp -d app/build/torbox-usenet-recovery.XXXXXX)
usenet_resolver_source=app/SourcesShared/DebridResolver.swift
# On the system Bash 3.2, nounset also rejects unguarded expansion of an empty array.
baseline_flags=()
selector_baseline=false
case_args=()
if [[ ${1:-} == --case ]]; then
  [[ $# -ge 2 ]] || { printf '%s\n' 'usage: --case <pending|episode|wait>' >&2; exit 2; }
  case $2 in
    pending) case_args=(--pending-selector-state);;
    episode) case_args=(--conflicting-episode-selector);;
    wait) case_args=(--torbox-wait);;
    *) printf '%s\n' 'unknown selector case' >&2; exit 2;;
  esac
  shift 2
fi
if [[ ${1:-} == --selector-baseline-ref ]]; then
  selector_baseline=true
  shift
  [[ $# == 1 ]] || { printf '%s\n' 'usage: --selector-baseline-ref <ref>' >&2; exit 2; }
fi
if [[ $# -gt 0 ]]; then
  git show "$1:app/SourcesShared/DebridResolver.swift" > "$usenet_recovery_dir/baseline.swift"
  # Supply only an inert URLSession; preserve the baseline resolver's network/control flow.
  sed 's/init(apiKey: String) {/init(apiKey: String, session: URLSession? = nil) {/;s/self.session = TorBoxUsenetWire.makeSession()/self.session = session ?? TorBoxUsenetWire.makeSession()/' \
    "$usenet_recovery_dir/baseline.swift" > "$usenet_recovery_dir/source.swift"
  usenet_resolver_source="$usenet_recovery_dir/source.swift"
  # A selector baseline predates the TorBox wait, so its cases are left out of that build.
  if [[ $selector_baseline == false ]]; then baseline_flags=(-D TORBOX_USENET_BASELINE)
  else baseline_flags=(-D TORBOX_USENET_SELECTOR_BASELINE); fi
fi
{
  printf '%s\n' 'import Foundation' 'import CryptoKit'
  printf '%s\n' 'enum DebridService: String, Sendable, CaseIterable { case torBox }'
  for type in 'enum DebridProbe' 'enum DebridQuery' 'struct DebridFile' 'struct DebridEpisode' 'enum DebridError' 'enum DebridResolve' 'enum TorBoxUsenetCacheGate' 'final class TorBoxUsenetJobLedger' 'actor TorBoxUsenetResolver'; do
    sed -n "/^$type[ :{]/,/^}/p" "$usenet_resolver_source"
  done
  sed -n '/^private extension Array {/,/^}/p' "$usenet_resolver_source"
  printf '%s\n' 'enum EpisodePlaybackIdentity {'
  for method in 'struct FileCandidate' 'struct EpisodeNumbers' 'static func provenEpisodeNumbers' 'static func pickFileOffset' 'private static func normalizedFileIdentity' 'private static func episodeMatchScore'; do
    sed -n "/^    $method[ (:]/,/^    }/p" app/SourcesShared/CoreModels.swift
  done
  printf '%s\n' '}'
} > "$usenet_recovery_dir/resolver.swift"
xcrun swiftc -j 2 -parse-as-library -strict-concurrency=complete -warnings-as-errors ${baseline_flags[@]+"${baseline_flags[@]}"} \
  "$usenet_recovery_dir/resolver.swift" app/SourcesShared/ServiceHealthHistory.swift app/SourcesShared/InstalledDebridAccess.swift app/SourcesShared/TorBoxUsenetWire.swift app/SourcesShared/TorBoxUsenetWait.swift \
  app/SourcesShared/UsenetNodeClient.swift app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/NativeTransportPolicy.swift \
  app/SourcesShared/DebridPublicURLPolicy.swift app/Tests/TorBoxUsenetRecoveryTests.swift \
  -o "$usenet_recovery_dir/recovery"
"$usenet_recovery_dir/recovery" ${case_args[@]+"${case_args[@]}"}
if [[ $usenet_resolver_source == app/SourcesShared/DebridResolver.swift && ${#case_args[@]} == 0 ]]; then
  bash scripts/test-apple-debrid-play-authority.sh
fi

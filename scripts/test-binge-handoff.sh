#!/usr/bin/env bash
# Binge handoff contracts: resume ownership after an advance, first-frame and audio receipts, and the release
# diagnostics that time the next episode's open. Unit and source checks only; nothing is built or launched.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
mkdir -p app/build
build_dir="$(mktemp -d app/build/binge-handoff.XXXXXX)"
trap 'rm -rf "$build_dir"' EXIT

swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
  app/Tests/DeferredResumeSeekReconciliationPolicyTests.swift -o "$build_dir/deferred-resume"
"$build_dir/deferred-resume"

swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/VXProbeRedaction.swift app/SourcesShared/BingeHandoffTrace.swift \
  app/Tests/BingeHandoffTraceTests.swift -o "$build_dir/trace"
"$build_dir/trace"

swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceIndexContract.swift app/SourcesShared/SourceIndexIdentity.swift \
  app/SourcesShared/EpisodeReturnIdentityPolicy.swift app/SourcesShared/EpisodeEndPrompt.swift \
  app/Tests/EpisodeEndPromptTests.swift -o "$build_dir/episode-choice"
"$build_dir/episode-choice"

swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BingeHandoffWiringTests.swift -o "$build_dir/wiring"
"$build_dir/wiring" "$repo_root"

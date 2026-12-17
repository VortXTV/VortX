#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/download-queue-actions.XXXXXX)
trap 'rm -rf "$out"' EXIT
{
  echo 'import Foundation'
  sed -n '/^enum DownloadState:/,/^}/p; /^enum DownloadRetryAction:/,/^}/p' app/SourcesShared/DownloadModels.swift
  sed -n '/^struct ReadyDownloadsViewer:/,/^}/p' app/SourcesiOS/DownloadQueueView.swift
  echo 'extension Inventory {'
  sed -n '/^    func groupedDownloads(/,/^    }/p; /^    func readyDownloads(/,/^    }/p; /^    func isAvailableInReady(/,/^    }/p' app/SourcesShared/DownloadStore.swift | sed 's/#if os(iOS)/#if TEST_IOS/g'
  echo '}'
  echo 'enum NativeDownloadOwner {'
  sed -n '/^    nonisolated static func isPersonalFile(/,/^    }/p; /^    nonisolated static func isLocalPeer(/,/^    }/p' app/SourcesShared/DownloadManager.swift
  echo '}'
  echo 'extension ButtonHost {'
  sed -n '/^    private func sourceExpired(for /,/^    }/p' app/SourcesShared/DownloadManager.swift
  sed -n '/^    func retryAction(for /,/^    }/p; /^    func perform(_ action: DownloadRetryAction/,/^    }/p' app/SourcesShared/DownloadManager.swift | sed 's/#if os(iOS)/#if TEST_IOS/g'
  echo '}'
} > "$out/model.swift"
result=0
for mode in TEST_IOS TEST_OTHER; do
  swiftc -parse-as-library -swift-version 6 -warnings-as-errors -D "$mode" "$out/model.swift" \
    app/Tests/DownloadQueueActionTests.swift -o "$out/actions"
  "$out/actions" || result=1
done
exit "$result"

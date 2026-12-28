#!/usr/bin/env bash
# Synthetic Apple source recovery. Isolate the real search parser, owner guards,
# provider transport, display projection and controls from any live app or account.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
mkdir -p "${1:-$root/app/build}"
work=$(mktemp -d "${1:-$root/app/build}/apple-source-recovery.XXXXXX")
echo "Apple source recovery fixture $work"
export TMPDIR="$work/"
export CLANG_MODULE_CACHE_PATH="$work/modules"
flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 -module-cache-path "$work/modules")
client=(app/Tests/NZBIndexerClientTestStubs.swift app/SourcesShared/NZBIndexerModels.swift app/SourcesShared/NZBIndexerClient.swift app/SourcesShared/NZBIndexerConnectionTest.swift)
compile_focused_swift() { nice -n 15 xcrun swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" "$@"; }

compile_focused_swift "${client[@]}" app/SourcesShared/SourceProviderRecovery.swift app/Tests/AppleSourceRecoveryTests.swift -o "$work/recovery"
"$work/recovery"

session=app/SourcesShared/VortxNativeSession.swift
facade=app/SourcesShared/VortxNativeCoreFacade.swift
{
    echo 'import Foundation'
    sed -n '/^indirect enum VortxJSON:/,/^final class VortxResourceBridge: /p' app/SourcesShared/VortxResourceBridge.swift
    sed -n '/^final class VortxResourceBridge: /,/^}$/p' app/SourcesShared/VortxResourceBridge.swift | sed '1d'
} > "$work/ResourceModels.swift"
sed '/^    static func embeddedStreamEntry/,$d' app/SourcesShared/VortxResourceProjection.swift > "$work/ResourceProjection.swift"
echo '}' >> "$work/ResourceProjection.swift"
{
    sed -n '/^    private func begin(_ name: String, expectedProfileID:/,/^    }$/p' "$session"
    sed -n '/^    private func current(_ name: String, _ ticket: UUID/,/^    }$/p' "$session"
    sed -n '/^    func retryStream(_ plan:/,/^    }$/p' "$session"
} > "$work/RetrySession.swift"
{
    sed -n '/^    struct MetadataSelectionReceipt: /,/^    }$/p' "$facade"
    sed -n '/^    func metadataSelectionIsCurrent(/,/^    }$/p' "$facade"
    sed -n '/^    func metadataSnapshot(expected /,/^    }$/p' "$facade"
    sed -n '/^    func retryStream(slot:/,/^    }$/p' "$facade"
} > "$work/RetryFacade.swift"
{
    sed -n '/^final class VortxNativeFacadeLock: /,/^}$/p; /^final class VortxNativeMetadataAdmissionFence: /,/^}$/p' "$facade"
    sed -n '/^enum VortxProviderLegPolicy {/,/^}$/p; /^struct VortxProviderHealthMemory: /,/^}$/p' "$session"
    sed -e "/PRODUCTION_SESSION/r $work/RetrySession.swift" -e "/PRODUCTION_FACADE/r $work/RetryFacade.swift" app/Tests/AppleProviderRetryTests.swift
} > "$work/Provider.swift"
compile_focused_swift "$work/ResourceModels.swift" "$work/ResourceProjection.swift" "$work/Provider.swift" -o "$work/provider"
"$work/provider"

sync=app/SourcesShared/VortXSyncManager.swift
sed -n '/^final class VortXWatchPartyProfileEpoch:/,/^}$/p' "$sync" > "$work/Epoch.swift"
{
    sed -n '/^    private let sourceRetryAuthEpoch =/,/^    private var watchPartyProfileObservation:/p' "$sync"
    sed -n '/^    private var credentialOwnerRetryFence: AuthOperationCapture? {/,/^    }/p' "$sync"
    sed -n '/^    var sourceRetryGeneration:/,/^    }/p' "$sync"
    sed -n '/^    func captureSourceRetryOwner(/,/^    }/p' "$sync"
} > "$work/Auth.swift"
sed -n '/^    private func observeWatchPartyProfileEpochIfNeeded()/,/^    }/p' "$sync" > "$work/Observe.swift"
sed -n '/^    private let sourceRetryPathEpoch =/,/^    }$/p' app/SourcesShared/ConnectivityMonitor.swift > "$work/Path.swift"
sed -e "/PRODUCTION_EPOCH/r $work/Epoch.swift" -e "/PRODUCTION_AUTH/r $work/Auth.swift" -e "/PRODUCTION_OBSERVER/r $work/Observe.swift" -e "/PRODUCTION_PATH/r $work/Path.swift" app/Tests/AppleSourceRetryOwnerTests.swift > "$work/Owner.swift"
compile_focused_swift "$work/Owner.swift" -o "$work/owner"
"$work/owner"

node scripts/extract-source-quick-filter-models.cjs "$root" > "$work/IndexedRows.swift"
sed -n '/^    func applyingIndexerOrder(/,/^    }$/p' app/SourcesShared/SourceListModel.swift > "$work/OrderProjection.swift"
sed -e "/ORDER_PROJECTION/r $work/OrderProjection.swift" app/Tests/AppleIndexerOrderTests.swift > "$work/Order.swift"
compile_focused_swift "${client[@]}" "$work/IndexedRows.swift" app/SourcesShared/{SourceProviderRecovery,UsenetStreamValidation,SourceQuickFilterPolicy,SourceSearch,SourceSortPolicy,CloudSourceOrder}.swift "$work/Order.swift" -o "$work/order"
"$work/order"

sources=("${client[@]}" "$work/IndexedRows.swift" app/SourcesShared/{SourceProviderRecovery,SourceProviderRecoveryControls,SourcePresentationPolicy,UsenetStreamValidation,AddonDisplayText,AddonSourceDisplay}.swift app/Tests/AppleSourceRetryControlsTests.swift)
compile_focused_swift "${sources[@]}" -o "$work/controls"
"$work/controls"

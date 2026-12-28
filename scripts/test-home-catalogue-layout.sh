#!/bin/bash
# Exercise the real manifest decoder and board projection without an app or network.
set -eu
cd "$(dirname "$0")/.."
build_root="${HOME_LAYOUT_TEST_BUILD_ROOT:-$PWD/app/build}"
mkdir -p "$build_root"
out=$(mktemp -d "$build_root/home-layout.XXXXXX")
trap 'rm -rf "$out"' EXIT
{
  echo 'import Foundation'
  echo 'enum CoreMetaItem { enum Credit {'
  sed -n '/^        static func text(_ raw: String?)/,/^        }/p' app/SourcesShared/CoreModels.swift
  echo '} }'
  echo 'extension CoreMeta { init() { self.init(id: "fixture", type: "movie", name: "Test", poster: nil, posterShape: nil, logo: nil, background: nil, description: nil, releaseInfo: nil, links: nil) } }'
  echo 'enum VortxNativeBootstrapArchive {'
  sed -n '/^    enum Failure: Error { case malformed, ambiguousCredentialCarrier/p; /^    private static func jsonUTF8View(/,/^    }/p; /^    private static func decodeJSON(/,/^    }/p; /^    static func requireUnambiguousJSON(/,/^    }/p; /^    private struct JSONMemberScanner {/,/^    }/p' app/SourcesShared/VortxNativeBootstrapArchive.swift
  echo '}'
  for type in CoreMeta CoreLink CoreBoardState CoreSearchSelected CoreCatalogPage CoreResourceRequest CoreResourcePath; do
    sed -n "/^struct $type:/,/^}$/p" app/SourcesShared/CoreModels.swift
  done
  sed -n '/^enum CoreLoadable</,/^}$/p' app/SourcesShared/CoreModels.swift
  sed -n '/^enum LiveTypes {/,/^}$/p' app/SourcesShared/CoreModels.swift
  sed -n '/^struct CatalogOrderSnapshot:/,/^}$/p' app/SourcesShared/CatalogPreferences.swift
  sed -n '/^indirect enum VortxJSON:/,/^}$/p' app/SourcesShared/VortxResourceBridge.swift
  sed -n '/^enum CatalogLayoutKey {/,/^}/p' app/SourcesShared/CatalogPreferences.swift
  sed -n '/^struct CoreDescriptor:/,/^    var isProtected:/p' app/SourcesShared/CoreModels.swift
  echo '}'
  for type in CoreDescriptorFlags CoreManifest CoreManifestBehaviorHints CoreManifestResource; do
    sed -n "/^struct $type:/,/^}$/p" app/SourcesShared/CoreModels.swift
  done
  echo 'enum AddonPairingProtocol {'
  sed -n '/^    static let maxManifestURLBytes = /p' app/SourcesShared/AddonPairingProtocol.swift
  echo '}'
  sed -n '/^struct CoreManifestCatalog: Decodable {/,/^}/p; /^struct CoreBoardRow: Identifiable {/,/^}/p' app/SourcesShared/CoreModels.swift
  sed -n '/^struct HomeCataloguePresentation {/,/^}/p' app/SourcesShared/HomeCatalogueRows.swift
  sed -n '/^struct CurationCollection:/,/^    static func legacy(/{ /^    static func legacy(/!p; }' app/SourcesShared/CurationCollection.swift
  echo '}'
  sed -n '/^struct CurationFolder:/,$p' app/SourcesShared/CurationCollection.swift
  sed -n '/^extension HomeCatalogueLayout {/,/^}/p' app/SourcesShared/CurationCollectionsIntegration.swift
} > "$out/Models.swift"
# Exercise the production bridge methods with a synchronous, in-memory board dispatcher.
{
  cat app/Tests/HomeCatalogueDemandTests.swift
  echo 'extension HomeRangeBridge {'
  sed -n '/^    func loadBoard(rows:/,/^    }/p; /^    func loadBoardNextPage(/,/^    }/p;
          /^    @MainActor private var usesHomeCatalogueWindow:/,/^    }/p;
          /^    @MainActor private func homeDemand(/,/^    }/p;
          /^    @MainActor var homeCatalogueAdmitted:/,/^    }/p;
          /^    @MainActor var homeCatalogueDemand:/,/^    }/p;
          /^    @MainActor private func dispatchHomeCatalogueRange(/,/^    }/p;
          /^    @MainActor func refreshHomeCatalogueDemand(/,/^    }/p;
          /^    private func widenBoardRange(/,/^    }/p;
          /^    private func ensureCatalogOrderRangeLoaded(/,/^    }/p' app/SourcesShared/CoreBridge.swift
  echo '}'
} > "$out/Demand.swift"
swiftc -swift-version 6 -warnings-as-errors -j 1 "$out/Models.swift" \
  app/SourcesShared/{HomeCatalogueLayout,HomeCatalogueDemand,HomeCatalogueTransfer,HomeGenreCatalogues,HomeGenreResults,AddonURLGuard,XperienceCollections,XperienceAddonBinding,XperienceCatalogClient,ProfileAddonPreferences}.swift \
  app/Tests/HomeCatalogueTransferTests.swift app/Tests/HomeCatalogueGenreTests.swift app/SourcesShared/HomeCatalogLoadPolicy.swift "$out/Demand.swift" \
  app/Tests/HomeCatalogueLayoutTests.swift -o "$out/check"
"$out/check"

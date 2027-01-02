#!/bin/bash
# Exercise the shipped decoders, admission, query fence and local index without an app or account.
set -euo pipefail
cd "$(dirname "$0")/.."
root=${SEARCH_REFINEMENT_TEST_ROOT:-"$PWD/app/build"}
mkdir -p "$root"
out=$(mktemp -d "$root/search-refinement.XXXXXX")
trap 'rm -rf "$out"' EXIT
export TMPDIR="$out"
s=app/SourcesShared
{
    echo 'import Foundation'
    sed -n '/^enum CatalogueAdmission {/,/^}$/p' "$s/PickTogether.swift"
    sed -n '/^enum VortxNativeError:/,/^}$/p' "$s/VortxNativeRuntime.swift"
    sed -n '/^indirect enum VortxJSON:/,/^}$/p; /^struct VortxResourceRequest:/,/^}$/p; /^struct VortxResourceAddon:/,/^}$/p; /^struct VortxResourceGroup:/,/^}$/p; /^struct VortxResourceSnapshot:/,/^}$/p' "$s/VortxResourceBridge.swift"
    sed -n '/^enum VortxResourceProjection {/,/^}$/p' "$s/VortxResourceProjection.swift"
    sed -n '/^enum LiveTypes /,/^}$/p; /^struct CoreSearchCard:/,/^}$/p; /^struct CoreMeta:/,/^}$/p; /^struct CoreLink:/,/^}$/p; /^struct CoreCWItem:/,/^}$/p; /^struct CoreLibState:/,/^}$/p' "$s/CoreModels.swift"
    echo 'enum CoreMetaItem {'
    sed -n '/^    struct Credit: Equatable, Sendable {$/,/^    }$/p' "$s/CoreModels.swift"
    echo '}'
    echo 'enum EpisodePlaybackIdentity { static func usesSeriesLifecycle(type: String) -> Bool { type == "series" } }'
    sed -n '/^final class CoreSearchPublicationFence:/,/^}$/p' "$s/CoreBridge.swift"
} > "$out/Models.swift"
{
    sed '$d' app/Tests/TitleSearchAccessTests.swift
    sed -n '/^    @MainActor private var currentSearchLibrary:/,/^    }$/p; /^    struct TitleSearchRevision:/,/^    }$/p; /^    @MainActor func titleSearchRevision(for query:/,/^    }$/p' "$s/CoreBridge.swift"
    echo '}'
} > "$out/Access.swift"
{
    cat app/Tests/TitleSearchReadinessTests.swift
    echo 'extension SearchReadinessFixture {'
    sed -n '/^    @MainActor private var currentSearchLibrary:/,/^    }$/p;
        /^    @MainActor private struct SearchReader {/,/^    }$/p;
        /^    @MainActor func needsTitleSearchRetry(/,/^    }$/p;
        /^    private func markInterruptedSearch(/,/^    }$/p;
        /^    @MainActor private func refreshLocalMatches(/,/^    }$/p;
        /^    @MainActor private func retireTitleSearch(/,/^    }$/p;
        /^    @MainActor private func unloadSearchIfNeeded(/,/^    }$/p;
        /^    private func localTitleMatches(/,/^    }$/p;
        /^    private func displayedTitleMatches(/,/^    }$/p;
        /^    @MainActor @discardableResult$/N;
        /\n    func prepareSearch(/,/^    }$/p;
        /^    private func loadSearchRange(/,/^    }$/p;
        /^    func search(_ query: String)/,/^    }$/p;
        /^    private func startTitleSearch(/,/^    }$/p;
        /^    private func acceptsTitleSample(/,/^    }$/p;
        /^    private func setSearchLoading(/,/^    }$/p' "$s/CoreBridge.swift"
    echo '}'
} > "$out/Readiness.swift"
swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -j 1 "$out/Models.swift" "$out/Access.swift" "$out/Readiness.swift" \
    "$s"/{AddonDisplayText,PortableWatchHistory,HomeProjection,FilmWatchOrders,TitleSearchRefinement}.swift \
    app/Tests/TitleSearchRefinementTests.swift -o "$out/check"
"$out/check"
python3 - <<'PY'
from pathlib import Path
app = Path('app')
touch = (app / 'SourcesiOS/iOSRootView.swift').read_text()
tv = (app / 'SourcesTV/SearchView.swift').read_text()
assert touch.count('TitleSearchRefinementLink(query: term)') == 2, 'dedicated and merged Search should both offer refinement'
assert tv.count('TitleSearchRefinementLink(query: term)') == 1, 'both TV editions share the same content'
for people in [tv, (app / 'SourcesiOS/iOSBrowseGridView.swift').read_text()]:
    assert people.count('TMDBClient.searchPeople(query: trimmed)') == 1
    assert 'TitleSearchPersonHint(query: trimmed)' in people and 'hint.accept(found)' in people
    assert 'hint.current(for: query)' in people and 'Did you mean ' in people
pane = (app / 'SourcesShared/TitleSearchRefinementView.swift').read_text()
assert 'SearchCatalogActions(query: query)' in pane
assert 'DetailView(type: hit.type, id: hit.route)' in pane and 'iOSDetailView(id: hit.route, type: hit.type, title: hit.name)' in pane
assert 'Task.isCancelled' in pane and 'installedSearchChoice(for:' in pane and 'feedback.mask' in pane
assert 'snapshot.index.allowsDetails(for: hit)' in pane
assert 'current == revision' in pane and 'current == snapshot' in pane
for forbidden in ['core.search(', 'core.suggestSearch(', '.loadLibrary(', '.searchPeople(', 'URLSession', 'loadMeta(', 'UserDefaults']:
    assert forbidden not in pane, forbidden
print('PASS  Apple platform controls, paging, explicit detail routes and local-only integration')
PY

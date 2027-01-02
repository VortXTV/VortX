#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${DETAIL_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/detail-presentation.XXXXXX")
trap 'rm -rf "$out"' EXIT
s=app/SourcesShared
{
    echo 'import Foundation'
    echo 'import CoreFoundation'
    echo 'struct CoreStream: Decodable, Equatable, Sendable { let ytId: String? }'
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p;
        /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
        /^extension ISO8601DateFormatter {/,/^}/p' "$s/CoreModels.swift"
    sed -n '/^struct RatingRequestKey:/,/^}/p; /^struct EpisodeScores:/,/^}/p' "$s/VortXRatings.swift" |
        sed '/^    var ratings: MDBListRatings {/,/^    }/d'
    sed -n '/^struct LocalizedMeta:/,/^}/p' "$s/LocalizedMetadata.swift"
    echo 'enum HomeProjection {'
    sed -n '/^    static func providerID(/,/^    }/p; /^    static func identity(type:/,/^    }/p' "$s/HomeProjection.swift"
    echo '}'
    echo 'enum TMDBClient {'
    sed -n '/^    struct CastMember: Identifiable, Hashable {/,/^    }$/p; /^    struct CreditsResult:/p;
        /^    static func credits(imdbID:/,/^    }$/p; /^    struct Financials:/p;
        /^    static func details(imdbID:/,/^    }$/p; /^    private static func numericCatalogMatch(/,/^    }$/p;
        /^    static func detailSeason(/,/^    }$/p' "$s/TMDBClient.swift"
    echo '}'
} > "$out/Models.swift"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 \
    "$out/Models.swift" "$s"/{ReleaseAgenda,EpisodeChart,EpisodeNavigator,EpisodeDetailPage,DetailPresentation}.swift \
    app/Tests/DetailPresentationTests.swift -o "$out/fixture"
"$out/fixture"
python3 - <<'PY'
from pathlib import Path
src = Path('app/SourcesShared')
for name in ['app/SourcesiOS/iOSDetailView.swift','app/SourcesTV/DetailView.swift']:
    body = Path(name).read_text()
    for text in ('DetailSynopsisButton(', 'DetailOptionsButton(', 'DetailGuestButton(', 'DetailRelatedPages(',
                 'DetailEpisodeInformation(', 'detailOptions.hideCast', 'detailOptions.hideSynopsis',
                 'detailOptions.preferOriginalArtwork', 'blurArt ? nil : v.thumbnail',
                 'blurArt ? [] :', 'rowReveal:', 'episodeHidden ? nil :', 'hidden: episodeHidden', 'ForEach(options.order', 'jump: jumpToChartEpisode'):
        assert text in body, (name, text)
    assert body.count('.environment(\\.detailInteraction,') >= 2, name
    assert 'creditsViewer == feedback.viewer' in body and 'fallbackOverview = result.overview' in body, name
    if 'SourcesTV' in name:
        assert '.onReceive(detailVisits)' in body and 'cancelForReview(videoID: meta?.videoId)' in body
        assert body.count('DetailSynopsisButton(synopsis: heroOverview(m))') == 2
    assert 'overview: detailOptions.hideSynopsis ? nil : (video.overview' not in body
    assert 'overview: detailOptions.hideSynopsis ? nil : (episode.overview' not in body
    assert 'Profit %.1fx' not in body and 'visible.prefix(20)' not in body
    assert 'if let imdb = meta.imdbRating {' not in body
ui = (src / 'DetailPresentationViews.swift').read_text()
assert "request(" not in (src / "LocalizedMetadata.swift").read_text().split("func originalLogo(for", 1)[1].split("}", 2)[1]
assert ui.count('@Environment(\\.detailInteraction)') == 5
assert ui.count('beginInteraction()') == 6
assert 'Text(verbatim:' in ui and 'onExitCommand' in ui and 'keyboardShortcut(.cancelAction)' in ui
assert 'viewer == feedback.viewer' in ui and 'member.id > 0' in ui
assert all(term not in ui for term in ['URLSession', 'openURL', 'AsyncImage', 'loadMeta(', 'loadStreams('])
for name in ['DevicePlaybackMemory.swift', 'RecommendationFeedback.swift']:
    assert 'vortx.local.detailPresentation.v1.' in (src / name).read_text()
print('PASS mobile, Mac and TV detail controls, masked art, scoped settings and menu wiring')
PY

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${TMPDIR:-$PWD/app/build}"
mkdir -p "$scratch"
dir=$(mktemp -d "$scratch/together.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$dir"
# Use the shipping preview decoder and Discover filters, including malformed link handling.
python3 -IB scripts/apple-discover-fixtures.py "$dir/Models.swift"
cat > "$dir/filmOrders.json" <<'JSON'
[{"name":"Example","films":[{"imdb":"tt9000021","tmdb":992,"title":"First","year":2010,"story":1},{"imdb":"tt9000022","tmdb":993,"title":"Second","year":2011,"story":2}]}]
JSON
swiftc -j 1 -swift-version 6 -warnings-as-errors -parse-as-library "$dir/Models.swift" \
    app/SourcesShared/{AddonDisplayText,PickTogether}.swift app/Tests/PickTogetherTests.swift -o "$dir/test"
"$dir/test"

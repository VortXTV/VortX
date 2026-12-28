#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source_file=app/Sources/Player/VXTrailerNetworkOwner.m
if grep -q 'dataTaskWithRequest:request completionHandler:' "$source_file"; then
    echo "Trailer windows are still buffered in full before validation" >&2
    exit 1
fi
mkdir -p app/build
dir=$(mktemp -d app/build/trailer-window-cap.XXXXXX)
trap 'rm -rf "$dir"' EXIT
cat "$source_file" app/Tests/TrailerWindowCapTests.m > "$dir/check.m"
xcrun clang -fobjc-arc -fblocks -Werror -Iapp/Sources/Player \
    "$dir/check.m" -framework Foundation -framework Network -o "$dir/check"
"$dir/check"

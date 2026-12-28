#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/film-orders.XXXXXX)
trap 'rm -f "$out/order-model" && rmdir "$out"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/FilmWatchOrders.swift app/Tests/FilmWatchOrdersTests.swift -o "$out/order-model"
"$out/order-model"

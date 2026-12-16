#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/segment-health.XXXXXX)
echo "Apple segment health evidence $out"
compile=(nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization
  -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$out/modules")
"${compile[@]}" app/SourcesShared/NativeTransportPolicy.swift app/SourcesShared/UsenetNodeClient.swift app/SourcesShared/OwnerHistoryExactJSON.swift \
    app/Tests/UsenetNodeClientIntegrationTests.swift -o "$out/transport"
"$out/transport"
"${compile[@]}" app/SourcesShared/RemoteConfig.swift app/Tests/RemoteConfigValidationTests.swift -o "$out/flags"
"$out/flags"

# Exercise the private installer with a unique defaults suite and a disposable cache.
python3 - "$out/ConfigLaunch.swift" <<'PYCONFIG'
from pathlib import Path
import sys
source = Path("app/SourcesShared/RemoteConfig.swift").read_text()
cache = 'cacheDirectory()?.appendingPathComponent("config.json")'
assert source.count(cache) == 1 and 'UserDefaults.standard' in source
source = source.replace(cache, 'ConfigFixture.file').replace('UserDefaults.standard', 'ConfigFixture.defaults')
Path(sys.argv[1]).write_text(source + "\n" + Path("app/Tests/RemoteConfigValidationTests.swift").read_text())
PYCONFIG
"${compile[@]}" -D CONFIG_INSTALL_FIXTURE "$out/ConfigLaunch.swift" -o "$out/launch"
"$out/launch" "$out/config.json"

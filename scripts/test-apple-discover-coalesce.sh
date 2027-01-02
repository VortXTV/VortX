#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/discover-coalesce.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$dir"
# Compile the production value type, decoders and callback fragments in a small offline host.
python3 - "$dir/Contract.swift" <<'PY'
import sys
from pathlib import Path

def declaration(source, marker, indent=''):
    assert source.count(marker) == 1, marker
    start = source.index(marker)
    end = '\n' + indent + '}'
    return source[start:source.index(end, start)+len(end)]

def section(source, start, end):
    assert source.count(start) == 1, start
    begin = source.index(start)
    return source[begin:source.index(end, begin)].rstrip()

models = Path('app/SourcesShared/CoreModels.swift').read_text()
bridge = Path('app/SourcesShared/CoreBridge.swift').read_text()
resources = Path('app/SourcesShared/VortxResourceBridge.swift').read_text()
test = Path('app/Tests/DiscoverCoalesceContractTests.swift').read_text()
types = ['struct CoreDiscover:', 'struct CoreDiscoverSelectable:', 'struct CoreSelectablePage:',
         'struct CoreSelectableType:', 'struct CoreSelectableCatalog:', 'struct CoreSelectableExtra:',
         'struct CoreSelectableExtraOption:', 'struct CoreCatalogPage:', 'struct CoreResourceRequest:',
         'struct CoreResourcePath:', 'enum CoreLoadable<', 'struct CoreRequest:', 'struct CoreRequestPath:',
         'enum LiveTypes {', 'struct CoreMeta:', 'struct CoreLink:']
parts = [declaration(models, marker) for marker in types]
parts.append(declaration(resources, 'indirect enum VortxJSON:'))
parts.append('enum CoreMetaItem { ' + declaration(models, 'struct Credit: Equatable, Sendable {', '    ') + ' }')
names = {marker.split()[1].rstrip(':').split('<')[0] for marker in types}
parts.extend(line for line in models.splitlines()
             if line.startswith('extension ') and line.split()[1].rstrip(':') in names and ': Sendable' in line)
model_parts = parts
parts = []
for marker in ['private struct NativeLegacyWork:', 'private struct NativeLegacyDiscoverSample:',
               'private final class DiscoverFingerprint:']:
    parts.append(declaration(bridge, marker, '    '))
parts.append(section(bridge, 'private var discoverPublishedFingerprint:', '\n'))
admit = declaration(bridge, 'private func admitNativeLegacyChange(', '    ')
worker = declaration(bridge, 'private static func prepareNativeLegacySample(', '    ')
publish = declaration(bridge, 'private func publishNativeLegacySample(', '    ')
for slot, code in {
    '// PRODUCTION_MODELS': '\n'.join(model_parts),
    '// PRODUCTION_TYPES': '\n'.join(parts),
    '// CAPTURE': section(admit, 'if fieldSet.contains("ctx"),', 'let capturedCWGeneration'),
    '// PREPARE': section(worker, 'var discover: NativeLegacyDiscoverSample?', 'let library ='),
    '// PUBLISH': section(publish, 'if let next = sample.discover,', 'publishNativeLegacyHistory('),
}.items():
    assert test.count(slot) == 1, slot
    test = test.replace(slot, code)
Path(sys.argv[1]).write_text(test)
PY
swiftc -j 2 -swift-version 6 -warnings-as-errors -parse-as-library "$dir/Contract.swift" -o "$dir/contract"
"$dir/contract"

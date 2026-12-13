#!/usr/bin/env bash
set -euo pipefail
[[ $# == 3 ]] || { echo "Usage: $0 <private-header> <public-header> <exports>" >&2; exit 2; }
private=$1
public=$2
exports=$3
scripts="$(cd "$(dirname "$0")" && pwd)"
names="$(python3 -IB "$scripts/engine_bundle.py" exports "$exports" --section ios-tvos)"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
compiler=(xcrun --sdk macosx clang -target arm64-apple-macos14.0 -isysroot "$sdk" -std=c11 -Werror -fsyntax-only -x c)

# Keep compiler diagnostics from the combined translation unit out of public logs.
if ! "${compiler[@]}" -include "$private" -include "$public" - </dev/null 2>/dev/null; then
    echo "The two engine headers are incompatible." >&2
    exit 1
fi
# A declaration added only by the second include would also compile in the combined unit.
if ! {
    printf 'void probe(void) {\n'
    while IFS= read -r name; do printf '(void)&%s;\n' "$name"; done <<< "$names"
    printf '}\n'
} | "${compiler[@]}" -include "$private" - 2>/dev/null; then
    echo "An expected declaration is unavailable in the input header." >&2
    exit 1
fi
while IFS= read -r name; do
    if ! printf 'void probe(void) { (void)&%s; }\n' "$name" |
        "${compiler[@]}" -include "$public" - 2>/dev/null; then
        echo "Public declaration missing or unusable: $name" >&2
        exit 1
    fi
done <<< "$names"

# Redeclaration checks alone cannot detect additional declarations or copied comments.
python3 -IB "$scripts/generate-public-engine-header.py" --private "$private" --exports "$exports" --check "$public"

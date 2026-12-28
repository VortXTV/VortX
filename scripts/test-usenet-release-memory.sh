#!/usr/bin/env bash
# Usenet release memory (Apple): the fixed failure vocabulary, the release report an engine that advertises it
# returns with each create, the per-device memory with its lifetimes and provider-change clearing, the engine's
# outcome contract as the shared fixture states it (scripts/fixtures/usenet-release-outcomes-v1.json, also read by
# the Android unit tests), and the ranker that sinks known-dead releases last and labels them. No app build,
# network, player, provider account or saved app data: the memory runs on its own defaults suite, removed again
# when the script ends, along with the build directory when this run created it empty.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
release_dir=$(mktemp -d "$PWD/app/build/usenet-release-memory.XXXXXX")
cleanup() {
  rm -rf "$release_dir"
  rmdir app/build 2>/dev/null || true
  defaults delete usenet-release-memory-tests >/dev/null 2>&1 || true
  # Each check may run on its own suite named after this one.
  for plist in "$HOME"/Library/Preferences/usenet-release-memory-tests*.plist; do
    [ -e "$plist" ] || continue
    defaults delete "$(basename "$plist" .plist)" >/dev/null 2>&1 || true
    rm -f "$plist"
  done
}
trap cleanup EXIT
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
swift_flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk"
  -module-cache-path "$release_dir/module-cache")

# Runs a check binary for at most check_limit seconds (perl's alarm survives the exec; perl ships on every macOS
# runner): a hang ends with a named FAIL line and a non-zero exit instead of a stuck runner.
check_limit=300
run_check() {
  local name=$1 status=0
  shift
  perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$check_limit" "$@" || status=$?
  if [ "$status" -eq 142 ]; then printf 'FAIL: %s did not finish within %s s\n' "$name" "$check_limit"; fi
  return "$status"
}

# Exits non-zero unless every line of FILE containing NEEDLE is compiled into the Lite build: no enclosing
# `#if !VORTX_NO_EMBEDDED_SERVER` branch and no `#else` of `#if VORTX_NO_EMBEDDED_SERVER`.
lite_compiles() {
  node - "$1" "$2" <<'JS'
const [file, needle] = process.argv.slice(2);
const stack = [];
let found = 0;
for (const line of require("fs").readFileSync(file, "utf8").split("\n")) {
  const text = line.trim();
  const opened = text.match(/^#if\s+(.*)$/);
  const elseIf = text.match(/^#elseif\s+(.*)$/);
  if (opened) stack.push({ cond: opened[1].trim(), inElse: false });
  else if (elseIf) stack[stack.length - 1] = { cond: elseIf[1].trim(), inElse: false };
  else if (text === "#else") stack[stack.length - 1] = { ...stack[stack.length - 1], inElse: true };
  else if (text === "#endif") stack.pop();
  else if (line.includes(needle)) {
    found += 1;
    const out = stack.some(({ cond, inElse }) =>
      (!inElse && /!\s*VORTX_NO_EMBEDDED_SERVER\b/.test(cond)) || (inElse && /^VORTX_NO_EMBEDDED_SERVER$/.test(cond)));
    if (out) { console.error(`${file}: "${needle}" is compiled out of Lite`); process.exit(1); }
  }
}
if (!found) { console.error(`${file}: "${needle}" not found`); process.exit(1); }
JS
}

printf '%s\n' 'Usenet release memory in Lite (TorBox route: played marks by NZB link, and the forget control)'
lite_compiles app/SourcesTV/TVPlayerView.swift 'UsenetReleaseMemory.shared.recordPlayed(nzbURLs: played.usenetURLs, postHash: nil)'
lite_compiles app/SourcesShared/UsenetProvider.swift 'rememberedReleasesSection'
lite_compiles app/SourcesShared/UsenetProvider.swift 'UsenetReleaseMemory.shared.forgetAll()'
# Lite records no dead verdicts (TorBox never says a release is missing on every provider), so its settings note
# must not promise them.
lite_note=$(sed -n '/^    #if VORTX_NO_EMBEDDED_SERVER$/,/^    #else$/p' app/SourcesShared/UsenetProvider.swift | grep 'rememberedReleasesNote')
grep -q 'rememberedReleasesNote(marksMissing: false)' <<<"$lite_note"
if grep -q 'marksMissing: true\|engineMarksMissing' <<<"$lite_note"; then echo 'The Lite note promises dead verdicts' >&2; exit 1; fi
printf '%s\n' 'PASS: Lite records played marks and offers the forget control'

printf '%s\n' 'Usenet release memory, report and vocabulary'
# The routed resolver's actual memory rule, without the rest of the resolver (engine, Keychain, owner).
{
  printf '%s\n' 'import Foundation' 'enum UsenetLocalResolver {'
  sed -n '/^    static func rememberRelease(/,/^    }/p' app/SourcesShared/UsenetProvider.swift
  printf '%s\n' '}'
} > "$release_dir/resolver.swift"
grep -Fq 'memory.engineAnswersStale(nzbURLs: nzbURLs, generation: asked)' "$release_dir/resolver.swift"
if grep -q 'recordDead' "$release_dir/resolver.swift"; then echo 'The resolver records dead from a report' >&2; exit 1; fi
nice -n 15 xcrun swiftc "${swift_flags[@]}" \
  app/SourcesShared/NativeTransportPolicy.swift app/SourcesShared/UsenetNodeClient.swift app/SourcesShared/OwnerHistoryExactJSON.swift \
  app/SourcesShared/UsenetReleaseMemory.swift app/SourcesShared/UsenetRoutingPolicy.swift \
  "$release_dir/resolver.swift" app/Tests/UsenetReleaseMemoryTests.swift -o "$release_dir/memory"
run_check 'the usenet release memory checks' "$release_dir/memory"

printf '%s\n' 'Usenet release memory, the source list reacting to a change made off the main thread'
# The actual SourceListModel.bind(...) against stand-in sources and the real memory. The memory posts its change
# on the thread that made it; the 0.5.8 build 303 Mac crash was that post reaching a main-actor closure in bind()
# from a background lookup. A trap ends the check binary, so it fails this step with a non-zero exit.
node - "$release_dir/source-list.swift" <<'JS'
const fs = require("fs");
const [out] = process.argv.slice(2);
const source = fs.readFileSync("app/SourcesShared/SourceListModel.swift", "utf8");
const fixture = fs.readFileSync("app/Tests/SourceListUsenetChangeTests.swift", "utf8");
const marker = "    func bind(core: CoreBridge,";
const begin = source.indexOf(marker);
if (begin < 0 || source.indexOf(marker, begin + 1) >= 0) { console.error("SourceListModel.bind: expected exactly one"); process.exit(1); }
const open = source.indexOf("{", source.indexOf(")", begin));
let depth = 0, quoted = false, escaped = false, lineComment = false, end = -1;
for (let i = open; i < source.length && end < 0; i++) {
  const c = source[i], n = source[i + 1];
  if (lineComment) { if (c === "\n") lineComment = false; continue; }
  if (quoted) { if (escaped) escaped = false; else if (c === "\\") escaped = true; else if (c === '"') quoted = false; continue; }
  if (c === "/" && n === "/") { lineComment = true; i++; continue; }
  if (c === '"') { quoted = true; continue; }
  if (c === "{") depth++;
  if (c === "}" && --depth === 0) end = i + 1;
}
if (end < 0) { console.error("SourceListModel.bind: unbalanced"); process.exit(1); }
const bind = source.slice(begin, end);
if (!bind.includes("UsenetReleaseMemory.didChange")) { console.error("SourceListModel.bind no longer observes the memory"); process.exit(1); }
if (!fixture.includes("    // PRODUCTION_BIND\n")) { console.error("fixture marker missing"); process.exit(1); }
const refusals = fs.readFileSync("app/SourcesShared/UsenetIndexerRefusals.swift", "utf8");
const signals = refusals.match(/^    static let didChange = Notification\.Name\("[^"]+"\)$/gm);
if (signals?.length !== 1 || !bind.includes("UsenetIndexerRefusals.didChange")) throw Error("missing refusal observer");
fs.writeFileSync(out, fixture.replace("    // PRODUCTION_BIND\n", bind + "\n") +
  "\n@MainActor enum UsenetIndexerRefusals {\n" + signals[0] + "\n}\n");
JS
nice -n 15 xcrun swiftc "${swift_flags[@]}" \
  app/SourcesShared/UsenetReleaseMemory.swift "$release_dir/source-list.swift" -o "$release_dir/source-list"
run_check 'the source list usenet change checks' "$release_dir/source-list"

printf '%s\n' 'Usenet release memory, the forget in settings'
# "Forget remembered releases" pays the forget owed since an account boundary only through forgetOnEngine, which
# the outcome contract below checks; the plain engine forget would leave the debt owed.
settings_forget=$(sed -n '/^    private static func forgetEngineReleases() {$/,/^    }$/p' app/SourcesShared/UsenetProvider.swift)
if ! grep -Eq '^ *[^ /].*UsenetReleaseOutcomes\.forgetOnEngine\(base: base, memory: memory, generation: generation\)' <<<"$settings_forget"; then
  echo 'FAIL: UsenetProvider.forgetEngineReleases does not call UsenetReleaseOutcomes.forgetOnEngine' >&2; exit 1
fi
printf '%s\n' 'PASS: the forget in settings calls UsenetReleaseOutcomes.forgetOnEngine'

printf '%s\n' 'Usenet outcome contract (the engine samples in scripts/fixtures/usenet-release-outcomes-v1.json)'
nice -n 15 xcrun swiftc "${swift_flags[@]}" \
  app/SourcesShared/NativeTransportPolicy.swift app/SourcesShared/UsenetNodeClient.swift app/SourcesShared/OwnerHistoryExactJSON.swift \
  app/SourcesShared/UsenetReleaseMemory.swift app/SourcesShared/UsenetReleaseOutcomes.swift \
  app/Tests/UsenetOutcomeContractTests.swift -o "$release_dir/contract"
run_check 'the usenet outcome contract checks' "$release_dir/contract"

printf '%s\n' 'Usenet release ranking (actual ranker and value types)'
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$release_dir/Fixtures.swift"
{
  sed -n '/^enum DebridService: /,/^    var id: /p' app/SourcesShared/DebridKeys.swift
  echo '}'
  sed -n '/^struct SourceOrigin: Equatable, Sendable {$/,/^}$/p' app/SourcesShared/CoreModels.swift
  echo '@MainActor enum SourceListModel {'
  sed -n '/^    nonisolated static func allowsInstalledWatch(/,/^    }$/p' app/SourcesShared/SourceListModel.swift
  echo '}'
} >> "$release_dir/Fixtures.swift"
nice -n 15 xcrun swiftc "${swift_flags[@]}" -whole-module-optimization -module-name UsenetReleaseRanking \
  "$release_dir/Fixtures.swift" \
  app/SourcesShared/InstalledDebridAccess.swift \
  app/SourcesShared/RankingMemo.swift app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/SourceTitleMatch.swift app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/SourceSettlementPolicy.swift app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/Tests/UsenetReleaseRankingTests.swift -o "$release_dir/ranking"
run_check 'the usenet release ranking checks' "$release_dir/ranking"

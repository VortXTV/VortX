'use strict';
// Metered source-unit regression only. No app, live preferences, engine, account or media.
if (process.platform !== 'darwin') throw Error('This source unit requires macOS and Xcode');
require('node:os').setPriority(0, 15);
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto');
const {fork, execFileSync} = require('node:child_process');
// The Xcode this job selected: scripts/select-release-xcode.sh exports DEVELOPER_DIR. In CI a missing
// selection stops here instead of compiling with the image default; a local run uses the active Xcode.
const developer = fs.realpathSync(process.env.DEVELOPER_DIR || (() => {
  if (process.env.GITHUB_ACTIONS === 'true') throw Error('DEVELOPER_DIR is unset: select the release Xcode first');
  return execFileSync('/usr/bin/xcode-select', ['-p'], {encoding: 'utf8'}).trim();
})());
const actual = fs.realpathSync(path.resolve(__dirname, '..'));
const fixturePath = actual + '/app/Tests/Fixtures/TVUpNextPrecheckBaseline.swift.txt';
const mode = process.argv[2];
if (!['baseline', 'current'].includes(mode)) throw Error('Expected baseline, or current <retained-baseline-stage>');
const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const entries = [
  [actual + '/app/SourcesTV/TVPlayerView.swift', null],
  [actual + '/app/SourcesShared/CoreModels.swift', null],
  [actual + '/app/SourcesShared/ManualEpisodeNavigationPolicy.swift', null],
  [fixturePath, 'd249cc8a1fe7603a4b536606f7e660b0c92fd7575b756f5e062d0736ed77261d'],
  [actual + '/scripts/native-migration-supervisor.cjs', '8564725ba74e292810a1512ca7723966578e126f2ac4f6aa66312de1ef9657fe'],
  [actual + '/app/Sources/Player/SkipSegments.swift', null],
  [actual + '/app/SourcesShared/ReleaseAgenda.swift', null],
  [actual + '/app/SourcesShared/WholeEpisodeChoices.swift', null],
];
const captured = entries.map(([file, expected]) => {
  const bytes = fs.readFileSync(file);
  const digest = sha(bytes);
  if (!fs.lstatSync(file).isFile() || (expected !== null && digest !== expected)) throw Error('Input drift: ' + file);
  return {file, sha256: digest, bytes};
});
function one(text, needle) {
  const at = text.indexOf(needle);
  if (at < 0 || text.indexOf(needle, at + needle.length) >= 0) throw Error('Missing/ambiguous source anchor');
  return at;
}
function member(text, marker) {
  const start = one(text, marker), open = text.indexOf('{', start);
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    if (text[i] === '{') depth++;
    if (text[i] === '}' && --depth === 0) return text.slice(start, i + 1);
  }
  throw Error('Unclosed fixed source member');
}
const tv = captured[0].bytes.toString(), models = captured[1].bytes.toString(), nav = captured[2].bytes.toString();
let fixture = captured[3].bytes.toString();
const markers = ['navigationEpisodeSource', 'allEpisodes', 'manualEpisodeNavigationInventory',
  'episodeIndex', 'hasNextEpisode', 'upNextRemaining', 'isCreditsUpNext'].map(name => '    private var ' + name + ':');
for (const marker of [markers[0], markers[3], markers[4]]) if (member(tv, marker) !== member(fixture, marker)) throw Error('TV extraction differs: ' + marker);
for (const [source, marker] of [[models, '    var orderedBySeasonEpisode:'], [nav, '    static func currentIndex(']]) {
  if (member(source, marker) !== member(fixture, marker)) throw Error('Dependency extraction differs');
}
fs.mkdirSync(actual + '/app/_build', {recursive: true});
const parent = fs.realpathSync(actual + '/app/_build');
if (parent !== actual + '/app/_build') throw Error('Unexpected build-directory symlink');
// A ticket may only be issued for an active series with a valid, advancing clock.
// These are the precise legacy positives that must now stay hidden.
const inactive = ['pending', 'movie-exact', 'live-exact'];
const invalidClocks = ['at-end', 'past-end', 'd-pos-inf', 't-nan', 't-pos-inf', 't-neg-inf', 'both-inf', 't-zero', 't-negative'];
let baseline;
if (mode === 'current') {
  const baselineStage = fs.realpathSync(process.argv[3]);
  if (!baselineStage.startsWith(parent + '/tv-upnext-precheck-20261019.')) throw Error('Wrong retained baseline');
  baseline = JSON.parse(fs.readFileSync(baselineStage + '/result.json'));
  if (!baseline.accepted || baseline.mode !== 'baseline' || baseline.inputs.length !== captured.length || baseline.inputs.some((x, i) => x.sha256 !== captured[i]?.sha256)) throw Error('Unaccepted baseline');
  // Keep the old fixture immutable. Compile actual accessors and the player-local
  // ordering implementation. Compare value fields, excluding only the test meter.
  const agenda = captured[6].bytes.toString();
  fixture = fixture.replace('struct CoreVideo {', [
    'enum ReleaseAgenda {',
    member(agenda, '    enum Stamp:'),
    member(agenda, '    private static func format('),
    member(agenda, '    static func automaticEpisodeDate('),
    '}',
    member(nav, 'final class AppleEpisodeNavigationOrder<'),
    member(captured[7].bytes.toString(), 'struct WholeEpisodeRoute {'),
    'struct CoreVideo: Equatable {',
    '    var released: String? = nil',
    '    static func == (a: Self, b: Self) -> Bool {',
    '        a.rawID == b.rawID && a.rawSeason == b.rawSeason && a.rawEpisode == b.rawEpisode && a.released == b.released',
    '    }'
  ].join('\n'));
  function changeProbe(name, suffix) {
    const at = one(fixture, '("' + name + '",');
    const tail = fixture.indexOf(suffix, at);
    const end = tail + suffix.length - 1;
    const probe = fixture.slice(at, end + 1);
    if (tail < at || probe.includes('\n') || probe.includes('), (') || !probe.endsWith(suffix)) throw Error('Unexpected baseline probe: ' + name);
    fixture = fixture.replace(probe, probe.slice(0, -suffix.length) + ',false)');
  }
  for (const name of invalidClocks) changeProbe(name, ',true)');
  for (const name of inactive) changeProbe(name, ', true)');
  // Keep the 111 cost rows comparable. Exercise each new reason to withhold
  // automatic advance separately, without counting those probes as navigation.
  fixture = fixture.replace('struct FixtureSkip { let kind: FixtureSkipKind }',
    'struct FixtureSkip { let kind: FixtureSkipKind; var manualOnly = false }');
  fixture = fixture.replace('final class Fixture {', [
    'extension FixtureMeta {',
    '    var type: String { usesSeriesLifecycle ? "series" : "movie" }',
    '    var libraryId: String { "series" }',
    '}',
    'struct EndTicket {',
    '    let series: String, current: String, video: AppleManualEpisodeNavigationCandidate',
    '    let episode: Int, source: Int, epoch: UInt64, load: Int',
    '}',
    'struct FixtureTimeline {',
    '    var protectedUntil = 0.0',
    member(captured[5].bytes.toString(), '    func holdsAdvance(at position:'),
    '}',
    'final class Fixture {',
    // Simulate the SDK and session boundaries, not the eligibility test or the ticket lookup.
    '    var meta: FixtureMeta? { metadata }',
    '    var leftPlayback = false, showPlaybackProblem = false, ownsEpisodeEnd = true',
    '    var allowsWholeEpisodeChoices: Bool { !isCurrentLiveStream }',
    '    func acceptsPlayerCommand() -> Bool { hasStartedPlaying && !loadFailed && !pendingAdvance }',
    '    enum Phase { case active, background }',
    '    var watchPartyScenePhase = Phase.active',
    '    struct Timing { var earTool: Int? }',
    '    var subtitleTiming = Timing()',
    '    struct Player { var activeLoadToken: Int? = 1 }',
    '    struct Coordinator { var player: Player? = Player() }',
    '    var coordinator = Coordinator()',
    '    func callbackBelongsToCommittedMedia(_ load: Int) -> Bool { load == 1 }',
    '    var activeEndCredits: FixtureSkip? { currentSkip?.kind == .credits ? currentSkip : nil }',
    '    var episodeSwitchGeneration = 0, sourceSwitchGeneration = 0',
    '    struct Countdown { let epoch: UInt64 = 0 }',
    '    let autoSkipCountdown = Countdown()',
    '    var skipTimingPending = false, skipTimeline = FixtureTimeline()',
    '    private let episodeOrder = AppleEpisodeNavigationOrder<CoreVideo>()',
    '    var authoritativeSeriesEpisodes: (id: String, type: String, rows: [CoreVideo])?',
    member(tv, '    private func automaticReleaseDate(_ id: String, fallback:'),
    // The historical cost ledger has no active profile or labels. Use the production ordinary route
    // with that snapshot. The annotated path is exercised separately in WholeEpisodeChoicesTests.
    '    private func projectedEpisodeRoute(after index: Int, snapshot: AppleEpisodeNavigationOrder<CoreVideo>.Snapshot, current: FixtureMeta?) -> WholeEpisodeRoute {',
    '        WholeEpisodeRoute(after: index, rows: snapshot.navigation)',
    '    }',
    member(tv, '    private var episodeEndTicket:'),
    member(tv, '    private var episodeSnapshot:')
  ].join('\n'));
  const probes = '            let identities:';
  one(fixture, probes);
  fixture = fixture.replace(probes, [
    '            f.metadata = meta("e1", 1, 1)',
    '            precondition(f.measured() == (20, true, true))',
    '            f.ownsEpisodeEnd = false',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.ownsEpisodeEnd = true',
    '            f.coordinator.player?.activeLoadToken = 2',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.coordinator.player?.activeLoadToken = 1',
    '            f.watchPartyScenePhase = .background',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.watchPartyScenePhase = .active',
    '            precondition(f.measured() == (20, true, true))',
    '            f.skipTimingPending = true',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.skipTimingPending = false',
    '            f.currentSkip?.manualOnly = true',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.currentSkip?.manualOnly = false',
    '            f.skipTimeline.protectedUntil = f.currentTime + 1',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.skipTimeline.protectedUntil = f.currentTime',
    '            precondition(f.measured() == (20, true, true))',
    '            f.skipTimeline.protectedUntil = 0',
    // Exercise the real date parser on the adjacent episode, including a backfill
    // that changes no coordinates. Keep the immutable baseline and cost ledger.
    '            f.launch[n - 2].released = "2999-01-01"',
    '            precondition(f.measured() == (nil, false, false))',
    '            f.launch[n - 2].released = "2000-01-01T00:00:00Z"',
    '            precondition(f.measured() == (20, true, true))',
    '            var refreshed = f.launch[n - 2]',
    '            refreshed.released = "2999-01-01"',
    '            f.authoritativeSeriesEpisodes = ("series", "series", [refreshed])',
    '            precondition(f.measured() == (nil, false, false))',
    // A larger refresh becomes the navigation source. An absent date there
    // cannot erase a known restriction on the same launch episode.
    '            f.loaded = rows + [CoreVideo(rawID: "extra", rawSeason: 3, rawEpisode: 1, meter: meter)]',
    '            f.authoritativeSeriesEpisodes = ("series", "series", f.loaded)',
    '            for date in ["2999-01-01", "TBA"] {',
    '                f.launch[n - 2].released = date',
    '                precondition(f.measured() == (nil, false, false))',
    '            }',
    '            f.loaded[n - 2].released = "2000-01-01"',
    '            f.authoritativeSeriesEpisodes = ("series", "series", f.loaded)',
    '            precondition(f.measured() == (20, true, true))',
    '            f.loaded = []',
    '            f.authoritativeSeriesEpisodes = nil',
    '            f.launch[n - 2].released = nil',
    '            precondition(f.measured() == (20, true, true))',
    probes
  ].join('\n'));
  for (const marker of [markers[1], markers[2], ...markers.slice(5)]) {
    fixture = fixture.replace(member(fixture, marker), member(tv, marker));
  }
}
const stage = fs.mkdtempSync(parent + '/tv-upnext-precheck-20261019.');
for (const folder of ['home', 'tmp', 'cache']) fs.mkdirSync(stage + '/' + folder);
for (let i = 0; i < captured.length; i++) fs.writeFileSync(stage + '/input-' + i, captured[i].bytes, {flag: 'wx', mode: 0o444});
fs.writeFileSync(stage + '/Fixture.swift', fixture, {flag: 'wx', mode: 0o444});
fs.writeFileSync(stage + '/supervisor.cjs', captured[4].bytes, {flag: 'wx', mode: 0o444});
const env = {PATH: '/usr/bin:/bin:/usr/sbin:/sbin', LANG: 'en_US.UTF-8', HOME: stage + '/home',
  CFFIXED_USER_HOME: stage + '/home', TMPDIR: stage + '/tmp'};
const policy = '(version 1)(allow default)(deny network*)(deny file-write*)' +
  '(allow file-write* (subpath ' + JSON.stringify(stage) + ') (literal "/dev/null"))' +
  '(deny file-read* (subpath ' + JSON.stringify(require('node:os').homedir()) + '))' +
  '(allow file-read* (subpath ' + JSON.stringify(stage) + '))' +
  '(deny mach-lookup (global-name "com.apple.cfprefsd.agent") (global-name "com.apple.cfprefsd.daemon"))';
const result = {mode, stage, inputs: captured.map(({file, sha256}) => ({file, sha256})),
  fixtureSHA256: sha(Buffer.from(fixture)), accepted: false, runtime: []};
let active, interrupted = false;
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => {
  interrupted = true; if (active?.connected) active.send({type: 'cancel', exit: 130}, () => {});
});
async function run(name, command, timeout) {
  if (interrupted) throw Error('Interrupted before launch');
  const nonce = crypto.randomBytes(16).toString('hex');
  const specification = {nonce, command: ['/usr/bin/sandbox-exec', '-p', policy, ...command], timeout,
    cwd: stage, log: stage + '/' + name + '.log', result: stage + '/' + name + '-supervisor-result.json'};
  fs.writeFileSync(stage + '/' + name + '-command.json', JSON.stringify({specification, env}, null, 2) + '\n', {flag: 'wx'});
  const log = fs.openSync(stage + '/' + name + '-anchor.log', 'wx');
  let ready = false, anchorExit;
  try { active = fork(stage + '/supervisor.cjs', [], {cwd: stage, env, detached: true,
    execArgv: ['--max-old-space-size=128', '--single-threaded'], stdio: ['ignore', log, log, 'ipc']}); }
  finally { fs.closeSync(log); }
  await new Promise((resolve, reject) => {
    active.once('error', reject);
    active.on('message', message => { if (message?.type === 'ready' && !ready) {
      ready = true;
      if (interrupted) active.send({type: 'cancel', exit: 130}, () => {});
      else active.send({type: 'start', specification}, error => { if (error && active?.connected) active.disconnect(); });
    }});
    active.once('close', (code, signal) => { anchorExit = {code, signal}; active = undefined; resolve(); });
  });
  const outcome = JSON.parse(fs.readFileSync(specification.result));
  if (outcome.nonce !== nonce || outcome.exit !== 0 || outcome.reason !== 'command-exit' || !ready || interrupted || anchorExit.signal !== 'SIGKILL') throw Error('Command failed: ' + name);
  const output = fs.readFileSync(specification.log, 'utf8');
  if (Buffer.byteLength(output) > 65536 || fs.statSync(stage + '/' + name + '-anchor.log').size) throw Error('Unexpected command output');
  return {...outcome, anchorExit, output};
}
function unchanged() { return captured.every((x, i) => sha(fs.readFileSync(x.file)) === x.sha256 &&
  sha(fs.readFileSync(stage + '/input-' + i)) === x.sha256) &&
  sha(fs.readFileSync(stage + '/supervisor.cjs')) === captured[4].sha256 &&
  sha(fs.readFileSync(stage + '/Fixture.swift')) === result.fixtureSHA256; }
function ledgers(output) {
  const lines = output.trimEnd().split('\n');
  if (lines.pop() !== 'TV Up Next precheck: 111 cases passed' || lines.length !== 111) throw Error('Incomplete fixture');
  const seen = new Set();
  return lines.map(line => {
    const m = /^(PASS \d+\/[^ ]+ r=.* c=(?:true|false) hidden=(?:true|false)) sources=(\d+) fields=(\d+) meta=(\d+)$/.exec(line);
    if (!m) throw Error('Bad case ledger');
    const name = m[1].split(' r=')[0];
    if (seen.has(name)) throw Error('Duplicate case');
    seen.add(name);
    return {value: m[1], cost: m.slice(2).map(Number)};
  });
}
(async () => {
  try {
    const compiler = developer + '/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc';
    // Swift resolves its working directory through parent paths. Keep those private
    // inside the sandbox and pass absolute paths for every input and output.
    result.compile = await run('compile', [compiler, '-working-directory', '/', '-target', 'arm64-apple-macosx14.0', '-sdk',
      developer + '/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk',
      '-swift-version', '6', '-strict-concurrency=complete', '-warnings-as-errors', '-O', '-whole-module-optimization',
      '-j', '1', '-num-threads', '1', '-parse-as-library', '-module-cache-path', stage + '/cache',
      stage + '/Fixture.swift', '-o', stage + '/fixture'], 180000);
    if (result.compile.output !== '' || !unchanged()) throw Error('Compiler/input gate');
    result.binarySHA256 = sha(fs.readFileSync(stage + '/fixture'));
    for (let i = 0; i < 2; i++) result.runtime.push(await run('runtime-' + i, [stage + '/fixture'], 30000));
    if (result.runtime[0].output !== result.runtime[1].output) throw Error('Non-repeatable ledger');
    result.ledgers = ledgers(result.runtime[0].output);
    if (mode === 'current') for (let i = 0; i < 111; i++) {
      const current = result.ledgers[i], prior = baseline.ledgers[i];
      const key = prior.value.split(' r=')[0];
      const name = key.split('/')[1];
      let expected = prior.value;
      if (invalidClocks.includes(name) || inactive.includes(name)) {
        const remaining = inactive.includes(name) ? 'Optional(20)' : 'nil';
        if (prior.value !== key + ' r=' + remaining + ' c=true hidden=true') throw Error('Unexpected legacy state: ' + key);
        expected = key + ' r=nil c=false hidden=false';
      }
      if (current.value !== expected || current.cost.some((n, j) => n > prior.cost[j])) throw Error('Result/cost regression: ' + key);
      if (/\/(far|suppressed|short60) /.test(current.value) &&
          (current.cost.some(n => n !== 0) || !prior.cost.some(n => n > 0))) throw Error('Required work reduction absent');
      if (/\/final20 /.test(current.value) &&
          (current.cost[0] * 2 !== prior.cost[0] || current.cost[2] !== prior.cost[2] ||
           current.cost[1] !== 0 || prior.cost[1] <= 0)) throw Error('Eligible lookup must read one snapshot and current metadata without another sort');
    }
    result.accepted = unchanged() && !interrupted;
  } catch (error) { result.failure = String(error); }
  fs.writeFileSync(stage + '/result.json', JSON.stringify(result, null, 2) + '\n', {flag: 'wx'});
  console.log(JSON.stringify({stage, mode, accepted: result.accepted, failure: result.failure || null}));
  process.exitCode = result.accepted ? 0 : 1;
})();

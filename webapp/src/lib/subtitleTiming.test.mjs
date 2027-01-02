import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

// Subtitle timing wave, task W2 (design sections 5.3, 5.4, 5.10 and S3): the web timing math and the timing
// state machine. Every vector comes from the shared fixture, so the web app, Apple and Android replay the same
// cases. The web player cannot check timing against the video (no reference) and has no community pool, so
// the web context test pins what the machine does there; the full table is still replayed so the three apps
// stay comparable.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const vectors = JSON.parse(
  readFileSync(new URL("../../../scripts/tests/fixtures/subtitle-timing-vectors.json", import.meta.url), "utf8"),
);
const timing = await import("./subtitleTiming.ts");
const { TIMING_COPY, FRAME_RATIOS, HAND_MAX_ABS_S } = await import("./subtitleTimingContract.ts");

const deepFrozen = (value) => {
  if (value && typeof value === "object" && !Object.isFrozen(value)) {
    Object.freeze(value);
    for (const inner of Object.values(value)) deepFrozen(inner);
  }
  return value;
};
const clone = (value) => JSON.parse(JSON.stringify(value));

// ---- Math vectors ---------------------------------------------------------------------------------------

test("delay text: tenths round half up with a mathematical floor, zero is +0.0", () => {
  assert.ok(vectors.formatDelay.length >= 17);
  for (const vector of vectors.formatDelay) {
    assert.equal(timing.toTenths(vector.ms), vector.tenths, `${vector.id} tenths`);
    assert.equal(timing.formatTenths(vector.tenths), vector.text, `${vector.id} text`);
  }
  assert.equal(timing.formatTenths(-0), "+0.0");
});

test("line anchor vectors: pause position minus the reaction allowance, refused past the hand bound", () => {
  assert.ok(vectors.lineAnchorHand.length >= 10);
  for (const vector of vectors.lineAnchorHand) {
    assert.deepEqual(
      timing.lineAnchorHand(vector.pausedAtMs, vector.cueShownStartMs, vector.currentHandSeconds),
      vector.expected,
      vector.id,
    );
  }
});

test("ear vectors: heard minus seen, refused when the presses are too far apart or past the hand bound", () => {
  assert.ok(vectors.earHand.length >= 8);
  for (const vector of vectors.earHand) {
    assert.deepEqual(timing.earHand(vector.heardAtMs, vector.seenAtMs, vector.currentHandSeconds), vector.expected, vector.id);
  }
});

test("line tool anchor cases: only a pause anchors, a seek drops it, and only the tool's own pause resumes", () => {
  assert.ok(vectors.lineTool.length >= 6);
  for (const vector of vectors.lineTool) {
    let tool = null;
    let pick;
    for (const event of vector.events) {
      if (event.type === "open") tool = timing.openLineTool(event.playback, event.positionMs);
      else if (event.type === "pick") pick = timing.linePick(deepFrozen(tool), event.cueShownStartMs, vector.initialHandSeconds);
      else tool = timing.lineToolStep(deepFrozen(tool), deepFrozen(event));
    }
    assert.deepEqual(pick === null ? { noChange: true } : pick, vector.expected, vector.id);
  }
});

test("a line tool opened while playing computes nothing from the open moment", () => {
  const opened = timing.openLineTool("playing", 605_000);
  assert.equal(opened.anchorMs, null);
  assert.equal(timing.linePick(opened, 601_000, 0), null);
  const pausedByViewer = timing.lineToolStep(opened, { type: "pause", positionMs: 610_000, by: "viewer" });
  assert.deepEqual(timing.linePick(pausedByViewer, 609_000, 0), { handSeconds: 0.8, resumes: false });
  const playing = timing.lineToolStep(pausedByViewer, { type: "play" });
  assert.equal(timing.linePick(playing, 609_000, 0), null, "playing again drops the anchor");
});

test("ear tool vectors: touch and remote forms, cancelled by a seek or a pause between presses", () => {
  assert.ok(vectors.earTool.length >= 9);
  for (const vector of vectors.earTool) {
    let tool = timing.openEarTool(vector.form);
    const results = [];
    for (const event of vector.events) {
      const next = timing.earToolStep(deepFrozen(tool), deepFrozen(event), vector.initialHandSeconds);
      tool = next.state;
      if (next.result) results.push(next.result);
    }
    assert.deepEqual(results, [vector.expected], vector.id);
  }
});

test("ear tool: a repeated press replaces the earlier one, and nothing is measured before both presses", () => {
  let tool = timing.openEarTool("touch");
  for (const atMs of [10_000, 12_000]) {
    const next = timing.earToolStep(tool, { type: "press", control: "hear", atMs }, 0);
    assert.equal(next.result, null);
    tool = next.state;
  }
  assert.deepEqual(timing.earToolStep(tool, { type: "press", control: "see", atMs: 12_500 }, 0).result, { handSeconds: -0.5 });
  const remote = timing.openEarTool("remote");
  assert.equal(timing.earToolStep(remote, { type: "answer", first: "sound" }, 0).result, null, "an answer needs two presses");
  assert.equal(timing.earToolStep(remote, { type: "pause", positionMs: 1 }, 0).result, null, "a pause with no press cancels nothing");
  const marked = [70_000, 90_001].reduce(
    (state, atMs) => timing.earToolStep(state, { type: "press", control: "mark", atMs }, 0).state,
    remote,
  );
  assert.equal(timing.earToolStep(remote, { type: "press", control: "mark", atMs: 70_000 }, 0).result, null);
  assert.deepEqual(
    timing.earToolStep(timing.earToolStep(remote, { type: "press", control: "mark", atMs: 70_000 }, 0).state,
      { type: "press", control: "mark", atMs: 90_001 }, 0).result,
    { refused: "N_TAPS_APART" },
    "the second press already shows a gap over the limit; no question is asked",
  );
  assert.equal(marked.marksMs.length, 0, "a refused pair starts over");
});

test("ratio vectors: the nearest table ratio within the snap limit, no ratio winning a tie", () => {
  assert.ok(vectors.ratio.length >= 19);
  for (const vector of vectors.ratio) {
    const ratio = timing.ratioFromAnchors(deepFrozen(vector.first), deepFrozen(vector.second));
    assert.equal(ratio?.id ?? null, vector.expected, vector.id);
    if (ratio) assert.ok(FRAME_RATIOS.includes(ratio), `${vector.id} returns the contract table entry`);
  }
});

test("line window vectors: shown starts within the window, nearest to the pause less the reaction allowance", () => {
  assert.ok(vectors.lineWindow.length >= 6);
  for (const vector of vectors.lineWindow) {
    assert.deepEqual(timing.lineWindow(deepFrozen(vector.cues), vector.aroundShownMs, vector.handSeconds), vector.expected, vector.id);
  }
});

test("line search vectors: case, accents, apostrophes and punctuation are ignored; the focus stays near the line", () => {
  assert.ok(vectors.lineSearchKey.length >= 9 && vectors.lineSearch.length >= 12);
  for (const vector of vectors.lineSearchKey) assert.equal(timing.lineSearchKey(vector.text), vector.key, vector.id);
  for (const vector of vectors.lineSearch) {
    const found = timing.lineSearch(deepFrozen(vector.lines), vector.query, vector.selected);
    assert.deepEqual({ matches: found.lines, focus: found.focus }, vector.expected, vector.id);
  }
});

// ---- Timing page ----------------------------------------------------------------------------------------

test("timing page vectors: status rows then rows, in order", () => {
  assert.ok(vectors.timingPage.length >= 14);
  for (const vector of vectors.timingPage) {
    const flags = { settingOn: vector.settingOn, delayAvailable: vector.delayAvailable, externalActive: vector.externalActive };
    assert.deepEqual(timing.timingRows({ phase: deepFrozen(vector.state) }, flags), vector.expected, vector.id);
  }
});

test("a missing time reference and an unsupported track give distinct reasons and no measured shift", () => {
  for (const [reason, expected] of [["noReference", "No timing reference found"],
    ["notEligible", "Auto sync unavailable for this track"]]) {
    const context = { settingOn: true, communityGate: false, playerCanCheck: true, delayAvailable: true, postsCommunity: false };
    const start = timing.reduceTiming(timing.initialTiming(context),
      { type: "mount", subtitleKey: "addon:A", kind: "addon", eligible: true, record: null });
    const result = timing.reduceTiming(start.state, { type: "verdict", attempt: 1, verdict: reason });
    assert.equal(timing.statusText(result.state), expected);
    assert.deepEqual(result.effects, []);
  }
});

test("status text comes from the contract copy with {d} and {label} filled", () => {
  const hand = (handSeconds, baseKind, ratioId = null) => ({ phase: { kind: "hand", handSeconds, baseKind, ratioId, baseShiftMs: 0, folded: false } });
  assert.equal(timing.statusText(hand(2, "none")), TIMING_COPY.ST_HAND.replace("{d}", "+2.0"));
  assert.equal(timing.statusText(hand(0, "none")), TIMING_COPY.ST_HAND_ORIGINAL);
  assert.equal(timing.statusText(hand(-120, "ratio", "r23976_25")), "Your timing: -120.0 s, 23.976 to 25 fps");
  assert.equal(timing.statusText(hand(0.3, "automatic")), "Your timing: +0.3 s plus automatic");
  assert.equal(timing.statusText({ phase: { kind: "corrected", source: "reference", shiftMs: -299, foldable: true } }), TIMING_COPY.ST_IN_TIME);
  assert.equal(timing.statusText({ phase: { kind: "original", reason: "playerCannot" } }), TIMING_COPY.ST_ORIGINAL_PLAYER);
  assert.equal(timing.copyText("N_RATIO", { label: FRAME_RATIOS[0].label }), "Frame rate fix applied: 25 to 23.976 fps");
  assert.equal(timing.copyText("N_TOO_FAR"), TIMING_COPY.N_TOO_FAR);
});

// ---- Transition vectors ---------------------------------------------------------------------------------

function replay(vector, check) {
  let state = timing.initialTiming(deepFrozen(clone(vector.context)));
  vector.steps.forEach((step, index) => {
    const out = timing.reduceTiming(deepFrozen(state), deepFrozen(clone(step.event)));
    check?.(step, out, `${vector.id} step ${index + 1} (${step.event.type})`, state);
    state = out.state;
  });
  return state;
}

test("every transition vector replays: ordered effects, state, status id and status text", () => {
  assert.ok(vectors.transitions.length >= 73);
  for (const vector of vectors.transitions) {
    replay(vector, (step, out, where) => {
      assert.deepEqual(out.effects, step.effects, `${where} effects`);
      assert.deepEqual(out.state.phase, step.state, `${where} state`);
      assert.equal(timing.statusId(out.state), step.status, `${where} status`);
      assert.equal(timing.statusText(out.state), step.statusText, `${where} status text`);
    });
  }
});

test("the replay covers every required case, including those without a reference", () => {
  const covered = new Set(vectors.transitions.flatMap((vector) => vector.covers));
  assert.deepEqual(vectors.requiredCoverage.filter((tag) => !covered.has(tag)), []);
  const withoutReference = vectors.transitions.filter((vector) => vector.steps.every((step) => step.event.type !== "verdict"));
  const kinds = new Set(withoutReference.flatMap((vector) => vector.steps.map((step) => step.state.kind === "original" ? `original(${step.state.reason})` : step.state.kind)));
  for (const kind of ["hand", "original(settingOff)", "original(playerCannot)", "original(restoreFailed)", "original(notEligible)"]) {
    assert.ok(kinds.has(kind), kind);
  }
  assert.ok(withoutReference.some((vector) => vector.steps.some((step) => step.event.type === "chooseRatio")), "ratio");
  assert.ok(withoutReference.some((vector) => vector.steps.some((step) => step.event.type === "toolDelta")), "tools");
});

test("protection rules hold over the whole replay (H1, H2, H6)", () => {
  const automatic = new Set(["verdict", "communityShift", "delayResetFailed", "load", "subtitleOff"]);
  for (const vector of vectors.transitions) {
    replay(vector, (step, out, where, before) => {
      const names = out.effects.map((effect) => effect.effect);
      if (automatic.has(step.event.type)) {
        assert.ok(!names.some((name) => name === "save" || name === "postCommunity" || name === "forget"), `${where} H2`);
      }
      // A reset failure answers the viewer's or the mount's own list (its own test below).
      const h1 = automatic.has(step.event.type) && !["mount", "load", "subtitleOff", "delayResetFailed"].includes(step.event.type);
      if (before.phase.kind === "hand" && h1) {
        assert.deepEqual(out.state.phase, before.phase, `${where} H1`);
      }
      const start = names.indexOf("startAttempt");
      if (start >= 0) assert.ok(names.indexOf("resetDelay") >= 0 && names.indexOf("resetDelay") < start, `${where} H6`);
      for (const [index, effect] of out.effects.entries()) {
        if (effect.effect !== "postCommunity") continue;
        const saved = out.effects[index - 1];
        assert.equal(saved?.effect, "save", `${where} a post follows its save`);
        assert.equal(saved.record.baseKind, "none", `${where} only plain hand values are posted`);
        assert.equal(saved.record.folded, false, `${where} a folded value is never posted`);
        assert.ok(!saved.subtitleKey.startsWith("file:"), `${where} an own file is never posted`);
      }
    });
  }
});

test("an unconfirmed delay reset answers only the list that reset the delay (rule 1b)", () => {
  // The list a reset failure answers: opened by a list with resetDelay, kept across a community shift and a
  // verdict that is not accepted, closed by anything else.
  let checked = 0;
  for (const vector of vectors.transitions) {
    let open = null;
    replay(vector, (step, out, where, before) => {
      const event = step.event;
      if (event.type === "delayResetFailed") {
        checked += 1;
        if (open === null) {
          assert.deepEqual(out.effects, [], `${where} a stale failure changes nothing`);
          assert.deepEqual(out.state.phase, before.phase, `${where} a stale failure changes nothing`);
        } else {
          const names = out.effects.map((effect) => effect.effect);
          for (const name of ["startAttempt", "save", "forget", "resetDelay"]) assert.ok(!names.includes(name), `${where} no ${name}`);
          assert.equal(out.state.liveAttempt, null, `${where} no attempt is left running`);
          for (const effect of out.effects.filter((item) => ["mountRaw", "reselect", "mountPrepared"].includes(item.effect))) {
            assert.ok(open.rest.some((item) => JSON.stringify(item) === JSON.stringify(effect)), `${where} mounts only what its list was about to mount`);
          }
          if (open.event.type === "useOriginal") {
            assert.deepEqual(out.effects, [], `${where} Use original timing is undone`);
            assert.deepEqual(out.state.phase, open.before.phase, `${where} Use original timing is undone`);
          } else if (before.phase.kind === "original" && before.phase.reason === "restoreFailed") {
            assert.deepEqual(out.state.phase, before.phase, `${where} a failed restore keeps its rows`);
            assert.ok(!names.includes("applyDelay"), `${where} a failed restore writes no delay`);
          } else {
            const phase = out.state.phase;
            assert.ok((phase.kind === "original" && phase.reason === "playerCannot") || (phase.kind === "corrected" && phase.source === "community"),
              `${where} ends in original(playerCannot)`);
          }
        }
      }
      const accepted = event.type === "verdict" && before.phase.kind === "checking" && event.attempt === before.liveAttempt;
      const keepsOpen = event.type === "communityShift" || (event.type === "verdict" && !accepted);
      if (!keepsOpen) open = null;
      const reset = out.effects.findIndex((effect) => effect.effect === "resetDelay");
      if (reset >= 0) open = { event, before, rest: out.effects.slice(reset + 1) };
    });
  }
  assert.ok(checked >= 8, "the vectors fail resets in every case rule 1b names");
});

// ---- The web player's context ---------------------------------------------------------------------------

const webContext = Object.freeze({ settingOn: true, communityGate: false, playerCanCheck: false, delayAvailable: true, postsCommunity: false });

test("on the web player a mount never starts an attempt, a community shift changes nothing, and nothing is posted", () => {
  let state = timing.initialTiming(webContext);
  let out = timing.reduceTiming(state, { type: "mount", subtitleKey: "addon:A", kind: "addon", eligible: true, record: null });
  assert.deepEqual(out.effects, [{ effect: "cancelAttempt" }, { effect: "resetDelay" }, { effect: "mountRaw", subtitleKey: "addon:A" }]);
  assert.equal(timing.statusText(out.state), TIMING_COPY.ST_ORIGINAL_PLAYER);
  state = out.state;
  out = timing.reduceTiming(state, { type: "communityShift", ms: 1200 });
  assert.deepEqual(out.effects, []);
  assert.deepEqual(out.state.phase, state.phase);
  out = timing.reduceTiming(out.state, { type: "step", deltaSeconds: 0.5 });
  assert.deepEqual(out.effects, [
    { effect: "applyDelay", seconds: 0.5 },
    { effect: "save", subtitleKey: "addon:A", record: { handSeconds: 0.5, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false } },
  ]);
  out = timing.reduceTiming(out.state, { type: "backToAutomatic" });
  assert.deepEqual(out.effects, [
    { effect: "forget", subtitleKey: "addon:A" },
    { effect: "resetDelay" },
    { effect: "reselect", subtitleKey: "addon:A", base: "original" },
    { effect: "showNotice", id: "N_NO_AUTO", text: TIMING_COPY.N_NO_AUTO },
  ]);
  assert.deepEqual(out.state.phase, { kind: "original", reason: "playerCannot" });

  const off = timing.reduceTiming(timing.initialTiming({ ...webContext, settingOn: false }),
    { type: "mount", subtitleKey: "file:f1", kind: "file", eligible: true, record: null });
  assert.equal(timing.statusText(off.state), TIMING_COPY.ST_ORIGINAL_OFF);
});

test("on the web player a ratio choice mounts the retimed file and Off returns to the raw file with the same value", () => {
  let out = timing.reduceTiming(timing.initialTiming(webContext), {
    type: "mount", subtitleKey: "addon:A", kind: "addon", eligible: true,
    record: { handSeconds: -0.4, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false },
  });
  assert.deepEqual(out.effects.map((effect) => effect.effect), ["cancelAttempt", "mountRaw", "applyDelay"]);
  out = timing.reduceTiming(out.state, { type: "chooseRatio", ratioId: "r25_24" });
  assert.deepEqual(out.effects[0], { effect: "mountPrepared", subtitleKey: "addon:A", base: "ratio:r25_24" });
  assert.equal(timing.statusText(out.state), "Your timing: -0.4 s, 25 to 24 fps");
  out = timing.reduceTiming(out.state, { type: "chooseRatio", ratioId: null });
  assert.deepEqual(out.effects, [
    { effect: "reselect", subtitleKey: "addon:A", base: "original" },
    { effect: "applyDelay", seconds: -0.4 },
    { effect: "save", subtitleKey: "addon:A", record: { handSeconds: -0.4, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false } },
  ]);
});

// ---- Untrusted input ------------------------------------------------------------------------------------

test("a saved record that cannot be rebuilt as written is treated as restore failed, never applied", () => {
  const context = { settingOn: true, communityGate: true, playerCanCheck: true, delayAvailable: true, postsCommunity: true };
  const bad = [
    { handSeconds: 0.5, baseKind: "ratio", ratioId: "r99_1", baseShiftMs: 0, folded: false },
    { handSeconds: 0.5, baseKind: "ratio", ratioId: "__proto__", baseShiftMs: 0, folded: false },
    { handSeconds: HAND_MAX_ABS_S + 0.1, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false },
    { handSeconds: Number.NaN, baseKind: "none", ratioId: null, baseShiftMs: 0, folded: false },
    { handSeconds: 0.5, baseKind: "elsewhere", ratioId: null, baseShiftMs: 0, folded: false },
  ];
  for (const record of bad) {
    const out = timing.reduceTiming(timing.initialTiming(context), { type: "mount", subtitleKey: "addon:A", kind: "addon", eligible: true, record });
    assert.deepEqual(out.state.phase, { kind: "original", reason: "restoreFailed" }, JSON.stringify(record));
    assert.ok(!out.effects.some((effect) => effect.effect === "applyDelay" || effect.effect === "startAttempt"));
  }
  const embeddedRatio = timing.reduceTiming(timing.initialTiming(context), {
    type: "mount", subtitleKey: "embedded:eng.t1", kind: "embedded", eligible: false,
    record: { handSeconds: 0.5, baseKind: "ratio", ratioId: "r25_24", baseShiftMs: 0, folded: false },
  });
  assert.deepEqual(embeddedRatio.state.phase, { kind: "original", reason: "restoreFailed" }, "an embedded track cannot be retimed");
});

test("a step that is not a number, a ratio that is not in the table, or a change with nothing mounted changes nothing", () => {
  const mounted = timing.reduceTiming(timing.initialTiming(webContext), { type: "mount", subtitleKey: "addon:A", kind: "addon", eligible: true, record: null }).state;
  for (const event of [
    { type: "step", deltaSeconds: Number.NaN },
    { type: "step", deltaSeconds: Number.POSITIVE_INFINITY },
    { type: "toolDelta", tool: "ear", deltaSeconds: Number.NaN },
    { type: "chooseRatio", ratioId: "r25_25" },
    { type: "chooseRatio", ratioId: null },
    { type: "useOriginal" },
    { type: "backToAutomatic" },
  ]) {
    const out = timing.reduceTiming(mounted, event);
    assert.deepEqual(out.effects, [], JSON.stringify(event));
    // Only the mount's open reset list closes (vectors conventions.stateMachine): any event in between does.
    assert.deepEqual({ ...out.state, openReset: null }, { ...mounted, openReset: null }, JSON.stringify(event));
    assert.equal(out.state.openReset, null, JSON.stringify(event));
    assert.deepEqual(timing.reduceTiming(out.state, { type: "delayResetFailed" }).effects, [], "a later reset failure changes nothing");
  }
  const empty = timing.initialTiming(webContext);
  for (const event of [{ type: "step", deltaSeconds: 0.5 }, { type: "chooseRatio", ratioId: "r25_24" }, { type: "toolDelta", tool: "line", deltaSeconds: 1 }]) {
    assert.deepEqual(timing.reduceTiming(empty, event).effects, [], JSON.stringify(event));
  }
  const embedded = timing.reduceTiming(timing.initialTiming(webContext), { type: "mount", subtitleKey: "embedded:eng.t1", kind: "embedded", eligible: false, record: null }).state;
  assert.deepEqual(timing.reduceTiming(embedded, { type: "chooseRatio", ratioId: "r25_24" }).effects, [], "no frame rate fix on an embedded track");
});

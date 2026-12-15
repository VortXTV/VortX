import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// The web twin of the game controller action table, replayed against the shared fixture
// scripts/fixtures/controller-actions-v1.json (Apple and Android replay the same file), plus the Gamepad API
// poller driven by stand-in pads.

const fixture = JSON.parse(readFileSync(new URL("../../../scripts/fixtures/controller-actions-v1.json", import.meta.url), "utf8"));
const g = await import("./gamepad.ts");

test("the setting, buttons, action titles and contexts are the shared ones", () => {
  assert.equal(g.CONTROLLER_SETTING_KEY, fixture.setting.key);
  assert.equal(g.CONTROLLER_WEB_FIELD, fixture.setting.webField);
  assert.equal(g.CONTROLLER_SETTING_DEFAULT, fixture.setting.default);
  assert.deepEqual(g.CONTROLLER_BUTTONS, fixture.buttons);
  assert.deepEqual(g.ACTION_TITLES, fixture.actions);
  for (const [context, map] of Object.entries(fixture.contexts)) {
    for (const button of fixture.buttons) {
      assert.equal(g.controllerAction(button, context), map[button] ?? null, `${context}: ${button}`);
    }
  }
});

test("each platform keeps the inputs it already handles", () => {
  for (const [platform, owned] of Object.entries(fixture.systemOwned)) {
    if (platform === "about") continue;
    for (const button of fixture.buttons) assert.equal(g.systemOwns(button, platform), owned.includes(button), `${platform} ${button}`);
    assert.equal(g.systemOwnsStick(platform), owned.includes("stick"), `${platform} stick`);
  }
});

test("held triggers seek further the longer they are held", () => {
  const seek = fixture.seekAcceleration;
  assert.deepEqual(g.SEEK_REPEAT, { delayMs: seek.delayMs, intervalMs: seek.intervalMs });
  assert.deepEqual(g.SEEK_TIERS, seek.tiers);
  for (const v of seek.multipliers) assert.equal(g.seekMultiplier(v.heldMs), v.multiplier, JSON.stringify(v));
  for (const v of seek.emissions) assert.deepEqual(g.seekEmissions(v.afterMs, v.throughMs), v.multipliers, JSON.stringify(v));
  for (const v of seek.seconds) assert.equal(g.seekSeconds(v.stepSeconds, v.heldMs), v.seconds, JSON.stringify(v));
  assert.equal(g.seekSeconds(Number.NaN, 0), 0);
  assert.equal(g.seekSeconds(-10, 0), 0);
  assert.deepEqual(g.NAVIGATION_REPEAT, { delayMs: fixture.navigationRepeat.delayMs, intervalMs: fixture.navigationRepeat.intervalMs });
});

test("analogue triggers press and release with a gap between the points", () => {
  const gates = fixture.analogGates;
  assert.equal(g.TRIGGER_PRESS_AT, gates.trigger.pressAt);
  assert.equal(g.TRIGGER_RELEASE_AT, gates.trigger.releaseAt);
  assert.equal(g.STICK_PRESS_AT, gates.stick.pressAt);
  assert.equal(g.STICK_RELEASE_AT, gates.stick.releaseAt);
  for (const v of gates.triggerVectors) {
    const gate = new g.AnalogGate();
    assert.deepEqual(v.values.map((value) => gate.update(value) ?? ""), v.edges, v.name);
  }
  const gate = new g.AnalogGate();
  assert.equal(gate.update(Number.NaN), null);
  assert.equal(gate.pressed, false);
});

test("shoulders move by chapter, then by episode", () => {
  const s = fixture.shoulders;
  assert.equal(g.SHOULDER_RESTART_AFTER_SECONDS, s.restartAfterSeconds);
  assert.equal(g.SHOULDER_LANDING_SLACK_SECONDS, s.landingSlackSeconds);
  for (const v of s.vectors) {
    const result = g.resolveShoulder({
      direction: v.direction, position: v.position, chapters: v.chapters,
      hasPreviousEpisode: v.hasPreviousEpisode, hasNextEpisode: v.hasNextEpisode, live: v.live,
    });
    assert.deepEqual(result, v.result, v.name);
  }
  assert.deepEqual(
    g.resolveShoulder({ direction: "next", position: 10, chapters: [Number.NaN, 0, 60, Infinity, -5], hasPreviousEpisode: false, hasNextEpisode: false, live: false }),
    { kind: "chapter", seconds: 60 },
  );
});

test("the shared input sequences give the same actions", () => {
  for (const c of fixture.sequences.cases) {
    const state = new g.ControllerInputState(c.platform, c.context);
    const events = [];
    for (const step of c.steps) {
      if ("press" in step) events.push(...state.press(step.press, step.at));
      else if ("release" in step) events.push(...state.release(step.release, step.at));
      else if ("analog" in step) events.push(...state.analog(step.analog, step.value, step.at));
      else if ("stick" in step) events.push(...state.stick(step.stick[0], step.stick[1], step.at));
      else if (step.tick) events.push(...state.tick(step.at));
      else assert.fail(`unknown step ${JSON.stringify(step)}`);
    }
    const expected = c.events.map((e) => ({ atMs: e.at, action: e.action, button: e.button, multiplier: e.multiplier, repeat: e.repeat }));
    assert.deepEqual(events, expected, c.name);
  }
});

test("the next repeat is scheduled from the soonest held button", () => {
  const state = new g.ControllerInputState("web", "player");
  assert.equal(state.nextRepeatMs, null);
  state.analog("r2", 1, 0);
  assert.equal(state.nextRepeatMs, 400);
  state.tick(400);
  assert.equal(state.nextRepeatMs, 800);
  state.press("down", 500);
  assert.equal(state.nextRepeatMs, 800);
  state.tick(950);
  assert.equal(state.nextRepeatMs, 1050);
  state.setContext("browse");
  assert.equal(state.nextRepeatMs, null);
  assert.deepEqual(state.tick(5000), []);
  assert.deepEqual(state.analog("r2", 1, 5100), [], "a trigger still held from the last screen does not start seeking");
});

test("glyphs follow the connected pad, from its USB ids first and then its name", () => {
  const { families, directions, webIds } = fixture.glyphs;
  for (const [family, table] of Object.entries(families)) {
    for (const button of fixture.buttons) {
      const entry = table[button] ?? directions[button];
      assert.deepEqual(g.controllerGlyph(button, family), { label: entry.label, spoken: entry.spoken }, `${family} ${button}`);
    }
  }
  for (const v of webIds) assert.equal(g.glyphFamilyForGamepadId(v.id), v.family, v.id);
  assert.equal(g.controllerSettingDescription(null), "Move around VortX with a gamepad. The D-pad or left stick moves, A chooses and B goes back. In the web player, Start plays or pauses, X opens subtitles and Select opens settings and audio. Where available, Y returns to sources, L2/R2 seek and L1/R1 change chapters. R1 can also start the next episode after the last chapter or when there are no chapters.");
  assert.equal(g.controllerSettingDescription("dualsense"), "Move around VortX with a gamepad. The D-pad or left stick moves, Cross chooses and Circle goes back. In the web player, Options plays or pauses, Square opens subtitles and Create opens settings and audio. Where available, Triangle returns to sources, L2/R2 seek and L1/R1 change chapters. R1 can also start the next episode after the last chapter or when there are no chapters.");
});

test("the standard gamepad layout is the shared binding", () => {
  const indexes = Object.fromEntries(Object.entries(g.STANDARD_BUTTONS).map(([i, b]) => [String(i), b]));
  assert.deepEqual(indexes, fixture.bindings.web.buttons);
});

// ---- The poller, with stand-in pads ----

function pad(overrides = {}) {
  return {
    index: 0,
    id: "Xbox Wireless Controller (STANDARD GAMEPAD Vendor: 045e Product: 0b13)",
    mapping: "standard",
    connected: true,
    buttons: Array.from({ length: 17 }, () => ({ pressed: false, value: 0 })),
    axes: [0, 0, 0, 0],
    ...overrides,
  };
}
const press = (p, index, value = 1) => { p.buttons[index] = { pressed: value > 0.1, value }; };
const lift = (p, index) => { p.buttons[index] = { pressed: false, value: 0 }; };

function harness({ pads = [pad()], context = "browse", enabled = true } = {}) {
  const h = { pads, context, enabled, time: 0, actions: [] };
  h.poller = g.createGamepadPoller({
    getGamepads: () => h.pads,
    now: () => h.time,
    context: () => h.context,
    isEnabled: () => h.enabled,
    onAction: (event) => h.actions.push(`${event.action}${event.repeat ? "*" : ""}${event.multiplier > 1 ? `x${event.multiplier}` : ""}`),
  });
  h.at = (ms) => { h.time = ms; return h.poller.poll(); };
  return h;
}

test("a press acts once on its way down, and a held D-pad repeats", () => {
  const h = harness();
  const p = h.pads[0];
  assert.equal(h.at(0), true, "keeps polling while a pad is connected");
  press(p, 0);
  h.at(16);
  h.at(32);
  lift(p, 0);
  h.at(48);
  press(p, 15);
  h.at(100);
  h.at(499);
  h.at(500);
  h.at(650);
  lift(p, 15);
  h.at(800);
  assert.deepEqual(h.actions, ["select", "moveRight", "moveRight*", "moveRight*"]);
  assert.equal(h.poller.family, "xbox");
});

test("triggers are read as analogue values and only seek in the player", () => {
  const h = harness({ context: "player" });
  const p = h.pads[0];
  h.at(0);
  press(p, 7, 0.45);
  h.at(10);
  press(p, 7, 0.8);
  h.at(20);
  h.at(420);
  press(p, 7, 0.4);
  h.at(500);
  press(p, 7, 0.2);
  h.at(600);
  h.at(2000);
  assert.deepEqual(h.actions, ["seekForward", "seekForward*"]);
  h.actions.length = 0;
  h.context = "browse";
  press(p, 7, 1);
  h.at(3000);
  press(p, 3);
  h.at(3100);
  assert.deepEqual(h.actions, [], "outside the player the triggers and Y do nothing");
});

test("a trigger, stick or button already held on entry must be released, including after a same-context reset", () => {
  const h = harness({ context: "player" });
  const p = h.pads[0];
  press(p, 7); press(p, 9); p.axes[0] = 0.9;
  h.at(0); h.at(1000);
  h.poller.reset();
  h.at(1100); h.at(2500);
  assert.deepEqual(h.actions, []);
  lift(p, 7); lift(p, 9); p.axes[0] = 0;
  h.at(2600);
  press(p, 7); press(p, 9); p.axes[0] = 0.9;
  h.at(2700);
  assert.deepEqual(h.actions, ["seekForward", "playPause", "moveRight"]);
});

test("the left stick moves like the D-pad, with a gap before it lets go", () => {
  const h = harness();
  const p = h.pads[0];
  h.at(0);
  p.axes = [0, -0.9, 0, 0];
  h.at(10);
  p.axes = [0, -0.5, 0, 0];
  h.at(20);
  p.axes = [0, -0.2, 0, 0];
  h.at(30);
  p.axes = [0.7, 0, 0, 0];
  h.at(40);
  assert.deepEqual(h.actions, ["moveUp", "moveRight"]);
});

test("the switch, the layout and a button already down are all respected", () => {
  const off = harness({ enabled: false });
  press(off.pads[0], 0);
  assert.equal(off.at(0), true);
  assert.deepEqual(off.actions, [], "nothing acts while the setting is off");
  off.enabled = true;
  off.at(10);
  assert.deepEqual(off.actions, [], "a button held as the switch turns on must be let go first");
  lift(off.pads[0], 0);
  off.at(20);
  press(off.pads[0], 0);
  off.at(30);
  assert.deepEqual(off.actions, ["select"]);

  const odd = harness({ pads: [pad({ mapping: "" })] });
  press(odd.pads[0], 0);
  assert.equal(odd.at(0), false, "a pad without the standard layout is not read");
  assert.deepEqual(odd.actions, []);

  const none = harness({ pads: [null, pad({ connected: false })] });
  assert.equal(none.at(0), false);
});

test("leaving a screen lets go of the held button", () => {
  const h = harness();
  const p = h.pads[0];
  press(p, 13);
  h.at(0);
  h.at(5);
  press(p, 13);
  h.at(10);
  h.context = "player";
  h.at(450);
  h.at(900);
  assert.deepEqual(h.actions, [], "the button already down at the first read does nothing until let go");
  lift(p, 13);
  h.at(950);
  press(p, 13);
  h.at(960);
  h.context = "browse";
  h.at(1500);
  assert.deepEqual(h.actions, ["moveDown"], "the new screen does not keep repeating a press from the last one");
});

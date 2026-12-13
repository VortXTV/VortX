import { test } from "node:test";
import assert from "node:assert/strict";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// Settings rebuilds its whole page after every change. These replay that repaint on a fake page and check that the
// viewer keeps their place: the same control is focused again, a control that just became disabled hands focus to
// its neighbour, and nothing is focused that the viewer did not have focused before.

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;

const { markFocus, restoreFocus } = await import("./focusKeep.ts");

/** A Settings-like page: an accent choice, a text size stepper, a switch and a link out. */
function page({ textAtMax = false } = {}) {
  return `
    <section class="settings-section">
      <div class="settings-row"><div class="settings-row-control">
        <button id="accent-vortx" data-action="set-accent" data-accent="vortx">VortX</button>
        <button id="accent-ember" data-action="set-accent" data-accent="ember">Ember</button>
      </div></div>
      <div class="settings-row"><div class="settings-row-control"><div class="stepper">
        <button id="text-smaller" class="stepper-btn" data-action="text-size" data-dir="-1">-</button>
        <span class="stepper-value">100%</span>
        <button id="text-larger" class="stepper-btn" data-action="text-size" data-dir="1"${textAtMax ? " disabled" : ""}>+</button>
      </div></div></div>
      <div class="settings-row"><div class="settings-row-control">
        <button id="controller" class="switch" role="switch" data-action="toggle-controller"></button>
      </div></div>
      <a id="addons" href="#/addons">Add-ons</a>
    </section>`;
}

function setUp() {
  dom.document.body.innerHTML = `<main id="main"></main><nav><a id="tab" href="#/settings">Settings</a></nav>`;
  const root = dom.document.getElementById("main");
  root.innerHTML = page();
  dom.document.activeElement = dom.document.body;
  return root;
}

/** Repaint the way Settings does: new elements for the same controls. */
function repaint(root, options) {
  const before = markFocus(root);
  root.innerHTML = page(options);
  restoreFocus(root, before);
}

const focusCalls = [];
const proto = Object.getPrototypeOf(dom.document.body);
const focus = proto.focus;
proto.focus = function (options) {
  focusCalls.push(options);
  focus.call(this, options);
};

test("after a repaint the same control has focus again, without scrolling the page", () => {
  const root = setUp();
  const chosen = dom.document.getElementById("accent-ember");
  chosen.focus();
  focusCalls.length = 0;
  repaint(root);
  const now = dom.document.activeElement;
  assert.notEqual(now, chosen, "the repaint made a new element");
  assert.equal(now.id, "accent-ember", "the viewer is still on Ember");
  assert.deepEqual(focusCalls, [{ preventScroll: true }]);
});

test("the switch keeps focus after it is pressed", () => {
  const root = setUp();
  dom.document.getElementById("controller").focus();
  repaint(root);
  assert.equal(dom.document.activeElement.id, "controller");
});

test("a stepper that reached its limit hands focus to the other button", () => {
  const root = setUp();
  dom.document.getElementById("text-larger").focus();
  repaint(root, { textAtMax: true });
  assert.equal(dom.document.activeElement.id, "text-smaller");
});

test("nothing is focused that was not focused before", () => {
  const root = setUp();
  repaint(root);
  assert.equal(dom.document.activeElement, dom.document.body, "nothing focused stays nothing focused");
  dom.document.getElementById("tab").focus();
  repaint(root);
  assert.equal(dom.document.activeElement.id, "tab", "focus outside the page is left alone");
  dom.document.getElementById("addons").focus();
  assert.equal(markFocus(root), null, "a control without an action is not one Settings repaints for");
});

test("a control that is gone after the repaint is not replaced by a guess", () => {
  const root = setUp();
  dom.document.getElementById("accent-ember").focus();
  const before = markFocus(root);
  root.innerHTML = `<button id="other" data-action="set-accent" data-accent="vortx">VortX</button>`;
  dom.document.activeElement = dom.document.body;
  restoreFocus(root, before);
  assert.equal(dom.document.activeElement, dom.document.body);
  restoreFocus(root, null);
  assert.equal(dom.document.activeElement, dom.document.body);
});

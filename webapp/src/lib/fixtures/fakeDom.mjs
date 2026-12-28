// A small DOM for Node tests of the web player chrome. Elements are built from the markup the chrome writes,
// simple selectors work, focus moves, and events capture down from the document, reach the target and bubble
// back up, so a listener's phase and stopImmediatePropagation behave as they do in a browser (a document
// capture listener runs before a document bubble listener whatever order they were added in). It is strict
// rather than forgiving: markup with a bare "<" in text, a stray closing tag or an unclosed element throws,
// and so does a selector it does not understand. No layout, no styles, no HTML error recovery.

import { setTimeout as wait } from "node:timers/promises";

// Native file reads and hashing can outlive several event loop turns under load.
// Keep the real deadline independent of the player's simulated timers.
export async function waitForElement(find, selector) {
  const deadline = performance.now() + 5000;
  let element;
  while (!(element = find(selector))) {
    if (performance.now() >= deadline) throw new Error("Timed out waiting for " + selector);
    await wait(10);
  }
  return element;
}

const VOID_TAGS = new Set(["area", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"]);
const NAMED = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " };
const MARKUP = /<!--[\s\S]*?-->|<\/([a-zA-Z][\w-]*)\s*>|<([a-zA-Z][\w-]*)((?:\s+[^\s=/>]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>|([^<]+)|(<)/g;
const ATTRIBUTE = /([^\s=/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;

function decode(text) {
  return text.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (whole, name) => {
    if (name[0] !== "#") return NAMED[name.toLowerCase()] ?? whole;
    const hex = name[1] === "x" || name[1] === "X";
    return String.fromCodePoint(parseInt(name.slice(hex ? 2 : 1), hex ? 16 : 10));
  });
}

const escapeText = (text) => text.replace(/[&<>]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[c]);
const escapeAttribute = (text) => text.replace(/[&"]/g, (c) => ({ "&": "&amp;", '"': "&quot;" })[c]);
const camel = (name) => name.replace(/-([a-z])/g, (_whole, letter) => letter.toUpperCase());

/** An event with the flags the chrome reads. `bubbles` defaults to false, as for `new Event()`. */
export class FakeEvent {
  constructor(type, init = {}) {
    Object.assign(this, {
      bubbles: false, cancelable: true, detail: 0, key: "", code: "",
      altKey: false, ctrlKey: false, metaKey: false, shiftKey: false, repeat: false, isComposing: false,
    }, init);
    this.type = type;
    this.defaultPrevented = false;
    this.target = null;
    this.currentTarget = null;
    this.propagationStopped = false;
    this.immediatePropagationStopped = false;
  }
  preventDefault() { if (this.cancelable) this.defaultPrevented = true; }
  stopPropagation() { this.propagationStopped = true; }
  stopImmediatePropagation() { this.propagationStopped = true; this.immediatePropagationStopped = true; }
}

const KEY_CODES = { " ": "Space", Escape: "Escape", Enter: "Enter", ArrowUp: "ArrowUp", ArrowDown: "ArrowDown", ArrowLeft: "ArrowLeft", ArrowRight: "ArrowRight" };

/** A bubbling keydown for `key`, with the matching `code` ("j" is "KeyJ"). */
export function keydown(key, init = {}) {
  const code = KEY_CODES[key] ?? (/^[a-z]$/i.test(key) ? `Key${key.toUpperCase()}` : key);
  return new FakeEvent("keydown", { bubbles: true, key, code, ...init });
}

function matchesCompound(element, text) {
  let rest = text;
  const tag = /^([a-z][\w-]*|\*)/i.exec(rest);
  if (tag) {
    if (tag[1] !== "*" && element.localName !== tag[1].toLowerCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest) {
    let match;
    if ((match = /^#([\w-]+)/.exec(rest))) {
      if (element.id !== match[1]) return false;
    } else if ((match = /^\.([\w-]+)/.exec(rest))) {
      if (!element.classList.contains(match[1])) return false;
    } else if ((match = /^\[([\w-]+)(?:(\^?=)(?:"([^"]*)"|'([^']*)'|([^\]"']*)))?\]/.exec(rest))) {
      const value = element.getAttribute(match[1]);
      if (value === null) return false;
      if (match[2]) {
        const wanted = match[3] ?? match[4] ?? match[5];
        if (match[2] === "=" ? value !== wanted : !value.startsWith(wanted)) return false;
      }
    } else if ((match = /^:not\(([^()]*)\)/.exec(rest))) {
      if (matchesCompound(element, match[1])) return false;
    } else {
      throw new Error(`fake DOM: unsupported selector "${text}"`);
    }
    rest = rest.slice(match[0].length);
  }
  return true;
}

/**
 * Build one document. `Base` is the class elements extend (pass globalThis.HTMLElement so `instanceof`
 * checks in the code under test hold); `createElement(tag)` may return its own object for a tag, or
 * undefined for an ordinary fake element.
 */
export function createFakeDom({ Base = class {}, createElement } = {}) {
  let document = null;

  class FakeNode extends Base {
    #listeners = [];
    parentNode = null;
    childNodes = [];

    addEventListener(type, listener, options) {
      if (!listener) return;
      const capture = options === true || !!options?.capture;
      if (this.#listeners.some((entry) => entry.type === type && entry.listener === listener && entry.capture === capture)) return;
      this.#listeners.push({ type, listener, capture, once: !!options?.once });
    }

    removeEventListener(type, listener, options) {
      const capture = options === true || !!options?.capture;
      this.#listeners = this.#listeners.filter((entry) => !(entry.type === type && entry.listener === listener && entry.capture === capture));
    }

    #invoke(event, capture) {
      event.currentTarget = this;
      for (const entry of [...this.#listeners]) {
        if (entry.type !== event.type || entry.capture !== capture || !this.#listeners.includes(entry)) continue;
        if (entry.once) this.removeEventListener(entry.type, entry.listener, { capture: entry.capture });
        if (typeof entry.listener === "function") entry.listener.call(this, event);
        else entry.listener.handleEvent(event);
        if (event.immediatePropagationStopped) return;
      }
    }

    /** Capture from the document down, the target (capture listeners first), then bubble back up. */
    dispatchEvent(event) {
      const path = [];
      for (let node = this; node; node = node.parentNode) path.push(node);
      event.target = this;
      for (let index = path.length - 1; index > 0 && !event.propagationStopped; index -= 1) path[index].#invoke(event, true);
      if (!event.propagationStopped) this.#invoke(event, true);
      if (!event.propagationStopped) this.#invoke(event, false);
      for (let index = 1; event.bubbles && index < path.length && !event.propagationStopped; index += 1) path[index].#invoke(event, false);
      event.currentTarget = null;
      return !event.defaultPrevented;
    }
  }

  class FakeText {
    constructor(text) { this.textContent = text; this.parentNode = null; }
    remove() { detach(this); }
  }

  function detach(node) {
    const parent = node.parentNode;
    if (parent) parent.childNodes = parent.childNodes.filter((child) => child !== node);
    node.parentNode = null;
  }

  function serialize(node) {
    if (node instanceof FakeText) return escapeText(node.textContent);
    const attributes = [...node.attributes].map(([name, value]) => ` ${name}="${escapeAttribute(value)}"`).join("");
    if (VOID_TAGS.has(node.localName)) return `<${node.localName}${attributes}>`;
    return `<${node.localName}${attributes}>${node.childNodes.map(serialize).join("")}</${node.localName}>`;
  }

  function parseInto(parent, html) {
    let open = parent;
    for (const match of html.matchAll(MARKUP)) {
      const [, closing, tag, attributes, selfClosing, text, bareLessThan] = match;
      if (closing) {
        let node = open;
        while (node !== parent && node.localName !== closing.toLowerCase()) node = node.parentNode;
        if (node === parent) throw new Error(`fake DOM: stray </${closing}>`);
        open = node.parentNode;
      } else if (tag) {
        const element = new FakeElement(tag);
        for (const attribute of attributes.matchAll(ATTRIBUTE)) {
          element.attributes.set(attribute[1].toLowerCase(), decode(attribute[2] ?? attribute[3] ?? attribute[4] ?? ""));
        }
        open.appendChild(element);
        if (!selfClosing && !VOID_TAGS.has(element.localName)) open = element;
      } else if (text !== undefined) {
        open.appendChild(new FakeText(decode(text)));
      } else if (bareLessThan) {
        throw new Error("fake DOM: a bare < in markup");
      }
    }
    if (open !== parent) throw new Error(`fake DOM: unclosed <${open.localName}>`);
  }

  class FakeElement extends FakeNode {
    constructor(tagName) {
      super();
      this.localName = String(tagName).toLowerCase();
      this.tagName = this.localName.toUpperCase();
      this.attributes = new Map();
      this.style = {};
    }

    get children() { return this.childNodes.filter((node) => node instanceof FakeElement); }
    get id() { return this.getAttribute("id") ?? ""; }
    set id(value) { this.setAttribute("id", value); }
    get className() { return this.getAttribute("class") ?? ""; }
    set className(value) { this.setAttribute("class", value); }
    get hidden() { return this.hasAttribute("hidden"); }
    set hidden(value) { if (value) this.setAttribute("hidden", ""); else this.removeAttribute("hidden"); }
    get disabled() { return this.hasAttribute("disabled"); }
    set disabled(value) { if (value) this.setAttribute("disabled", ""); else this.removeAttribute("disabled"); }
    get isContentEditable() { return false; }
    get dataset() {
      const values = {};
      for (const [name, value] of this.attributes) if (name.startsWith("data-")) values[camel(name.slice(5))] = value;
      return values;
    }
    get classList() {
      const element = this;
      const names = () => element.className.split(/\s+/).filter(Boolean);
      const write = (list) => { element.className = list.join(" "); };
      return {
        contains: (name) => names().includes(name),
        add: (...added) => write([...new Set([...names(), ...added])]),
        remove: (...removed) => write(names().filter((name) => !removed.includes(name))),
        toggle(name, force) {
          const on = force === undefined ? !names().includes(name) : !!force;
          if (on) this.add(name); else this.remove(name);
          return on;
        },
      };
    }

    setAttribute(name, value) { this.attributes.set(String(name).toLowerCase(), String(value)); }
    getAttribute(name) { const key = String(name).toLowerCase(); return this.attributes.has(key) ? this.attributes.get(key) : null; }
    hasAttribute(name) { return this.attributes.has(String(name).toLowerCase()); }
    removeAttribute(name) { this.attributes.delete(String(name).toLowerCase()); }

    appendChild(node) {
      if (node.parentNode) detach(node);
      node.parentNode = this;
      this.childNodes.push(node);
      return node;
    }
    insertBefore(node, reference) {
      if (!reference) return this.appendChild(node);
      if (node.parentNode) detach(node);
      const at = this.childNodes.indexOf(reference);
      if (at < 0) throw new Error("fake DOM: insertBefore reference is not a child");
      node.parentNode = this;
      this.childNodes.splice(at, 0, node);
      return node;
    }
    remove() { detach(this); }

    get textContent() { return this.childNodes.map((node) => node.textContent).join(""); }
    set textContent(value) {
      for (const node of [...this.childNodes]) detach(node);
      const text = String(value ?? "");
      if (text) this.appendChild(new FakeText(text));
    }
    get innerHTML() { return this.childNodes.map(serialize).join(""); }
    set innerHTML(html) {
      for (const node of [...this.childNodes]) detach(node);
      parseInto(this, String(html));
    }

    matches(selector) {
      return String(selector).split(",").some((part) => {
        const compounds = part.trim().split(/\s+/);
        if (!matchesCompound(this, compounds[compounds.length - 1])) return false;
        let node = this.parentNode;
        for (let index = compounds.length - 2; index >= 0; index -= 1) {
          while (node instanceof FakeElement && !matchesCompound(node, compounds[index])) node = node.parentNode;
          if (!(node instanceof FakeElement)) return false;
          node = node.parentNode;
        }
        return true;
      });
    }
    closest(selector) {
      for (let node = this; node instanceof FakeElement; node = node.parentNode) if (node.matches(selector)) return node;
      return null;
    }
    querySelectorAll(selector) {
      const found = [];
      const walk = (node) => {
        for (const child of node.children) {
          if (child.matches(selector)) found.push(child);
          walk(child);
        }
      };
      walk(this);
      return found;
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
    contains(node) {
      for (let current = node; current; current = current.parentNode) if (current === this) return true;
      return false;
    }
    get isConnected() { return document.contains(this); }

    focus() { document.activeElement = this; }
    blur() { if (document.activeElement === this) document.activeElement = document.body; }
    click() { this.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 0 })); }
    getBoundingClientRect() { return { left: 0, top: 0, right: 100, bottom: 20, width: 100, height: 20 }; }
    setPointerCapture() {}
    scrollIntoView() {}
  }

  class FakeDocument extends FakeNode {
    constructor() {
      super();
      this.documentElement = new FakeElement("html");
      this.body = new FakeElement("body");
      this.documentElement.appendChild(this.body);
      this.documentElement.parentNode = this;
      this.activeElement = this.body;
      this.fullscreenElement = null;
      this.pictureInPictureElement = null;
    }
    createElement(tag) { return createElement?.(tag) ?? new FakeElement(tag); }
    getElementById(id) { return this.documentElement.querySelector(`#${id}`); }
    contains(node) {
      for (let current = node; current; current = current.parentNode) if (current === this) return true;
      return false;
    }
  }

  document = new FakeDocument();
  return { document, FakeElement };
}

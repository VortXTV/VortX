import type { Addon, MetaItem } from "./types";

type Visit = {
  addon: Addon;
  id: string;
  type: string;
  hash: string;
  current(): boolean;
  accepts(meta: MetaItem): boolean;
  visible(value: unknown): boolean;
};

let active: Visit | undefined;

/** A browser history entry is a locator only. Neither provider addresses nor
 * private title IDs leave the mounted catalogue, even in a copied link. */
export function openOnDemand(addon: Addon, item: MetaItem, current: () => boolean, accepts: Visit["accepts"], visible: Visit["visible"]) {
  if (!current()) return;
  const nonce = Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, "0")).join("");
  const hash = "#/on-demand/" + nonce;
  const visit: Visit = { addon, id: item.id, type: item.type, hash, accepts, visible,
    current: () => visit === active && location.hash === hash && current() };
  active = visit;
  location.hash = hash;
}

export function onDemandVisit(hash: string) {
  return active && active.hash === hash && active.current() ? active : undefined;
}

export function forgetOnDemandVisit() { active = undefined; }

import { selectedStorageProfile } from "./profiles";
import { canDisplaySavedPosters, captureSessionOwnership, sessionOwner } from "./vault";

// A local Kids profile can still open its own browser saves. This guard authenticates
// the painted viewer only. It never grants permission for metadata or recommendations.
export function capturePosterViewer(): () => boolean {
  const { session, revision, mode } = sessionOwner();
  const profile = selectedStorageProfile();
  if (!profile || mode === "blocked" ||
      (profile.nativeScope && profile.nativeScope !== "account." + session?.account.id.toLowerCase())) return () => false;
  const owns = session ? captureSessionOwnership(session) : () => canDisplaySavedPosters(revision);
  return () => {
    const live = selectedStorageProfile();
    return !!live && live.id === profile.id && live.owner === profile.owner && live.binding === profile.binding &&
      live.kids === profile.kids && live.nativeScope === profile.nativeScope && owns();
  };
}

// A storage notification can arrive after the viewer has already changed. Delegated
// gestures must check the viewer who painted the cards, even before a menu opens.
const owners = new WeakMap<Node, () => boolean>();

export function bindPosterOwner(root: HTMLElement, current: () => boolean): void {
  if (!owners.has(root)) {
    root.addEventListener("click", event => {
      const card = (event.target as Element | null)?.closest?.<HTMLElement>("a.poster, .card-remove");
      if (!card || posterCurrent(card)) return;
      event.preventDefault();
      event.stopPropagation();
    }, true);
  }
  owners.set(root, current);
}

export function posterCurrent(card: HTMLElement): boolean {
  for (let node: Node | null = card; node; node = node.parentNode) {
    const owns = owners.get(node);
    if (owns && !owns()) return false;
  }
  return true;
}

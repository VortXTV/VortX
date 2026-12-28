// Rows always come from the active media element or a bounded native sample.
// Never accept a release label, URL, device name or free-form metadata here.
export type InfoRows = [string, [string, string | undefined, number[]?][]][];

export function measured(n: unknown, max: number, min = 0): n is number {
  return typeof n === "number" && Number.isFinite(n) && n >= min && n <= max;
}

export function dimensions(w: unknown, h: unknown): string | undefined {
  return measured(w, 65535, 1) && measured(h, 65535, 1) && Number.isInteger(w) && Number.isInteger(h)
    ? w + " × " + h : undefined;
}

export function bitrate(bits: unknown): string | undefined {
  if (!measured(bits, 1e11, 1)) return;
  return bits >= 1e6 ? Number((bits / 1e6).toFixed(2)) + " Mb/s" : Math.max(1, Math.round(bits / 1000)) + " kb/s";
}

export function channels(n: unknown): string | undefined {
  if (measured(n, 64, 1) && Number.isInteger(n)) return n + " ch";
}

export function seconds(n: unknown): string | undefined {
  if (measured(n, 604800)) return Number(n.toFixed(1)) + " s";
}

export function frameRate(n: unknown): string | undefined {
  if (measured(n, 1000, 0.01)) return Number(n.toFixed(3)) + " fps";
}

export function infoKey(e: KeyboardEvent) {
  return (e.key === "Info" || e.key === "XF86Info" || e.keyCode === 457) &&
    !e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey;
}

/** One panel per opening. An old sample can only update the now detached panel that asked for it. */
export function openInfo(host: HTMLElement, initial: InfoRows, onClose: (restore: boolean, back: boolean) => void, more?: () => void) {
  const panel = document.createElement("section");
  panel.className = "pl-menu pl-info";
  panel.setAttribute("aria-label", "Playback info");
  panel.innerHTML = '<header><h2>Playback info</h2><button type="button" aria-label="Close playback info">Close</button></header>' +
    '<div class="pl-info-body" aria-live="off"></div>';
  const close = panel.querySelector("button")!;
  const body = panel.querySelector<HTMLElement>(".pl-info-body")!;
  // TV OK opens this panel from the picture. Keep that shortcut and offer a route to the full menu.
  const options = more ? document.createElement("button") : null;
  if (options) {
    options.type = "button";
    options.textContent = "More";
    options.setAttribute("aria-label", "More player controls");
    panel.querySelector("header")!.appendChild(options);
  }
  let open = true;
  const dismiss = (restore = true, back = false) => {
    if (!open) return;
    open = false;
    document.removeEventListener("visibilitychange", visibility);
    panel.remove();
    onClose(restore, back);
  };
  const back = () => dismiss(true, true);
  const visibility = () => { if (document.hidden) dismiss(false); };
  const scroll = (direction: number) => { body.scrollTop += direction * Math.max(64, body.clientHeight * 0.6); };
  const key = (e: KeyboardEvent) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return false;
    if (e.key === "Tab") { dismiss(); return false; }
    if (e.shiftKey) return false;
    if (options && (e.key === "ArrowLeft" || e.key === "ArrowRight")) {
      (e.key === "ArrowRight" ? options : close).focus();
    } else if (options && document.activeElement === options && ["Enter", "Select", " "].includes(e.key)) {
      if (!e.repeat) options.click();
    } else if (["ArrowUp", "ArrowDown", "PageUp", "PageDown"].includes(e.key)) {
      scroll(e.key.endsWith("Up") ? -1 : 1);
    } else if (["Escape", "GoBack", "Backspace"].includes(e.key)) {
      if (!e.repeat) back();
    } else if (infoKey(e) || ["Enter", "Select", " "].includes(e.key)) {
      if (!e.repeat) dismiss();
    } else return false;
    return true;
  };
  const gamepad = (action: string, repeat: boolean) => {
    if (action === "moveUp" || action === "moveDown") scroll(action === "moveUp" ? -1 : 1);
    else if ((action === "select" || action === "info") && !repeat) dismiss();
    else return false;
    return true;
  };
  let layout = "";
  let values: HTMLElement[] = [];
  const update = (groups: InfoRows) => {
    const sections = groups.map(([title, rows]) => ({ title, rows: rows.filter(([, value]) => value) }))
      .filter(section => section.rows.length);
    const shape = JSON.stringify(sections.map(({ title, rows }) => [title, ...rows.map(([name]) => name)]));
    // Most samples only change counters. Leave the heading, focus and scroll position alone.
    const scrollTop = body.scrollTop;
    if (layout !== shape) {
      layout = shape;
      values = [];
      body.textContent = "";
      for (const { title, rows } of sections) {
        body.appendChild(document.createElement("h3")).textContent = title;
        const list = body.appendChild(document.createElement("dl"));
        for (const [name] of rows) {
          list.appendChild(document.createElement("dt")).textContent = name;
          values.push(list.appendChild(document.createElement("dd")));
        }
      }
    }
    let i = 0;
    for (const { rows } of sections) for (const [, value, trend] of rows) {
      const node = values[i++];
      if (node.textContent !== value) node.textContent = value!;
      if (trend?.length) {
        // The text above the bars gives the accessible values. No motion or live announcements.
        const chart = node.querySelector(".pl-history") ?? node.appendChild(document.createElement("span"));
        chart.className = "pl-history";
        chart.setAttribute("aria-hidden", "true");
        const peak = Math.max(1, ...trend);
        while (chart.children.length > trend.length) chart.children[0].remove();
        trend.forEach((n, i) => {
          const bar = chart.children[i] as HTMLElement || chart.appendChild(document.createElement("span"));
          bar.style.height = Math.max(4, Math.round(100 * n / peak)) + "%";
        });
      }
    }
    if (scrollTop) body.scrollTop = scrollTop;
  };
  update(initial);
  host.appendChild(panel);
  close.addEventListener("click", () => dismiss());
  options?.addEventListener("click", () => {
    if (!open) return;
    dismiss(false);
    more?.();
  });
  document.addEventListener("visibilitychange", visibility);
  close.focus({ preventScroll: true });
  return { panel, dismiss, back, key, gamepad, update, options };
}

import { admitsPublicCatalog, type CatalogRef } from "../lib/addon";
import { escapeHtml } from "../lib/dom";
import { familyCatalog, familyLimit, familyMoods, familySource, rankFamily, type FamilyVote } from "../lib/familyPicker";
import { hiddenRecommendations } from "../lib/hiddenRecommendations";
import { catalogKey, openHomeChoices, openHomeViewer, pickKey } from "../lib/homeChoices";
import { recommendationVisible } from "../lib/homeLayout";
import { activeProfile, onProfilesChange } from "../lib/profiles";
import { navigate } from "../lib/router";
import { showDiscoverDialog } from "./discoverPreview";

const genres = ["Action", "Adventure", "Animation", "Comedy", "Crime", "Documentary", "Drama", "Family",
  "Fantasy", "History", "Horror", "Mystery", "Romance", "Sci-Fi", "Thriller", "Western"];
const eras = { any: "Any year", earlier: "Before 2010", recent: "2010 or later" };
const times = [30, 60, 90, 120, 150, 180];
const ratings = new Map([[0, "G / U"], [7, "7+"], [10, "PG / 10"], [12, "12"], [13, "PG-13"], [15, "15"]]);

/** Discover can show ordinary posters for a protected or hidden catalogue. Picking together needs
 * both a positive recommendation grant and the active viewer's current Home visibility. */
export function bindFamilyPicker(ref: CatalogRef, allowed: () => boolean, matches: () => ReadonlySet<string> | undefined) {
  const slot = document.getElementById("family-picker-slot");
  const { addon, def } = ref;
  if (!slot || (def.type !== "movie" && def.type !== "series") || !admitsPublicCatalog(addon) ||
      !familySource(addon.manifest) || !familySource(def)) return;
  const hidden = hiddenRecommendations();
  const viewer = openHomeViewer();
  if (!hidden || !viewer) return;
  const key = catalogKey(ref);
  const catalogue = familyCatalog(def.type);
  let closeSession: (() => void) | undefined;

  function current(): boolean {
    try {
      const profile = activeProfile();
      if (!allowed() || !hidden?.current() || profile.id !== hidden.id ||
          !familySource(addon.manifest) || !familySource(def) || catalogKey(ref) !== key) return false;
      return admitsPublicCatalog(addon) && !!addon.manifest.catalogs?.includes(def) && recommendationVisible(ref, viewer);
    } catch { return false; }
  }

  // Only the active request may append rows. Close a session if a page in flight changes its evidence.
  return (page: readonly unknown[]) => {
    if (!current()) { closeSession?.(); return; }
    if (!catalogue.append(page, true)) return;
    closeSession?.();
    if (!slot.hidden) return;
    const trigger = document.createElement("button");
    trigger.type = "button";
    trigger.className = "chip";
    trigger.textContent = "Pick together";
    trigger.setAttribute("aria-haspopup", "dialog");
    trigger.setAttribute("data-family", "open");
    slot.appendChild(trigger);
    slot.hidden = false;
    trigger.addEventListener("click", () => {
      if (!current() || !trigger.isConnected) return;
      const choices = openHomeChoices();
      const list = hidden.read();
      if (!choices || !list) {
        slot.textContent = "Check this profile to pick together.";
        return;
      }
      const skipped = new Set([...choices.choices.dismissed, ...list.entries.map(entry => entry.key)]);
      const selection = matches();
      if (!selection) return;
      const pool = catalogue.titles(item => skipped.has(pickKey(item))).filter(item => selection.has(item.id));
      const snapshot = list.entries.map(entry => entry.key).join("");
      const valid = () => current() && matches() === selection && choices.ownsChoices() &&
        hidden.read()?.entries.map(entry => entry.key).join("") === snapshot;
      showDiscoverDialog(trigger, valid, `
        <div class="discover-preview-panel family-picker">
          <header><h2 id="discover-preview-title">Pick together</h2>
            <button type="button" class="chip" data-preview="back">Close</button></header>
          <div class="family-turn"></div>
        </div>`, (dialog, active, close) => {
        closeSession = close;
        const stop = onProfilesChange(close);
        const events = ["vortx:recommendations-changed", "vortx:library-changed", "vortx:account-sync-changed"];
        for (const event of events) window.addEventListener(event, close);
        mountTurns(dialog, pool, active, close, def.type);
        return () => {
          closeSession = undefined;
          stop();
          for (const event of events) window.removeEventListener(event, close);
          dialog.textContent = "";
        };
      });
    });
  };
}

function control(action: string, label: string, pressed?: boolean, primary = false): string {
  return `<button type="button" class="${primary ? "btn-primary" : "chip"}" data-family="${action}"${pressed === undefined
    ? "" : ` aria-pressed="${pressed}"`}>${label}</button>`;
}

function mountTurns(dialog: HTMLElement, pool: Parameters<typeof rankFamily>[0], active: () => boolean,
  close: () => void, type: string): void {
  const turn = dialog.querySelector<HTMLElement>(".family-turn")!;
  if (!pool.length) {
    turn.innerHTML = `<h3>No eligible titles in this catalogue</h3>
      <p>Try changing your filters or choosing another catalogue. Hidden titles stay hidden.</p>`;
    return;
  }
  let votes: FamilyVote[] = [];
  let index = 0;
  let results: ReturnType<typeof rankFamily> = [];
  let result = 0;
  const episode = type === "series";
  turn.innerHTML = `
    <h3>How many people are watching?</h3>
    <p>Take turns choosing what you like. We’ll use up to ${familyLimit} loaded titles that match your Discover filters.
      Your choices disappear when you close this window.</p>
    <div class="family-options" role="group" aria-label="People watching">
      ${[2, 3, 4, 5, 6].map(n => control("count-" + n, String(n))).join("")}
    </div>`;

  function paintVote(focus?: string): void {
    const vote = votes[index];
    const mood = familyMoods.find(choice => choice.key === vote.mood) ?? familyMoods[0];
    const next = index + 1 < votes.length ? "Next person" : "Find our pick";
    turn.innerHTML = `
      <h3 tabindex="-1">Person ${index + 1} of ${votes.length}</h3>
      <fieldset><legend>Genres</legend>
        <p>Press once to like, twice to avoid and again to clear.</p>
        <div class="family-options">${genres.map(genre => {
          const state = vote.likes.includes(genre) ? "Like" : vote.avoids.includes(genre) ? "Avoid" : "";
          return control("genre-" + genre, state ? state + " · " + genre : genre, !!state);
        }).join("")}</div>
      </fieldset>
      <fieldset><legend>${episode ? "Episode time limit" : "Time limit"}</legend>
        <div class="family-options">${control("time-any", "No limit", vote.minutes === null)}
          ${times.map(time => control("time-" + time, time + " min", vote.minutes === time)).join("")}</div>
      </fieldset>
      <fieldset><legend>Maximum age rating</legend>
        <div class="family-options">${control("age-any", "No limit", vote.age === null)}
          ${[...ratings].map(([age, label]) => control("age-" + age, label, vote.age === age)).join("")}</div>
      </fieldset>
      <fieldset><legend>Mood</legend>
        <div class="family-options">${familyMoods.map(({ key, label }) =>
          control("mood-" + key, label, mood.key === key)).join("")}</div>
        ${mood.genres.length ? "<p>Break ties in favour of " + mood.genres.join(" or ") + ".</p>" : ""}
      </fieldset>
      <fieldset><legend>Preferred release year</legend>
        <div class="family-options">${Object.entries(eras).map(([era, label]) =>
          control("era-" + era, label, vote.era === era)).join("")}</div>
      </fieldset>
      <div class="discover-preview-actions">${index ? control("previous", "Previous person") : ""}
        ${control("next", next, undefined, true)}</div>`;
    turn.querySelector<HTMLElement>(focus ? `[data-family="${focus}"]` : "h3")?.focus();
  }

  function showResults(): void {
    const pick = results[result];
    if (!pick) {
      const canRelax = votes.some(v => v.likes.length) && rankFamily(pool, votes, true).length > 0;
      turn.innerHTML = `
        <h3 tabindex="-1">No match in this catalogue</h3>
        <p>${canRelax ? "No title matches everyone’s likes. You can allow partial matches and keep all avoids and limits."
          : "Try changing your choices or load another catalogue. Missing or conflicting ratings and lengths can’t satisfy a limit."}</p>
        <div class="discover-preview-actions">${control("edit", "Review choices")}
          ${canRelax ? control("relax", "Allow partial matches") : ""}</div>`;
    } else {
      const { title, matches } = pick;
      const facts = [episode ? "Series" : "Movie", title.year, title.rating ?? "Rating unknown",
        title.minutes ? title.minutes + (episode ? " min per episode" : " min") : "Length unknown"].filter(Boolean);
      turn.innerHTML = `
        <h3 tabindex="-1" data-family-title>${escapeHtml(title.name)}</h3>
        <p>${escapeHtml(facts.join(" · "))}</p>
        <h4>Why it fits</h4>
        <ul>${matches.map((reasons, i) => {
          const vote = votes[i];
          const notes = [...reasons];
          if (vote.age !== null) notes.push("within rating limit");
          if (vote.minutes !== null) notes.push("within time limit");
          if (vote.avoids.length) notes.push("no avoided genres");
          if (!notes.length) notes.push(vote.likes.length || vote.era !== "any" || (vote.mood && vote.mood !== "any") ? "no preference matched" : "open to anything");
          return `<li>Person ${i + 1} · ${escapeHtml(notes.join(", "))}</li>`;
        }).join("")}</ul>
        <p>Pick ${result + 1} of ${results.length}</p>
        <div class="discover-preview-actions">${control("details", "View details", undefined, true)}
          ${results.length > 1 ? control("another", "Another option") : ""}
          ${control("edit", "Review choices")}</div>`;
    }
    turn.querySelector<HTMLElement>("h3")!.focus();
  }

  turn.addEventListener("click", event => {
    const hit = (event.target as HTMLElement).closest<HTMLButtonElement>("[data-family]");
    if (!hit || !turn.contains(hit)) return;
    if (!active()) return close();
    const action = hit.dataset.family!;
    const vote = votes[index];
    if (action === "details") {
      const { type, id } = results[result].title;
      close();
      navigate({ name: "detail", type, id });
      return;
    }
    if (action === "another") {
      result = (result + 1) % results.length;
      return showResults();
    }
    if (action === "relax" || (action === "next" && index === votes.length - 1)) {
      results = rankFamily(pool, votes, action === "relax");
      result = 0;
      return showResults();
    }
    if (action.startsWith("count-")) {
      votes = Array.from({ length: Number(action.slice(6)) }, () => ({
        likes: [], avoids: [], age: null, minutes: null, era: "any", mood: "any",
      }));
    } else if (action === "next") index++;
    else if (action === "previous") index--;
    else if (action === "edit") { index = 0; results = []; }
    else {
      if (action.startsWith("genre-")) {
        const genre = action.slice(6);
        if (vote.likes.includes(genre)) {
          vote.likes = vote.likes.filter(value => value !== genre);
          vote.avoids.push(genre);
        } else if (vote.avoids.includes(genre)) vote.avoids = vote.avoids.filter(value => value !== genre);
        else vote.likes.push(genre);
      } else if (action.startsWith("time-")) vote.minutes = action === "time-any" ? null : Number(action.slice(5));
      else if (action.startsWith("age-")) vote.age = action === "age-any" ? null : Number(action.slice(4));
      else if (action.startsWith("mood-")) vote.mood = familyMoods.find(choice => choice.key === action.slice(5))?.key ?? "any";
      else if (action.startsWith("era-")) vote.era = action.slice(4) as FamilyVote["era"];
      return paintVote(action);
    }
    paintVote();
  });
}

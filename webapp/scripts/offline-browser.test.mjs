// Run with OFFLINE_TEST_DIR pointing at a dedicated scratch directory and CHROME_BIN
// set to a local Chromium executable. No package install or application build.
import { createServer } from "node:http";
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { stripTypeScriptTypes } from "node:module";
import { once } from "node:events";
import assert from "node:assert/strict";
import test from "node:test";

test("a clean browser imports, restarts, resumes, retires and removes real IndexedDB copies", {
  skip: !process.env.OFFLINE_TEST_DIR || !process.env.CHROME_BIN, timeout: 120000,
}, async () => {
  const root = mkdtempSync(join(process.env.OFFLINE_TEST_DIR, "offline-fixture-"));
  const sample = readFileSync(new URL("../src/lib/playback-sample.mp4", import.meta.url)).toString("base64");
  let finish;
  const server = createServer((req, res) => {
    const path = req.url;
    if (path === "/result" && req.method === "POST") {
      let value = ""; req.on("data", chunk => { value += chunk; });
      req.on("end", () => { res.end("ok"); finish(value); });
      return;
    }
    if (path === "/first" || path === "/second") {
      res.setHeader("Content-Type", "text/html");
      res.setHeader("Content-Security-Policy", "script-src 'self'; object-src 'none'");
      res.end('<!DOCTYPE html><main id="main"></main><script type="module" src="/test.mjs"></script>');
      return;
    }
    if (path === "/test.mjs") {
      res.setHeader("Content-Type", "text/javascript");
      res.end(browser.toString() + '\nawait browser(await (await fetch("/sample")).text(), location.pathname.slice(1));');
      return;
    }
    if (path === "/sample") {
      res.setHeader("Content-Type", "text/plain");
      res.end(sample);
      return;
    }
    if (/^\/lib\/[a-zA-Z0-9-]+\.json$/.test(path)) {
      res.setHeader("Content-Type", "application/json");
      res.end(readFileSync(new URL("../src" + path, import.meta.url))); return;
    }
    if (/^\/(lib|views)\/[a-zA-Z0-9-]+$/.test(path)) {
      try {
        let source = readFileSync(new URL("../src" + path + ".ts", import.meta.url), "utf8");
        // The isolated server has no public HTTPS file. Substitute only the
        // origin predicate for our synthetic blob to exercise native event order.
        if (path === "/lib/offlinePlayer") {
          source = source.replace("offlineInventory, publicVideo, readPublicVideo", "offlineInventory, readPublicVideo") +
            "\nconst publicVideo = (url: string) => url === globalThis.fixtureAddress;";
        }
        res.setHeader("Content-Type", "text/javascript");
        res.end(stripTypeScriptTypes(source)); return;
      } catch { /* A missing dependency fails the fixture. */ }
    }
    res.writeHead(404); res.end();
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  try {
    for (const stage of ["first", "second"]) {
      const result = new Promise(resolve => { finish = resolve; });
      const child = spawn(process.env.CHROME_BIN, ["--headless", "--disable-gpu", "--disable-background-networking",
        "--disable-component-update", "--disable-sync", "--disable-default-apps", "--no-first-run", "--no-default-browser-check",
        "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1", "--autoplay-policy=no-user-gesture-required",
        "--user-data-dir=" + root, "http://127.0.0.1:" + server.address().port + "/" + stage], { stdio:"ignore" });
      const exited = once(child, "exit");
      const timer = setTimeout(() => finish("browser timed out"), 40000);
      try {
        const message = await Promise.race([result, exited.then(() => "browser exited early")]);
        assert.equal(message, stage + " passed");
      } finally { clearTimeout(timer); child.kill("SIGTERM"); await exited; }
    }
  } finally {
    server.close();
    rmSync(root, { recursive:true, force:true, maxRetries:5 });
  }
});

async function browser(sample, stage) {
  const report = window.fetch.bind(window);
  const ok = (value, note) => { if (!value) throw Error(note); };
  const wait = async (test, note) => {
    for (let i = 0; i < 500; i++) {
      if (test()) return;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    throw Error(note);
  };
  try {
    let network = 0, opened = 0, closed = 0;
    window.fetch = async () => { network++; throw Error("network"); };
    const create = URL.createObjectURL.bind(URL), revoke = URL.revokeObjectURL.bind(URL);
    URL.createObjectURL = blob => { opened++; return create(blob); };
    URL.revokeObjectURL = url => { closed++; return revoke(url); };
    const { renderOffline } = await import("/views/offline");
    const { offlineViewer } = await import("/lib/offlineViewer");
    const { offlineInventory } = await import("/lib/offlineInventory");
    const profiles = await import("/lib/profiles");
    const vault = await import("/lib/vault");
    vault.startSessionAuthority();
    const data = Uint8Array.from(atob(sample), c => c.charCodeAt(0));
    const owner = profiles.profiles()[0].id;
    if (stage === "first") {
      const { mountOfflineSave } = await import("/lib/offlinePlayer");
      for (const mode of ["playing", "seeked", "revoked", "disposed"]) {
        const video = document.createElement("video"), button = document.createElement("button");
        video.muted = true;
        video.playsInline = true;
        document.body.append(video, button);
        const url = globalThis.fixtureAddress = URL.createObjectURL(new Blob([data], {type:"video/mp4"}));
        let credited = false, shownEarly = false;
        const stop = mountOfflineSave(button, video, { url, title:"Ferry", current:() => credited }, () => {});
        ok(stop && button.hidden, "save appeared before playback");
        // The controls mount before the player's own first picture listener.
        // Chrome can run queued microtasks between these native listeners.
        video.addEventListener("playing", () => {
          video.pause();
          const admit = () => {
            shownEarly = !button.hidden;
            credited = true;
            if (mode === "revoked") window.dispatchEvent(new Event("vortx:profile-changed"));
            if (mode === "disposed") stop();
          };
          if (mode === "playing") return admit();
          video.addEventListener("seeked", admit, {once:true});
          setTimeout(() => { video.currentTime = 1.2; }, 20);
        }, {once:true});
        video.src = url;
        await video.play();
        await wait(() => credited, "native video failed to reach " + mode);
        await new Promise(resolve => setTimeout(resolve, 25));
        ok(!shownEarly && button.hidden === (mode === "revoked" || mode === "disposed"),
          "offline eligibility after " + mode + " hidden=" + button.hidden);
        stop();
        video.removeAttribute("src"); video.load(); video.remove(); button.remove();
        URL.revokeObjectURL(url);
      }
      delete globalThis.fixtureAddress;
    }
    const host = document.querySelector("main");
    const get = value => host.querySelector("[data-offline-" + value + "]");
    const mount = () => renderOffline(host);
    const status = () => get("status")?.textContent ?? host.textContent;
    const checked = offlineViewer();
    ok(checked?.current(), "no owner");
    let shelf = offlineInventory(checked);
    const dispose = mount();
    await wait(() => get("import") && !get("import").disabled, "missing import " + status());
    const pick = bytes => {
      const list = new DataTransfer();
      list.items.add(new File([bytes], "Ferry.mp4", { type:"video/mp4" }));
      get("file").files = list.files;
      get("file").dispatchEvent(new Event("change"));
    };
    if (stage === "first") {
      ok((await shelf.list()).length === 0, "unclean browser");
      const media = new Blob([data], {type:"video/mp4"});
      for (const observed of [{duration:30,videoWidth:160,videoHeight:90}, {duration:4,videoWidth:1280,videoHeight:720}]) {
        await shelf.save(media, "Different rendition", 0, new AbortController().signal, observed)
          .then(() => { throw Error("mismatched source accepted"); }, () => {});
      }
      ok((await shelf.list()).length === 0, "rendition mismatch left a copy");
      pick(data.slice(0, 200));
      await wait(() => /couldn.t|incomplete|unsupported|unavailable/i.test(status()), "invalid file accepted " + status());
      ok((await shelf.list()).length === 0, "bad record");
      pick(data);
      await wait(() => get("play"), "no playable copy " + status());
      shelf = offlineInventory(checked);
      const [row] = await shelf.list();
      ok(row.title === "Ferry" && row.bytes === data.length && row.duration > 3, "wrong receipt " + JSON.stringify(row));
      ok(!JSON.stringify(row).includes("http") && !(row.file instanceof Blob), "raw receipt");
      ok(host.textContent.includes("Ferry") && /KB|kB/.test(host.textContent), "missing item or size");
      get("play").click();
      await wait(() => host.querySelector("video")?.readyState >= 2, "first open " + status());
      const video = host.querySelector("video");
      video.pause(); video.currentTime = 1.2;
      await wait(() => !video.seeking, "first seek");
      get("stop").click();
      await wait(() => !host.querySelector("video"), "stop did not unmount");
      await wait(() => get("play")?.textContent.includes("Resume"), "resume missing " + status());
      ok(Math.abs((await shelf.list())[0].position - 1.2) < .25, "position not saved");
      dispose();
    } else {
      const [row] = await shelf.list();
      ok(row.title === "Ferry" && row.position >= 1, "restart lost receipt");
      await wait(() => get("play"), "restart list missing");
      ok(get("review"), "no storage review");
      get("review").click();
      await wait(() => /Complete/.test(get("list").textContent), "review did not verify " + status());
      ok(/verified/i.test(get("list").textContent), "missing verified byte count");
      let external, altered = false, full = false;
      const destination = await navigator.storage.getDirectory();
      const folder = await destination.getDirectoryHandle("picker", {create:true});
      window.showDirectoryPicker = async () => ({kind:"directory", async getFileHandle(name, options) {
        const handle = await folder.getFileHandle(name, options);
        external = handle;
        return {kind:"file", name,
          getFile:async () => {
            const file = await handle.getFile();
            if (!altered || !file.size) return file;
            const bytes = new Uint8Array(await file.arrayBuffer());
            bytes[0] ^= 1; return new Blob([bytes]);
          },
          async createWritable(options) {
            if (full) throw new DOMException("fixture", "QuotaExceededError");
            return handle.createWritable(options);
          }};
      }});
      const copy = async (move, expected) => {
        get(move ? "move" : "copy").click();
        if (move) { ok(get("confirm"), "move needs consent"); get("confirm").click(); }
        await wait(() => expected.test(status()) && !get("shelf").hidden, "transfer " + status());
      };
      await copy(false, /Verified/);
      ok((await external.getFile()).size === data.length, "wrong copy size");
      const written = new Uint8Array(await (await external.getFile()).arrayBuffer());
      ok(data.every((byte, i) => written[i] === byte), "wrong file bytes");
      ok((await shelf.list())[0].position >= 1, "copy lost resume");
      altered = true;
      await copy(true, /Original kept/);
      ok((await shelf.list()).length === 1, "altered destination removed original");
      altered = false;
      full = true;
      await copy(true, /Original kept/);
      ok((await shelf.list()).length === 1, "full destination removed original");
      full = false;
      await copy(true, /Verified/);
      ok(!(await shelf.list()).length && get("restore"), "move did not retain undo");
      await shelf.open(row.id, new AbortController().signal).then(() => { throw Error("removed file opened"); }, () => {});
      get("restore").click();
      await wait(() => get("play"), "missing restored playback");
      ok((await shelf.list())[0].position >= 1, "restore lost resume");
      get("play").click();
      await wait(() => host.querySelector("video")?.currentTime >= 1, "restart did not seek");
      await shelf.manage([row], "remove").then(() => { throw Error("active reader removed"); }, () => {});
      const retiredVideo = host.querySelector("video");
      const alt = profiles.addProfile("Other", "x");
      ok(!host.textContent.includes("Ferry") && !retiredVideo.getAttribute("src"), "revoked playback or label");
      ok((await offlineInventory(offlineViewer()).list()).length === 0, "cross-profile read");
      profiles.setActiveProfile(owner);
      ok(!checked.current(), "A-B-A revived a grant");
      await shelf.open(row.id, new AbortController().signal).then(() => { throw Error("stale grant"); }, () => {});
      profiles.deleteProfile(alt.id);
      dispose();
      const retire = mount();
      await wait(() => get("delete"), "delete missing");
      get("delete").click();
      ok(get("confirm") && get("cancel"), "delete has no confirmation");
      get("cancel").click();
      ok(get("play"), "cancel removed file");
      get("delete").click(); get("confirm").click();
      await wait(() => !get("play") && get("import") && !get("import").disabled, "file remains after delete");
      const next = offlineInventory(offlineViewer());
      ok((await next.list()).length === 0, "removed media remounted");
      ok(get("restore") && get("purge"), "cleanup not recoverable");
      get("purge").click();
      ok(get("confirm") && get("cancel"), "purge needs a second confirmation");
      get("cancel").click();
      ok((await next.list(true)).length === 1, "cancel deleted media");
      get("purge").click(); get("confirm").click();
      await wait(() => !get("restore") && !get("import").disabled, "purge failed");
      ok(!(await next.list(true)).length, "purged file retained");
      const save = () => next.save(new Blob([data], {type:"video/mp4"}), "https://private.invalid/secret", 0,
        new AbortController().signal);
      await save(); await save();
      const rows = await next.list();
      ok(rows.length === 1 && rows[0].title === "Offline video", "duplicate or title leak");
      const original = IDBObjectStore.prototype.put;
      IDBObjectStore.prototype.put = () => { throw new DOMException("synthetic", "QuotaExceededError"); };
      await save().then(() => { throw Error("save reported success"); }, () => {});
      IDBObjectStore.prototype.put = original;
      ok((await next.list()).length === 1, "quota failure lost previous media");
      const viewer = offlineViewer();
      const db = await new Promise((resolve, reject) => {
        const open = indexedDB.open(viewer.key + "." + localStorage.getItem(viewer.key));
        open.onsuccess = () => resolve(open.result);
        open.onerror = () => reject(open.error);
      });
      const replace = file => new Promise((resolve, reject) => {
        const tx = db.transaction("files", "readwrite");
        const files = tx.objectStore("files"), read = files.get(rows[0].id);
        read.onsuccess = () => files.put({...read.result, file});
        tx.oncomplete = resolve; tx.onabort = () => reject(tx.error);
      });
      const changed = data.slice();
      changed[changed.length - 1] ^= 1;
      await replace(new Blob([changed], {type:"video/mp4"}));
      await next.open(rows[0].id, new AbortController().signal)
        .then(() => { throw Error("same-size corruption opened"); }, () => {});
      const corruptionReport = await next.inspect(rows[0], new AbortController().signal);
      ok(corruptionReport.state === "Changed" && corruptionReport.verified === 0, "same-size change was not identified");
      await replace(null);
      const [missing] = await next.list();
      ok((await next.inspect(missing, new AbortController().signal)).state === "Missing", "missing blob undetected");
      await replace(new Blob([data.slice(0,100)], {type:"video/mp4"}));
      db.close();
      const [broken] = await next.list();
      ok(broken.unavailable && broken.bytes === 100, "partial copy counted as complete");
      ok((await next.inspect(broken, new AbortController().signal)).state === "Partial", "partial copy confirmed");
      await next.manage([broken], "remove");
      await next.manage(await next.list(true), "purge");
      ok(!(await next.list()).length, "damaged copy could not be removed");
      await save();
      await next.manage(await next.list(), "remove");
      ok(!(await next.list()).length, "clear failed");
      retire();
    }
    ok(opened === closed, "leaked object URL " + opened + "/" + closed);
    ok(network === 0, "unexpected request");
    await report("/result", {method:"POST", body: stage + " passed"});
  } catch (error) {
    await report("/result", {method:"POST", body:String(error) + " " + (error.stack ?? "")});
  }
}

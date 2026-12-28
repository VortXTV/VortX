import Foundation

/// Fixed self-contained bytes. No server interpolation of capability, owner or file metadata.
enum ProfilePickerToolsTransferPhonePage {
    static let script = #"""
"use strict";
(() => {
  const MAX = 10 * 1024 * 1024;
  const message = document.getElementById("message");
  const status = document.getElementById("status");
  const upload = document.getElementById("upload");
  const download = document.getElementById("download");
  const chooser = document.getElementById("file");
  let capability = location.hash.slice(1);
  history.replaceState(null, "", "/");
  let stopped = false, busy = false, timer = null, lastPoll = -Infinity;
  let mode = null, stage = null;
  const started = performance.now();
  const valid = /^[0-9a-f]{32,128}$/.test(capability) && capability.length % 2 === 0;
  function text(value) { message.textContent = value; }
  function stop(value) {
    stopped = true; capability = ""; clearTimeout(timer); timer = null;
    upload.disabled = true; download.disabled = true; chooser.disabled = true;
    if (value) text(value);
  }
  function options(method) {
    return { method, headers: { Authorization: "Bearer " + capability },
      cache: "no-store", credentials: "omit", mode: "same-origin", redirect: "error",
      referrerPolicy: "no-referrer" };
  }
  function checkResponse(response) {
    if (!response.ok) throw new Error("refused");
    return response;
  }
  function render() {
    const inputMode = mode === "repair" || mode === "restore";
    chooser.hidden = !inputMode; upload.hidden = !inputMode;
    upload.disabled = stopped || busy || stage !== "waiting-for-file" || !chooser.files.length;
    chooser.disabled = stopped || busy || stage !== "waiting-for-file";
    download.hidden = mode === "restore";
    download.disabled = stopped || busy || stage !== "available";
    const labels = { "waiting-for-file": "Choose the encrypted backup file.",
      preparing: "TV is checking the file. Keep the TV screen open.",
      "review-on-tv": "Review and continue on the TV. Restore confirmation is on the TV only.",
      available: "TV has made one encrypted file available.",
      "local-send-complete": "TV finished sending. Check the download on your phone and save it there.",
      closed: "This transfer is closed. Continue on the TV." };
    status.textContent = labels[stage] || "Continue on the TV.";
  }
  function schedule(delay) {
    clearTimeout(timer);
    if (!stopped && !document.hidden) timer = setTimeout(poll, delay);
  }
  async function poll() {
    if (stopped || document.hidden) return;
    const now = performance.now();
    if (now - started >= 300000) { stop("Transfer expired. Continue on the TV and rescan its current QR."); return; }
    if (now - lastPoll < 1000) { schedule(1000 - (now - lastPoll)); return; }
    lastPoll = now;
    try {
      const response = checkResponse(await fetch("/state", options("GET")));
      // Only bounded, fixed server metadata is parsed. Uploaded files never pass through JSON.
      const body = await response.text();
      if (body.length > 256) throw new Error("state");
      const state = JSON.parse(body);
      if (!["download", "repair", "restore"].includes(state.mode) ||
          !["waiting-for-file", "preparing", "review-on-tv", "available", "local-send-complete", "closed"].includes(state.stage)) throw new Error("state");
      mode = state.mode; stage = state.stage; render();
      if (stage === "closed" || stage === "local-send-complete") { stop(); return; }
    } catch (_) { stop("Transfer unavailable. Continue on the TV and rescan its current QR."); return; }
    schedule(1000);
  }
  chooser.addEventListener("change", () => {
    const file = chooser.files[0];
    if (file && (file.size < 1 || file.size > MAX)) {
      text("Choose a nonempty file up to 10 MiB. The TV checks the actual received bytes.");
      chooser.value = "";
    } else { text("Your original file will remain unchanged."); }
    render();
  });
  upload.addEventListener("click", async () => {
    if (busy || stopped || stage !== "waiting-for-file") return;
    const file = chooser.files[0];
    if (!file || file.size < 1 || file.size > MAX) return;
    busy = true; render(); text("Sending the original file bytes to the TV…");
    try {
      const request = options("POST");
      // WebKit otherwise sends a null Origin. Only the fragment-free local page can be the referrer.
      request.referrerPolicy = "same-origin";
      request.headers["Content-Type"] = "application/octet-stream";
      request.body = file;
      checkResponse(await fetch("/input", request));
      text("File sent for TV checks. Continue on the TV; this does not confirm an account restore.");
      stage = "preparing";
    } catch (_) { stop("Upload did not finish. Use Retry on the TV after it finishes closing this attempt, then rescan."); }
    busy = false; render();
  });
  download.addEventListener("click", async () => {
    if (busy || stopped || stage !== "available") return;
    busy = true; render(); text("Receiving the encrypted file…");
    try {
      const response = checkResponse(await fetch("/file", options("GET")));
      const length = response.headers.get("Content-Length");
      if (!/^[1-9][0-9]{0,7}$/.test(length || "") || Number(length) > MAX) throw new Error("length");
      const blob = await response.blob();
      if (blob.size !== Number(length) || blob.size < 1 || blob.size > MAX) throw new Error("length");
      const link = document.createElement("a");
      const url = URL.createObjectURL(blob);
      link.href = url;
      link.download = mode === "repair" ? "vortx-account-repaired.json" : "vortx-account-backup.json";
      link.rel = "noreferrer";
      document.body.appendChild(link); link.click(); link.remove();
      setTimeout(() => URL.revokeObjectURL(url), 60000);
      stop("Browser prepared a download. Check and save it on your phone. TV sending status does not confirm a saved file. For another attempt, use Retry same file on the TV and rescan.");
    } catch (_) { stop("Download did not finish. Use Retry same file on the TV after it closes this attempt, then rescan."); }
    busy = false;
  });
  document.addEventListener("visibilitychange", () => {
    clearTimeout(timer); timer = null;
    if (!document.hidden) schedule(Math.max(0, 1000 - (performance.now() - lastPoll)));
  });
  window.addEventListener("pagehide", () => stop());
  if (!valid) { stop("Rescan the current QR on the TV. Reloading loses this transfer capability."); return; }
  schedule(0);
})();
"""#
    static let style = #"""
body{font:17px system-ui,sans-serif;max-width:38rem;margin:2rem auto;padding:0 1rem;background:#10131c;color:#edf2ff}button,input{font:inherit;margin:.7rem 0;padding:.7rem;max-width:100%}button{display:block}p{line-height:1.5}button:disabled{opacity:.5}[hidden]{display:none!important}
"""#
    static let html = #"""
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="referrer" content="no-referrer"><title>VortX TV file transfer</title><style>
"""# + style + #"""
</style></head><body><h1>VortX TV file transfer</h1><p>Use a phone on the same trusted Wi-Fi. Keep the TV screen open.</p><p>This local HTTP connection does not encrypt transfer authority or outer file metadata, including preserved unknown fields. Use trusted Wi-Fi.</p><p id="status" role="status" aria-live="polite">Checking the transfer…</p><input id="file" type="file" accept=".json,application/json,application/octet-stream" aria-label="Encrypted account backup file" hidden disabled><button id="upload" hidden disabled>Send file to TV</button><button id="download" hidden disabled>Download encrypted file</button><p id="message" role="status" aria-live="polite">Your original file remains unchanged. Review and Restore confirmation stay on the TV.</p><noscript>JavaScript is needed. Open this QR in your phone browser with JavaScript enabled.</noscript><script>
"""# + script + #"""
</script></body></html>
"""#
    static var bytes: Data { Data(html.utf8) }
    static let contentSecurityPolicy = #"""
default-src 'none'; script-src 'sha256-lSng/JbK+hWSl0yhCqYmgTyc/4nYbo5tn0xCnEhuMeQ='; style-src 'sha256-ucKjrAdUx47tyZnC8TVYmm13HTP2q1o/7ceuswwAPnc='; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; object-src 'none'
"""#

    // A separate, static page keeps account actions and file metadata out of this receiver.
    static let subtitleScript = #"""
"use strict";
(() => {
  const max = 8 * 1024 * 1024;
  const chooser = document.getElementById("file");
  const send = document.getElementById("upload");
  const status = document.getElementById("status");
  const controller = new AbortController();
  let key = location.hash.slice(1), ready = false, busy = false;
  history.replaceState(null, "", "/");
  function stop(message) {
    ready = false; key = ""; controller.abort();
    chooser.value = ""; chooser.disabled = send.disabled = true;
    status.textContent = message;
  }
  function request(method) {
    return { method, headers: { Authorization: "Bearer " + key }, signal: controller.signal,
      cache: "no-store", credentials: "omit", mode: "same-origin", redirect: "error", referrerPolicy: "no-referrer" };
  }
  const rescan = "Transfer closed. Open Add subtitle file on your TV and scan the new code.";
  window.addEventListener("pagehide", () => stop(rescan));
  if (!/^[0-9a-f]{64}$/.test(key)) { stop(rescan); return; }
  setTimeout(() => { if (key) stop(rescan); }, 120000);
  fetch("/state", request("GET")).then(async reply => {
    if (!reply.ok) throw Error();
    const state = await reply.json();
    if (!key || state.mode !== "subtitle" || state.stage !== "waiting-for-file") throw Error();
    ready = true; chooser.disabled = false;
    status.textContent = "Choose an SRT, VTT, ASS or SSA file up to 8 MiB.";
  }).catch(() => stop(rescan));

  function decode(bytes) {
    let even = 0, odd = 0, n = Math.min(512, Math.floor(bytes.length / 2));
    for (let i = 0; i < n; i++) { even += bytes[i * 2] === 0; odd += bytes[i * 2 + 1] === 0; }
    if ((bytes[0] === 255 && bytes[1] === 254) || (odd * 2 >= n && even * 10 < n))
      return new TextDecoder("utf-16le", { fatal: true }).decode(bytes);
    if ((bytes[0] === 254 && bytes[1] === 255) || (even * 2 >= n && odd * 10 < n))
      return new TextDecoder("utf-16be", { fatal: true }).decode(bytes);
    try { return new TextDecoder("utf-8", { fatal: true }).decode(bytes); }
    catch (_) { return new TextDecoder("windows-1252").decode(bytes); }
  }
  function time(value) {
    const m = /^(?:(\d{1,3}):)?([0-5]?\d):([0-5]\d)[.,](\d{1,3})$/.exec(value.trim());
    if (!m) return null;
    return [m[1] || "0", m[2], m[3]].map(x => x.padStart(2, "0")).join(":") + "," + m[4].padEnd(3, "0");
  }
  // Send only timed dialogue. Never send the original file, name, styling, script header or attachments.
  // The TV independently validates and re-encodes every cue before offering it for review.
  async function subtitles(file) {
    const bytes = new Uint8Array(await file.arrayBuffer());
    if (bytes.length !== file.size || bytes.length > max) throw Error();
    const text = decode(bytes).replace(/\r\n?/g, "\n").trim();
    if (text.includes("\0") || text.split("\n", 100001).length > 100000) throw Error();
    const output = [];
    function cue(a, b, value) {
      const start = time(a), end = time(b);
      if (!start || !end || value.length > 16384) return;
      const plain = value.replace(/\{\\[^{}]*\}|<[^<>]*>/g, "").replace(/\\[nN]/g, "\n")
        .replace(/\\h/g, " ").replace(/\n{2,}/g, "\n").trim();
      if (!plain || plain.length > 8192) return;
      if (output.length >= 12000) throw Error();
      output.push((output.length + 1) + "\n" + start + " --> " + end + "\n" + plain + "\n\n");
    }
    if (/^\[script info\]/i.test(text)) {
      let events = false, start = 1, end = 2, body = 9;
      for (const row of text.split("\n")) {
        const line = row.trim();
        if (line.startsWith("[")) events = line.toLowerCase() === "[events]";
        if (!events || line.length > 16384) continue;
        if (/^format:/i.test(line)) {
          const fields = line.slice(7).toLowerCase().split(",").map(x => x.trim());
          start = fields.indexOf("start"); end = fields.indexOf("end"); body = fields.indexOf("text");
          if (start < 0 || end < 0 || body !== fields.length - 1 || body > 32) throw Error();
        } else if (/^dialogue:/i.test(line)) {
          const fields = line.slice(9).split(",");
          if (fields.length > body) cue(fields[start], fields[end], fields.slice(body).join(","));
        }
      }
    } else {
      if (!/^WEBVTT\b|^(?:\d+\s*\n)?\d[\d:.,]*\s*-->/.test(text)) throw Error();
      for (const block of text.split(/\n\n+/)) {
        if (/^(?:WEBVTT|NOTE|REGION|STYLE)\b/.test(block)) continue;
        const lines = block.split("\n"), i = lines[0].includes("-->") ? 0 : 1;
        const times = /^([\d:.,]+)\s*-->\s*([\d:.,]+)(?:\s|$)/.exec((lines[i] || "").trim());
        if (times) cue(times[1], times[2], lines.slice(i + 1).join("\n"));
      }
    }
    const body = new TextEncoder().encode(output.join(""));
    if (!body.length || body.length > max) throw Error();
    return body;
  }
  function valid(file) {
    return file && /\.(srt|vtt|ass|ssa)$/i.test(file.name) && file.size > 0 && file.size <= max;
  }
  chooser.addEventListener("change", () => {
    if (!ready || busy) return;
    send.disabled = !valid(chooser.files[0]);
    status.textContent = send.disabled ? "Choose an SRT, VTT, ASS or SSA file up to 8 MiB." : "Ready to send timed text.";
  });
  send.addEventListener("click", async () => {
    const file = chooser.files[0];
    if (!ready || busy || !valid(file)) return;
    busy = send.disabled = chooser.disabled = true;
    status.textContent = "Preparing subtitles…";
    let body;
    try { body = await subtitles(file); }
    catch (_) {
      if (ready) {
        status.textContent = "No readable subtitles found. Choose another file.";
        busy = chooser.disabled = false; chooser.value = "";
      }
      return;
    }
    if (!ready || !key) return;
    status.textContent = "Sending subtitles…";
    try {
      const options = request("POST");
      // Keep the numeric Origin on POST. The fragment is already removed and redirects are forbidden.
      options.referrerPolicy = "same-origin";
      options.headers["Content-Type"] = "application/octet-stream"; options.body = body;
      const reply = await fetch("/input", options);
      if (!reply.ok) throw Error();
      stop("Sent for review. Confirm on your TV to use these subtitles.");
    } catch (_) { stop("Check your TV. If the subtitles did not arrive, scan a new code."); }
  });
})();
"""#
    static let subtitleBytes = Data((#"""
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="referrer" content="no-referrer"><title>Send subtitles to Apple TV</title><style>
"""# + style + #"""
</style></head><body><h1>Send subtitles to Apple TV</h1><p>Use the same trusted home network. Your subtitle text and the transfer code travel over unencrypted local HTTP. Only timed text goes to the TV.</p><p id="status" role="status" aria-live="polite">Checking the transfer…</p><input id="file" type="file" accept=".srt,.vtt,.ass,.ssa" aria-label="Subtitle file" disabled><button id="upload" disabled>Send subtitles</button><p>Keep the TV screen open. The code expires after two minutes.</p><noscript>Open this page in a browser with JavaScript enabled.</noscript><script>
"""# + subtitleScript + #"""
</script></body></html>
"""#).utf8)
    static let subtitleContentSecurityPolicy = #"""
default-src 'none'; script-src 'sha256-6yHry0Cj65egi//SZZluMq7nLpaIITbrIt25GIFa6qM='; style-src 'sha256-ucKjrAdUx47tyZnC8TVYmm13HTP2q1o/7ceuswwAPnc='; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; object-src 'none'
"""#

    enum Status: String { case ok = "200 OK", badRequest = "400 Bad Request", forbidden = "403 Forbidden", conflict = "409 Conflict", gone = "410 Gone", tooLarge = "413 Content Too Large" }
    enum BodyKind { case bootstrap, subtitleBootstrap, metadata, file(ProfilePickerToolsTransferPolicy.Filename) }
    /// All values are typed/fixed; untrusted filenames/header strings are never accepted.
    static func responseHead(status: Status, kind: BodyKind, byteCount: Int) throws -> Data {
        guard (0...ProfilePickerToolsTransferPolicy.maxFileBytes).contains(byteCount) else {
            throw ProfilePickerToolsTransferPolicy.Refusal.length
        }
        let type: String
        var csp = contentSecurityPolicy
        var attachment = ""
        switch kind {
        case .bootstrap:
            guard byteCount == bytes.count else { throw ProfilePickerToolsTransferPolicy.Refusal.length }
            type = "text/html; charset=utf-8"
        case .subtitleBootstrap:
            guard byteCount == subtitleBytes.count else { throw ProfilePickerToolsTransferPolicy.Refusal.length }
            type = "text/html; charset=utf-8"
            csp = subtitleContentSecurityPolicy
        case .metadata:
            guard byteCount <= 256 else { throw ProfilePickerToolsTransferPolicy.Refusal.length }
            type = "application/json"
        case .file(let name):
            guard byteCount > 0 else { throw ProfilePickerToolsTransferPolicy.Refusal.length }
            type = "application/octet-stream"
            attachment = "Content-Disposition: attachment; filename=\"" + name.rawValue + "\"\r\n"
        }
        return Data(("HTTP/1.1 " + status.rawValue + "\r\nContent-Type: " + type
            + "\r\nContent-Length: " + String(byteCount) + "\r\n" + attachment
            + "Connection: close\r\nCache-Control: no-store\r\nPragma: no-cache\r\n"
            + "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
            + "X-Frame-Options: DENY\r\nContent-Security-Policy: " + csp + "\r\n\r\n").utf8)
    }
}

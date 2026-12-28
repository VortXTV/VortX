import test from "node:test";
import assert from "node:assert/strict";
import "./auth-adoption.fixtures.mjs";

test("transfer summaries use delivered bytes over elapsed wall time, with reset and unit limits", async t => {
  const { transferMeter, transferSpeed } = await import("./playbackMeters.ts");
  let wall = 0;
  t.mock.method(performance, "now", () => wall);
  const progress = transferMeter();
  assert.equal(progress(0), undefined);
  wall += 100;
  assert.equal(progress(50000), undefined);
  wall += 900;
  assert.equal(progress(1250000), "1.25 MB/s");
  wall += 1000;
  assert.equal(progress(2250000), "1.00 MB/s");
  wall += 1000;
  assert.equal(progress(2000), undefined);
  wall += 1000;
  assert.equal(progress(2001), "<0.01 MB/s");
  assert.equal(transferSpeed(1e6, 500), "2.00 MB/s");
  assert.equal(transferSpeed(1e6, -50), undefined);
  assert.equal(transferSpeed(1e6, 0), undefined);
  assert.equal(transferSpeed(NaN, 1000), undefined);
  assert.equal(transferSpeed(-1000, 1000), undefined);
});

test("30 second history expires old extrema, isolates discontinuities and retains honest zeroes", async () => {
  const { meterHistory } = await import("./playbackMeters.ts");
  const sample = meterHistory();
  for (let n = 0; n < 41; n++) {
    const rows = sample(n * 1000, {ahead:n, dropped:n + 1, input:n * 125000});
    if (n !== 40) continue;
    assert.deepEqual(rows.find(([key]) => key === "Buffer low / high")[2], Array.from({length:31},(_, i) => i+10));
    assert.equal(rows.find(([key]) => key === "Output drops")[1], "30");
    assert.equal(rows.find(([key]) => key === "Input low / high")[1], "10.00 to 40.00 Mb/s");
  }
  const rendered = rows => rows.map(([,value]) => value).filter(Boolean);
  assert.deepEqual(rendered(sample(41000, {ahead:0, dropped:0, input:0})), []);
  assert.match(rendered(sample(42000, {ahead:0, dropped:0, input:0})).join(" "), /0 to 0 s/);
  assert.deepEqual(rendered(sample(90000, {dropped:1, ahead:42})), []);
});

test("streamed save progress is measured from the consumed response and aborts stop reading", async t => {
  const { readTransfer } = await import("./playbackMeters.ts");
  let wall = 0;
  t.mock.method(performance, "now", () => wall);
  const gate = new AbortController();
  let push, cancelled = false;
  const response = () => new Response(new ReadableStream({
    start(controller) { push = controller; }, cancel() { cancelled = true; },
  }), {headers:{"content-type":"video/mp4"}});
  const updates = [];
  const result = readTransfer(response(), 1500000, gate.signal, (read, rate) => updates.push([read,rate]));
  wall += 1000;
  push.enqueue(new Uint8Array(1000000));
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(updates, [[1000000,"1.00 MB/s"]]);
  wall += 1000;
  push.enqueue(new Uint8Array(500000));
  push.close();
  const file = await result;
  assert.equal(file.size, 1500000);
  assert.equal(file.type, "video/mp4");
  assert.deepEqual(updates[1], [1500000,"0.50 MB/s"]);
  const abort = readTransfer(response(), 50000, gate.signal, () => assert.fail("stale update"));
  gate.abort();
  await assert.rejects(abort);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(cancelled, true);
  const tooLarge = readTransfer(response(), 100, new AbortController().signal, () => assert.fail("overflow"));
  push.enqueue(new Uint8Array(101));
  await assert.rejects(tooLarge);
});

test("missing counts cannot bridge a decoder reset or produce negative drops", async () => {
  const { meterHistory } = await import("./playbackMeters.ts");
  const sample = meterHistory();
  sample(0,{dropped:40});
  sample(1000,{});
  assert.deepEqual(sample(2000,{dropped:4}),[]);
  assert.equal(sample(3000,{dropped:4}).find(([key])=>key==="Output drops")[1],"0");
});

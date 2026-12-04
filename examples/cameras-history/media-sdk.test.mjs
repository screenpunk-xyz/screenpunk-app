import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { createContext, runInContext } from "node:vm";

const runtime = readFileSync(new URL(
  "../../packages/ScreenpunkApple/Sources/ScreenpunkApple/Resources/runtime-sdk.js", import.meta.url
), "utf8");

function client() {
  const requests = [];
  let receive;
  const context = createContext({
    TextEncoder, setInterval, clearInterval, setTimeout, clearTimeout, crypto: webcrypto,
    innerWidth: 800, innerHeight: 1000,
    document: { hidden: false, addEventListener() {}, removeEventListener() {} },
    getComputedStyle: () => ({ visibility: "visible" })
  });
  runInContext(runtime, context);
  const dashboard = context.ScreenpunkSDK.createDashboardClient({ transport: {
    onMessage(handler) { receive = handler; return () => {}; },
    send(request) {
      requests.push(request);
      const value = request.method === "runtime.onStatus" ? { media: 1, maxVideoPlayers: 12 } : { state: "paused", position: 3 };
      queueMicrotask(() => receive({ id: request.id, kind: "result", value }));
    }
  } });
  return { dashboard, requests };
}

test("media bridge only transmits aliases, clip handles, and explicit seek coordinates", async () => {
  const { dashboard, requests } = client();
  assert.equal(await dashboard.media.supported(), true);
  assert.equal(await dashboard.media.maxPlayers(), 12);
  assert.equal(await dashboard.cameras.maxPlayers(), 12);
  await dashboard.media.coverage("history", { from: 100, to: 200, cursor: 50 });
  await dashboard.media.calendar("history", 150);
  const item = {
    isConnected: true,
    getBoundingClientRect() { return { x: 0, y: 0, width: 400, height: 300, right: 400, bottom: 300 }; }
  };
  const player = dashboard.media.mount(item, "history", { recordingId: "handle" });
  try {
    assert.equal((await player.seek({ instant: 134 })).position, 3);
    await player.play();
    await player.pause();
    assert.equal(requests.find(request => request.method === "media.mount").recordingId, "handle");
    assert.equal(requests.find(request => request.method === "media.seek").instant, 134);
    assert.equal(requests.find(request => request.method === "media.coverage").cursor, 50);
    assert.equal(requests.find(request => request.method === "media.calendar").instant, 150);
    assert.throws(() => player.seek({ instant: 134, seconds: 10 }), { code: "validation_failed" });
    assert.throws(() => dashboard.media.recordings("history", { from: 200, to: 100 }), { code: "validation_failed" });
  } finally {
    player.dispose();
    dashboard.dispose();
  }
  assert.ok(requests.some(request => request.method === "media.dispose"));
});

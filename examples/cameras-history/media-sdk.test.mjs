import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { createContext, runInContext } from "node:vm";

const runtime = readFileSync(new URL(
  "../../packages/ScreenpunkApple/Sources/ScreenpunkApple/Resources/runtime-sdk.js", import.meta.url
), "utf8");

function client(gallerySettings) {
  const requests = [];
  let receive;
  const context = createContext({
    TextEncoder, queueMicrotask, setInterval, clearInterval, setTimeout, clearTimeout, crypto: webcrypto,
    innerWidth: 800, innerHeight: 1000,
    document: { hidden: false, addEventListener() {}, removeEventListener() {} },
    getComputedStyle: () => ({ visibility: "visible" })
  });
  runInContext(runtime, context);
  const dashboard = context.ScreenpunkSDK.createDashboardClient({ transport: {
    onMessage(handler) { receive = handler; return () => {}; },
    send(request) {
      requests.push(request);
      const value = request.method === "gallery.configure" ? gallerySettings(request.feeds) : request.method === "runtime.onStatus" ? { media: 1, maxVideoPlayers: 12 } : { state: "paused", position: 3 };
      queueMicrotask(() => receive({ id: request.id, kind: "result", value }));
    }
  } });
  return { dashboard, requests, event: message => receive({ kind: "event", ...message }) };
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

test("gallery History suspends mounts, identifies the selected feed, and restores its context", async () => {
  const { dashboard, requests, event } = client(feeds => ({
    order: [], refresh: false, history: [feeds[1].id]
  }));
  const element = { isConnected: true, getBoundingClientRect() {
    return { x: 0, y: 0, width: 100, height: 100, right: 100, bottom: 100 };
  } };
  let opened;
  const handles = ["first", "second"].map((name, order) => dashboard.cameras.mount(element, {
    kind: "homeAssistant", connection: "home", entityId: "camera." + name
  }, () => {}, { controls: "gallery", order, label: name,
    history: { source: name + "-recordings", onOpen(context) { opened = context; } } }));
  const presented = () => requests.filter(r => r.operation === "cameraPresent");
  try {
    await new Promise(resolve => setTimeout(resolve, 850));
    const second = presented().find(r => r.parameters.historySource === "second-recordings");
    assert.ok(second);
    assert.equal(second.parameters.showRefresh, "false");
    assert.ok(!presented().some(r => r.parameters.historySource === "first-recordings"));
    event({ method: "gallery.history", id: second.parameters.id, value: "test-session" });
    assert.equal(opened.camera.entityId, "camera.second");
    assert.equal(opened.source, "second-recordings");
    const count = presented().length;
    await new Promise(resolve => setTimeout(resolve, 850));
    assert.equal(presented().length, count);
    await opened.close();
    assert.equal(requests.find(r => r.method === "gallery.finishHistory").restore, true);
    assert.equal(presented().length, count + 2);
  } finally {
    handles.forEach(handle => handle.stop());
    dashboard.dispose();
  }
});

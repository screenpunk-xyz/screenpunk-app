import { timingSafeEqual } from "node:crypto";
import { createReadStream, readFileSync, statSync } from "node:fs";
import { createServer } from "node:https";

const env = process.env;
const { MEDIA_CLIP, MEDIA_CERT, MEDIA_KEY, MEDIA_BEARER } = env;
const duration = Number(env.MEDIA_CLIP_SECONDS ?? 10);
if (!MEDIA_CLIP || !MEDIA_CERT || !MEDIA_KEY || !MEDIA_BEARER || !Number.isFinite(duration) || duration <= 0)
  throw new Error("Set the fixture clip, certificate, key, bearer, and positive duration.");

const expectedAuth = Buffer.from("Bearer " + MEDIA_BEARER);
const fileLength = statSync(MEDIA_CLIP).size;
const anchor = Math.floor(Date.now() / 1000) - duration - 30;
const recordings = [
  { id: "first", start: anchor - duration - 30, end: anchor - 30 },
  { id: "second", start: anchor, end: anchor + duration }
];
const server = createServer({ cert: readFileSync(MEDIA_CERT), key: readFileSync(MEDIA_KEY) }, (request, response) => {
  response.setHeader("Cache-Control", "no-store");
  const auth = Buffer.from(request.headers.authorization ?? "");
  if (auth.length !== expectedAuth.length || !timingSafeEqual(auth, expectedAuth)) {
    response.writeHead(401).end();
    return;
  }
  const url = new URL(request.url, "https://fixture.invalid");
  if (request.method !== "GET" || url.searchParams.get("resource") !== "screenpunk-reference") {
    response.writeHead(404).end();
    return;
  }
  if (url.pathname === "/media/v1/recordings") {
    const from = Number(url.searchParams.get("from"));
    const to = Number(url.searchParams.get("to"));
    const offset = Number(url.searchParams.get("offset"));
    const limit = Number(url.searchParams.get("limit"));
    if (!Number.isFinite(from) || !Number.isFinite(to) || from >= to ||
        !Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(limit) || limit < 1 || limit > 50) {
      response.writeHead(400).end();
      return;
    }
    const matches = recordings.filter(entry => entry.start < to && entry.end > from);
    const nextOffset = offset + limit < matches.length ? offset + limit : null;
    response.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify({
      recordings: matches.slice(offset, offset + limit), nextOffset, complete: true
    }));
  } else if (url.pathname === "/media/v1/playback") {
    if (!recordings.some(entry => entry.id === url.searchParams.get("recording"))) {
      response.writeHead(404).end();
      return;
    }
    const range = /^bytes=(\d+)-(\d+)$/.exec(request.headers.range ?? "");
    const start = Number(range?.[1]);
    const end = Math.min(fileLength - 1, Number(range?.[2]));
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || start >= fileLength) {
      response.writeHead(416, { "Content-Range": "bytes */" + fileLength }).end();
      return;
    }
    response.writeHead(206, { "Content-Type": "video/mp4", "Accept-Ranges": "bytes",
      "Content-Length": end - start + 1, "Content-Range": `bytes ${start}-${end}/${fileLength}` });
    const stream = createReadStream(MEDIA_CLIP, { start, end });
    stream.on("error", () => response.destroy());
    response.on("close", () => stream.destroy());
    stream.pipe(response);
  } else {
    response.writeHead(404).end();
  }
});
server.listen(Number(env.MEDIA_PORT ?? 9443), env.MEDIA_BIND ?? "127.0.0.1", () => console.log("Media fixture listening"));

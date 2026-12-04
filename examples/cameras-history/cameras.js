/* Declare these aliases in the screen manifest and bind history in Settings. */
const liveSource = "camera-live";
const historySource = "camera-history";
const el = id => document.getElementById(id);
const media = window.screenpunk?.media;
const video = el("video");
const browser = el("browser");
const timeline = el("timeline");
const status = el("status");
let player, calendar, dayCoverage = [], clips = [], currentClip, selectedHour;
let generation = 0, selection = 0, mode, intended, playing = false, incomplete = false;

function formatter(options) {
  return new Intl.DateTimeFormat(undefined, { timeZone: calendar.timeZone, ...options });
}
function formatTime(instant, seconds = false) {
  return formatter({ hour: "numeric", minute: "2-digit",
                     ...(seconds ? { second: "2-digit" } : {}), timeZoneName: "shortOffset" }).format(instant * 1000);
}
function setStatus(message) { status.textContent = message; }
function playerState(state) {
  if (state.state === "playing" || state.state === "paused") {
    playing = state.state === "playing";
    el("pause").textContent = playing ? "Pause" : "Play";
  }
  if (state.state === "failed") {
    setStatus(state.code === "permission_required" ? "Review this screen’s camera access in Settings."
      : "Couldn’t play this video. Try again.");
  }
  if (mode === "history" && selectedHour && Number.isFinite(state.instant) && intended === undefined) {
    if (state.instant >= selectedHour.start && state.instant < selectedHour.end) {
      timeline.value = String(Math.floor(state.instant - selectedHour.start));
      el("time").value = formatTime(state.instant, true);
    }
  }
}
function leavePlayer() {
  player?.dispose();
  player = undefined;
  currentClip = undefined;
  el("pause").hidden = true;
}
function setMode(value) {
  mode = value;
  el("live").setAttribute("aria-pressed", String(value === "live"));
  el("history").setAttribute("aria-pressed", String(value === "history"));
  browser.hidden = value !== "history";
}
async function readPages(method, window, listKey) {
  let cursor, complete = true;
  const results = [];
  for (let index = 0; index < 100; index++) {
    const page = await media[method](historySource, { from: window.start, to: window.end, cursor });
    results.push(...page[listKey]);
    complete &&= page.complete;
    if (page.nextCursor === undefined) return { results, complete };
    cursor = page.nextCursor;
  }
  return { results, complete: false };
}
async function loadDay(instant, preferredHour) {
  const request = ++generation;
  selection++;
  leavePlayer();
  setMode("history");
  timeline.disabled = true;
  el("hours").disabled = true;
  el("next-recording").hidden = true;
  setStatus("Loading recording history…");
  try {
    const nextCalendar = await media.calendar(historySource, instant);
    const [coverage, recordings] = await Promise.all([
      readPages("coverage", nextCalendar.day, "intervals"),
      readPages("recordings", nextCalendar.day, "recordings")
    ]);
    if (request !== generation) return;
    calendar = nextCalendar;
    dayCoverage = coverage.results;
    clips = recordings.results.sort((left, right) => left.start - right.start);
    incomplete = !coverage.complete || !recordings.complete;
    el("day").textContent = formatter({ dateStyle: "full" }).format(calendar.day.start * 1000);
    el("hours").replaceChildren();
    calendar.hours.forEach((hour, index) => {
      const covered = dayCoverage.some(interval => interval.start < hour.end && interval.end > hour.start);
      el("hours").add(new Option(formatTime(hour.start) + (covered ? " · Recorded" : incomplete ? " · Unknown" : " · Empty"), String(index)));
    });
    el("hours").disabled = false;
    const index = preferredHour === undefined
      ? calendar.hours.findIndex(hour => dayCoverage.some(interval => interval.start < hour.end && interval.end > hour.start))
      : calendar.hours.findIndex(hour => preferredHour >= hour.start && preferredHour < hour.end);
    if (index >= 0) el("hours").value = String(index);
    selectHour();
  } catch (error) {
    if (request === generation) setStatus(error.code === "permission_required"
      ? "Allow recording coverage, listing, and playback in Settings for this screen." : "Recording history is unavailable.");
  }
}
function selectHour() {
  if (!calendar) return;
  selection++;
  selectedHour = calendar.hours[Number(el("hours").value)];
  intended = undefined;
  if (!selectedHour) return;
  const length = selectedHour.end - selectedHour.start;
  timeline.disabled = false;
  timeline.max = String(Math.max(0, Math.ceil(length) - 1));
  timeline.value = "0";
  el("time").value = formatTime(selectedHour.start, true);
  el("coverage").replaceChildren();
  for (const interval of dayCoverage) {
    const start = Math.max(interval.start, selectedHour.start);
    const end = Math.min(interval.end, selectedHour.end);
    if (end <= start) continue;
    const bar = document.createElement("span");
    bar.style.left = ((start - selectedHour.start) / length * 100) + "%";
    bar.style.width = ((end - start) / length * 100) + "%";
    el("coverage").append(bar);
  }
  setStatus(incomplete ? "Some recording coverage is unknown." : "");
  el("next-recording").hidden = !clips.some(clip => clip.start >= selectedHour.start);
}
async function playAt(instant) {
  const request = ++selection;
  const clip = clips.find(entry => entry.start <= instant && instant < entry.end);
  intended = instant;
  if (!clip) {
    setStatus(incomplete ? "Coverage is unknown at this time." : "No recording at this time.");
    el("next-recording").hidden = !clips.some(entry => entry.start > instant);
    return;
  }
  if (currentClip?.id !== clip.id) {
    leavePlayer();
    currentClip = clip;
    player = media.mount(video, historySource, { recordingId: clip.id, onState: playerState });
  }
  const selectedPlayer = player;
  try {
    // Loading is asynchronous. Wait for reported seekable ranges before the first seek.
    let state = await selectedPlayer.state();
    for (let tries = 0; tries < 40 && state.seekable?.length === 0 && state.state !== "failed"; tries++) {
      await new Promise(resolve => setTimeout(resolve, 250));
      if (request !== selection || player !== selectedPlayer) return;
      state = await selectedPlayer.state();
    }
    if (request !== selection || player !== selectedPlayer) return;
    await selectedPlayer.seek({ instant });
    if (request !== selection || player !== selectedPlayer) return;
    await selectedPlayer.play();
    if (request !== selection || player !== selectedPlayer) return;
    intended = undefined;
    el("pause").hidden = false;
    setStatus("");
  } catch (error) {
    if (request !== selection || player !== selectedPlayer) return;
    if (error.code === "expired") {
      await loadDay(instant, instant);
      setStatus("That recording has expired. History was refreshed.");
    } else {
      intended = undefined;
      setStatus("Couldn’t seek to that time.");
    }
  }
}
el("live").addEventListener("click", () => {
  generation++;
  selection++;
  leavePlayer();
  setMode("live");
  setStatus("");
  player = media.mount(video, liveSource, { autoplay: true, onState: playerState });
  el("pause").hidden = false;
});
el("pause").addEventListener("click", () => {
  const action = playing ? player?.pause() : player?.play();
  action?.catch(() => setStatus("Couldn’t change playback."));
});
el("history").addEventListener("click", () => { void loadDay(Date.now() / 1000); });
el("previous").addEventListener("click", () => { if (calendar) void loadDay(calendar.day.start - 1); });
el("next").addEventListener("click", () => { if (calendar) void loadDay(calendar.day.end); });
el("today").addEventListener("click", () => { void loadDay(Date.now() / 1000); });
el("hours").addEventListener("change", selectHour);
timeline.addEventListener("input", () => {
  if (!selectedHour) return;
  intended = selectedHour.start + Number(timeline.value);
  el("time").value = formatTime(intended, true);
  timeline.setAttribute("aria-valuetext", el("time").value);
});
timeline.addEventListener("change", () => { if (intended !== undefined) void playAt(intended); });
el("next-recording").addEventListener("click", () => {
  const instant = intended ?? selectedHour?.start;
  const next = clips.find(clip => clip.start > instant);
  if (!next) return;
  const index = calendar.hours.findIndex(hour => next.start >= hour.start && next.start < hour.end);
  if (index < 0) return;
  el("hours").value = String(index);
  selectHour();
  timeline.value = String(next.start - selectedHour.start);
  void playAt(next.start);
});
window.addEventListener("pagehide", leavePlayer);
async function prepare() {
  if (!media || !await media.supported()) {
    el("live").disabled = true;
    el("history").disabled = true;
    setStatus("Recording history requires a Screenpunk device with Media v1.");
    return;
  }
  try {
    const live = await media.describe(liveSource);
    el("live").disabled = !live.operations.includes("live");
  } catch { el("live").disabled = true; }
  if (!el("live").disabled) el("live").click();
  else void loadDay(Date.now() / 1000);
}
void prepare().catch(() => setStatus("Media is unavailable."));

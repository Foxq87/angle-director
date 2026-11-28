// Angle Director: tiny backend that keeps the fal key off the phone and the browser.
// Run:  FAL_KEY=xxxx node server.js     (or MOCK=1 node server.js to test the UI for free)

import express from "express";
import { existsSync, readFileSync } from "node:fs";
import { fal } from "@fal-ai/client";

// Load .env (gitignored) so the key never has to be typed on the command line.
if (existsSync(".env")) {
  for (const line of readFileSync(".env", "utf8").split("\n")) {
    const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/);
    if (m && !(m[1] in process.env)) process.env[m[1]] = m[2].replace(/^["']|["']$/g, "");
  }
}

const PORT = process.env.PORT || 3000;
const FAL_KEY = process.env.FAL_KEY;
const MOCK = process.env.MOCK === "1" || !FAL_KEY;

// Models (see README for why each one was picked). Override any of them with env vars.
const VISION_ENDPOINT = "openrouter/router/vision";
// First id is tried; if fal's router rejects it, the next one is used from then on.
// gemini-3.5/3.8-flash are reasoning-only on fal (slower, rejected without reasoning), so 2.5-flash plans the angles.
const DIRECTOR_MODELS = [process.env.DIRECTOR_MODEL || "google/gemini-2.5-flash", "google/gemini-2.5-flash-lite"];
const LIVE_MODELS = [process.env.LIVE_MODEL || "google/gemini-3.1-flash-lite", "google/gemini-2.5-flash-lite", "google/gemini-2.5-flash"];
const ANGLE_ENDPOINT = "fal-ai/qwen-image-edit-2511-multiple-angles";
const PREVIEW_STEPS = Number(process.env.PREVIEW_STEPS || 10); // model default is 28; fewer = faster
const PRICE_PER_MP = 0.035; // multiple-angles list price, used to estimate preview cost
// Upload the captured photo to fal storage once, then reuse the URL for the director + 3 previews.
const UPLOAD = process.env.UPLOAD !== "0";

if (FAL_KEY) fal.config({ credentials: FAL_KEY });

const app = express();
app.use(express.json({ limit: "15mb" }));
app.use(express.static("public"));

// A public server URL would let anyone spend our fal credits: when APP_TOKEN is set, every /api call except
// /api/health must send it in x-app-token. The iOS build embeds it from ios/.app-token (gitignored).
const APP_TOKEN = process.env.APP_TOKEN || "";
app.use("/api", (req, res, next) => {
  if (!APP_TOKEN || req.path === "/health" || req.get("x-app-token") === APP_TOKEN) return next();
  res.status(401).json({ error: "missing or wrong x-app-token" });
});

// ---------- cost + latency log (per app session, for the demo) ----------

const sessions = new Map(); // sessionId -> { calls, cost, byRoute }

function track(req, route, ms, cost = 0) {
  const id = req.get("x-session-id") || "anon";
  const s = sessions.get(id) || { calls: 0, cost: 0, byRoute: {} };
  const r = s.byRoute[route] || { calls: 0, cost: 0, totalMs: 0 };
  s.calls += 1;
  s.cost += cost;
  r.calls += 1;
  r.cost += cost;
  r.totalMs += ms;
  s.byRoute[route] = r;
  sessions.set(id, s);
  console.log(
    `[${route}] ${ms}ms  $${cost.toFixed(5)}  | session ${id.slice(0, 8)}: ${s.calls} calls, $${s.cost.toFixed(4)} total`
  );
  return s;
}

app.get("/api/stats", (req, res) => {
  const id = req.get("x-session-id") || req.query.session;
  if (id) return res.json(sessions.get(id) || { calls: 0, cost: 0, byRoute: {} });
  res.json(Object.fromEntries(sessions));
});

// ---------- fal helpers ----------

async function callFal(endpoint, input) {
  const res = await fetch(`https://fal.run/${endpoint}`, {
    method: "POST",
    headers: { Authorization: `Key ${FAL_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(input),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${endpoint} -> ${res.status}: ${text.slice(0, 400)}`);
  return JSON.parse(text);
}

/**
 * Calls the vision router with a list of model ids; on an error that looks like "unknown model",
 * drops the failing id so later calls go straight to the one that works.
 */
async function callVision(models, input) {
  let lastError;
  while (models.length) {
    try {
      return { out: await callFal(VISION_ENDPOINT, { ...input, model: models[0] }), model: models[0] };
    } catch (e) {
      lastError = e;
      // Some models only run with reasoning on (slower, and it leaks into the output): skip those too.
      const reasoningOnly = /reasoning is mandatory/i.test(e.message);
      const modelProblem = reasoningOnly || (/model/i.test(e.message) && !/image|url|uri|403|access|restricted/i.test(e.message));
      if (!modelProblem || models.length === 1) break;
      console.warn(`model ${models[0]} failed (${e.message.slice(0, 120)}); falling back to ${models[1]}`);
      models.shift();
    }
  }
  throw lastError;
}

// If the router turns out not to accept base64 data URIs, upload frames to fal storage instead.
let liveNeedsUpload = process.env.LIVE_UPLOAD === "1";

/** data:image/jpeg;base64,... -> https URL on fal storage (once per photo). */
async function uploadDataUri(dataUri) {
  if (!dataUri.startsWith("data:")) return dataUri;
  const [meta, b64] = dataUri.split(",");
  const type = meta.slice(5).split(";")[0] || "image/jpeg";
  const blob = new Blob([Buffer.from(b64, "base64")], { type });
  return fal.storage.upload(blob);
}

function parseJson(text) {
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start === -1 || end === -1) throw new Error("Model did not return JSON");
  return JSON.parse(text.slice(start, end + 1));
}

const clamp = (v, min, max, fallback) => {
  const n = Number(v);
  return Number.isFinite(n) ? Math.min(max, Math.max(min, n)) : fallback;
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------- fal concurrency ----------
// The fal account runs FAL_CONCURRENCY requests at once (2 on ours), counted across ALL models. Without this,
// the live-cue loop took one of the 2 slots during "Generate", so the 3 previews mostly ran one at a time.
// Planner + preview calls ("heavy") wait in line for a slot; a live cue only runs when a slot is free and no
// heavy call is waiting, otherwise it is skipped (the app keeps showing its on-device cues).
const FAL_SLOTS = Math.max(1, Number(process.env.FAL_CONCURRENCY || 2));
let slotsBusy = 0;
let heavyPending = 0;
const slotLine = [];

function acquireSlot() {
  if (slotsBusy < FAL_SLOTS) {
    slotsBusy++;
    return Promise.resolve();
  }
  return new Promise((resolve) => slotLine.push(resolve));
}

function releaseSlot() {
  const next = slotLine.shift();
  if (next) next(); // hand the slot straight to the next heavy call
  else slotsBusy--;
}

async function heavy(fn) {
  heavyPending++;
  try {
    await acquireSlot();
    try {
      return await fn();
    } finally {
      releaseSlot();
    }
  } finally {
    heavyPending--;
  }
}

function tryLiveSlot() {
  if (heavyPending > 0 || slotsBusy >= FAL_SLOTS) return false;
  slotsBusy++;
  return true;
}

// ---------- 1) /api/direct: look at the captured photo, propose 3 better angles ----------

function directorPrompt(count, taken) {
  const takenText = taken.length
    ? `\nThese viewpoints are ALREADY being rendered, so do not repeat or closely resemble them: ${taken
        .map((t) => `"${t.title}" (horizontal_angle ${t.horizontal_angle}, vertical_angle ${t.vertical_angle}, zoom ${t.zoom})`)
        .join("; ")}.`
    : "";
  return `You are a world-class photography director. Study the photo: subject, background, light, composition.
Propose exactly ${count} DIFFERENT camera viewpoints that would make a clearly better photo of the same subject.${takenText}
Each must be reachable by the photographer (walk around the subject, crouch, raise the phone, step closer or back).

Camera parameters (they drive an AI that re-renders the scene from the new viewpoint):
- horizontal_angle: 0-360. Orbit around the subject. 0 = current view, 45 = front-right three-quarter, 90 = right side, 270 = left side, 315 = front-left three-quarter. Avoid 120-240 (back views) unless the back is the point.
- vertical_angle: -30 to 90. -30 = low angle looking up, 0 = eye level, 30 = elevated, 60 = high angle, 90 = top-down.
- zoom: 0-10. 0 = wide, 5 = same distance, 10 = close-up.

Make them clearly different from each other${taken.length ? " and from the ones already rendering" : ""} (e.g. one low, one orbit, one tighter or higher).
Answer with ONLY valid JSON, no markdown:
{"tips":[{"title":"2-4 words, e.g. Low hero angle","horizontal_angle":0,"vertical_angle":-25,"zoom":5}]}`;
}

const MOCK_TIPS = [
  { title: "Low hero angle", horizontal_angle: 0, vertical_angle: -25, zoom: 5 },
  { title: "45° side", horizontal_angle: 45, vertical_angle: 0, zoom: 5 },
  { title: "Tight and high", horizontal_angle: 0, vertical_angle: 35, zoom: 7.5 },
];

app.post("/api/direct", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image } = req.body;
    if (!image) return res.status(400).json({ error: "image missing" });
    // The app may already be rendering one angle (it starts "Low hero angle" right away): plan the rest.
    const count = clamp(req.body.count, 1, 3, 3);
    const taken = Array.isArray(req.body.taken) ? req.body.taken.slice(0, 3) : [];
    if (MOCK) {
      await heavy(() => sleep(600));
      const ms = Date.now() - t0;
      track(req, "direct", ms);
      const takenTitles = new Set(taken.map((t) => t.title));
      const tips = MOCK_TIPS.filter((t) => !takenTitles.has(t.title)).slice(0, count);
      return res.json({ tips, image_url: image, ms, mock: true });
    }
    const imageUrl = UPLOAD ? await uploadDataUri(image) : image;
    const { out } = await heavy(() =>
      callVision(DIRECTOR_MODELS, {
        image_urls: [imageUrl],
        system_prompt: directorPrompt(count, taken),
        prompt: "Direct me. Return the JSON only.",
        temperature: 0.4,
        max_tokens: 300,
      })
    );
    const data = parseJson(out.output);
    const tips = (data.tips || []).slice(0, count).map((t) => ({
      title: String(t.title || "New angle").split(/\s+/).slice(0, 4).join(" "),
      horizontal_angle: clamp(t.horizontal_angle, 0, 360, 0),
      vertical_angle: clamp(t.vertical_angle, -30, 90, 0),
      zoom: clamp(t.zoom, 0, 10, 5),
    }));
    const ms = Date.now() - t0;
    const cost = Number(out.usage?.cost || 0);
    track(req, "direct", ms, cost);
    res.json({ tips, image_url: imageUrl, ms, cost });
  } catch (e) {
    console.error(e);
    res.status(500).json({ error: e.message });
  }
});

// ---------- 2) /api/preview: render one tip from the new viewpoint ----------

app.post("/api/preview", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, tip } = req.body;
    if (!image || !tip) return res.status(400).json({ error: "image or tip missing" });
    if (MOCK) {
      await heavy(() => sleep(1200 + Math.random() * 800));
      const ms = Date.now() - t0;
      track(req, "preview", ms);
      return res.json({ url: image, ms, mock: true });
    }
    // Waits for one of our fal slots, then uses fal's queue API (never a 429 if someone else shares the key).
    let startedAt = 0; // when fal actually began rendering (the rest of the time was spent in fal's queue)
    const { data: out } = await heavy(() => fal.subscribe(ANGLE_ENDPOINT, {
      onQueueUpdate: (u) => { if (u.status === "IN_PROGRESS" && !startedAt) startedAt = Date.now(); },
      input: {
      image_urls: [image],
      horizontal_angle: clamp(tip.horizontal_angle, 0, 360, 0),
      vertical_angle: clamp(tip.vertical_angle, -30, 90, 0),
      zoom: clamp(tip.zoom, 0, 10, 5),
      additional_prompt: "same subject, same lighting and colors, realistic smartphone photo",
      num_inference_steps: PREVIEW_STEPS,
      acceleration: "regular",
      output_format: "jpeg",
      num_images: 1,
    } }));
    const img = out.images?.[0];
    const mp = img?.width && img?.height ? (img.width * img.height) / 1e6 : 1;
    const ms = Date.now() - t0;
    const cost = mp * PRICE_PER_MP; // estimate: the endpoint does not return its cost
    if (startedAt) console.log(`  preview: waited ${((startedAt - t0) / 1000).toFixed(1)}s, rendered ${((Date.now() - startedAt) / 1000).toFixed(1)}s`);
    track(req, "preview", ms, cost);
    res.json({ url: img?.url, ms, cost });
  } catch (e) {
    console.error(e);
    res.status(500).json({ error: e.message });
  }
});

// ---------- 3) /api/live: one short creative cue for the current frame ----------

const LIVE_KINDS = ["height", "zoom", "tilt", "position", "distance", "ok"];

function livePrompt(target) {
  let goal = "Make this a better photo.";
  if (target) {
    const v = Number(target.vertical_angle ?? 0);
    const h = Number(target.horizontal_angle ?? 0);
    const z = Number(target.zoom ?? 5);
    const parts = [];
    if (v <= -10) parts.push("a LOW angle (camera near knee height, looking up)");
    else if (v >= 45) parts.push("a HIGH angle looking down");
    else if (v >= 15) parts.push("a slightly elevated angle");
    if (h >= 20 && h <= 160) parts.push("a view from the subject's right side");
    if (h >= 200 && h <= 340) parts.push("a view from the subject's left side");
    if (z >= 6.5) parts.push("tighter framing (closer)");
    if (z <= 3.5) parts.push("wider framing (further back)");
    goal = `The user wants to reach this target shot "${target.title || "target"}": ${parts.join(", ") || "same viewpoint"}. Steer them toward it.`;
  }
  return `You coach a photographer live through their phone camera. ${goal}
Give the ONE most useful next physical action, max 5 words, imperative. Examples: "Get to knee level", "Raise the phone higher", "Switch to 2x", "Step closer", "Walk left a few steps", "Subject to left third".
If the shot already looks great, use kind "ok" and cue "Looks good".
Return ONLY JSON: {"cue":"...","kind":"height|zoom|tilt|position|distance|ok","zoom":2}
Include "zoom" (0.5, 1, 2, 3 or 5) only when kind is "zoom".`;
}

const MOCK_CUES = [
  { cue: "Get to knee level", kind: "height" },
  { cue: "Switch to 2x", kind: "zoom", zoom: 2 },
  { cue: "Step closer", kind: "distance" },
  { cue: "Subject to left third", kind: "position" },
  { cue: "Looks good", kind: "ok" },
];
let mockCueIndex = 0;

app.post("/api/live", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, target } = req.body;
    if (!image) return res.status(400).json({ error: "image missing" });
    if (!tryLiveSlot()) return res.json({ skipped: true, ms: Date.now() - t0 }); // previews have priority
    try {
      if (MOCK) return await mockLive(req, res, t0);
      await realLive(req, res, t0, image, target);
    } finally {
      releaseSlot();
    }
  } catch (e) {
    console.error(e);
    res.status(500).json({ error: e.message });
  }
});

async function mockLive(req, res, t0) {
  await sleep(350 + Math.random() * 300);
  const cue = MOCK_CUES[mockCueIndex++ % MOCK_CUES.length];
  const ms = Date.now() - t0;
  track(req, "live", ms);
  return res.json({ ...cue, ms, mock: true });
}

async function realLive(req, res, t0, image, target) {
  const ask = async (url) =>
    callVision(LIVE_MODELS, {
      image_urls: [url],
      system_prompt: livePrompt(target),
      prompt: "Next cue? JSON only.",
      temperature: 0,
      max_tokens: 60,
    });
  let out;
  try {
    ({ out } = await ask(liveNeedsUpload ? await uploadDataUri(image) : image));
  } catch (e) {
    if (liveNeedsUpload || !/image|url|uri|download|fetch/i.test(e.message)) throw e;
    console.warn("data URI rejected for live frames; uploading to fal storage from now on");
    liveNeedsUpload = true;
    ({ out } = await ask(await uploadDataUri(image)));
  }
  const data = parseJson(out.output);
  const kind = LIVE_KINDS.includes(data.kind) ? data.kind : "ok";
  const cue = String(data.cue || "Looks good").split(/\s+/).slice(0, 5).join(" ");
  const zoom = kind === "zoom" ? clamp(data.zoom, 0.5, 10, undefined) : undefined;
  const ms = Date.now() - t0;
  const cost = Number(out.usage?.cost || 0);
  track(req, "live", ms, cost);
  res.json({ cue, kind, zoom, ms, cost });
}

// The app calls this on launch and shows LIVE or MOCK in its header, so nobody demos mock data by accident.
app.get("/api/health", (req, res) => {
  res.json({
    ok: true,
    mock: MOCK,
    models: { live: LIVE_MODELS[0], director: DIRECTOR_MODELS[0], preview: ANGLE_ENDPOINT, preview_steps: PREVIEW_STEPS },
    fal_slots: FAL_SLOTS,
    token_required: Boolean(APP_TOKEN),
  });
});

app.listen(PORT, () => {
  console.log(`Angle Director on http://localhost:${PORT}  ${MOCK ? "(MOCK mode: put FAL_KEY in .env for real calls)" : "(LIVE: real fal calls)"}`);
  if (!MOCK) console.log(`live=${LIVE_MODELS[0]}  director=${DIRECTOR_MODELS[0]}  previews=${ANGLE_ENDPOINT} (${PREVIEW_STEPS} steps)  fal slots=${FAL_SLOTS}`);
});

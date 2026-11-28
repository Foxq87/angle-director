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
// Pose demos: the multiple-angles model follows a pose instruction in additional_prompt (tested: "raise the right
// arm, look right" works), so no extra key permission is needed. A dedicated editor that takes {prompt, image_urls}
// (e.g. fal-ai/nano-banana/edit) can be swapped in with POSE_MODEL once the key allows it.
const POSE_ENDPOINT = process.env.POSE_MODEL || ANGLE_ENDPOINT;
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

async function callFal(endpoint, input, signal) {
  const res = await fetch(`https://fal.run/${endpoint}`, {
    method: "POST",
    headers: { Authorization: `Key ${FAL_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(input),
    signal,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${endpoint} -> ${res.status}: ${text.slice(0, 400)}`);
  return JSON.parse(text);
}

/**
 * Calls the vision router with a list of model ids; on an error that looks like "unknown model",
 * drops the failing id so later calls go straight to the one that works.
 */
async function callVision(models, input, signal) {
  let lastError;
  while (models.length) {
    try {
      return { out: await callFal(VISION_ENDPOINT, { ...input, model: models[0] }, signal), model: models[0] };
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

// Every planner/preview/pose call gets CALL_TIMEOUT_MS (60 s) from the moment the phone asks, including time
// spent waiting for a slot. Past that it is cancelled at fal, so it stops holding a slot and stops costing.
const CALL_TIMEOUT_MS = Number(process.env.CALL_TIMEOUT_MS || 60000);
class TimeoutError extends Error {}

function acquireSlot(deadline) {
  if (slotsBusy < FAL_SLOTS) {
    slotsBusy++;
    return Promise.resolve();
  }
  return new Promise((resolve, reject) => {
    let timer;
    const take = () => {
      clearTimeout(timer);
      resolve();
    };
    if (deadline) {
      timer = setTimeout(() => {
        const i = slotLine.indexOf(take);
        if (i >= 0) slotLine.splice(i, 1);
        reject(new TimeoutError("waited too long for a fal slot"));
      }, Math.max(0, deadline - Date.now()));
    }
    slotLine.push(take);
  });
}

function releaseSlot() {
  const next = slotLine.shift();
  if (next) next(); // hand the slot straight to the next heavy call
  else slotsBusy--;
}

async function heavy(fn, deadline) {
  heavyPending++;
  try {
    await acquireSlot(deadline);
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

// ---------- shoot types: people, products and views need different advice ----------

const SHOOT_TYPES = ["person", "product", "view"];
const PLAYBOOK = {
  person:
    'PERSON shoots: eyes on the upper third line, a little headroom, never crop at joints (ankles, knees, wrists), camera at chest-to-eye height (slightly lower makes people look taller), 2x for portraits (no face distortion), soft light on the face, a simple background separated from the person. You may also coach the SUBJECT\'s pose (kind "pose"), e.g. "Chin slightly down", "Turn shoulders a bit", "Relax your hands", "Weight on back leg".',
  product:
    "PRODUCT shoots (an object, food or detail): fill the frame with it, clean uncluttered background, a 45° three-quarter angle shows its shape, top-down for flat items (food, flat lays), avoid glare and harsh reflections, keep vertical edges straight, 2x compresses the background.",
  view:
    "VIEW shoots (landscape, city, architecture, interior): horizon perfectly level and on a third (never the middle), foreground interest for depth, 0.5x for wide vistas and interiors, straight verticals on buildings, step back to fit tall subjects.",
};
const typeOf = (t) => (SHOOT_TYPES.includes(t) ? t : undefined);

/** Short card title: up to 5 words, never ending on a dangling "of/the/a/and/with/to". */
function shortTitle(text, fallback) {
  const words = String(text || fallback).trim().split(/\s+/).slice(0, 5);
  while (words.length > 1 && /^(of|the|a|an|and|with|to|for|on|at|in)$/i.test(words[words.length - 1])) words.pop();
  return words.join(" ");
}

// ---------- 1) /api/direct: look at the captured photo, propose better angles (+ poses for people) ----------

function directorPrompt(count, taken, type, avoid = []) {
  const takenText = taken.length
    ? `\nThese viewpoints are ALREADY being rendered, so do not repeat or closely resemble them: ${taken
        .map((t) => `"${t.title}" (horizontal_angle ${t.horizontal_angle}, vertical_angle ${t.vertical_angle}, zoom ${t.zoom})`)
        .join("; ")}.`
    : "";
  const typeText = type
    ? `This is a "${type}" shoot. ${PLAYBOOK[type]}`
    : `First decide the shoot type: "person", "product" or "view". Use the matching advice:\n${PLAYBOOK.person}\n${PLAYBOOK.product}\n${PLAYBOOK.view}`;
  return `You are a world-class photography director. Study the photo: subject, background, light, composition.
${typeText}
Propose exactly ${count} DIFFERENT camera viewpoints that would make a clearly better photo of the same subject.${takenText}
${avoid.length ? `Recently suggested for this user (offer fresh ideas instead): ${avoid.map((t) => `"${t}"`).join(", ")}.` : ""}
Every viewpoint must be a BIG change that anyone instantly sees: orbit at least 45° (horizontal_angle 45-100 or 260-315),
or a strong height change (vertical_angle -30 to -20, or 35 to 80), or a strong distance change (zoom 7.5-10 or 0-2.5).
Small tweaks (10° turns, zoom 5 to 6) render as copies of the photo and are useless.
Each must be reachable by the photographer (walk around the subject, crouch, raise the phone, step closer or back).

Camera parameters (they drive an AI that re-renders the scene from the new viewpoint):
- horizontal_angle: 0-360. Orbit around the subject. 0 = current view, 45 = front-right three-quarter, 90 = right side, 270 = left side, 315 = front-left three-quarter. Avoid 120-240 (back views) unless the back is the point.
- vertical_angle: -30 to 90. -30 = low angle looking up, 0 = eye level, 30 = elevated, 60 = high angle, 90 = top-down.
- zoom: 0-10. 0 = wide, 5 = same distance, 10 = close-up.

Make them clearly different from each other${taken.length ? " and from the ones already rendering" : ""} (e.g. one low, one orbit, one tighter or higher).

If people are the subject ("person"), ALSO suggest exactly 3 poses for them, suited to the setting and clearly DIFFERENT from how they
stand now and from each other. Each must be a BOLD change of body position that is obvious in a photo (never subtle tweaks like "relax your
shoulders" or "weight on back leg"): e.g. arms crossed with a confident smile, hands in the hair, sitting on a step or the ground, walking
toward the camera mid-stride, leaning back against a real wall or railing, looking back over the shoulder with the body turned away,
hand on hip with the other arm relaxed, jumping. Each pose has a short title and one sentence that says exactly where the arms, hands,
legs, head and gaze go, precisely enough for an image editor. For "product" and "view", "poses" is an empty list.

Answer with ONLY valid JSON, no markdown:
{"type":"person|product|view","tips":[{"title":"2-4 words, e.g. Low hero angle","horizontal_angle":0,"vertical_angle":-25,"zoom":5}],
 "poses":[{"title":"2-4 words, e.g. Look to the right","prompt":"The person turns their head and shoulders to look to their right, hands relaxed."}]}`;
}

// ---------- make every suggested viewpoint a real, distinct change ----------
// A weak move (10° orbit, zoom 5 -> 6) renders as a copy of the photo. Tested on real photos: orbits of 45-90°,
// vertical -30/+35 and zoom 7.5+/2.5- all produce clearly new perspectives.

const signedOrbit = (h) => {
  const a = ((Number(h) % 360) + 360) % 360;
  return a > 180 ? a - 360 : a; // -180..180, + = to the subject's right
};

function moveKind(t) {
  const orbit = signedOrbit(t.horizontal_angle);
  if (Math.abs(orbit) >= 30) return orbit > 0 ? "orbit-right" : "orbit-left";
  if (t.vertical_angle <= -10) return "low";
  if (t.vertical_angle >= 20) return "high";
  if (t.zoom >= 6.5) return "closer";
  if (t.zoom <= 3.5) return "wider";
  return "none";
}

function strengthen(t) {
  let orbit = signedOrbit(t.horizontal_angle);
  let v = t.vertical_angle;
  let z = t.zoom;
  if (Math.abs(orbit) >= 10) orbit = Math.sign(orbit) * Math.min(100, Math.max(45, Math.abs(orbit)));
  else orbit = 0;
  if (v < -5) v = Math.min(v, -25);
  else if (v > 8) v = Math.max(v, 35);
  if (z > 5.5) z = Math.max(z, 7.5);
  else if (z < 4.5) z = Math.min(z, 2.5);
  return { ...t, horizontal_angle: (orbit + 360) % 360, vertical_angle: v, zoom: z };
}

const POOL = {
  person: [
    { title: "Low hero angle", horizontal_angle: 0, vertical_angle: -25, zoom: 5 },
    { title: "Three-quarter left", horizontal_angle: 315, vertical_angle: 0, zoom: 6 },
    { title: "Side profile close-up", horizontal_angle: 90, vertical_angle: 0, zoom: 7.5 },
    { title: "High and close", horizontal_angle: 0, vertical_angle: 35, zoom: 7.5 },
    { title: "Wide with the setting", horizontal_angle: 0, vertical_angle: 0, zoom: 2.5 },
  ],
  product: [
    { title: "Raised 3/4 view", horizontal_angle: 45, vertical_angle: 30, zoom: 6.5 },
    { title: "Top-down flat lay", horizontal_angle: 0, vertical_angle: 80, zoom: 6 },
    { title: "Low hero angle", horizontal_angle: 0, vertical_angle: -20, zoom: 7.5 },
    { title: "Side view", horizontal_angle: 90, vertical_angle: 10, zoom: 6 },
    { title: "Macro close-up", horizontal_angle: 0, vertical_angle: 15, zoom: 9 },
  ],
  view: [
    { title: "Wide, low horizon", horizontal_angle: 0, vertical_angle: -10, zoom: 2.5 },
    { title: "High overview", horizontal_angle: 0, vertical_angle: 40, zoom: 3 },
    { title: "Turn to the left", horizontal_angle: 315, vertical_angle: 0, zoom: 4 },
    { title: "Turn to the right", horizontal_angle: 45, vertical_angle: 0, zoom: 4 },
    { title: "Tighter detail", horizontal_angle: 0, vertical_angle: 0, zoom: 7.5 },
  ],
};

/** Strong moves only, one per kind, none repeating what's already rendering; gaps filled from the pool. */
function diversify(tips, count, taken, type) {
  const used = new Set(taken.map((t) => moveKind(strengthen({ horizontal_angle: 0, vertical_angle: 0, zoom: 5, ...t }))));
  const out = [];
  for (const t of tips.map(strengthen)) {
    const kind = moveKind(t);
    if (kind === "none" || used.has(kind)) continue;
    used.add(kind);
    out.push(t);
    if (out.length === count) return out;
  }
  for (const t of POOL[type] || POOL.person) {
    const kind = moveKind(t);
    if (used.has(kind) || taken.some((x) => x.title === t.title)) continue;
    used.add(kind);
    out.push(t);
    if (out.length === count) break;
  }
  return out;
}

const MOCK_POSES = [
  { title: "Look to the right", prompt: "The person turns their head to look to their right." },
  { title: "Hand in pocket", prompt: "The person puts one hand in a pocket and relaxes the other arm." },
  { title: "Cross your legs", prompt: "The person crosses one leg in front of the other at the ankles." },
];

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
    const avoid = Array.isArray(req.body.avoid) ? req.body.avoid.slice(0, 8).map((t) => String(t).slice(0, 40)) : [];
    const hintedType = typeOf(req.body.type); // from the app: user's choice or the live coach's best guess
    const deadline = t0 + CALL_TIMEOUT_MS;
    if (MOCK) {
      await heavy(() => sleep(600), deadline);
      const ms = Date.now() - t0;
      track(req, "direct", ms);
      const takenTitles = new Set(taken.map((t) => t.title));
      const tips = diversify(MOCK_TIPS.filter((t) => !takenTitles.has(t.title)), count, taken, hintedType || "person");
      const type = hintedType || "person";
      return res.json({ type, tips, poses: type === "person" ? MOCK_POSES : [], image_url: image, ms, mock: true });
    }
    const imageUrl = UPLOAD ? await uploadDataUri(image) : image;
    let out;
    try {
      ({ out } = await heavy(
        () =>
          callVision(
            DIRECTOR_MODELS,
            {
              image_urls: [imageUrl],
              system_prompt: directorPrompt(count, taken, hintedType, avoid),
              prompt: "Direct me. Return the JSON only.",
              temperature: 0.7,
              max_tokens: 700,
            },
            AbortSignal.timeout(Math.max(1, deadline - Date.now()))
          ),
        deadline
      ));
    } catch (e) {
      if (e instanceof TimeoutError || e.name === "TimeoutError" || e.name === "AbortError") {
        throw new TimeoutError(`Planner timed out after ${CALL_TIMEOUT_MS / 1000}s`);
      }
      throw e;
    }
    const data = parseJson(out.output);
    const type = hintedType || typeOf(data.type) || "product";
    const planned = (data.tips || []).map((t) => ({
      title: shortTitle(t.title, "New angle"),
      horizontal_angle: clamp(t.horizontal_angle, 0, 360, 0),
      vertical_angle: clamp(t.vertical_angle, -30, 90, 0),
      zoom: clamp(t.zoom, 0, 10, 5),
    }));
    const tips = diversify(planned, count, taken, type);
    const poses =
      type === "person"
        ? (data.poses || []).slice(0, 3).map((p) => ({
            title: shortTitle(p.title, "New pose"),
            prompt: String(p.prompt || p.title || "").slice(0, 300),
          }))
        : [];
    const ms = Date.now() - t0;
    const cost = Number(out.usage?.cost || 0);
    const fmt = (t) => `${t.title} (h${t.horizontal_angle} v${t.vertical_angle} z${t.zoom})`;
    console.log(`  plan: ${type} | asked ${planned.map(fmt).join(", ")} | using ${tips.map(fmt).join(", ")} | poses ${poses.map((p) => p.title).join(", ") || "-"}`);
    track(req, "direct", ms, cost);
    res.json({ type, tips, poses, image_url: imageUrl, ms, cost });
  } catch (e) {
    sendError(res, e);
  }
});

/** Mock render honouring the same 60 s rule; MOCK_RENDER_MS makes it slow on purpose to test timeouts. */
async function mockRender(t0) {
  const deadline = t0 + CALL_TIMEOUT_MS;
  const ms = Number(process.env.MOCK_RENDER_MS || 1200 + Math.random() * 1000);
  await heavy(async () => {
    if (Date.now() + ms > deadline) {
      await sleep(Math.max(0, deadline - Date.now()));
      throw new TimeoutError(`Timed out after ${CALL_TIMEOUT_MS / 1000}s (fal is busy)`);
    }
    await sleep(ms);
  }, deadline);
}

function sendError(res, e) {
  if (e instanceof TimeoutError) return res.status(504).json({ error: e.message, timeout: true });
  console.error(e);
  res.status(500).json({ error: e.message });
}

// ---------- image renders (angles and poses) ----------

/** One fal job inside our slot budget and a time limit (cancelled at fal past it). Returns fal's output. */
async function runFal(endpoint, input, t0, label, timeoutMs = CALL_TIMEOUT_MS) {
  let startedAt = 0; // when fal actually began rendering (the rest of the time was spent in fal's queue)
  let requestId;
  const deadline = t0 + timeoutMs;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), Math.max(0, deadline - Date.now()));
  let out;
  try {
    ({ data: out } = await heavy(
      () =>
        fal.subscribe(endpoint, {
          input,
          abortSignal: controller.signal,
          onEnqueue: (id) => (requestId = id),
          onQueueUpdate: (u) => {
            if (u.status === "IN_PROGRESS" && !startedAt) startedAt = Date.now();
          },
        }),
      deadline
    ));
  } catch (e) {
    if (controller.signal.aborted || e instanceof TimeoutError) {
      if (requestId) fal.queue.cancel(endpoint, { requestId }).catch(() => {}); // stop it at fal too
      console.warn(`  ${label}: cancelled after ${((Date.now() - t0) / 1000).toFixed(0)}s (${startedAt ? "was rendering" : "still queued"})`);
      throw new TimeoutError(`Timed out after ${timeoutMs / 1000}s (fal is busy)`);
    }
    throw e;
  } finally {
    clearTimeout(timer);
  }
  if (startedAt) {
    console.log(`  ${label}: waited ${((startedAt - t0) / 1000).toFixed(1)}s, rendered ${((Date.now() - startedAt) / 1000).toFixed(1)}s`);
  }
  return out;
}

/** One image render (angles, poses). Returns {url, cost}. */
async function renderImage(endpoint, input, t0, label) {
  const out = await runFal(endpoint, input, t0, label);
  const img = out.images?.[0];
  const mp = img?.width && img?.height ? (img.width * img.height) / 1e6 : 1;
  return { url: img?.url, cost: mp * PRICE_PER_MP }; // estimate: these endpoints don't return their cost
}

// ---------- 2) /api/preview: render one tip from the new viewpoint ----------

app.post("/api/preview", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, tip } = req.body;
    if (!image || !tip) return res.status(400).json({ error: "image or tip missing" });
    if (MOCK) {
      await mockRender(t0);
      const ms = Date.now() - t0;
      track(req, "preview", ms);
      return res.json({ url: image, ms, mock: true });
    }
    // Waits for one of our fal slots, then uses fal's queue API (never a 429 if someone else shares the key).
    const { url, cost } = await renderImage(
      ANGLE_ENDPOINT,
      {
        image_urls: [image],
        horizontal_angle: clamp(tip.horizontal_angle, 0, 360, 0),
        vertical_angle: clamp(tip.vertical_angle, -30, 90, 0),
        zoom: clamp(tip.zoom, 0, 10, 5),
        additional_prompt: "same subject, same lighting and colors, realistic smartphone photo",
        num_inference_steps: PREVIEW_STEPS,
        acceleration: "regular",
        output_format: "jpeg",
        num_images: 1,
      },
      t0,
      "preview"
    );
    const ms = Date.now() - t0;
    track(req, "preview", ms, cost);
    res.json({ url, ms, cost });
  } catch (e) {
    sendError(res, e);
  }
});

// ---------- 2b) /api/pose: the same person, same camera, in a suggested pose (a demo to show the subject) ----------

app.post("/api/pose", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, pose } = req.body;
    if (!image || !pose?.prompt) return res.status(400).json({ error: "image or pose missing" });
    if (MOCK) {
      await mockRender(t0);
      const ms = Date.now() - t0;
      track(req, "pose", ms);
      return res.json({ url: image, ms, mock: true });
    }
    const edit = `The person changes pose: ${pose.prompt} The new pose must be clearly different from the original photo. Keep the same person, face, hair, clothes, background and lighting. Realistic photo.`;
    const input =
      POSE_ENDPOINT === ANGLE_ENDPOINT
        ? {
            image_urls: [image],
            horizontal_angle: 0, // camera stays put: only the person changes
            vertical_angle: 0,
            zoom: 5,
            additional_prompt: edit,
            num_inference_steps: PREVIEW_STEPS,
            acceleration: "regular",
            output_format: "jpeg",
            num_images: 1,
          }
        : { prompt: edit, image_urls: [image], num_images: 1, output_format: "jpeg" };
    const { url, cost } = await renderImage(POSE_ENDPOINT, input, t0, "pose");
    const ms = Date.now() - t0;
    track(req, "pose", ms, cost);
    res.json({ url, ms, cost });
  } catch (e) {
    sendError(res, e);
  }
});

// ---------- 4) Stories: a 5 s vertical (9:16) video made from one photo ----------
// Step 1 (/api/story/plan): Gemini looks at the photo and picks the camera move that suits it (pan toward the
// side with more interest, tilt up to the sky, push in on a face, turntable a product, reveal the view around a
// person) and writes the video prompt. Step 2 (/api/story/render): H3 Max turns the photo into the clip.
// The phone sends a 9:16 crop (H3 Max's video takes the shape of the input image).

// First model the key may use wins: standard H3 Max, else the Turbo variant (a 403 moves on to the next).
const VIDEO_MODELS = [process.env.VIDEO_MODEL || "minimax/h3-max/image-to-video", "minimax/h3-max-turbo/image-to-video"];
const VIDEO_RESOLUTION = process.env.VIDEO_RESOLUTION || "768P";
const VIDEO_SECONDS = 5;
const VIDEO_PRICE_PER_S = { "480P": 0.05, "768P": 0.08, "1080P": 0.16 }; // H3 Max standard rates (fal page, Nov 2026)
const VIDEO_TIMEOUT_MS = Number(process.env.VIDEO_TIMEOUT_MS || 150000);
const STORY_MOVES = ["pan-left", "pan-right", "tilt-up", "tilt-down", "push-in", "pull-out", "orbit-left", "orbit-right",
  "fly-forward", "crane-up", "reveal"];

// How fast the camera should feel, per shoot type. Scenery used to come out as a slow drift; it now gets an
// energetic move that covers real distance in 5 s. People and products stay smooth (speed distorts faces and labels).
const STORY_PACE = {
  view: "Dynamic, energetic camera movement that covers real distance within the 5 seconds, confident and steady like a gimbal or a drone, with strong parallax between foreground and background. Not a slow drift.",
  person: "Smooth, steady gimbal motion with a clear sense of movement; the person stays sharp and undistorted.",
  product: "Smooth, steady, premium motion; the product's shape and any text stay exact.",
};

function storyPlanPrompt(type) {
  return `You are an AI cinematographer turning ONE photo into a 5-second vertical (9:16) Instagram story clip.
${type ? `The user says this is a "${type}" shoot.` : 'First decide the shoot type: "person", "product" or "view".'}
Design the SINGLE BEST camera movement for THIS exact situation, from the photo's composition and content.

Moves and when to use them:
- tilt-up (BOTTOM TO TOP): waterfalls, tall buildings, monuments, trees, cliffs; start low, sweep up to the top or the sky.
- tilt-down (TOP TO BOTTOM): high viewpoints, stairs, a view descending onto a valley, a street or a table.
- pan-left / pan-right: wide streets, coastlines, skylines, landscapes; sweep TOWARD the side with the most interest
  (light, a path, the horizon opening up), never off the subject.
- fly-forward: a drone-like flight forward, low over the foreground (water, a road, a field, a path) toward the main
  feature, which grows large in frame.
- crane-up: the camera rises vertically from near the ground, over the foreground, revealing the whole scene below.
- orbit-left / orbit-right: a curved arc around a subject: a person, a statue, a car, a product, a plate of food.
- push-in: emotional portraits, hero objects, doorways and alleys; a steady dolly forward.
- pull-out: start close on the subject and pull back fast to reveal the environment around it.
- reveal: start on a foreground element (a branch, a rock, a wall) and move past it to reveal the scene.

Pace by type:
- view (landscape, city, architecture): DYNAMIC. Prefer fly-forward, crane-up, a fast sweeping pan with foreground
  parallax, a tilt up a tall feature, or a pull-out reveal. The move must cover real ground in 5 s: say how far it
  travels (e.g. "sweeps the full width of the bay", "flies from the rocks to the base of the falls"). Use words like
  swift, sweeping, soaring, rising, gliding fast. NEVER use slow, gentle, subtle, slight or drift.
  Make the scene alive too: water rushing, clouds moving, leaves in the wind, traffic, birds.
  If a person is in the view, keep them in frame the whole time: orbit around them, or pull out fast from them to
  reveal the view; their face and body stay natural.
- person (portrait or selfie): a confident push-in toward the face or an arc around the person; natural motion
  (hair in the wind, a blink, a small smile). Keep the face and body undistorted and fully recognisable.
- product (an object, food, a detail): a turntable orbit around it, or a smooth push-in to its best detail;
  clean, steady, premium.

Answer with ONLY valid raw JSON, no markdown:
{"type":"person|product|view","move":"${STORY_MOVES.join("|")}","title":"2-4 words, e.g. Soaring crane up",
 "prompt":"2-3 sentences for the video model: the exact camera move, its direction and how far it travels, what moves in the scene, the mood. Keep the exact same real place, lighting and subject. One continuous shot, no cuts, no text."}`;
}

const MOCK_STORIES = [
  { type: "view", move: "fly-forward", title: "Fly-in to the falls", prompt: "A swift drone flight forward low over the rocks toward the waterfall." },
  { type: "person", move: "push-in", title: "Hero push-in", prompt: "The camera pushes in steadily toward the person's face." },
  { type: "product", move: "orbit-left", title: "Turntable orbit", prompt: "The camera orbits around the product." },
];
let mockStoryIndex = 0;

app.post("/api/story/plan", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image } = req.body;
    if (!image) return res.status(400).json({ error: "image missing" });
    const hinted = typeOf(req.body.type);
    if (MOCK) {
      await heavy(() => sleep(500), t0 + CALL_TIMEOUT_MS);
      const plan = MOCK_STORIES[mockStoryIndex++ % MOCK_STORIES.length];
      track(req, "story-plan", Date.now() - t0);
      return res.json({ ...plan, type: hinted || plan.type, image_url: image, ms: Date.now() - t0, mock: true });
    }
    const imageUrl = await uploadDataUri(image); // reused by the render call
    const deadline = t0 + CALL_TIMEOUT_MS;
    const { out } = await heavy(
      () =>
        callVision(
          DIRECTOR_MODELS,
          { image_urls: [imageUrl], system_prompt: storyPlanPrompt(hinted), prompt: "Plan the clip. JSON only.", temperature: 0.6, max_tokens: 400 },
          AbortSignal.timeout(Math.max(1, deadline - Date.now()))
        ),
      deadline
    );
    const data = parseJson(out.output);
    const plan = {
      type: hinted || typeOf(data.type) || "view",
      move: STORY_MOVES.includes(data.move) ? data.move : "push-in",
      title: shortTitle(data.title, "Story"),
      prompt: String(data.prompt || "").slice(0, 600) || "The camera pushes in steadily. Photorealistic, one continuous shot.",
    };
    plan.prompt += " " + STORY_PACE[plan.type]; // the render step only sees the prompt, so the pace travels with it
    const ms = Date.now() - t0;
    const cost = Number(out.usage?.cost || 0);
    console.log(`  story plan: ${plan.type} | ${plan.move} | ${plan.title} | ${plan.prompt.slice(0, 120)}`);
    track(req, "story-plan", ms, cost);
    res.json({ ...plan, image_url: imageUrl, ms, cost });
  } catch (e) {
    sendError(res, e);
  }
});

app.post("/api/story/render", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, prompt } = req.body;
    if (!image || !prompt) return res.status(400).json({ error: "image or prompt missing" });
    if (MOCK) {
      await mockRender(t0);
      track(req, "story", Date.now() - t0);
      return res.json({ url: null, poster: image, ms: Date.now() - t0, mock: true }); // the app animates the still
    }
    const input = {
      prompt: `${prompt} Vertical 9:16 framing kept throughout. Photorealistic, one continuous shot, no cuts, no text.`,
      image_url: await uploadDataUri(image),
      duration: VIDEO_SECONDS,
      resolution: VIDEO_RESOLUTION,
      prompt_expansion_mode: "balanced",
    };
    let out;
    for (;;) {
      try {
        out = await runFal(VIDEO_MODELS[0], input, t0, `story (${VIDEO_MODELS[0]})`, VIDEO_TIMEOUT_MS);
        break;
      } catch (e) {
        const blocked = e.status === 403 || /does not have access/i.test(String(e.body?.detail || e.message));
        if (!blocked || VIDEO_MODELS.length === 1) throw e;
        console.warn(`  key can't use ${VIDEO_MODELS[0]}; using ${VIDEO_MODELS[1]} from now on`);
        VIDEO_MODELS.shift();
      }
    }
    const ms = Date.now() - t0;
    const cost = VIDEO_SECONDS * (VIDEO_PRICE_PER_S[VIDEO_RESOLUTION] ?? 0.08); // estimate from the list price
    track(req, "story", ms, cost);
    res.json({ url: out.video?.url, ms, cost });
  } catch (e) {
    sendError(res, e);
  }
});

// ---------- 3) /api/live: one short creative cue for the current frame ----------

const LIVE_KINDS = ["height", "zoom", "tilt", "position", "distance", "pose", "ok"];

function livePrompt(target, ctx = {}) {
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
  const hint = typeOf(ctx.type_hint);
  const typeLine = hint
    ? ctx.forced
      ? `The user says this is a "${hint}" shoot: use that type.`
      : `The phone's own detector guesses "${hint}"; correct it if the frame clearly says otherwise.`
    : "";
  const zoom = Number(ctx.zoom) || 1;
  const zooms = Array.isArray(ctx.zooms) && ctx.zooms.length ? ctx.zooms.join(", ") : "0.5, 1, 2";
  const last = ctx.last_cue ? `The last cue shown was "${ctx.last_cue}": repeat it only if it is still clearly the biggest problem.` : "";
  return `You coach a photographer live through their phone camera. ${goal}
First decide the shoot type: "person" (people are the subject), "product" (an object, food or detail up close) or "view" (landscape, city, architecture, interior). ${typeLine}
Then give the ONE most useful next action FOR THAT TYPE, max 5 words, imperative.
${PLAYBOOK.person}
${PLAYBOOK.product}
${PLAYBOOK.view}
The camera is at ${zoom}x; available zooms: ${zooms}. Never suggest the zoom already in use. ${last}
If the shot already looks great for its type, use kind "ok" and cue "Looks good".
Return ONLY JSON: {"type":"person|product|view","cue":"...","kind":"height|zoom|tilt|position|distance|pose|ok","zoom":2}
Include "zoom" only when kind is "zoom".`;
}

const MOCK_CUES = [
  { type: "person", cue: "Chin slightly down", kind: "pose" },
  { type: "person", cue: "Switch to 2x", kind: "zoom", zoom: 2 },
  { type: "product", cue: "Fill the frame", kind: "distance" },
  { type: "view", cue: "Horizon on lower third", kind: "tilt" },
  { type: "person", cue: "Looks good", kind: "ok" },
];
let mockCueIndex = 0;

app.post("/api/live", async (req, res) => {
  const t0 = Date.now();
  try {
    const { image, target, context } = req.body;
    if (!image) return res.status(400).json({ error: "image missing" });
    if (!tryLiveSlot()) return res.json({ skipped: true, ms: Date.now() - t0 }); // previews have priority
    try {
      if (MOCK) return await mockLive(req, res, t0, context || {});
      await realLive(req, res, t0, image, target, context || {});
    } finally {
      releaseSlot();
    }
  } catch (e) {
    console.error(e);
    res.status(500).json({ error: e.message });
  }
});

async function mockLive(req, res, t0, ctx) {
  await sleep(350 + Math.random() * 300);
  const forced = ctx.forced && typeOf(ctx.type_hint);
  const pool = forced ? MOCK_CUES.filter((c) => c.type === forced || c.kind === "ok") : MOCK_CUES;
  let cue = pool[mockCueIndex++ % pool.length];
  if (forced) cue = { ...cue, type: forced };
  const ms = Date.now() - t0;
  track(req, "live", ms);
  return res.json({ ...cue, ms, mock: true });
}

async function realLive(req, res, t0, image, target, ctx) {
  const ask = async (url) =>
    callVision(LIVE_MODELS, {
      image_urls: [url],
      system_prompt: livePrompt(target, ctx),
      prompt: "Next cue? JSON only.",
      temperature: 0,
      max_tokens: 80,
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
  const type = ctx.forced && typeOf(ctx.type_hint) ? ctx.type_hint : typeOf(data.type);
  const ms = Date.now() - t0;
  const cost = Number(out.usage?.cost || 0);
  track(req, "live", ms, cost);
  res.json({ type, cue, kind, zoom, ms, cost });
}

// The app calls this on launch and shows LIVE or MOCK in its header, so nobody demos mock data by accident.
app.get("/api/health", (req, res) => {
  res.json({
    ok: true,
    mock: MOCK,
    models: { live: LIVE_MODELS[0], director: DIRECTOR_MODELS[0], preview: ANGLE_ENDPOINT, pose: POSE_ENDPOINT, video: VIDEO_MODELS[0], preview_steps: PREVIEW_STEPS },
    fal_slots: FAL_SLOTS,
    call_timeout_s: CALL_TIMEOUT_MS / 1000,
    token_required: Boolean(APP_TOKEN),
  });
});

app.listen(PORT, () => {
  console.log(`Angle Director on http://localhost:${PORT}  ${MOCK ? "(MOCK mode: put FAL_KEY in .env for real calls)" : "(LIVE: real fal calls)"}`);
  if (!MOCK) console.log(`live=${LIVE_MODELS[0]}  director=${DIRECTOR_MODELS[0]}  previews=${ANGLE_ENDPOINT} (${PREVIEW_STEPS} steps)  fal slots=${FAL_SLOTS}`);
});

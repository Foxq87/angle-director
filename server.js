// Angle Director: tiny backend that keeps the fal key off the phone and the browser.
// Run:  FAL_KEY=xxxx node server.js     (or MOCK=1 node server.js to test the UI for free)

import express from "express";
import { fal } from "@fal-ai/client";

const PORT = process.env.PORT || 3000;
const FAL_KEY = process.env.FAL_KEY;
const MOCK = process.env.MOCK === "1" || !FAL_KEY;

// Models (see README for why each one was picked). Override any of them with env vars.
const VISION_ENDPOINT = "openrouter/router/vision";
const DIRECTOR_MODEL = process.env.DIRECTOR_MODEL || "google/gemini-3.8-flash"; // smarter, runs once per photo
const LIVE_MODEL = process.env.LIVE_MODEL || "google/gemini-3.1-flash-lite"; // fastest/cheapest, runs every ~3.5 s
const ANGLE_ENDPOINT = "fal-ai/qwen-image-edit-2511-multiple-angles";
const PREVIEW_STEPS = Number(process.env.PREVIEW_STEPS || 20); // model default is 28; fewer = faster
const PRICE_PER_MP = 0.035; // multiple-angles list price, used to estimate preview cost
// Upload the captured photo to fal storage once, then reuse the URL for the director + 3 previews.
const UPLOAD = process.env.UPLOAD !== "0";

if (FAL_KEY) fal.config({ credentials: FAL_KEY });

const app = express();
app.use(express.json({ limit: "15mb" }));
app.use(express.static("public"));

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

// ---------- 1) /api/direct: look at the captured photo, propose 3 better angles ----------

const DIRECTOR_PROMPT = `You are a world-class photography director. Study the photo: subject, background, light, composition.
Propose exactly 3 DIFFERENT camera viewpoints that would make a clearly better photo of the same subject.
Each must be reachable by the photographer (walk around the subject, crouch, raise the phone, step closer or back).

Camera parameters (they drive an AI that re-renders the scene from the new viewpoint):
- horizontal_angle: 0-360. Orbit around the subject. 0 = current view, 45 = front-right three-quarter, 90 = right side, 270 = left side, 315 = front-left three-quarter. Avoid 120-240 (back views) unless the back is the point.
- vertical_angle: -30 to 90. -30 = low angle looking up, 0 = eye level, 30 = elevated, 60 = high angle, 90 = top-down.
- zoom: 0-10. 0 = wide, 5 = same distance, 10 = close-up.

Make the 3 clearly different from each other (e.g. one low, one orbit, one tighter or higher).
Answer with ONLY valid JSON, no markdown:
{"tips":[{"title":"2-4 words, e.g. Low hero angle","horizontal_angle":0,"vertical_angle":-25,"zoom":5}]}`;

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
    if (MOCK) {
      await sleep(600);
      const ms = Date.now() - t0;
      track(req, "direct", ms);
      return res.json({ tips: MOCK_TIPS, image_url: image, ms, mock: true });
    }
    const imageUrl = UPLOAD ? await uploadDataUri(image) : image;
    const out = await callFal(VISION_ENDPOINT, {
      model: DIRECTOR_MODEL,
      image_urls: [imageUrl],
      system_prompt: DIRECTOR_PROMPT,
      prompt: "Direct me. Return the JSON only.",
      temperature: 0.4,
      max_tokens: 300,
    });
    const data = parseJson(out.output);
    const tips = (data.tips || []).slice(0, 3).map((t) => ({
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
      await sleep(1200 + Math.random() * 800);
      const ms = Date.now() - t0;
      track(req, "preview", ms);
      return res.json({ url: image, ms, mock: true });
    }
    const out = await callFal(ANGLE_ENDPOINT, {
      image_urls: [image],
      horizontal_angle: clamp(tip.horizontal_angle, 0, 360, 0),
      vertical_angle: clamp(tip.vertical_angle, -30, 90, 0),
      zoom: clamp(tip.zoom, 0, 10, 5),
      additional_prompt: "same subject, same lighting and colors, realistic smartphone photo",
      num_inference_steps: PREVIEW_STEPS,
      acceleration: "regular",
      output_format: "jpeg",
      num_images: 1,
    });
    const img = out.images?.[0];
    const mp = img?.width && img?.height ? (img.width * img.height) / 1e6 : 1;
    const ms = Date.now() - t0;
    const cost = mp * PRICE_PER_MP; // estimate: the endpoint does not return its cost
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
    if (MOCK) {
      await sleep(350 + Math.random() * 300);
      const cue = MOCK_CUES[mockCueIndex++ % MOCK_CUES.length];
      const ms = Date.now() - t0;
      track(req, "live", ms);
      return res.json({ ...cue, ms, mock: true });
    }
    const out = await callFal(VISION_ENDPOINT, {
      model: LIVE_MODEL,
      image_urls: [image],
      system_prompt: livePrompt(target),
      prompt: "Next cue? JSON only.",
      temperature: 0,
      max_tokens: 60,
    });
    const data = parseJson(out.output);
    const kind = LIVE_KINDS.includes(data.kind) ? data.kind : "ok";
    const cue = String(data.cue || "Looks good").split(/\s+/).slice(0, 5).join(" ");
    const zoom = kind === "zoom" ? clamp(data.zoom, 0.5, 10, undefined) : undefined;
    const ms = Date.now() - t0;
    const cost = Number(out.usage?.cost || 0);
    track(req, "live", ms, cost);
    res.json({ cue, kind, zoom, ms, cost });
  } catch (e) {
    console.error(e);
    res.status(500).json({ error: e.message });
  }
});

app.listen(PORT, () => {
  console.log(`Angle Director on http://localhost:${PORT}  ${MOCK ? "(MOCK mode: set FAL_KEY for real calls)" : ""}`);
  if (!MOCK) console.log(`director=${DIRECTOR_MODEL}  live=${LIVE_MODEL}  previews=${ANGLE_ENDPOINT} (${PREVIEW_STEPS} steps)`);
});

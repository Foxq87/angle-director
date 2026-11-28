# Angle Director

**A camera that directs your photo shoot.** While you frame, it coaches you live with short cues ("Get to knee level", "Switch to 2x", "Level the horizon"). After you take a photo, tap **✨ Generate better angles**: an AI picks 3 better viewpoints and **renders what your shot would look like from each one**. Tap a preview and it becomes a ghost over the live camera, and the coach steers you until your view matches it.

Other camera assistants say "move up". Angle Director shows you the better photo before you take it.

Built for the fal Generative Media Hackathon (Istanbul, Nov 2026), Dev track.

```
iPhone (SwiftUI)                                 server.js (holds FAL_KEY)                 fal
─────────────────                                ─────────────────────────                 ───
CoreMotion + Vision, 10 Hz, on-device ──┐
  level · tilt · subject size/placement │  cue pill (debounced, one cue at a time)
                                        │
384px frame every ~3.5 s ──────────────────▶ POST /api/live ────────▶ openrouter/router/vision (Gemini Flash-Lite)
                                                                       → {cue, kind, zoom}
Shutter → photo → "Generate better angles"
  1024px photo ────────────────────────────▶ POST /api/direct ──────▶ upload to fal storage (once)
                                                                    ─▶ openrouter/router/vision (Gemini Flash)
                                                                       → 3 × {title, horizontal_angle, vertical_angle, zoom}
  3 previews in parallel ──────────────────▶ POST /api/preview ×3 ──▶ fal-ai/qwen-image-edit-2511-multiple-angles
Tap a preview → ghost overlay + target-aware cues (/api/live gets the target angles)
```

## Models and why

| Step | Model | Why this one | Latency | Cost |
|---|---|---|---|---|
| Level, tilt, subject position and size (10 Hz) | **Apple CoreMotion + Vision** on the phone (horizon, face and human rectangles, attention saliency) | Instant and free. Geometry problems don't need a cloud model, and a 10 Hz loop can't wait for a network round trip | ~0 ms | $0 |
| Live creative cue (every ~3.5 s, only when the scene changed) | `openrouter/router/vision` → **`google/gemini-3.1-flash-lite`** | The fastest and cheapest current Gemini vision model. One 384 px frame, temperature 0, `max_tokens` 60, strict JSON | target < 1.5 s | ≈ $0.0003 per call |
| Plan 3 better angles (once per photo) | `openrouter/router/vision` → **`google/gemini-3.8-flash`** | Runs once, so we can afford a smarter model for composition. It returns numbers that feed the angle model 1:1 | ~2–4 s | ≈ $0.002 |
| Render each new viewpoint (3 in parallel) | **`fal-ai/qwen-image-edit-2511-multiple-angles`** | Takes exact `horizontal_angle`, `vertical_angle` and `zoom`, so the director's plan maps directly to a picture. 20 steps with `acceleration: regular` for speed | target < 15 s for all 3 | $0.035/MP ≈ $0.028 each at 768×1024 |

**Per "Generate better angles": ≈ $0.09.** **Live coaching: ≈ $0.005 per minute.** The server logs latency and cost for every call, keeps a running total per app session (`GET /api/stats`), and the app shows it in the header.

Swap models without code changes: `LIVE_MODEL`, `DIRECTOR_MODEL`, `PREVIEW_STEPS` env vars.

## Run

```bash
npm install
npm run mock                     # free: every endpoint answers with canned data, no fal calls
FAL_KEY=your_key npm start       # real models
npm run smoke -- photo.jpg       # hits /api/live, /api/direct and 3 × /api/preview, prints latency and cost
```

**iOS app:** see [ios/README-iOS.md](ios/README-iOS.md). Short version: `cd ios && xcodegen`, open `AngleDirector.xcodeproj`, set your team, run on an iPhone, then set the server URL with the gear button. The Simulator works too: it plays a synthetic scene in place of the camera, so all UI work can happen without a phone.

**Web prototype:** `public/index.html` is served at http://localhost:3000. It is an older version of the flow, kept as a fallback.

## Keys

`FAL_KEY` lives only in the server's environment. The app and the browser never see it, and nothing in this repo contains a key.

## API

| Endpoint | Body | Returns |
|---|---|---|
| `POST /api/live` | `{image, target?}` | `{cue, kind, zoom?, ms, cost}`; `kind` ∈ `height, zoom, tilt, position, distance, ok` |
| `POST /api/direct` | `{image}` | `{tips: [{title, horizontal_angle, vertical_angle, zoom}] ×3, image_url, ms, cost}` |
| `POST /api/preview` | `{image, tip}` | `{url, ms, cost}` |
| `GET /api/stats` | header `x-session-id` | calls, cost and latency per route for that session |

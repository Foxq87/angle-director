# Angle Director

**A camera that directs your photo shoot.** While you frame, it coaches you live with short cues ("Get to knee level", "Switch to 2x", "Level the horizon"). After you take a photo, tap **✨ Generate better angles**: an AI picks 3 better viewpoints and **renders what your shot would look like from each one**. Tap a preview and it becomes a ghost over the live camera, and the coach steers you until your view matches it.

Other camera assistants say "move up". Angle Director shows you the better photo before you take it.

**It knows what you're shooting.** A chip under the cue shows Portrait, Product or Scenery (detected live, or set it yourself), and both the live cues and the suggested angles follow that type's playbook: headroom and 2x for people, fill-the-frame and a raised 3/4 view for products, a dead-level horizon and foreground depth for scenery.

**It suggests poses.** For portraits, a Poses tab shows the *same person* in 3 suggested poses (e.g. "Look over your shoulder", "Hand in pocket"), rendered by fal from your photo. Tap one to show it full screen to your subject. Previews can be tucked away while they render.

**Fast by design.** Planning and rendering start the moment you press the shutter, so the previews are usually ready by the time you open the photo. The server enforces big, distinct camera moves (45°+ orbits, strong low/high angles, real zoom changes) because small tweaks render as copies of the photo. Tap the photo thumbnail to compare any preview with your shot (drag the divider), or pick "Match this angle".

**It makes 5 s Instagram stories.** Under the shutter, swipe or tap PHOTO / VIDEO. In Video mode, take a photo and tap **Make a 5 s story**: Gemini reads the scene and picks the camera move that suits it (pan left or right toward the interesting side, tilt up a waterfall or a tower, push in on a person, orbit a product, pull back to reveal a person in the landscape), the phone crops the photo to 9:16 around the subject, and fal's **MiniMax H3 Max** image-to-video renders the clip. Share it straight to Instagram or save it to Photos. The flip button (bottom right) switches to the front camera for selfies.

**Nothing is lost, nothing hangs.** Every generation (photo, angles, poses) is kept in an in-app library (the four-square button; never written to your photo gallery), including results that arrive after you've moved on to a newer photo. Any render that takes longer than 60 s is cancelled at fal so it stops holding a slot and stops costing; its card offers "Tap to retry".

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
| Live creative cue (every ~3.5 s, only when the scene changed) | `openrouter/router/vision` → **`google/gemini-3.1-flash-lite`** | The fastest and cheapest current Gemini vision model. One 384 px frame, temperature 0, `max_tokens` 60, strict JSON | measured 1.1–1.7 s warm | $0.00033 per call (measured) |
| Plan 3 better angles (once per photo) | `openrouter/router/vision` → **`google/gemini-2.5-flash`** | Smarter than Flash-Lite at composition, and it returns numbers that feed the angle model 1:1. The newer 3.5/3.8 Flash only run in reasoning mode on fal: slower, and rejected without it | measured 4.5 s | $0.00055 (measured) |
| Pose demos for portraits (3, on demand) | **`fal-ai/qwen-image-edit-2511-multiple-angles`** with the camera kept still and the pose in `additional_prompt` | Follows pose instructions well (tested) and needs no extra key permission; set `POSE_MODEL` to a dedicated editor such as `fal-ai/nano-banana/edit` if your key allows it | ~10–60 s each (fal load) | $0.011 each at 640 px |
| 5 s story: pick the camera move (Video mode, on demand) | `openrouter/router/vision` → **`google/gemini-2.5-flash`** | Looks at the 9:16 frame and the shoot type, returns `{move, title, prompt}` | measured 13.6 s | $0.0004 |
| 5 s story: render the clip | **`minimax/h3-max-turbo/image-to-video`** (standard `minimax/h3-max/image-to-video` first if the key allows it; set `VIDEO_MODEL`) | Keeps the input's 9:16 shape, follows camera-move prompts, 5 s at 768P | measured 4.5–5 s render | $0.40 per clip at 768P |
| Render each new viewpoint (3 via fal's queue) | **`fal-ai/qwen-image-edit-2511-multiple-angles`** | Takes exact `horizontal_angle`, `vertical_angle` and `zoom`, so the director's plan maps directly to a picture. 10 steps (default 28) with `acceleration: regular`: about 3× faster with no visible loss | measured ~12 s each; 2 run at once on our account, so the 3rd lands at ~30 s | $0.017 each at 768 px (measured) |

**Generate is scheduled around fal's per-account limit (2 requests at once):** a "Low hero angle" preview starts the moment you tap, while Gemini plans 2 other angles; the server hands its 2 fal slots to the planner and previews first and skips cloud cues until they finish (the phone's own cues keep running). Measured: first card 9.5 s instead of 21 s, all three 36 s instead of 54 s, zero "limit reached" errors. Render time itself depends on fal's load: the same 640 px preview took 9 s, 36 s and 68 s within ten minutes on hackathon day.

**Per "Generate better angles": ≈ $0.035 (measured, 640 px photos).** **Live coaching: ≈ $0.006 per minute.** The server logs latency and cost for every call, keeps a running total per app session (`GET /api/stats`), and the app shows it in the header.

Swap models without code changes: `LIVE_MODEL`, `DIRECTOR_MODEL`, `PREVIEW_STEPS` env vars.

## Run

```bash
npm install
cp .env.example .env             # paste your fal key into .env (gitignored)
npm start                        # real models (falls back to MOCK when no key is set)
npm run mock                     # free: every endpoint answers with canned data, no fal calls
npm run smoke -- photo.jpg       # hits /api/live, /api/direct and 3 × /api/preview, prints latency and cost
scripts/demo.sh --install        # server + https tunnel + build, install and launch on a plugged-in iPhone
```

**Live demo on an iPhone:** see [DEMO.md](DEMO.md).

**iOS app:** see [ios/README-iOS.md](ios/README-iOS.md). Short version: `cd ios && xcodegen`, open `AngleDirector.xcodeproj`, set your team, run on an iPhone, then set the server URL with the gear button. The Simulator works too: it plays a synthetic scene in place of the camera, so all UI work can happen without a phone.

**Web prototype:** `public/index.html` is served at http://localhost:3000. It is an older version of the flow, kept as a fallback.

## Keys

`FAL_KEY` lives only in the server's environment. The app and the browser never see it, and nothing in this repo contains a key.

## API

| Endpoint | Body | Returns |
|---|---|---|
| `POST /api/live` | `{image, target?, context: {type_hint, forced, zoom, zooms, last_cue}}` | `{type, cue, kind, zoom?, ms, cost}`; `type` ∈ `person, product, view`; `kind` ∈ `height, zoom, tilt, position, distance, pose, ok` |
| `POST /api/direct` | `{image, count?, taken?, type?}` | `{type, tips: [{title, horizontal_angle, vertical_angle, zoom}], poses: [{title, prompt}] (people only), image_url, ms, cost}` |
| `POST /api/preview` | `{image, tip}` | `{url, ms, cost}` |
| `POST /api/pose` | `{image, pose: {title, prompt}}` | `{url, ms, cost}`: the same person in that pose |
| `POST /api/story/plan` | `{image, type?}` (9:16 jpeg) | `{type, move, title, prompt, image_url, ms, cost}`; `move` ∈ `pan-left, pan-right, tilt-up, tilt-down, push-in, pull-out, orbit-left, orbit-right, reveal` |
| `POST /api/story/render` | `{image, prompt}` | `{url, ms, cost}`: a 5 s mp4 |
| `GET /api/stats` | header `x-session-id` | calls, cost and latency per route for that session |
| `GET /api/health` | | `{ok, mock, models}`; the app shows LIVE / MOCK / OFFLINE from it |

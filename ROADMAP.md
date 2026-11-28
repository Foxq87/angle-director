# Angle Director: 6-hour plan (2 people)

**Starting point (done):** the server implements the new spec (`/api/live`, simplified `/api/direct`, preview pipeline, cost log, MOCK mode). The iOS app compiles and runs in the Simulator with the full flow in MOCK mode: always-on cues, shutter → "Generate better angles" → 3 previews → ghost + target-aware cues. **None of it has run on a real iPhone or with real fal models yet.** That is the first hour.

## Scope

**Must ship (the demo script):**
1. Live cues within a second of opening, changing as the phone moves: on-device level/tilt/composition plus a cloud creative cue.
2. Photo → pop-up → 3 previews with latency badges.
3. Tap preview → ghost → cues steer toward it → final photo.
4. MOCK mode end to end; README with models, reasons and cost per step; public repo; 5-minute video.

**Should:** cue quality tuned on real scenes, horizontal-angle direction verified, preview set under 15 s, ghost match score calibrated (or hidden).

**One stretch, only if checkpoint 3 is green:** pick ONE from the list at the bottom.

**Won't:** web prototype updates, accounts, Android, history or gallery, onboarding.

## Who does what

- **A, iOS (owns the iPhone + Xcode):** device bring-up, cue feel (thresholds, debounce, haptics), camera and zoom, ghost UX, screen recordings.
- **B, server + models + story (owns the fal key):** model checks, prompts, latency and cost, README, demo script and voiceover, submission.

Work on `main` with small commits; A touches `ios/`, B touches `server.js`, `scripts/`, the docs. No merge conflicts that way.

## Timeline

| Time | A (iOS) | B (server / fal) | Checkpoint |
|---|---|---|---|
| **0:00–0:40** | Set the signing team, run on the iPhone. Check camera permission, the lens switch at 0.5/1/2/3x, the roll sign (tilt right → "Level the horizon", the indicator stays level), elevation (point at the floor → "Tilt up"), and the Vision boxes (eye button) on a real person | Claim credits, `FAL_KEY=… npm start`, `npm run smoke -- photo.jpg` on a real photo of a person. **Verify:** (1) both Gemini ids work through `openrouter/router/vision`, (2) data URIs work in `image_urls` (if not, set `UPLOAD=1` and also upload in `/api/live`), (3) which way `horizontal_angle` 45 vs 315 rotates: render both and fix the prompt wording. Start the tunnel or share the LAN IP | **C1 (0:40): the phone talks to the real server** and gets real cues |
| **0:40–2:00** | Tune cues on real scenes: thresholds, `minShow`, cue priority, make sure "Switch to 2x" is tappable and switches lens. Fix anything that feels jumpy | Tune `/api/live`: latency (< 1.5 s, try `google/gemini-2.5-flash-lite` if 3.1 is slower), cue usefulness, 5-word limit. Tune `/api/direct` (3 really different angles). Preview: 20 vs 28 steps, quality vs time. Note the numbers for the README | **C2 (2:00): demo steps 1–3 work on the phone with real models** |
| **2:00–3:30** | Ghost UX: calibrate the match % (log distances at "same view" vs "different view") or hide it; target-aware tilt; card polish; error states (server offline → on-device cues keep going) | Target-aware `/api/live` prompt (target −20° → "Get to knee level"). Then the stretch, if C2 was on time | **C3 (3:30): feature freeze.** Only bug fixes after this |
| **3:30–4:30** | Bug bash outdoors and indoors, 2–3 subjects. **Record backup clips** of every demo step (screen recording + a second phone filming) | Same, from the cost and latency side: check `/api/stats` numbers, confirm MOCK mode still works, README draft | **C4: a full demo run with no crash, twice** |
| **4:30–5:30** | Record the final screen capture of the demo | Write the voiceover, edit the video (≤ 5 min), finish the README (models, why, cost per step, run steps), make the repo public, check it has no keys (`git log -p \| grep -i key`) | **C5: video exported, repo public** |
| **5:30–6:00** | Buffer | Submit at tally.so/r/ArBEEz. Open every link in a private window | **Done** |

If you're behind at a checkpoint, cut from the bottom of the priority list in the spec: target-aware cues, then cloud cues (on-device cues alone still make a demo), never the photo → previews flow.

## Demo video (≤ 5:00)

| Time | Content |
|---|---|
| 0:00–0:25 | Problem: people don't know where to stand. Camera apps say "move up"; we **show** the better shot |
| 0:25–2:30 | Live: open the app → cues → take a photo → Generate → 3 previews appear (point at the latency badges) → tap → ghost → follow the cues → final shot next to the first one |
| 2:30–3:45 | **Models and why** (this is where the "use of generative media" score is won): the hybrid design (on-device 10 Hz vs cloud every 3.5 s), Flash-Lite for live vs Flash for planning, the multi-angle model because its inputs are exactly the planner's outputs. Show the cost header: ≈ $0.005/min live, ≈ $0.09 per generate |
| 3:45–4:30 | Engineering: debounce and priority, scene-change throttling, one upload reused for 4 calls, key only on the server, MOCK mode |
| 4:30–5:00 | What's next + close |

## Risks and fallbacks

| Risk | Fallback |
|---|---|
| Hackathon Wi-Fi isolates devices | cloudflared tunnel, or the phone's hotspot for the Mac |
| Live cue > 1.5 s | 2.5-flash-lite, a 320 px frame, a shorter prompt; on-device cues hide the gap anyway |
| Previews > 15 s | `PREVIEW_STEPS=12`, 768 px input (`maxSide` in `DirectorViewModel.generate`) |
| A model id isn't accepted by fal's router | `LIVE_MODEL=… DIRECTOR_MODEL=…` env vars; try `google/gemini-2.5-flash` / `-flash-lite` |
| Live demo fails on stage | Recorded clips from 3:30–4:30, and MOCK mode |
| Credits run low | Live costs pennies; previews are the cost. Use MOCK for UI work |

## Stretch options (pick at most one)

1. **"Show me the walk" clip (best fit for the judging):** generate a 3–5 s video from the photo you took to the chosen preview, so the user sees the camera move. Use first/last-frame or keyframes-to-video (FLUX 3 Max keyframes, or H3 Max image-to-video with camera controls; ask fal Agent which supports first+last frame). ~3–5 s to generate, ≈ $0.19–0.28 per clip. Play it in the card on long-press.
2. **Spoken cues:** `AVSpeechSynthesizer` on the device (free, instant). A cloud TTS adds latency for no gain here, which is itself a good trade-off to mention in the video.
3. **Before/after card:** a shareable image of your first photo next to the final one (`ImageRenderer`), with the cost of the session.

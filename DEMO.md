# Real iPhone demo: runbook

## One-time setup (about 10 minutes)

1. **Accept Apple's license agreement.** Signing is blocked until you do: sign in at developer.apple.com/account and accept the updated Program License Agreement banner. Only the account holder can do this.
2. **fal key:** `cp .env.example .env`, then paste your key from fal.ai/dashboard/keys. `.env` is gitignored.
3. **iPhone:** plug it in with a cable, unlock it, tap "Trust this computer", and turn on **Settings → Privacy & Security → Developer Mode** (the phone restarts once).
4. **Check signing once in Xcode** (optional, gives clearer errors): `open ios/AngleDirector.xcodeproj` → target → Signing & Capabilities → Team = your team. The bundle id is `com.foxq87.angledirector`.

## Every demo: one command

```bash
scripts/demo.sh --install
```

This starts the server with real fal models, opens an https tunnel, builds the app with that tunnel URL baked in, installs it on the plugged-in iPhone and launches it. Keep the terminal open: it shows every call with its latency and cost. Ctrl-C stops everything.

- On the phone, the header badge must say **LIVE** (green). **MOCK** means no key was loaded; **OFFLINE** means the phone can't reach the server. A new tunnel hostname can take up to a minute to resolve, and the app re-checks every 4 s.
- First launch asks for Camera (allow), Photos "add only" (allow, so shots are saved), and maybe Local Network.
- Without `--install` (app already on the phone): the tunnel URL is copied to the Mac clipboard. On the phone: gear button → long-press the field → Paste (Universal Clipboard) → Save.
- Free rehearsal: `scripts/demo.sh mock --install`.

## Pre-flight (10 minutes before you present)

1. `npm run smoke -- ~/Pictures/some-person.jpg`: one real photo of a person through every endpoint, about $0.05. Every line should say 200. Measured on our key: live cue 1.1–1.7 s (the first call after a pause can take 3–14 s), planner 4.5 s, previews ~12 s each, all 3 by ~30 s (our account runs 2 at a time; ask fal staff to raise the concurrency limit).
2. **Check which way the angle turns:** open the "45° side" preview URL from the smoke output. If the camera went to the subject's left instead of right, the side labels are mirrored. Tell the team; it's a one-line prompt fix in `server.js`.
3. On the phone: badge LIVE; tilt the phone → "Level the horizon"; point at the floor → "Tilt up slightly"; a cue with a ✦ sparkle came from the cloud model.
4. Do the whole flow once (below) and keep that photo: it's your backup.
5. Mirror the phone to the projector: QuickTime Player → File → New Movie Recording → arrow next to the record button → choose your iPhone (cable). Also start a recording of that window as a backup clip.

## The demo (about 2 minutes on stage)

1. **Open the app, point it at a person** (a teammate, 1.5–3 m away, good light, plain background). The chip under the cue says "Portrait · auto" (point at a cup: "Product"; at the view: "Scenery"); tap it to set the type yourself. Cues appear at once and change as you move: tilt → "Level the horizon", too far → "Switch to 2x" (tap the pill: it switches lens).
2. **Take a photo** → it's saved → the **"✨ Generate better angles"** pop-up appears. Tap it.
3. **3 previews arrive** in parallel, each with its latency badge ("Low hero angle", "45° side", …). Say: "These were rendered by fal's multi-angle model from my photo, under 2 cents each." The "Low hero angle" card lands first; the other two follow. Render time swings with fal's load (9–70 s per card on hackathon day), so do a warm-up Generate right before you present, and have the backup clip ready.
4. **Portrait? Open the Poses tab:** the same person in 3 suggested poses. Tap one and turn the phone around: "show this to your subject". Then back to Angles.
5. **Tap a preview** → it becomes a ghost over the camera. Drag the slider to fade it. The cues now steer toward that target (e.g. a low-angle target → "Get to knee level", "Tilt up slightly").
6. **Move until it matches, take the final photo.** Show the first and final shots in the Photos app if there's time.
7. Point at the header: "about 5 cents for everything you just saw."

## Always-on server (fixes "OFFLINE" for good)

The Mac is a fragile server: it idle-sleeps (this one after 1 minute), a quick tunnel gets a new address every restart, and a server started from a Claude session stops when the session ends. The fix is a cloud server with a fixed https address. The app tries the Mac's server first and **fails over to the cloud server in about 4 s**, and switches back when the Mac returns.

1. Push the repo to GitHub (public is fine: keys and the app token are gitignored).
2. render.com → New → **Blueprint** → pick the repo. It reads `render.yaml` (Node, `npm start`, health check `/api/health`, **Starter** plan; the free plan sleeps and takes ~1 min to wake).
3. In the service's Environment, set **`FAL_KEY`** (your fal key) and **`APP_TOKEN`** (copy the value from your local `.env`; it's also in `ios/.app-token`).
4. Copy the service URL (e.g. `https://angle-director.onrender.com`) into `API_CLOUD_URL` in `ios/project.yml`, run `cd ios && xcodegen`, then press Run in Xcode.
5. Settings (gear) in the app shows which server it's **Using**.

Railway works the same way with no config file: New Project → Deploy from GitHub → add the two variables.

**The app token:** with `APP_TOKEN` set, every `/api` call except `/api/health` needs the `x-app-token` header, so nobody who finds the URL can spend your fal credits. The iOS build embeds it from `ios/.app-token` (gitignored). The old web prototype in `public/` doesn't send it.

**Local mode without the cloud:** run `scripts/demo.sh` in your own Terminal, not through Claude. It keeps the Mac awake while the server runs (`caffeinate`). Don't close the lid.

## If something goes wrong

| Problem | Do this |
|---|---|
| Badge OFFLINE | With the cloud server set up the app fails over by itself. Without it: is `scripts/demo.sh` still running and the Mac awake? A new tunnel needs ~30 s for DNS; after restarting the script, press Run in Xcode again (new tunnel address) |
| Venue Wi-Fi blocks everything | Turn on the iPhone's Personal Hotspot, connect the Mac to it, rerun `scripts/demo.sh --install` |
| Previews slow | `PREVIEW_STEPS=8` in `.env`, restart the script. Do one warm-up Generate before going on stage |
| A model id rejected | The server falls back automatically (see the terminal). Or set `LIVE_MODEL` / `DIRECTOR_MODEL` in `.env` |
| Bad scene or lighting | Photo button (top right) → pick your backup photo → Generate |
| Nothing works | `scripts/demo.sh mock --install`, and say it's showing recorded behavior. Or play the backup clip |

## Getting good previews from real photos

- One clear subject (a person, a statue, a product on a table), filling about a third of the frame.
- Plain background, even light. Busy scenes confuse the angle model.
- Modest moves render best: orbits up to ~45°, vertical −25° to +35°. The director prompt already prefers these.
- Portrait orientation only; the app is locked to it.

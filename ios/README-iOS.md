# Angle Director: SwiftUI iOS app

The app talks only to `server.js`, which holds the fal key.

## Setup (5 minutes)

1. **Server** on the Mac:
   ```bash
   npm install && npm run mock        # or: FAL_KEY=your_key npm start
   ```
2. **Project:** `AngleDirector.xcodeproj` is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen). After adding files or changing settings, run `cd ios && xcodegen`. Don't edit the `.xcodeproj` by hand.
3. **Signing:** open the project → target → Signing & Capabilities → pick your team. If the bundle id is taken, change `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml` and regenerate.
4. **Run on an iPhone** (the Simulator has no camera, but it plays a synthetic scene so the UI and network flow still work).
5. **Point the app at the server:** tap the gear button, paste the URL, Save. Options:
   - Same Wi-Fi: `http://<your-mac-LAN-IP>:3000`. Lowest latency, and allowed by `NSAllowsLocalNetworking`.
   - Anything else: an https tunnel, `cloudflared tunnel --url http://localhost:3000` (`brew install cloudflared`) or `npx localtunnel --port 3000`.
   - Simulator: the default `http://localhost:3000` works as is.

Portrait only. Info.plist (generated from `project.yml`) already has the camera, photo-library-add and local-network strings.

## Build from the command line

```bash
cd ios && xcodegen
xcodebuild -project AngleDirector.xcodeproj -scheme AngleDirector \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

## Files

| File | What it does |
|---|---|
| `CameraManager.swift` | AVFoundation session on the triple / dual-wide virtual camera (so 0.5x/1x/2x/3x switch lenses), a ~10 Hz portrait frame stream, photo capture, and the Simulator's synthetic scene |
| `FrameAnalyzer.swift` | Vision (horizon, faces, humans, saliency) → `SceneGeometry`; 8×8 luma signature for scene-change detection; CoreMotion roll and camera elevation |
| `LiveCoach.swift` | Always-on cue engine: priority rules, cloud cue throttling (3.5 s, one in flight, only on scene change), debounce (≥1.5 s per cue), haptics, experimental ghost match score |
| `DirectorViewModel.swift` | Shutter → save → "Generate better angles" → `/api/direct` → 3 parallel `/api/preview` → ghost selection |
| `APIClient.swift` | Server calls, JSON models, image and frame encoders, running cost |
| `ContentView.swift` | Camera UI: cue pill, zoom row, preview cards, ghost overlay, level indicator, debug overlay (eye button), settings |

## Tuning knobs

All in `LiveCoach.swift`: `cloudInterval`, `minShow`, `persistFor`, `sceneChangeThreshold`, and the thresholds in `candidate(now:)` / `compositionCue()` (roll > 10° is urgent, > 3.5° is mild, subject area < 4% → zoom or step closer). Console lines starting with `[coach]` show every cue change.

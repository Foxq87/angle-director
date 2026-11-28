# Demo video plan (5:00 max, aim for 4:40)

**One line to remember:** other camera apps say "move up". Angle Director *shows you* the better photo before you take it, coaches you into it, and turns your shot into a 5 s Instagram story.

The judges score **creativity, implementation quality and use of generative media**. Every segment below shows at least one of the three, and the on-screen latency and cost numbers prove the implementation is real.

## Roles (two people)

- **A, operator and voice:** holds the iPhone, runs the app, says the lines.
- **B, subject and editor:** is the person in the portrait and in the scenery story, films the B-roll on a second phone, then edits.

## Setup before recording (15 min)

1. On the Mac, `scripts/demo.sh` is running and the Mac stays awake. In the app the badge says **LIVE** (green).
2. iPhone: Do Not Disturb on, brightness up, battery above 50 %, portrait lock on.
3. Clean the library so the badge count looks tidy: long-press old entries → Delete.
4. **Warm-up:** do one Generate and one story off camera. fal is faster once warm, and you get a backup of each.
5. Recording: **iPhone screen recording** (Control Center → Record, long-press → Microphone on, so A's voice is recorded live). B films over A's shoulder on a second phone for the real-world shots.
6. Budget: about 5 Generates ($0.04 each) + 3 stories ($0.40 each) ≈ **$1.50**.

## Shot list

| Time | Segment | What's on screen | A says (roughly) |
|---|---|---|---|
| **0:00–0:15** | Cold open | A finished scenery story playing full screen (from the warm-up), B in the frame | "This was one photo. Ten seconds ago it was a still." |
| **0:15–0:35** | The idea | B-roll: A framing B, unsure where to stand | "Phone cameras tell you to move up or level the horizon. We built a camera that *shows* you the better photo, then walks you into it. It's Angle Director." |
| **0:35–1:15** | Live coaching | Point at B: the chip says **Portrait**. Tilt the phone → "Level the horizon". Step back → "Switch to 2x", tap the pill, the lens switches. Point at a cup → **Product**; at the view → **Scenery**: the cues change | "It knows what you're shooting. Geometry runs on the phone with Vision at 10 frames a second, free. Every few seconds Gemini Flash-Lite on fal adds a creative cue: about a third of a cent each." |
| **1:15–2:05** | Better angles | Shoot B. The tray fills with 3 angles ("Low hero angle", "45° side", …) with their time badges, **while the camera stays live** | "The moment I press the shutter, Gemini plans three better viewpoints and fal's Qwen multiple-angles model renders what *my* photo would look like from each one. About 2 cents a preview." |
| **2:05–2:30** | Compare and poses | Tap the thumbnail → drag the before/after divider. Poses tab → tap a pose → turn the phone to B | "Compare any angle with my shot. For people it also suggests poses: the same person, rendered in the pose, to show your subject." |
| **2:30–3:00** | Match the ghost | Tap an angle → it becomes a ghost over the camera. Move until **Match 80 %+**, shoot the final photo | "Pick one and it becomes a ghost. The coach steers me until my view matches, and I take the real photo." |
| **3:00–3:55** | 5 s story | Swipe to **VIDEO**. Frame a view with B in it, shoot, tap **Make a 5 s story**. Back on the camera, the Stories tray shows it rendering (cut the wait). Tap it: it plays. Share → Instagram in the share sheet | "Video mode turns a photo into a 9:16 story. Gemini reads the scene and picks the camera move: a fly-in, a crane up, a sweep toward the interesting side, keeping the person in frame. MiniMax H3 Max on fal renders 5 seconds in about 5 seconds. Forty cents, ready for Instagram." |
| **3:55–4:10** | Selfie | Flip button → front camera, B takes a selfie, the chip says Portrait | "Flip for selfies; the cues follow." |
| **4:10–4:25** | Library | Four-square button: every photo with its angles, poses and stories | "Everything you generate stays in the app, not your gallery, even renders that finish after you've moved on." |
| **4:25–4:45** | Under the hood | Screen grab of the README model table and the diagram, or the server terminal with the latency and cost lines | "Four fal models, each picked for its job. The key never leaves our server, and every call is logged with its latency and cost." |
| **4:45–5:00** | Close | The cold-open story again, or the before/after of B's first and final photos | "Angle Director: see the better shot, then take it." |

## Editing

- **Cut every wait.** Keep the first second of each spinner so it's honest, then jump to the result. Never speed up the camera's live cues; they're fast already.
- **Add captions** for model names and numbers when they appear: *Gemini 3.1 Flash-Lite · 1.3 s · $0.0003*, *Qwen multiple-angles · 12 s · $0.017*, *H3 Max · 5 s · $0.40*.
- Music low under the voice, and quiet during the story clip so it lands.
- Export 1080p vertical or horizontal (vertical fits the app better), under 5:00.

## Fallbacks while recording

| Problem | Do this |
|---|---|
| A render takes over 30 s | Keep recording, cut it in the edit. A render that hits 60 s is cancelled; tap its card to retry |
| Badge OFFLINE | Check `scripts/demo.sh` is still running on the Mac. If you restarted it, press Run in Xcode again (new tunnel address) |
| A story looks wrong (warped person, odd move) | Tap "Make another story" in the photo viewer; the planner picks again. Or use the warm-up story |
| Bad light or busy background | Move B in front of a plain wall or open sky; one clear subject filling about a third of the frame |

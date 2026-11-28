import { fal } from "@fal-ai/client";
import fs from "node:fs";

// API Key
const falKey = process.env.FAL_KEY ||
    JSON.parse(fs.readFileSync("./FAL_KEY.json", "utf8"));
fal.config({ credentials: falKey });

const DIRECTOR_SYSTEM_PROMPT = `You are an AI Photography Coach (like Google Pixel Camera Coach).
Analyze the user's current camera frame, identify the photography CASE (e.g. "portrait", "food_tabletop", "architecture_city", "product_object", "pet", "landscape_street"), and propose 3 clearly different, physically achievable alternative angles that improve the photo while keeping the real background consistent.

Angle Parameter Rules for the generator:
- horizontal_angle: integer 0..360 where 0 = front, 30..60 = step right, 300..330 = step left. Keep strictly within [0..60] or [300..360] so the background stays realistic and doesn't distort.
- vertical_angle: integer -30..60 where -30..-25 = strong low-angle looking up, 0 = eye-level, 40..60 = strong high-angle looking down. Avoid weak middle values like -10 or +15.
- zoom: integer 2..9 where 5 = current distance, 7..9 = step closer / close-up, 2..3 = step back / wider view.
- qwen_prompt: short description of the angle shift while explicitly preserving the exact same background, lighting, and environment.

Spread Rule (No two suggestions may have near values!):
- Suggestion 1: Strong LOW vertical angle (-30 to -25).
- Suggestion 2: Strong HIGH vertical angle (40 to 60) with a different zoom from Suggestion 1.
- Suggestion 3: Clear SIDE horizontal shift (35..60 or 300..325, on the opposite side of Suggestions 1 & 2) with a contrasting zoom (2..3 wide or 8..9 close-up).
- Ensure at least 30° difference in horizontal OR vertical angle between every pair of suggestions.

Respond ONLY with valid raw JSON (no markdown fences) matching this exact schema:
{
  "scene_case": "string",
  "scene_analysis": "1 short sentence about current framing",
  "suggestions": [
    {
      "id": "opt_1",
      "title": "2-4 word badge title",
      "horizontal_angle": 320,
      "vertical_angle": -30,
      "zoom": 7,
      "qwen_prompt": "low angle perspective looking up, keeping the exact same background and natural lighting",
      "coach_steps": {
        "instruction": "Short human guidance, e.g. Step 2 paces left, crouch low, tilt camera up",
        "move_horizontal_deg": -40,
        "tilt_vertical_deg": -30,
        "zoom_delta": 2
      }
    }
  ]
}`;

function parseJsonOutput(rawText) {
    const start = rawText.indexOf("{");
    const end = rawText.lastIndexOf("}");
    if (start === -1 || end === -1) {
        throw new Error(`Invalid JSON from vision model: ${rawText}`);
    }
    return JSON.parse(rawText.slice(start, end + 1));
}

export async function inspireMe(imageBlob) {
    const sourceImageUrl = await fal.storage.upload(imageBlob);
    console.log("1. Uploaded local image to:", sourceImageUrl);

    const visionRes = await fal.subscribe("openrouter/router/vision", {
        input: {
            model: "google/gemini-3.0-flash-preview-09-2025",
            system_prompt: DIRECTOR_SYSTEM_PROMPT,
            prompt: "Analyze this camera frame and generate 3 case-specific angle suggestions.",
            image_urls: [sourceImageUrl]
        }
    });

    const plan = parseJsonOutput(visionRes.data.output);
    console.log(`2. Detected case: "${plan.scene_case}" -> Generating ${plan.suggestions.length} angles in parallel...`);

    const options = await Promise.all(
        plan.suggestions.map(async (item) => {
            const genRes = await fal.subscribe("fal-ai/qwen-image-edit-2511-multiple-angles", {
                input: {
                    image_urls: [sourceImageUrl],
                    horizontal_angle: item.horizontal_angle,
                    vertical_angle: item.vertical_angle,
                    zoom: item.zoom,
                    prompt: item.qwen_prompt
                }
            });

            return {
                ...item,
                preview_url: genRes.data.images[0].url
            };
        })
    );

    return {
        source_url: sourceImageUrl,
        scene_case: plan.scene_case,
        scene_analysis: plan.scene_analysis,
        options
    };
}

const ASSIST_SYSTEM_PROMPT = `You are a real-time Camera Coach guiding a user to match a target camera angle.
You will receive 3 images in order:
- Image 1: ORIGINAL starting frame (where the user started — if Image 3 still looks like Image 1's angle, score MUST be <= 35).
- Image 2: TARGET generated perspective (the angle and framing the user wants to achieve).
- Image 3: CURRENT LIVE camera frame from the user.

Compare Image 3's camera angle, vertical elevation, horizontal viewpoint, and subject scale/zoom against Image 2 (ignoring minor AI lighting/texture differences in Image 2).

Scoring & Action Rules:
- 0..35: User hasn't moved much from Image 1 yet, or moved the wrong way.
- 36..65: Moving in the right direction, needs clear adjustment.
- 66..79: Close! Needs a small fine-tuning nudge.
- 80..100: Perspective, angle, and framing closely match Image 2! Set primary_direction to "HOLD_STEADY".

Choose primary_direction from ONLY:
"MOVE_LEFT" | "MOVE_RIGHT" | "TILT_UP" | "TILT_DOWN" | "STEP_CLOSER" | "STEP_BACK" | "HOLD_STEADY"

Respond ONLY with raw JSON:
{
  "match_score": 84,
  "primary_direction": "HOLD_STEADY",
  "secondary_direction": null,
  "coach_tip": "Hold steady! Perfect low-angle match.",
  "trigger_auto_capture": true
}`;

export async function assistMatch({ liveImageBlob, sourceUrl, targetPreviewUrl, targetSteps }) {
    const liveUrl = await fal.storage.upload(liveImageBlob);

    const visionRes = await fal.subscribe("openrouter/router/vision", {
        input: {
            model: "google/gemini-2.5-flash",
            system_prompt: ASSIST_SYSTEM_PROMPT,
            prompt: `Target camera delta from original: horizontal ${targetSteps.move_horizontal_deg}°, vertical ${targetSteps.tilt_vertical_deg}°, zoom delta ${targetSteps.zoom_delta}. Evaluate Image 3 (live) vs Image 1 (original) and Image 2 (target).`,
            image_urls: [sourceUrl, targetPreviewUrl, liveUrl],
            max_tokens: 180
        }
    });

    const data = parseJsonOutput(visionRes.data.output);
    const score = Math.max(0, Math.min(100, Number(data.match_score) || 0));

    return {
        match_score: score,
        primary_direction: score >= 80 ? "HOLD_STEADY" : data.primary_direction,
        secondary_direction: score >= 80 ? null : (data.secondary_direction || null),
        coach_tip: data.coach_tip,
        trigger_auto_capture: score >= 80,
        auto_capture_hold_ms: 800
    };
}

const VIDEO_DIRECTOR_SYSTEM_PROMPT = `You are an AI Cinematography Coach.
Analyze the user's current camera frame, identify the scene CASE (e.g. "portrait", "food_tabletop", "architecture_city", "product_object", "pet", "landscape_street"), and design the SINGLE BEST 3-5 second handheld smartphone camera movement for this exact situation.

Choose movement_type based on the scene situation:
- "BOTTOM_TO_TOP": tall buildings, monuments, trees, full-body hero reveals (tilt/pedestal up from low to high)
- "TOP_TO_BOTTOM": high viewpoints, stairs, tabletop food reveal descending to side view
- "LEFT_TO_RIGHT": wide streets, landscapes, interiors, group scenes (smooth pan/truck left to right)
- "RIGHT_TO_LEFT": wide scenes where visual interest leads from right to left
- "ORBIT_ARC": portraits, products, cars, statues, coffee/food plates (smooth curved arc around the subject)
- "PUSH_IN": emotional portraits, hero objects, doorways/alleys (steady forward dolly push-in)
- "PULL_BACK": dramatic reveal starting on subject and pulling back to show environment

Rules:
- duration: number between 4 and 5 (seconds).
- video_prompt: Clear, realistic single-shot camera movement instruction for an image-to-video model. Describe ONLY smooth real-world camera motion (e.g. "Smooth handheld gimbal shot tilting steadily from bottom to top..."), natural parallax, and keeping the exact same real environment, lighting, and subject consistent with zero cuts or surreal effects.
- angles: specify start and end relative angles (in degrees) so the app can coach the user how to record this clip.

Respond ONLY with valid raw JSON (no markdown fences):
{
  "scene_case": "architecture_city",
  "title": "Bottom-to-Top Hero Tilt",
  "movement_type": "BOTTOM_TO_TOP",
  "duration": 4,
  "video_prompt": "Smooth steady handheld camera tilt from bottom to top, gradually revealing the upper structure against the sky, natural parallax, consistent real-world lighting and environment, single continuous shot",
  "angles": {
    "start_horizontal_deg": 0,
    "end_horizontal_deg": 0,
    "start_vertical_deg": -20,
    "end_vertical_deg": 35,
    "zoom_delta": 0
  },
  "coach_instruction": "Hold phone steady at chest height, tilt slightly down, then slowly sweep upward over 4 seconds."
}`;

export async function inspireVideo(imageBlob, existingSourceUrl = null) {
    const sourceImageUrl = existingSourceUrl || await fal.storage.upload(imageBlob);
    console.log("1. Source image for video:", sourceImageUrl);

    // 1. Ask Vision Director to decide situation-based movement, angles, and video prompt
    const visionRes = await fal.subscribe("openrouter/router/vision", {
        input: {
            model: "google/gemini-2.5-flash",
            system_prompt: VIDEO_DIRECTOR_SYSTEM_PROMPT,
            prompt: "Analyze this scene and design the best 3-5 second camera movement video suggestion.",
            image_urls: [sourceImageUrl]
        }
    });

    const videoPlan = parseJsonOutput(visionRes.data.output);
    const duration = Math.max(3, Math.min(5, Number(videoPlan.duration) || 4));
    console.log(
        `2. Video Director chose "${videoPlan.movement_type}" (${duration}s): ${videoPlan.title}`
    );

    // 2. Generate the 3-5s preview video using minimax/h3-max/image-to-video
    const videoRes = await fal.subscribe("minimax/h3-max/image-to-video", {
        input: {
            image_url: sourceImageUrl,
            prompt: videoPlan.video_prompt,
            duration,
            resolution: "768P"
        },
        logs: true
    });

    return {
        source_url: sourceImageUrl,
        ...videoPlan,
        duration,
        video_url: videoRes.data.video.url
    };
}

const buffer = fs.readFileSync("./test.jpeg");
const result = await inspireVideo(new Blob([buffer], { type: "image/jpeg" }));
console.log(JSON.stringify(result, null, 2));

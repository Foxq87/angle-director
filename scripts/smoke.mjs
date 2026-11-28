// Smoke test every endpoint against a running server with a real photo.
// Usage: node scripts/smoke.mjs path/to/photo.jpg [http://localhost:3000]
import { readFileSync } from "node:fs";

const [file, base = "http://localhost:3000"] = process.argv.slice(2);
if (!file) {
  console.error("usage: node scripts/smoke.mjs photo.jpg [server-url]");
  process.exit(1);
}
const image = "data:image/jpeg;base64," + readFileSync(file).toString("base64");
const envToken = (() => {
  try {
    return readFileSync(".env", "utf8").match(/^APP_TOKEN=(.*)$/m)?.[1]?.trim();
  } catch {
    return undefined;
  }
})();
const token = process.env.APP_TOKEN || envToken || "";
const headers = { "content-type": "application/json", "x-session-id": "smoke-" + Date.now(), "x-app-token": token };

async function post(path, body) {
  const t0 = Date.now();
  const res = await fetch(base + path, { method: "POST", headers, body: JSON.stringify(body) });
  const json = await res.json();
  console.log(`${path}  ${res.status}  ${Date.now() - t0}ms  cost=${json.cost ?? "-"}`);
  if (!res.ok) console.log("   ", json.error);
  return json;
}

const live = await post("/api/live", { image });
console.log("   cue:", live.cue, `[${live.kind}]`, live.zoom ?? "");

const plan = await post("/api/direct", { image });
for (const t of plan.tips ?? []) console.log("   tip:", t);

const target = plan.tips?.[0];
if (target) {
  const steered = await post("/api/live", { image, target });
  console.log(`   cue toward "${target.title}":`, steered.cue, `[${steered.kind}]`);
  const t0 = Date.now();
  const previews = await Promise.all((plan.tips ?? []).map((tip) => post("/api/preview", { image: plan.image_url || image, tip })));
  console.log(`3 previews in parallel: ${Date.now() - t0}ms`);
  previews.forEach((p, i) => console.log(`   ${plan.tips[i].title}: ${String(p.url).slice(0, 100)}`));
}
console.log("session totals:", await (await fetch(base + "/api/stats", { headers })).json());

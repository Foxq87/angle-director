#!/usr/bin/env bash
# One command for the iPhone demo.
#
#   scripts/demo.sh              real fal models (needs FAL_KEY in .env)
#   scripts/demo.sh mock         canned data, no credits
#   scripts/demo.sh --install    also build + install + launch on the USB/Wi-Fi-paired iPhone,
#   scripts/demo.sh mock --install   with this run's tunnel URL baked in as the app's default server
#
# Env: PORT (3000), TEAM (signing team id; auto-detected from your Apple Development cert), DEVICE (iPhone UDID).
set -euo pipefail
cd "$(dirname "$0")/.."

MODE=live
INSTALL=0
for arg in "$@"; do
  case "$arg" in
    mock) MODE=mock ;;
    --install) INSTALL=1 ;;
    *) echo "unknown argument: $arg"; exit 1 ;;
  esac
done
PORT=${PORT:-3000}
mkdir -p logs

say() { printf '\n\033[1;33m▶ %s\033[0m\n' "$*"; }

# --- 1. key check -------------------------------------------------------------
if [[ $MODE == live ]]; then
  if ! grep -qE '^FAL_KEY=.{20,}' .env 2>/dev/null || grep -q 'paste-your-fal-key-here' .env; then
    echo "No real FAL_KEY in .env. Run:  cp .env.example .env  and paste your key (fal.ai/dashboard/keys)."
    echo "Or run the free version:  scripts/demo.sh mock"
    exit 1
  fi
fi
[[ -d node_modules ]] || { say "npm install"; npm install --silent; }

# --- 2. server ----------------------------------------------------------------
if lsof -ti "tcp:$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "Port $PORT is busy (an old server?). Stop it first:  kill \$(lsof -ti tcp:$PORT -sTCP:LISTEN)"
  exit 1
fi
say "Starting server ($MODE) on :$PORT"
if [[ $MODE == mock ]]; then MOCK=1 node server.js >logs/server.log 2>&1 & else MOCK=0 node server.js >logs/server.log 2>&1 & fi
SERVER_PID=$!
TUNNEL_PID=""
# Keep the Mac from idle-sleeping while the server runs (sleep kills the server and the tunnel for the phone).
caffeinate -i -w $SERVER_PID &
cleanup() { kill $SERVER_PID ${TUNNEL_PID:-} 2>/dev/null || true; }
trap cleanup EXIT INT TERM

for _ in $(seq 1 30); do curl -fs "http://localhost:$PORT/api/health" >/dev/null && break; sleep 0.3; done
curl -fs "http://localhost:$PORT/api/health" || { echo "server did not start:"; cat logs/server.log; exit 1; }
echo

# --- 3. https tunnel ------------------------------------------------------------
URL=""
if command -v cloudflared >/dev/null; then
  say "Opening https tunnel (cloudflared)"
  cloudflared tunnel --no-autoupdate --url "http://localhost:$PORT" >logs/tunnel.log 2>&1 &
  TUNNEL_PID=$!
  for _ in $(seq 1 40); do
    URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' logs/tunnel.log | head -1 || true)
    [[ -n $URL ]] && break
    sleep 0.5
  done
  if [[ -n $URL ]]; then
    # Check through public DNS: asking the local resolver too early caches a "not found" for the new
    # hostname (on a Personal Hotspot that cache is the iPhone's own).
    HOST=${URL#https://}
    OK=0
    for _ in $(seq 1 40); do
      IP=$(dig +short @1.1.1.1 "$HOST" 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true)
      if [[ -n $IP ]] && curl -fs -m 5 --resolve "$HOST:443:$IP" "$URL/api/health" >/dev/null 2>&1; then OK=1; break; fi
      sleep 1
    done
    [[ $OK == 1 ]] && echo "Tunnel answers: $URL" || echo "(tunnel not answering yet; see logs/tunnel.log)"
  else
    echo "cloudflared gave no URL; see logs/tunnel.log"
  fi
else
  echo "cloudflared not installed (brew install cloudflared); use the LAN URL below."
fi

LAN_IP=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)
APP_URL=${URL:-http://$LAN_IP:$PORT}
# Xcode device builds read this file, so pressing Run in Xcode also points the app here.
printf '%s' "$APP_URL" > ios/.server-url

# --- 4. optional: build + install on the iPhone ---------------------------------
if [[ $INSTALL == 1 ]]; then
  DEVICE=${DEVICE:-$(xcrun devicectl list devices 2>/dev/null | awk '/physical/ && !/unavailable/' | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}|[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}' | head -1 || true)}
  TEAM=${TEAM:-$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | grep -oE 'OU ?= ?[A-Z0-9]{10}' | grep -oE '[A-Z0-9]{10}$' || true)}
  if [[ -z $DEVICE ]]; then
    echo "No connected iPhone found (plug it in, unlock it, trust this Mac). Skipping install."
  elif [[ -z $TEAM ]]; then
    echo "No signing team found; set TEAM=XXXXXXXXXX. Skipping install."
  else
    say "Building for iPhone $DEVICE (team $TEAM), default server $APP_URL"
    (cd ios && xcodegen -q && xcodebuild -project AngleDirector.xcodeproj -scheme AngleDirector \
      -destination "id=$DEVICE" -derivedDataPath build -allowProvisioningUpdates \
      DEVELOPMENT_TEAM="$TEAM" API_BASE_URL="$APP_URL" build >../logs/build.log 2>&1) \
      || { echo "Build failed; last lines of logs/build.log:"; grep -E "error" logs/build.log | sort -u | tail -5; exit 1; }
    say "Installing and launching"
    xcrun devicectl device install app --device "$DEVICE" ios/build/Build/Products/Debug-iphoneos/AngleDirector.app >logs/install.log 2>&1 \
      && xcrun devicectl device process launch --device "$DEVICE" com.foxq87.angledirector >>logs/install.log 2>&1 \
      && echo "App installed and launched." || { echo "Install failed; see logs/install.log"; tail -5 logs/install.log; }
  fi
fi

# --- 5. summary -------------------------------------------------------------------
[[ -n $URL ]] && printf '%s' "$URL" | pbcopy
say "Ready"
echo "  Mode:        $MODE   (the app header shows LIVE or MOCK)"
[[ -n $URL ]] && echo "  Tunnel:      $URL   (copied: paste on the iPhone with Universal Clipboard)"
[[ -n $LAN_IP ]] && echo "  Same Wi-Fi:  http://$LAN_IP:$PORT"
echo "  iPhone:      press Run in Xcode (or use --install); the build picks up this URL"
echo "  In the app:  gear button → Server URL to change it by hand"
echo "  Costs:       curl localhost:$PORT/api/stats"
echo
echo "Server log (Ctrl-C stops the server and the tunnel):"
tail -n +1 -f logs/server.log

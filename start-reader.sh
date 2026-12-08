#!/usr/bin/env bash
# Build the story-reader Docker image if it does not exist yet, start the
# container in the background, connect it to a Cloudflare quick tunnel,
# wait until the public URL actually answers, then create a QR code for
# that public URL (saved to qr.png and printed in the terminal).
#
# Usage:
#   ./start-reader.sh [PORT]     Start app + tunnel, show QR, keep running
#   ./start-reader.sh stop       Stop a running instance (from another terminal)
#
# Environment:
#   PORT               Local port for the app (default: 3000, or the positional arg)
#   IMAGE              Docker image name (default: story-reader)
#   CONTAINER_NAME     Docker container name (default: story-reader)
#   CLOUDFLARED_BIN    Path to a cloudflared binary (default: ./bin/cloudflared, then PATH)
#
# Notes:
#   - The image is built only when missing; an existing image is reused as-is
#     (remove it with `docker rmi story-reader` to force a rebuild).
#   - After a successful start, the idle BuildKit builder container left by
#     the build (buildx_buildkit_multiarch-builder0) is stopped again.
#   - A quick-tunnel URL changes on every run and is public to anyone who
#     has it; the app's delete endpoints modify local files. Stop the
#     tunnel when you're done (see below).
#   - After the QR code is shown, this script exits and leaves the tunnel
#     and container running in the background; tunnel output goes to
#     reader-tunnel.log, not the terminal. Stop them from any terminal
#     with `./start-reader.sh stop`.
#   - If the container was already running before this script started, it
#     is reused and left running by `stop`; a container started by this
#     script is stopped and removed by `stop`. ./data and ./state are kept.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

IMAGE="${IMAGE:-story-reader}"
CONTAINER_NAME="${CONTAINER_NAME:-story-reader}"
BUILDKIT_CONTAINER="${BUILDKIT_CONTAINER:-buildx_buildkit_multiarch-builder0}"
PORT="${PORT:-3000}"
ACTION="start"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-}"
QR_FILE="$ROOT_DIR/qr.png"
URL_FILE="$ROOT_DIR/tunnel-url.txt"
PID_FILE="$ROOT_DIR/.start-reader.pid"

TUNNEL_PID=""
TUNNEL_LOG="$ROOT_DIR/reader-tunnel.log"
BUILT_IMAGE=0
APP_STARTED_BY_ME=0
DETACHED=0

cleanup() {
  trap - EXIT INT TERM HUP
  # Detached instance: the tunnel (and the container this script started)
  # keep running in the background and are stopped later with
  # `./start-reader.sh stop`. State was already written to $PID_FILE.
  [[ "$DETACHED" == "1" ]] && return 0
  if [[ -n "$TUNNEL_PID" ]]; then
    kill "$TUNNEL_PID" 2>/dev/null || true
    wait "$TUNNEL_PID" 2>/dev/null || true
  fi
  if [[ -f "$PID_FILE" && "$(head -n 1 "$PID_FILE" 2>/dev/null || true)" == "$$" ]]; then
    rm -f "$PID_FILE"
  fi
  if [[ "$APP_STARTED_BY_ME" == "1" ]]; then
    docker stop "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

usage() {
  echo "Usage: $0 [PORT]"
  echo "       $0 stop"
  echo "  PORT    Local app port (default: \$PORT or 3000)"
}

# A live instance is either this script still starting up (pidfile line 1
# = script pid) or the detached cloudflared tunnel it left behind
# (pidfile line 1 = tunnel pid, line 2 = whether the script started the
# container). On systems without /proc only the pid is checked.
pid_is_live_instance() {
  local pid="${1:-}" cmdline=""
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [[ -r "/proc/$pid/cmdline" ]]; then
    cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline")"
    case "$cmdline" in
      *start-reader*|*cloudflared*tunnel*) ;;
      *) return 1 ;;
    esac
  fi
}

running_pid() {
  local pid
  pid="$(head -n 1 "$PID_FILE" 2>/dev/null || true)"
  if pid_is_live_instance "$pid"; then
    printf '%s\n' "$pid"
  fi
}

stop_container_if_started_by_me() {
  [[ "${1:-}" == "1" ]] || return 0
  docker stop "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
}

stop_reader() {
  local pid="" started_by_me=""
  if [[ -f "$PID_FILE" ]]; then
    pid="$(sed -n '1p' "$PID_FILE" 2>/dev/null || true)"
    started_by_me="$(sed -n '2p' "$PID_FILE" 2>/dev/null || true)"
  fi

  if [[ -z "$pid" ]] || ! pid_is_live_instance "$pid"; then
    # Nothing live (never started, or the tunnel died on its own). Still
    # remove a container this script started, per the recorded flag.
    stop_container_if_started_by_me "$started_by_me"
    rm -f "$PID_FILE"
    echo "start-reader is not running."
    return 0
  fi

  if [[ -z "$started_by_me" ]]; then
    # Startup still in progress: pidfile holds the main script's pid.
    # Terminating it makes its cleanup stop the tunnel and container.
    echo "Stopping start-reader (pid $pid) ..."
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in {1..15}; do
      pid_is_live_instance "$pid" || break
      sleep 1
    done
    if pid_is_live_instance "$pid"; then
      echo "error: process $pid did not exit after SIGTERM." >&2
      return 1
    fi
    rm -f "$PID_FILE"
    echo "Stopped."
    return 0
  fi

  # Detached instance: pidfile holds the cloudflared tunnel pid.
  echo "Stopping cloudflared tunnel (pid $pid) ..."
  kill -TERM "$pid" 2>/dev/null || true
  local i
  for i in {1..10}; do
    pid_is_live_instance "$pid" || break
    sleep 1
  done
  if pid_is_live_instance "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
  stop_container_if_started_by_me "$started_by_me"
  rm -f "$PID_FILE"
  echo "Stopped."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help|help) usage; exit 0 ;;
    stop) ACTION="stop" ;;
    [0-9]*) PORT="$1" ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "error: invalid port: $PORT" >&2
  exit 2
fi

# The tunnel URL/QR files are shared, so only run one instance at a time.
if [[ "$ACTION" == "stop" ]]; then
  stop_reader
  exit $?
fi
existing_pid="$(running_pid || true)"
if [[ -n "$existing_pid" ]]; then
  echo "error: start-reader is already running (pid $existing_pid)." >&2
  echo "Stop it with '$0 stop' first." >&2
  exit 1
fi
printf '%s\n' "$$" > "$PID_FILE" || true

# --- Preflight: Docker, image, cloudflared ------------------------------------

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker is not installed or not in PATH." >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "error: cannot reach the Docker daemon. Is Docker running?" >&2
    exit 1
  fi
}

# Build story-reader only if the image does not exist yet.
ensure_image() {
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "Docker image $IMAGE already exists — reusing it (no build)."
    return 0
  fi
  echo "Docker image $IMAGE not found — building it..."
  docker build -t "$IMAGE" .
  BUILT_IMAGE=1
  echo "Built image: $IMAGE"
}

# Resolve cloudflared like start-tunnel.sh: $CLOUDFLARED_BIN, then
# ./bin/cloudflared, then PATH — otherwise download the official Linux
# binary into ./bin/.
ensure_cloudflared() {
  if [[ -n "$CLOUDFLARED_BIN" && -x "$CLOUDFLARED_BIN" ]]; then
    :
  elif [[ -x "$ROOT_DIR/bin/cloudflared" ]]; then
    CLOUDFLARED_BIN="$ROOT_DIR/bin/cloudflared"
  elif command -v cloudflared >/dev/null 2>&1; then
    CLOUDFLARED_BIN="$(command -v cloudflared)"
  else
    if [[ "$(uname -s)" != "Linux" ]]; then
      echo "error: cloudflared not found and auto-download is Linux-only." >&2
      echo "Install it from https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/" >&2
      exit 1
    fi
    local suffix tmp url
    case "$(uname -m)" in
      x86_64|amd64) suffix="amd64" ;;
      aarch64|arm64) suffix="arm64" ;;
      *) echo "error: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
    esac
    url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$suffix"
    echo "cloudflared not found — downloading linux-$suffix to ./bin/cloudflared ..."
    mkdir -p "$ROOT_DIR/bin"
    tmp="$ROOT_DIR/bin/.cloudflared.tmp.$$"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "$url" -o "$tmp" || { rm -f "$tmp"; echo "error: failed to download cloudflared from $url" >&2; exit 1; }
    elif command -v wget >/dev/null 2>&1; then
      wget -q -O "$tmp" "$url" || { rm -f "$tmp"; echo "error: failed to download cloudflared from $url" >&2; exit 1; }
    else
      echo "error: curl or wget is required to download cloudflared." >&2
      exit 1
    fi
    chmod +x "$tmp"
    mv "$tmp" "$ROOT_DIR/bin/cloudflared"
    CLOUDFLARED_BIN="$ROOT_DIR/bin/cloudflared"
  fi
  if ! "$CLOUDFLARED_BIN" --version >/dev/null 2>&1; then
    echo "error: $CLOUDFLARED_BIN is not executable/working" >&2
    exit 1
  fi
  echo "Using cloudflared: $CLOUDFLARED_BIN"
}

# Stop the idle BuildKit builder container a build leaves behind.
# Stopping (not removing) keeps the builder; Buildx restarts it on the
# next build. Best-effort only.
stop_buildkit_builder() {
  if docker ps -q -f "name=^${BUILDKIT_CONTAINER}$" | grep -q .; then
    echo "Stopping BuildKit builder container $BUILDKIT_CONTAINER ..."
    docker stop "$BUILDKIT_CONTAINER" >/dev/null 2>&1 \
      || echo "warning: could not stop $BUILDKIT_CONTAINER" >&2
  fi
}

container_running() {
  docker ps -q -f "name=^${CONTAINER_NAME}$" | grep -q .
}

published_port() {
  local mapping
  mapping="$(docker port "$CONTAINER_NAME" 3000/tcp 2>/dev/null | head -n 1 || true)"
  printf '%s' "${mapping##*:}"
}

# --- Start the app in the background ------------------------------------------

start_container() {
  mkdir -p "$ROOT_DIR/data" "$ROOT_DIR/state"

  if container_running; then
    local actual_port
    actual_port="$(published_port)"
    if [[ "$actual_port" != "$PORT" ]]; then
      echo "error: $CONTAINER_NAME is already running on port ${actual_port:-unknown}." >&2
      echo "Stop it first (./deploy.sh stop), or run: $0 ${actual_port:-$PORT}" >&2
      exit 1
    fi
    echo "Container $CONTAINER_NAME is already running on port $PORT — reusing it."
    APP_STARTED_BY_ME=0
    return 0
  fi

  # Replace a stopped leftover so name/port/mounts/user match this run.
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

  echo "Starting container $CONTAINER_NAME in the background on http://localhost:$PORT ..."
  docker run -d \
    --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    --user "$(id -u):$(id -g)" \
    -e PORT=3000 \
    -e DATA_DIR=/app/data \
    -e PROGRESS_FILE=/app/state/progress.json \
    -p "$PORT:3000" \
    -v "$ROOT_DIR/data:/app/data" \
    -v "$ROOT_DIR/state:/app/state" \
    "$IMAGE" >/dev/null
  APP_STARTED_BY_ME=1
}

wait_local_ready() {
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    echo "warning: neither curl nor wget found — skipping the local readiness check." >&2
    return 0
  fi
  local i
  for i in {1..30}; do
    container_running || break
    if command -v curl >/dev/null 2>&1; then
      curl -fs --max-time 2 "http://127.0.0.1:$PORT/api/library" >/dev/null 2>&1 && return 0
    else
      wget -q -T 2 -O /dev/null "http://127.0.0.1:$PORT/api/library" && return 0
    fi
    sleep 1
  done
  echo "error: app did not respond on port $PORT within 30s. Recent container logs:" >&2
  docker logs --tail=30 "$CONTAINER_NAME" >&2 2>/dev/null || true
  exit 1
}

# --- Cloudflare quick tunnel ----------------------------------------------------

# Quick tunnels can fail provisioning with 429 (rate limit) when created
# in quick succession — retry a few times like start-tunnel.sh.
start_tunnel() {
  URL=""
  local attempt=1 max_attempts=5 i
  local tunnel_cmd=("$CLOUDFLARED_BIN" tunnel --url "http://localhost:$PORT" --no-autoupdate)
  if command -v setsid >/dev/null 2>&1; then
    tunnel_cmd=(setsid "${tunnel_cmd[@]}")
  fi
  while (( attempt <= max_attempts )); do
    echo "Starting Cloudflare quick tunnel (attempt $attempt/$max_attempts) ..."
    # Detached from this script's session and ignoring INT/HUP, so the
    # tunnel keeps running in the background after this script exits at
    # the QR code; it is stopped later with `./start-reader.sh stop`.
    # Output goes to $TUNNEL_LOG (reader-tunnel.log), not the terminal.
    (trap '' INT HUP; exec "${tunnel_cmd[@]}") >"$TUNNEL_LOG" 2>&1 &
    TUNNEL_PID=$!

    for i in {1..60}; do
      kill -0 "$TUNNEL_PID" 2>/dev/null || break
      URL="$(grep -oE 'https://[A-Za-z0-9.-]+\.trycloudflare\.com' "$TUNNEL_LOG" 2>/dev/null | head -n 1 || true)"
      [[ -n "$URL" ]] && break
      sleep 1
    done
    [[ -n "$URL" ]] && return 0

    if kill -0 "$TUNNEL_PID" 2>/dev/null; then
      kill "$TUNNEL_PID" 2>/dev/null || true
    fi
    wait "$TUNNEL_PID" 2>/dev/null || true
    TUNNEL_PID=""
    if (( attempt < max_attempts )); then
      echo "cloudflared did not produce a tunnel URL (rate limit 429?) — last output:" >&2
      tail -n 5 "$TUNNEL_LOG" >&2 2>/dev/null || true
      local retry_wait=$((15 * attempt))
      echo "Retrying in ${retry_wait}s ..."
      sleep "$retry_wait"
    fi
    attempt=$((attempt + 1))
  done

  echo "error: cloudflared did not produce a tunnel URL. Its output:" >&2
  cat "$TUNNEL_LOG" >&2 2>/dev/null || true
  exit 1
}

# Wait until the public URL actually serves the app (not just until
# cloudflared has printed it — the edge needs a moment to route it).
wait_public_ready() {
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    echo "warning: neither curl nor wget found — cannot verify the public URL; showing the QR code anyway." >&2
    return 0
  fi
  echo "Waiting for $URL to become accessible ..."
  local start=$SECONDS waited
  while (( SECONDS - start < 120 )); do
    if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
      echo "error: cloudflared exited before $URL became accessible. Its output:" >&2
      cat "$TUNNEL_LOG" >&2 2>/dev/null || true
      exit 1
    fi
    if command -v curl >/dev/null 2>&1; then
      if curl -fs --max-time 3 "$URL/api/library" >/dev/null 2>&1; then
        echo "Public URL is accessible (after $((SECONDS - start))s): $URL"
        return 0
      fi
    else
      if wget -q -T 3 -O /dev/null "$URL/api/library"; then
        echo "Public URL is accessible (after $((SECONDS - start))s): $URL"
        return 0
      fi
    fi
    waited=$((SECONDS - start))
    if (( waited > 0 && waited % 15 == 0 )); then echo "  ... still waiting (${waited}s)"; fi
    sleep 1
  done
  echo "error: $URL did not become accessible within 120s. Its output:" >&2
  cat "$TUNNEL_LOG" >&2 2>/dev/null || true
  exit 1
}

# --- QR code --------------------------------------------------------------------

make_qr() {
  local url="$1"
  if command -v qrencode >/dev/null 2>&1; then
    if qrencode -t PNG -s 10 -m 4 -l H -o "$QR_FILE" "$url"; then
      qrencode -t ANSIUTF8 -m 2 "$url" || true
    else
      echo "warning: qrencode failed to create $QR_FILE" >&2
    fi
  elif python3 -c 'import qrcode' >/dev/null 2>&1; then
    python3 - "$url" "$QR_FILE" <<'PY' || echo "warning: QR generation failed" >&2
import sys, qrcode
url, out = sys.argv[1], sys.argv[2]
qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_H, border=4)
qr.add_data(url)
qr.make(fit=True)
qr.make_image(fill_color="black", back_color="white").save(out)
qr.print_ascii(invert=True)
PY
  elif python3 -c 'import segno' >/dev/null 2>&1; then
    if python3 - "$url" "$QR_FILE" <<'PY'
import sys, segno
segno.make(sys.argv[1], error="h").save(sys.argv[2], scale=10, border=4)
PY
    then
      echo "(QR saved to $QR_FILE — install qrencode to also show it in the terminal)"
    else
      echo "warning: QR generation failed" >&2
    fi
  else
    echo "warning: no QR tool found. Install one of:" >&2
    echo "  qrencode:  sudo apt install qrencode   # or: brew install qrencode" >&2
    echo "  python:    pip install qrcode" >&2
    echo "The URL above still works — type it into your phone's browser." >&2
  fi
}

# --- Main -----------------------------------------------------------------------

ensure_docker
ensure_image
ensure_cloudflared
start_container
wait_local_ready

# App started successfully — stop the idle BuildKit builder from our build.
if [[ "$BUILT_IMAGE" == "1" ]]; then
  stop_buildkit_builder
fi

echo "App is up at http://localhost:$PORT"
start_tunnel
printf '%s\n' "$URL" > "$URL_FILE"
wait_public_ready

echo
echo "================================================================"
echo "  Public URL:  $URL"
echo "  QR code:     $QR_FILE"
echo "  URL saved:   $URL_FILE"
echo "  Scan the QR code below with your phone, or open the URL."
echo "================================================================"
echo
make_qr "$URL"
echo

# QR code is shown — hand over to the background instead of staying in
# the foreground: persist the tunnel pid (line 1) and whether this script
# started the container (line 2) for `./start-reader.sh stop`, detach the
# tunnel from the job table, and exit. The tunnel and container keep
# running; further tunnel output goes only to $TUNNEL_LOG.
printf '%s\n%s\n' "$TUNNEL_PID" "$APP_STARTED_BY_ME" > "$PID_FILE"
DETACHED=1
disown "$TUNNEL_PID" 2>/dev/null || true

echo "Running in the background (tunnel pid $TUNNEL_PID, log: $TUNNEL_LOG)."
echo "Stop it with: $0 stop"
exit 0

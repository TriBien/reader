#!/usr/bin/env bash
# Build and run the reader locally with Docker — no cloudflared tunnel.
#
# Usage:
#   ./deploy.sh build            Build the Docker image only
#   ./deploy.sh start [PORT]     Build (if needed) and start in the background
#   ./deploy.sh stop             Stop and remove the container
#   ./deploy.sh restart [PORT]   Stop, then start again
#   ./deploy.sh status           Show the container and local HTTP status
#   ./deploy.sh logs             Follow the container logs (Ctrl+C to exit)
#   ./deploy.sh                  Same as: ./deploy.sh start
#
# Environment:
#   PORT    Host port to publish (default: 3000, or the positional arg on start)
#
# The app is then reachable at http://localhost:$PORT on this machine only.
# Stories (./data) and reading progress (./state) are bind-mounted from the
# host, so they survive `stop` and image rebuilds.
# After a successful build/start, the idle BuildKit builder container
# (buildx_buildkit_multiarch-builder0) left behind by `docker build` is
# stopped; Buildx starts it again automatically on the next build.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

IMAGE="${IMAGE:-story-reader}"
CONTAINER_NAME="${CONTAINER_NAME:-story-reader}"
BUILDKIT_CONTAINER="${BUILDKIT_CONTAINER:-buildx_buildkit_multiarch-builder0}"
PORT="${PORT:-3000}"
ACTION="start"

DOCKER_MODE="" # "compose" or "raw"
COMPOSE_CMD=()

usage() {
  echo "Usage: $0 [build|start|stop|restart|status|logs] [PORT]"
  echo "  build            Build the Docker image only"
  echo "  start [PORT]     Build (if needed) and start in the background (default)"
  echo "  stop             Stop and remove the container (./data and ./state are kept)"
  echo "  restart [PORT]   Stop, then start again"
  echo "  status           Show the container and local HTTP status"
  echo "  logs             Follow the container logs (Ctrl+C to exit)"
  echo "  PORT             Host port (default: \$PORT or 3000)"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help|help) usage; exit 0 ;;
    build) ACTION="build" ;;
    start|up) ACTION="start" ;;
    stop|down) ACTION="stop" ;;
    restart) ACTION="restart" ;;
    status|ps) ACTION="status" ;;
    logs) ACTION="logs" ;;
    [0-9]*) PORT="$1" ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "error: invalid port: $PORT" >&2
  exit 2
fi

# --- Docker preflight ---------------------------------------------------------

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker is not installed or not in PATH." >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "error: cannot reach the Docker daemon. Is Docker running?" >&2
    exit 1
  fi
  if docker compose version >/dev/null 2>&1; then
    DOCKER_MODE="compose"
    COMPOSE_CMD=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    DOCKER_MODE="compose"
    COMPOSE_CMD=(docker-compose)
  else
    DOCKER_MODE="raw"
  fi
}

# docker-compose.yml runs the container as ${UID}:${GID} (default 1000:1000)
# so files deleted from the UI are removed as their owner. Fill in this
# machine's uid/gid in .env (gitignored) if they are not set there yet.
ensure_uid_gid_env() {
  [[ "$DOCKER_MODE" == "compose" ]] || return 0
  touch "$ROOT_DIR/.env"
  grep -q '^UID=' "$ROOT_DIR/.env" || printf 'UID=%s\n' "$(id -u)" >> "$ROOT_DIR/.env"
  grep -q '^GID=' "$ROOT_DIR/.env" || printf 'GID=%s\n' "$(id -g)" >> "$ROOT_DIR/.env"
}

# `docker compose build` / `docker build` (BuildKit bake) starts a
# persistent builder container and leaves it running idle afterwards.
# Stop it once the build/start has succeeded — stopping (not removing)
# keeps the builder definition, and Buildx restarts the container on the
# next build. Best-effort only: never fail an otherwise successful run.
stop_buildkit_builder() {
  if docker ps -q -f "name=^${BUILDKIT_CONTAINER}$" | grep -q .; then
    echo "Stopping BuildKit builder container $BUILDKIT_CONTAINER ..."
    docker stop "$BUILDKIT_CONTAINER" >/dev/null 2>&1 \
      || echo "warning: could not stop $BUILDKIT_CONTAINER" >&2
  fi
}

show_recent_logs() {
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    PORT="$PORT" "${COMPOSE_CMD[@]}" logs --tail=30 reader 2>/dev/null || true
  else
    docker logs --tail=30 "$CONTAINER_NAME" 2>/dev/null || true
  fi
}

wait_ready() {
  local ready=0 i
  for i in {1..30}; do
    if command -v curl >/dev/null 2>&1; then
      curl -fs --max-time 2 "http://127.0.0.1:$PORT/api/library" >/dev/null 2>&1 \
        && { ready=1; break; }
    elif command -v wget >/dev/null 2>&1; then
      wget -q -T 2 -O /dev/null "http://127.0.0.1:$PORT/api/library" \
        && { ready=1; break; }
    else
      ready=1
      break
    fi
    if [[ "$DOCKER_MODE" == "raw" ]] && ! docker ps -q -f "name=^${CONTAINER_NAME}$" | grep -q .; then
      break
    fi
    sleep 1
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "error: app did not respond on port $PORT within 30s. Recent logs:" >&2
    show_recent_logs >&2
    echo "hint: '$0 logs' to follow logs, '$0 stop' to clean up" >&2
    exit 1
  fi
}

# --- Commands -----------------------------------------------------------------

build_image() {
  ensure_docker
  echo "Building Docker image..."
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    PORT="$PORT" "${COMPOSE_CMD[@]}" build
  else
    docker build -t "$IMAGE" .
  fi
  stop_buildkit_builder
  echo "Built image: $IMAGE"
}

start_app() {
  ensure_docker
  mkdir -p "$ROOT_DIR/data" "$ROOT_DIR/state"
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    ensure_uid_gid_env
    echo "Starting reader on http://localhost:$PORT ..."
    PORT="$PORT" "${COMPOSE_CMD[@]}" up -d --build
  else
    echo "Building Docker image..."
    docker build -t "$IMAGE" .
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    echo "Starting reader on http://localhost:$PORT ..."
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
  fi

  wait_ready

  # App is up — stop the idle BuildKit builder container from the build.
  stop_buildkit_builder

  echo
  echo "Running at http://localhost:$PORT"
  echo "Logs:   $0 logs"
  echo "Stop:   $0 stop"
}

stop_app() {
  ensure_docker
  echo "Stopping reader..."
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    # Removes the container/network; bind-mounted ./data and ./state stay.
    PORT="$PORT" "${COMPOSE_CMD[@]}" down
  else
    docker stop "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  echo "Stopped. Stories in ./data and progress in ./state are kept."
}

status_app() {
  ensure_docker
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    PORT="$PORT" "${COMPOSE_CMD[@]}" ps || true
  else
    docker ps -a --filter "name=^${CONTAINER_NAME}$" || true
  fi
  if command -v curl >/dev/null 2>&1; then
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/api/library" || true)"
    echo "Local: http://localhost:$PORT (HTTP ${code:-000})"
  fi
}

logs_app() {
  ensure_docker
  echo "Following logs — Ctrl+C to exit (the app keeps running) ..."
  if [[ "$DOCKER_MODE" == "compose" ]]; then
    PORT="$PORT" "${COMPOSE_CMD[@]}" logs -f reader
  else
    docker logs -f "$CONTAINER_NAME"
  fi
}

case "$ACTION" in
  build) build_image ;;
  start) start_app ;;
  stop) stop_app ;;
  restart) stop_app; echo; start_app ;;
  status) status_app ;;
  logs) logs_app ;;
esac

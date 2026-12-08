# Story Reader

A mobile-first, dependency-free web reader for local story text files. The server scans a `data/` directory, exposes a small JSON API, and serves a Vietnamese-language single-page UI.

## Requirements

- Node.js 18+ (uses `node:http`, `fs.rm`, Unicode property escapes)
- No npm dependencies to install

## Run

```bash
npm start
```

Then open <http://localhost:3000>. Set `PORT` to use a different port:

```bash
PORT=8080 npm start
```

## Run with Docker Compose

```bash
docker compose up -d --build   # build + start (detached)
docker compose logs -f         # follow logs
docker compose down            # stop and remove the container
```

Then open <http://localhost:3000> (host port: `PORT=8080 docker compose up -d`). Two host directories are bind-mounted into the container:

| Host | Container | Purpose |
| --- | --- | --- |
| `./data` | `/app/data` | Story directories (`chapter_*.txt`) read by the server |
| `./state` | `/app/state` | `progress.json` reading progress, persisted across rebuilds |

Because `data/` is a bind mount (not baked into the image), deleting a chapter or a whole story from the UI deletes the real files on the host, exactly as with `npm start`. The container runs as `${UID:-1000}:${GID:-1000}` so deletions happen as the files' owner; on a machine where your uid/gid isn't 1000, put them in `.env` first: `printf "UID=%s\nGID=%s\n" "$(id -u)" "$(id -g)" > .env`.

In Docker, progress lives in `./state/progress.json` instead of the project root. To keep your existing history, copy it over before the first `docker compose up`: `cp progress.json state/progress.json`.

## Run locally with Docker (`deploy.sh`)

`deploy.sh` wraps the Docker Compose setup above for local use only — no Cloudflare tunnel:

```bash
./deploy.sh build    # build the Docker image only
./deploy.sh start    # build (if needed) + start in the background
./deploy.sh stop     # stop and remove the container (./data and ./state are kept)
./deploy.sh restart  # stop, then start again
./deploy.sh status   # container + local HTTP status
./deploy.sh logs     # follow logs (Ctrl+C exits; the app keeps running)
./deploy.sh start 8080        # or: PORT=8080 ./deploy.sh start
```

Then open <http://localhost:3000>. Running `./deploy.sh` with no arguments is the same as `start`. The script creates `.env` with your `UID`/`GID` on first start if they're not set there yet. After a successful build/start it also stops the idle BuildKit builder container (`buildx_buildkit_multiarch-builder0`) left behind by the build — Buildx restarts it automatically on the next build.

## Run with Docker + Cloudflare tunnel (`start-reader.sh`)

`start-reader.sh` builds the `story-reader` image only if it doesn't exist yet, starts the container in the background, waits for a Cloudflare quick-tunnel URL to actually serve the app, then prints/saves (`qr.png`) a QR code for the public URL:

```bash
./start-reader.sh          # app port 3000
./start-reader.sh 8080     # or: PORT=8080 ./start-reader.sh
./start-reader.sh stop     # stop a running instance from another terminal
```

The script returns after showing the QR code, leaving the tunnel and container running in the background (tunnel output goes to `reader-tunnel.log`); stop them with `./start-reader.sh stop` — a container the script started is removed then, an already-running one is left up. To force an image rebuild, remove the image first: `docker rmi story-reader`.

## Run with a Cloudflare tunnel + QR code

`start-tunnel.sh` starts the app — automatically via Docker Compose when available (`USE_DOCKER=0` forces local `node`, `USE_DOCKER=1` requires Docker), and stops the container again on exit (`docker compose down`; bind-mounted `data/`/`state/` are kept) — opens a Cloudflare quick tunnel to it, and prints a QR code for the public URL (also saved to `qr.png` with the URL in `tunnel-url.txt`), so you can open it from your phone:

```bash
./start-tunnel.sh          # app port 3000
./start-tunnel.sh 8080     # or: PORT=8080 ./start-tunnel.sh
./start-tunnel.sh -d       # detached/background: prints URL + QR, then returns
./start-tunnel.sh status   # background instance: pid, URL, local HTTP check
./start-tunnel.sh stop     # stop the background (or foreground) instance
```

In background mode (`-d` / `--detach` / `--background`, or `BACKGROUND=1`) the script re-launches itself detached with output in `tunnel.log`, waits for the tunnel URL, shows it with the QR code, and exits — the app and tunnel keep running (one instance at a time; re-running while it's up reprints the existing URL/QR). Stop it from any terminal with `./start-tunnel.sh stop`.

Needs `qrencode` for the QR code (`sudo apt install qrencode` / `brew install qrencode`; a Python `qrcode` or `segno` module also works). For `cloudflared` the script looks at `$CLOUDFLARED_BIN`, then `./bin/cloudflared`, then `PATH`, and downloads the official binary to `./bin/` if none is found (Linux; `bin/` is gitignored). In foreground mode press Ctrl+C to stop both the app and the tunnel. Quick-tunnel URLs change on every run; for a stable URL, create a named tunnel routed to `localhost:<port>` in Cloudflare, then run `TUNNEL_NAME=<name> TUNNEL_URL=https://<hostname> ./start-tunnel.sh`.

> Anyone with the tunnel URL can reach the app, including the delete endpoints. Stop the script when you're done.

## Adding stories

Stories live in `data/`, one directory per story; chapters are plain `.txt` files inside it:

```
data/
  My story/
    chapter_1.txt
    chapter_2.txt
    chapter_10.txt
```

- Only files named `chapter_<number>.txt` (case-insensitive) are listed, ordered by number.
- Story names are sorted by Vietnamese collation.
- Text is normalized (BOM/CRLF/control chars removed, whitespace collapsed), an optional leading `Chương|Cháp|Phần|Part <n>` heading is stripped, and sentences are regrouped into paragraphs by length and dialogue boundaries.
- The library is scanned at startup and after a deletion; restart the server (or reload `/api/library`) after adding files externally.

## Features

- Library search (Vietnamese-insensitive), sorting by chapter count ascending by default or by name, and an all / fully read filter; recent/continue reading list
- Chapter list with read/unread and progress hints; random-story picker
- Distraction-free reader with reading progress bar and automatic scroll progress tracking (saved at 92% as read)
- Paragraphs containing `lồn`, `bướm`, or `âm đạo` (any letter case) are highlighted and the terms marked in the reader
- Settings: light/sepia/dark themes, font size, line height
- Per-browser display settings in `localStorage` (`reader.settings.v1`)
- Reading history and progress shared across browsers in a server-side JSON file
- Delete a chapter or an entire story from the UI — this removes the underlying files from `data/` permanently and prunes their progress records

## Reading progress storage

Progress is kept in `progress.json` at the project root (created on the first update) — or in `./state/progress.json` under Docker Compose, via the `PROGRESS_FILE` env var (`DATA_DIR` works the same way for the stories directory). Both default to the local paths when unset, so `npm start` is unchanged. Each record is keyed by `JSON.stringify([storyName, chapterFile])` and stores `ratio` (0–1), `at` (last-read timestamp in ms), and `done`. The `at` values drive the "Tiếp tục đọc" history list.

Writes are atomic (temporary file plus rename) and serialized. Existing `reader.progress.v2` data in `localStorage` is imported once on first load, then removed from browser storage. Deleting a story or chapter also removes its records.

## API

| Method | Endpoint | Description |
| --- | --- | --- |
| `GET` | `/api/library` | All stories with their chapters |
| `GET` | `/api/chapter/:storyId/:chapterId` | Chapter metadata and formatted paragraphs |
| `DELETE` | `/api/chapter/:storyId/:chapterId` | Delete a chapter file |
| `DELETE` | `/api/story/:storyId` | Delete a story directory |
| `GET` | `/api/progress` | All progress records |
| `PUT` | `/api/progress` | Merge records: `{"records":{"[\"Story\",\"chapter_1.txt\"]":{"ratio":0.5,"at":1700000000000,"done":false}}}`. Optional `onlyIfEmpty: true` imports only when no records exist. |
| `DELETE` | `/api/progress` | Remove records: `{"keys":["[\"Story\",\"chapter_1.txt\"]"]}` |

IDs are positional indexes into the scanned library, so they can change when stories or chapters are added/removed.

## Project structure

```
server.js          HTTP server, library scanning, text formatting, API
Dockerfile         node:22-alpine image (non-root, healthcheck)
docker-compose.yml reader service with ./data and ./state bind mounts
deploy.sh          Local Docker build/start/stop (no tunnel)
start-reader.sh    Build story-reader image if missing, run it + Cloudflare tunnel, QR code for the public URL
start-tunnel.sh    Start app (Docker Compose or node) + Cloudflare tunnel, print/save QR code
public/index.html  App shell
public/app.js      Hash-router UI, settings, progress, API calls
public/styles.css  Responsive light/sepia/dark styles
progress.json      Reading history/progress for local node runs (created automatically)
state/             Docker reading history — state/progress.json lives here
data/              Story directories with chapter_*.txt files
```

The server has no authentication or write/upload API. Do not expose it directly to untrusted networks, since the delete endpoints modify local files.

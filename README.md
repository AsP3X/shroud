<p align="center"><img src="design/icon/shroud-favicon.svg" width="96" alt="Shroud"></p>

# Shroud

End-to-end encrypted messenger: a **Rust + PostgreSQL** server, and native **iOS**, **Android** and **web** clients.

## Repository layout

| Path | Purpose |
| --- | --- |
| `design/iOS-App.quill` | iOS design source (Quill) |
| `design/iPad-App.pen` | iPad design source (open in Quill; saving creates `iPad-App.quill`) |
| `design/webclient.quill` | Web client frames (desktop three-pane + mobile) |
| `design/Android-App.quill` | Android design source (Quill) |
| `design/admin.pen` | Operator console frames (open in Quill; saving creates `admin.quill`) |
| `server/` | Rust workspace — Axum API, migrations, integration tests |
| `web/` | Vite + React web client (same-origin `/api/v1` via nginx) |
| `ios/` | Native iOS app — SwiftUI, ShroudUI component library |
| `android/` | Native Android app — Kotlin, Jetpack Compose ([android/README.md](android/README.md)) |
| `admin/` | Operator console — Rust API and Vite UI, served at the site's `/admin` |
| `docs/` | [Architecture](docs/architecture.md), [server plan](docs/server-plan.md), [web client](docs/web-client.md), [admin console](docs/admin.md), [calls](docs/calls.md), [anonymity](docs/anonymity-plan.md) |

## Prerequisites

- **Docker** + Docker Compose v2 — API, web, Postgres, Redis, Nebular
- **Xcode 16+** — iOS app (full Xcode, not Command Line Tools only)
- **Rust** (optional) — native `cargo run` / tests without rebuilding the API image

## Deploy (recommended)

Same shape as Ownly / pzserver: a wizard writes `.env`, then Compose builds the stack.

```bash
./deploy.sh            # first run: wizard; later runs: rebuild/start
./deploy.sh --status   # web URL + API URL + container table
./deploy.sh --logs api
.\deploy.ps1           # Windows
```

On Windows, `deploy.ps1` runs in both Windows PowerShell 5.1 (`powershell.exe`, built into Windows) and PowerShell 7 (`pwsh`). Windows PowerShell 5.1 reads a script without a byte order mark as Windows-1252, so the `.ps1` files stay ASCII-only; CI fails on any other character.

The Docker images run the repository's shell scripts, SQL, nginx templates and Compose files on Linux, where a CR at a line end breaks them (`set: Illegal option -`). `.gitattributes` makes git check out every text file with LF on Windows too, even with Git's default `core.autocrlf=true`; only `*.bat` and `*.cmd` get CRLF. CI fails on a committed CR. A clone made before that rule still has CRLF files on disk after `git pull`. Refresh it once, in PowerShell from the repository folder, after committing or stashing your own changes (the last command rewrites every tracked file):

```powershell
git pull
git status                 # must say "nothing to commit"
git rm -r --cached -q .
git reset -q --hard
git ls-files --eol web/scripts/build-link-tls.sh   # shows w/lf
```

### Operator console

The operator console is a page of the Shroud site (`WEB_PUBLIC_URL` + `/admin`, for example `https://shroud-app.com/admin`), or of its own host when `ADMIN_HOST` is set, which keeps it on a separate origin from the messenger ([docs/admin.md](docs/admin.md#a-host-of-its-own-recommended)). Its container port stays on the Docker network. The web nginx proxies `/admin` and `/api/admin` to the console container. While the console is off, those paths do not answer. Turn it on without re-running the setup wizard:

```bash
./deploy.sh --admin                              # turn it on and deploy it
./deploy.sh --admin bootstrap                    # one-time operator setup link
./deploy.sh --admin bootstrap --recover          # re-enrol the only operator
./deploy.sh --admin bootstrap --recover --name NAME
./deploy.sh --admin off                          # turn it off; the key stays in .env
```

Windows uses `.\deploy.ps1 -Admin` with the same words. Backup, a lost `ADMIN_SECRET_KEY`, and what the cookie does are in [docs/admin.md](docs/admin.md).

Sign in with a password and an authenticator app. A recovery code stands in for the app. Two roles: **Admin** can change things, **View only** can read the pages. A change asks for a fresh authenticator code, and that code stays valid for five minutes. Each code works once, so the code that signed in can't also approve a change. Every sign-in and change is kept in the audit log.

Failed sign-ins for one operator name where the password was right have a ceiling, counted across all addresses. Past it, each further attempt with that password waits its turn, so someone who knows a password can't guess codes quickly from many addresses. A wrong password never counts, so knowing a name alone slows nothing down. Both numbers are set in `.env` ([docs/admin.md](docs/admin.md#sign-in-limits)):

| Variable | Default | Meaning |
| --- | --- | --- |
| `ADMIN_SIGN_IN_CEILING` | `50` | Failed sign-ins with the right password for one operator name in an hour before its attempts slow down |
| `ADMIN_SIGN_IN_DELAY_SECS` | `30` | Seconds between that name's attempts past the ceiling (1 to 3600) |

| Page | What it shows |
| --- | --- |
| Overview | Whether Postgres, Redis and the media store answer, which push and call services are configured, and counters since the API last started |
| Privacy checks | What this server keeps that could identify someone, read from the database and the configuration when the page opens. The username-hash row follows `GET /api/v1/auth/username-kdf`: a strong Argon2id answer is "Username hashes are slow to guess"; a missing, failed or cheaper answer is "Username hashes are quick to guess", with the live account count |
| Users | Accounts by id. The username is not stored. An admin can remove a device, sign every device out, or delete the account. Deleting signs the devices out, removes that account's keys, contacts and stored media, and leaves a placeholder so other people's chats say "Deleted account". A device's label comes from its push registration |
| Sign-ups | Unused. Registration is open |
| Operators | Who can sign in. An admin can add an operator, change the role, reset an authenticator, or disable one |
| Storage | Where media lives, how many objects and bytes, and how many objects are not attached to a message |
| Retention | The cleanup rules built into the server |
| Push delivery | How many devices are registered with Apple, the web and UnifiedPush. The tokens themselves stay hidden |
| Calls | The ICE servers handed to clients, without credentials, and whether the TURN relay is on. Call audio and video stay off this server. The call count is since the API last started |
| Client versions | The latest and minimum versions for iOS, Android and the web build, and what the API tells each band |
| Configuration | The environment the console started with. A secret is shown only as set or unset |
| Rate limits | The fixed windows built into the server |
| Audit log | Operator sign-ins and actions. Entries cannot be edited or removed, not even with the console's own database login |

Message text, photos, voice, device names, username hashes and password hashes are not granted to the console. Contact, block, conversation and message counts are not shown on an account. The console also cannot tell which username hashes are still the old SHA-256: those rows move the next time that account signs in.

| `PROXY_MODE` | How you reach it |
| --- | --- |
| `local` (default) | Web `http://localhost:8081` (every interface), API `http://localhost:8080/api/v1` (this machine only) |
| `npm` | Joins the external `proxy-network`. NPM hosts: `http://shroud-web:80`, `http://shroud-api:8080` (`<project>-web` and `<project>-api` under another project name, see [Two stacks on one machine](#two-stacks-on-one-machine)) |

In `local` mode the API port binds to `127.0.0.1`. Phones and other devices on the LAN reach the API through the web port, `http://<this machine>:8081/api/v1`. To expose the API port itself on the LAN, set `API_BIND=0.0.0.0` in `.env`.

Rate limits per IP address count the client a trusted proxy names in `X-Real-IP` / `X-Forwarded-For`, and the address of any other peer. A private address alone is not trusted (security audit S3). In `local` mode the API trusts only the web container's nginx, and nginx trusts nothing in front of it. So every client on the LAN is keyed on its own address, or on Docker's gateway under Docker Desktop and rootless Docker. In `npm` mode, nothing is published, so the API and nginx trust the Compose networks they are on (`TRUST_PROXY_NETWORKS`), which is where NPM connects from. Put a CDN or a proxy on another host in `TRUSTED_PROXIES` (addresses, CIDR ranges or host names). Both the API and nginx read it.

The wizard asks for the **public web URL** (and API URL for iOS). The browser always talks same-origin (`/api/v1` proxied by web nginx). `WEB_PUBLIC_URL` is also sent to the API as CORS for split-origin setups.

Media blobs (always ciphertext, up to 2 GiB each) live in [Nebular OS](https://github.com/AsP3X/nebular-os), run from its published 0.2.0 image pinned by digest. The API is its only client. It signs every request with an access key Nebular limits to the `shroud-media` bucket, and clients only ever reach `/api/v1/media/{id}/content`. The wizard generates that key and Nebular's secrets. `./deploy.sh` adds any that an older `.env` lacks, and on first start the API moves blobs from the old local media volume into Nebular.

The wizard and `./deploy.sh` write `USERNAME_KDF_SALT` once: 16 random bytes, 32 hex characters. Clients use it as the public salt of the username lookup hash (Argon2id, 64 MiB, 8 iterations, one lane). Leave the value in place. Replacing it makes every username stop matching. An empty value stops the API from starting.

Voice and video calls are WebRTC between the two devices. The API rings them and relays signaling it cannot read. Where a direct path fails, the wizard can turn on the bundled coturn (`COMPOSE_PROFILES=calls`). Open UDP and TCP 3478 and UDP 49160–49259. Logins are short-lived and minted from `TURN_SECRET`. There is no shared TURN password. coturn gets the secret from a config file it writes as it starts, into a tmpfs only its own user can read, and never on its command line, where any user on the host could read it with `ps`. After changing `TURN_SECRET` in `.env`, `./deploy.sh` recreates coturn with the new one. See [docs/calls.md](docs/calls.md). A secret without `TURN_URLS` leaves calls on Google's STUN (`stun:stun.l.google.com:19302`) until both are set.

### Manual Compose

```bash
# Local ports (iOS Simulator / curl, no NPM):
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --build

# Behind Nginx Proxy Manager (create the network once if NPM has not):
docker network create proxy-network
docker compose -f docker-compose.yml -f docker-compose.npm.yml up -d --build

# Either one with data in folders instead of named volumes (see Data storage). Make the three
# folders first, or Docker creates them as root, and give nebular/ to Nebular's user, which
# its entrypoint doesn't do (./deploy.sh does both):
mkdir -p data/database data/nebular data/media
sudo chown 10001:10001 data/nebular
SHROUD_DATA_DIR="$PWD/data" docker compose -f docker-compose.yml -f docker-compose.local.yml -f docker-compose.data-dir.yml up -d --build

curl http://127.0.0.1:8080/api/v1/health/live
# {"status":"ok"}
```

Those commands start the API, the web client, Postgres, Redis and Nebular. The operator console is the `admin` profile, and the TURN relay is the `calls` profile. `./deploy.sh --admin` and the wizard turn those on.

| Service | Local port | Notes |
| --- | --- | --- |
| `web` | `8081` | SPA + reverse-proxy `/api/v1` (incl. WebSocket), `/admin` and `/api/admin` |
| `api` | `127.0.0.1:8080` | Axum `/api/v1`; iOS talks here; migrations on startup. This machine only unless `API_BIND` is set |
| `nebular` | `127.0.0.1:9000` | Media store (this machine only); clients use API `/media/{id}/content` |
| `postgres` | `127.0.0.1:5432` | Database (this machine only); user/db from `.env` |
| `redis` | `127.0.0.1:6379` | Fan-out, presence and shared rate limits (this machine only). Needs `REDIS_PASSWORD`. Nothing is kept on disk |

Logging: set `RUST_LOG` in `.env` (wizard default `info`). At `info` the API logs routes and
outcomes but no user, device, chat or call ids; `debug` and `trace` add them, so turn them back
down after looking into something. Compose keeps at most 3 × 10 MB of logs per container.
Behind NPM, its access log records each request's full URL, including the token of an operator
setup link. Turn it off on the console's proxy host, or finish setup as soon as the link is made
([docs/admin.md](docs/admin.md#setup-links-and-proxy-logs)).

Stop:

```bash
./deploy.sh --down              # keep the data
./deploy.sh --down --volumes    # wipe Postgres / Nebular / media data
```

The API logs in to Postgres as its own role, `shroud_api`, with `API_DB_PASSWORD`; every `./deploy.sh` sets that password on the role before the API starts, so it may be changed in `.env`. `POSTGRES_PASSWORD` is the superuser's, which no service uses; Postgres applies it only the first time it sets up its data, so changing it in `.env` later changes nothing. The deploy and the init scripts hand `API_DB_PASSWORD` and `ADMIN_DB_PASSWORD` to `psql` through the postgres container's environment (`\getenv`), never as a command-line argument.

Schema `public` belongs to `shroud_api`, so in the API's database the superuser searches `pg_catalog` alone: a function or operator the API's role put in `public` never runs with the superuser's rights. Every SQL step the deploy runs as the superuser sets this itself, and `api-role.sql` makes it the superuser's default in that database. In `psql` as the superuser, name the API's tables with their schema (`SELECT count(*) FROM public.users`) rather than adding `public` to the search path.

The API's operator listener (`OPERATOR_PORT`, 8090, on while `OPERATOR_TOKEN` is set) is never published. It binds only the API's address on `shroud-internal`, which Compose names with the alias `shroud-api-operator`, so in `npm` mode no container on `proxy-network` can connect to it. The console reaches it at `http://api:8090`.

The web, API, Nebular and console containers run with a read-only root file system, `no-new-privileges`, and every capability dropped except the few their entrypoints need. The web container's nginx writes only its rendered config, its pid and its temp files, all to tmpfs (`/run`, and `/var/cache/nginx` capped at 64 MB). Console requests are capped at 64 KB (413 past that), and API uploads stream through without landing there. It keeps `NET_BIND_SERVICE`, `SETUID`, `SETGID` and `CHOWN`, so its master can bind port 80, start the workers as `nginx` and give them the temp directories.

Every image is pinned by digest with its tag kept in front (`postgres:16-alpine@sha256:…`), in `docker-compose.yml` and in the Dockerfiles, so a pull or rebuild can't swap one. Dependabot (`.github/dependabot.yml`) proposes new digests and new crate, npm and GitHub Actions versions as pull requests against `dev`. The Postgres and Redis digests in `.github/workflows/` and the data tool image of the deploy scripts and `orbit.toml` follow `docker-compose.yml` by hand.

Rebuild after server or web changes: `./deploy.sh --rebuild`.

### Two stacks on one machine

Containers, the internal network and the named volumes all take their names from the Compose project name: `<project>-postgres`, `<project>-api`, `<project>-internal`, `<project>_shroud_pg_data` and so on. The project name is the checkout's folder name unless `.env` sets `COMPOSE_PROJECT_NAME`, so a plain clone in a folder named `shroud` keeps the names it always had (`shroud-postgres`, `shroud-internal`, `shroud_shroud_pg_data`) and its data.

A second checkout on the same machine is a separate stack as long as its project name differs: its own containers, network and volumes, and none of its containers can reach the first one's database. Two checkouts in folders with the same name (`~/a/shroud` and `~/b/shroud`) would share one project, so give the second its own name in its `.env` before its first deploy. In `local` mode the host ports are fixed by default, and two stacks can't publish the same one, so pick free ones too:

```bash
# .env of the second checkout
COMPOSE_PROJECT_NAME=shroud-two
WEB_PORT=8181
API_PORT=8180
POSTGRES_PORT=5532
REDIS_PORT=6479
NEBULAR_PORT=9100
```

Set the web URLs to match (`WEB_PUBLIC_URL=http://localhost:8181`, `CORS_ALLOWED_ORIGINS` the same, `API_PUBLIC_URL=http://localhost:8180`); the wizard asks for the web and API ports and URLs. With `npm`, both stacks join `proxy-network` and NPM reaches the second one at `http://shroud-two-web:80` and `http://shroud-two-api:8080`; `./deploy.sh --status` prints them. Each web nginx sends `/api/v1` and the console to its own stack's containers by name. Their APIs and nginx trust every address on `proxy-network` to name the client (`TRUST_PROXY_NETWORKS`), so each stack also trusts the other's nginx there, as it trusts any container on that network. The `calls` profile runs coturn on the host network at port 3478 and the relay range, so only one stack per machine can turn it on.

Don't change the project name of a stack that already holds data: the new name points it at new, empty volumes, and the old ones stay behind under the old name. An upgrade from a release that pinned the names changes nothing for a checkout in a folder named `shroud`. A checkout in another folder gets containers and a network under its own name on the next deploy; its volumes were named after the folder already, so it keeps its data, and the old `shroud-internal` network it leaves behind can go once nothing uses it (`docker network rm shroud-internal`). Behind NPM, point that checkout's proxy hosts at `<project>-web` and `<project>-api`.

### Data storage

Postgres, Nebular (media blobs) and the API's media folder keep their data in one of two places. Redis keeps nothing on disk.

| Mode | Where | Turn on |
| --- | --- | --- |
| Named volumes (default) | Docker volumes `<project>_shroud_pg_data`, `_shroud_nebular_data`, `_shroud_media_data` (`<project>` is the checkout's folder name, e.g. `shroud`) | `./deploy.sh --named-volumes` |
| Data folder | `database/`, `nebular/` and `media/` inside one folder, `./data` by default | `./deploy.sh --data-dir [path]` |

`--data-dir` takes a path relative to the repository or an absolute one, saves it in `.env` as `SHROUD_DATA_DIR`, and deploys; later plain `./deploy.sh` runs keep it. `--named-volumes` removes the setting. Windows: `.\deploy.ps1 -DataDir [path]` and `-NamedVolumes`. The wizard asks too. `--status` shows which storage is in use. The files in the folders belong to the containers' users (Postgres uid 70, Nebular 10001, media `nobody`), so `./deploy.sh --down --volumes` empties those three folders through a container and leaves everything else in the folder alone.

**Back up** with the stack down (`./deploy.sh --down`): in folder mode, copy the data folder as root (or with `sudo`) so owners and modes stay; with named volumes, copy each volume out through a container:

```bash
docker run --rm -v shroud_shroud_pg_data:/from:ro -v "$PWD/backup/database:/to" postgres:16-alpine cp -a /from/. /to/
```

**Switching** never moves, deletes or overwrites data on its own. When the side you leave holds a database and the other side is empty, the switch stops and prints the copy commands for your setup. Copy with the stack down, then switch:

```bash
./deploy.sh --down
mkdir -p data/database data/nebular data/media
docker run --rm -v shroud_shroud_pg_data:/from:ro -v "$PWD/data/database:/to" postgres:16-alpine cp -a /from/. /to/
docker run --rm -v shroud_shroud_nebular_data:/from:ro -v "$PWD/data/nebular:/to" postgres:16-alpine cp -a /from/. /to/
docker run --rm -v shroud_shroud_media_data:/from:ro -v "$PWD/data/media:/to" postgres:16-alpine cp -a /from/. /to/
./deploy.sh --data-dir
```

Going back works the same way the other round: create each volume with Compose's labels (`docker volume create --label com.docker.compose.project=shroud --label com.docker.compose.volume=shroud_pg_data shroud_shroud_pg_data`), copy `data/database` into it, and so on, then `./deploy.sh --named-volumes`. Or add `--migrate` to the switch: after you confirm, it stops the stack and runs those copies itself. Either way the old volumes or folders stay where they are; remove them once the switch works (`docker volume rm …`, or `docker run --rm -v "$PWD/data:/data" postgres:16-alpine rm -rf /data/database /data/nebular /data/media`).

## Android APK

Same shape as `./deploy.sh`. The first run asks what to build and writes `android/.apk.env`. Later runs reuse those options.

```bash
./apk.sh            # build (wizard on the first run)
./apk.sh --edit     # change an option
./apk.sh --init     # ask again, then build
./apk.sh --status   # show the saved options
./apk.sh --clean    # this build only: clean first
```

The default is a signed phone release. It opens on the official server, and the APK is copied to `~/Desktop/Shroud`. The release key is created once at `~/.shroud/shroud-release.p12` (RSA 4096, valid 30 years) and reused, so the next file installs over the last one. Back it up with its password: without both, no release installs over the last one. The version code goes up by one after each build that works. `android/.apk.env` holds the options and the keystore password. It is not committed. Change it by hand, or use `--edit`.

## Server (native Cargo — optional)

Useful for fast iteration without rebuilding the image. Keep Compose infra running with host ports:

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d postgres redis nebular

cp server/.env.example server/.env
# Point at host-mapped ports (defaults already do):
# DATABASE_URL=postgres://shroud:shroud@127.0.0.1:5432/shroud
# REDIS_URL=redis://:<REDIS_PASSWORD>@127.0.0.1:6379
# NEBULAR_URL=http://127.0.0.1:9000
# Nebular's access key: copy NEBULAR_ACCESS_KEY_ID / NEBULAR_SECRET_ACCESS_KEY from the
# repository's .env into server/.env. Without NEBULAR_URL, media goes to MEDIA_DATA_DIR.

cd server && cargo run -p shroud-server
```

Server tests need Postgres (`DATABASE_URL`, and they pass as skipped without it). Media tests use a temp directory. Set `SHROUD_TEST_NEBULAR_URL`, `SHROUD_TEST_NEBULAR_ACCESS_KEY_ID` and `SHROUD_TEST_NEBULAR_SECRET_ACCESS_KEY` to run them, and `tests/media_store_nebular.rs`, against a Nebular set up like `docker-compose.yml`:

```bash
cd server && DATABASE_URL=postgres://… cargo test -p shroud-server
```

## iOS

Open `ios/shroud.xcodeproj` in Xcode, select the **shroud** scheme, and run on a simulator.

Debug API base URL: `http://127.0.0.1:8080/api/v1` (requires the Compose `api` service or a local `cargo run`).

## Tests

```bash
# Server (requires Postgres — start compose infra or full stack)
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d postgres
cd server && cargo test --workspace
cd server && cargo clippy --all-targets -- -D warnings
cd server && cargo fmt --check

# iOS
xcodebuild test -scheme shroud -destination 'platform=iOS Simulator,name=iPhone 17' -project ios/shroud.xcodeproj

# Admin console. The page tests need ADMIN_TEST_DATABASE_URL and GRANT_TEST_SUPER_URL.
# Without either one they return immediately, so a green run is not proof they executed.
cd admin/api && cargo test
cd admin/api && cargo clippy --all-targets -- -D warnings
# CI creates the console's role with server/docker/init-admin-role.sh first. Run from the host, that
# script needs psql 15 or newer: it reads the password with \getenv.
# The column grants with the API's own role, on a throwaway Postgres where api-role.sql ran
# first: the steps of the "grants with the API role" job in .github/workflows/admin.yml.
cd admin/api && GRANT_TEST_API_URL=postgres://shroud_api:…@localhost:5432/shroud cargo test --test grants -- --skip api_role_cannot_hijack_the_superuser_deploy_sql
cd admin/ui && npm ci --ignore-scripts && npm run typecheck && npm run build
```

## Security

Message plaintext and private keys stay on the device. The server relays ciphertext and keeps what delivery needs: who is connected to whom, when a message was sent, push tokens, and a slow hash of the username rather than the name. See [docs/architecture.md](docs/architecture.md), [docs/anonymity-plan.md](docs/anonymity-plan.md), [docs/server-plan.md](docs/server-plan.md), and `.cursor/rules/security-crypto.mdc`.

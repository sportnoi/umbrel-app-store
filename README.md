# Finance Casa App Store

A private [Umbrel](https://umbrel.com) community app store, targeting
**umbrelOS 1.7.4**. Two apps:

| App | What it is | Source |
|---|---|---|
| **Finance Casa** (`finance-casa`) | self-hosted home finance tracker | [sportnoi/home-finance-tracker](https://github.com/sportnoi/home-finance-tracker) (private) |
| **Photo Frame Dashboard** (`finance-photoframe`) | family wall dashboard — calendar, photos, chores, shopping | [sportnoi/photo-frame-dashboard](https://github.com/sportnoi/photo-frame-dashboard) (public) |

> The `finance-` prefix on both ids is forced by umbrelOS, not a description:
> every app id must be prefixed with the store id, which is `finance`. See
> [Adding another app to this store](#adding-another-app-to-this-store).

## Install

On your Umbrel: **App Store → ⋯ (top right) → Community App Stores**, then add:

```
https://github.com/sportnoi/umbrel-app-store
```

"Finance Casa" then appears under the store and installs like any other app.

> The repository must be **publicly readable** — Umbrel clones community stores
> unauthenticated and cannot use your GitHub credentials.

## Layout

```
umbrel-app-store.yml          store manifest (id: finance)
finance-casa/                 app: Finance Casa
  umbrel-app.yml              app manifest (id: finance-casa)
  docker-compose.yml          frontend + backend + telegram-bot
  icon.svg                    app icon
  gallery/                    store screenshots (1.jpg, 2.jpg, 3.jpg)
finance-photoframe/           app: Photo Frame Dashboard
  umbrel-app.yml              app manifest (id: finance-photoframe)
  docker-compose.yml          one service, pulled straight from GHCR
  icon.svg                    app icon
  gallery/                    store screenshots (1.jpg, 2.jpg, 3.jpg)
ONBOARDING-A-NEW-APP.md       prompt for containerising the next app
RELEASING.md                  Finance Casa release runbook
lan-proxy/                    LAN HTTPS reverse proxy (never installed)
scripts/                      host-side: registry unit, backup, cert minting
```

> **Naming:** umbrelOS requires each app's `id` and directory to be prefixed
> with the store `id`. Store `finance` + app `casa` gives `finance-casa`, so the
> directory is `finance-casa/` rather than `finance-app/`.

## Architecture

| Service | Image | Reachable from |
|---|---|---|
| `app_proxy` | Umbrel built-in | Host `:3333` |
| `frontend` (Next.js, :3000) | `localhost:5000/home-finance-tracker-frontend` | app_proxy only |
| `backend` (`server.py`, :8080) | `localhost:5000/home-finance-tracker-backend` | `frontend` only — no host port |
| `telegram-bot` | `localhost:5000/home-finance-tracker-telegram-bot` | internal only |

### Differences from the app repo's `docker-compose.yml`

| Upstream | Here | Why |
|---|---|---|
| `build:` from local context | `image:` from a local registry mirror | umbrelOS pulls images, it never builds |
| `ports: ["${FRONTEND_PORT}:3000"]` | no `ports:` | `port: 3333` in `umbrel-app.yml` publishes it via `app_proxy` |
| `container_name: finance-*` | removed | umbrelOS names containers `finance-casa_<service>_1`; `app_proxy` cannot find the app otherwise |
| `networks: finance_net` | removed | umbrelOS manages the app network and puts `app_proxy` on it |
| `./data:/data` | `${APP_DATA_DIR}/data:/data` | same directory, addressed the way Umbrel expects |
| `restart: unless-stopped` | `restart: on-failure` | Umbrel's convention, so it honours a stopped app |
| plain `depends_on` | `depends_on` + backend healthcheck | ordering that waits for the port to actually accept connections |

`BACKEND_URL=http://backend:8080` and `FINANCE_DB_PATH=/data/finance.db` are
unchanged from upstream.

## Data

Everything lives in one directory on the Umbrel host — `${APP_DATA_DIR}/data`,
i.e. `/home/umbrel/umbrel/app-data/finance-casa/data`, containing `finance.db`.
Both `backend` and `telegram-bot` bind-mount it at `/data`, matching upstream.

### Ownership

The backend runs as `appuser` (uid 1000). A bind-mount source that does not
exist is created by Docker as **root-owned**, which leaves the container unable
to write and crashing on start. So `data/` and `finance.db` must be owned by
uid 1000:

```sh
sudo mkdir -p /home/umbrel/umbrel/app-data/finance-casa/data
sudo chown -R 1000:1000 /home/umbrel/umbrel/app-data/finance-casa/data
```

The backend image cannot create a schema from scratch — `setup_database.py` and
`migrate_multiuser.py` are excluded from it by the app repo's `.dockerignore`,
so `categories`, `expenses` and `users` are never created. A fresh install
therefore needs an existing `finance.db` copied in **before** first start.

### Backup

Do **not** plain-copy `finance.db` while the app runs — the backend and the
Telegram bot both hold it open, and you can capture a torn file. Use the
sqlite3 backup API, which is safe against concurrent writers:

```sh
sudo sh scripts/backup-finance-casa.sh
```

It writes `/home/umbrel/backups/finance-casa/finance-<timestamp>.db.gz`, keeps
the newest 14 and prunes older ones. Override with `FINANCE_CASA_BACKUP_DIR`
and `FINANCE_CASA_BACKUP_KEEP`.

Copy the script to `/home/umbrel/scripts/` first — the store clone under
`app-stores/` is overwritten on every refresh.

### Scheduling it nightly

umbrelOS ships no `cron`, so use a systemd timer.

```sh
sudo tee /etc/systemd/system/finance-casa-backup.service >/dev/null <<'EOF'
[Unit]
Description=Finance Casa database backup
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/sh /home/umbrel/scripts/backup-finance-casa.sh
EOF

sudo tee /etc/systemd/system/finance-casa-backup.timer >/dev/null <<'EOF'
[Unit]
Description=Nightly Finance Casa database backup

[Timer]
OnCalendar=*-*-* 03:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now finance-casa-backup.timer
```

`Persistent=true` catches up a run missed while the machine was off.

Check and test:

```sh
systemctl list-timers finance-casa-backup.timer
sudo systemctl start finance-casa-backup.service   # run once, now
journalctl -u finance-casa-backup -n 30 --no-pager
ls -la /home/umbrel/backups/finance-casa/
```

Units in `/etc/systemd/system/` may not survive a umbrelOS update, which
manages its own root filesystem. Re-check `systemctl list-timers` after an OS
upgrade.

Backups on the same disk are not backups. Pull them somewhere else
periodically. Note that scp reads anything before a colon as a hostname, so a
Windows drive path as the destination fails with
`Could not resolve hostname c` — cd to the destination and use `.` instead:

```powershell
cd D:\backups
scp "umbrel@<umbrel-ip>:/home/umbrel/backups/finance-casa/*.db.gz" .
```

Quote the remote side so the glob is expanded by the remote shell rather than
the local one.

If the destination is a cloud-synced folder (Dropbox, OneDrive, iCloud), the
database leaves your machine in readable form — which undoes much of the point
of self-hosting it. Encrypt before it syncs:

```sh
gpg --symmetric --cipher-algo AES256 \
  /home/umbrel/backups/finance-casa/finance-2026-09-03-0330.db.gz
```

and copy only the resulting `.gpg` file.

### Restore

```sh
# stop the app from the dashboard first
gunzip -c /home/umbrel/backups/finance-casa/finance-2026-09-03-0330.db.gz \
  | sudo tee /home/umbrel/umbrel/app-data/finance-casa/data/finance.db >/dev/null
sudo chown 1000:1000 /home/umbrel/umbrel/app-data/finance-casa/data/finance.db
# then start the app
```

Verify a backup is readable without restoring it:

```sh
gunzip -c /home/umbrel/backups/finance-casa/finance-2026-09-03-0330.db.gz > /tmp/check.db
python3 -c "import sqlite3;print(sorted(r[0] for r in sqlite3.connect('/tmp/check.db').execute(\"select name from sqlite_master where type='table'\")))"
rm /tmp/check.db
```

You should see `users`, `expenses`, `categories` and `budgets` among the tables.

## Telegram bot token

umbrelOS has no UI for per-app secrets. Create
`/home/umbrel/umbrel/app-data/finance-casa/.env`:

```sh
sudo tee /home/umbrel/umbrel/app-data/finance-casa/.env >/dev/null <<'EOF'
TELEGRAM_BOT_TOKEN=123456789:AAaBbCc...
EOF
sudo chown 1000:1000 /home/umbrel/umbrel/app-data/finance-casa/.env
sudo chmod 600 /home/umbrel/umbrel/app-data/finance-casa/.env
```

then restart the app.

**The `chown` is not optional.** `sudo tee` creates the file as `root:root`, and
mode 600 then makes it unreadable to anyone else. umbreld runs compose as the
`umbrel` user (uid 1000), and `env_file` is read at config-parse time — so a
root-owned 600 `.env` makes compose fail to parse the whole project. Every
service stops, not just the bot, and an in-flight update hangs part-way. The
symptom is no containers at all plus an app stuck mid-update; the fix is the
`chown` above followed by `sudo systemctl restart umbrel`.

The `telegram-bot` service pulls this in with an explicit
`env_file: ${APP_DATA_DIR}/.env`. Compose's *implicit* `.env` lookup does not
work here: umbreld invokes compose with several `-f` files, including its own
under `/opt/umbreld/source/modules/apps/legacy-compat/`, so the project
directory is not this app's data directory and a `.env` sitting there is never
read. An absolute `env_file` path sidesteps the question entirely.

For the same reason there is no `TELEGRAM_BOT_TOKEN` under the service's
`environment:` key — `environment:` wins over `env_file:`, so a
`${TELEGRAM_BOT_TOKEN:-}` default would resolve to empty and overwrite the real
token.

**The `.env` file must exist before installing**, or the service fails to start
and takes the install with it. If you do not want the bot, either create the
file empty (`sudo touch`) or delete the `telegram-bot` service from
`docker-compose.yml`.

Verify the token actually reached the container:

```sh
sudo docker inspect finance-casa_telegram-bot_1 --format '{{json .Config.Env}}' | tr ',' '\n' | grep TELEGRAM
```

## Images: GHCR build, local mirror

umbrelOS does **not** run `docker build` — it only pulls — so all three images
are built and published by `.github/workflows/publish-images.yml` in the app
repo, tagged from a `v*` git tag.

They are **not** pulled from GHCR by Umbrel, though. umbreld pulls through the
Docker Engine API (`docker-modem`), and unlike the `docker` CLI the Engine API
never reads `~/.docker/config.json` — the CLI attaches credentials as an
`X-Registry-Auth` header per request, and the daemon stores none itself. So a
private GHCR package fails at install with:

```
Error: (HTTP code 401) - Head "https://ghcr.io/v2/sportnoi/home-finance-tracker-frontend/manifests/1.0.0": unauthorized
```

`docker login` on the host does not fix this; it only helps the CLI.

To keep the packages private, the Umbrel host runs its own registry on
`127.0.0.1:5000` and the images are mirrored into it. Docker permits plain HTTP
to `localhost` with no `insecure-registries` entry, and loopback binding keeps
it off the LAN.

### One-time: start the registry

Supervised by systemd, not Docker's restart policy — see
`scripts/local-registry.service` for why.

```sh
sudo mkdir -p /home/umbrel/registry-data
sudo cp scripts/local-registry.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now local-registry
curl -s http://localhost:5000/v2/_catalog
```

### Every release: mirror the new images

With the host logged in to GHCR (`docker login ghcr.io -u sportnoi`, classic PAT
with `read:packages`):

```sh
VERSION=1.0.0
for img in backend frontend telegram-bot; do
  sudo docker pull  ghcr.io/sportnoi/home-finance-tracker-$img:$VERSION
  sudo docker tag   ghcr.io/sportnoi/home-finance-tracker-$img:$VERSION \
                    localhost:5000/home-finance-tracker-$img:$VERSION
  sudo docker push  localhost:5000/home-finance-tracker-$img:$VERSION
done
```

Then bump the three tags in `finance-casa/docker-compose.yml` and `version:` in
`umbrel-app.yml`.

Restarts do not need the registry — the images stay in the host's image cache;
only installs and updates pull. Making the GHCR packages public instead would
remove the mirror step entirely, at the cost of publishing the built app.

## Nginx Proxy Manager

`app_proxy` sets `PROXY_AUTH_ADD: "false"` so Umbrel's own auth layer does not
sit in front of the app — that layer misbehaves behind an external reverse
proxy. Point an NPM proxy host at:

```
Forward Hostname/IP: <your Umbrel LAN IP>
Forward Port:        3333
Websockets Support:  enabled
```

Enable **Block Common Exploits** and attach a certificate. Because Umbrel's auth
is off, the app's own login is the only gate — verify it holds before exposing
this beyond your LAN.

Host port 3333 avoids the 3000–3010 / 8080–8099 / 9000 ranges that Umbrel
community apps commonly take. The app repo's `.env.example` defaults to 8347
instead; either is fine, but `port:` in `umbrel-app.yml` is what matters here.

### NPM cannot have ports 80 or 443 on the Umbrel

On umbrelOS 2.0, umbreld binds **both** 80 and 443, and binds them as wildcards:

```
LISTEN *:80    users:(("node",pid=1177))
LISTEN *:443   users:(("node",pid=1177))
```

A wildcard socket covers every address the host has, so the kernel refuses any
attempt to bind `<some-ip>:443` alongside it. That rules out all of:

- **Rebinding NPM to 443.** It worked on umbrelOS 1.7.4, when only port 80 was
  taken, by editing NPM's rendered compose. umbrelOS reverted that edit on every
  app update, and 2.0 took the port outright.
- **Giving the host a second LAN IP** and binding NPM to that. The wildcard
  covers the new address too.
- **Forwarding** `<second-ip>:443` to NPM's port. Same reason — the listener
  cannot be created.

So the app is reached at NPM's own published port:

```
https://finance.casa:40443
```

For a URL with no port, the reverse proxy has to live on a **different host** —
any always-on device with its own IP, where nothing contests 80 and 443. That
also ends the pattern of umbrelOS reclaiming things placed on it: the rendered
compose twice, then the port itself.

Check what umbrelOS 2.0 offers natively before building anything. It serves
HTTPS itself now, so it may also handle custom domains for apps, which would
make an external proxy unnecessary for this.

## Icons and gallery images

Both must be **absolute URLs** in `umbrel-app.yml`. Files sitting in this
directory are not served by umbreld.

`app-repository.ts` builds them from Umbrel's own gallery repository, keyed by
app id:

```js
gallery: meta.id === 'umbrel-app-store'
  ? app.gallery.map(f => `https://getumbrel.github.io/umbrel-apps-gallery/${app.id}/${f}`)
  : app.gallery,                                          // community: verbatim
// TODO: make this work for custom repos
icon: app.icon ?? `https://getumbrel.github.io/umbrel-apps-gallery/${app.id}/icon.svg`,
```

A community store cannot publish into that repository, so the icon fallback
404s and the dashboard shows its placeholder. The `TODO` is upstream's own.

Two consequences:

- **`icon:`** is an optional manifest field that takes precedence over the
  fallback. Set it and the icon works.
- **`gallery:`** entries are passed through verbatim for a community store, so
  bare filenames resolve against the dashboard's own origin
  (`umbrel.local/community-app-store/...`) and 404. Full URLs are used as given.

`raw.githubusercontent.com` serves these correctly — `image/svg+xml`,
`image/jpeg`, and `access-control-allow-origin: *` — so the files in this repo
are their own host, with no GitHub Pages or CDN needed. **This only works while
the repository is public**, which it must be anyway for Umbrel to clone it.

A version bump is required for the dashboard tile to pick up a changed icon,
since the installed app reads its own copy of the manifest.

## Updating the app

See **[RELEASING.md](RELEASING.md)** for the full release runbook — ordering,
preconditions, verification, known error signatures and rollback.

The one rule worth repeating here: **mirror the images into the host registry
before bumping the store version.** Umbrel offers the update the moment it sees
a new version, and a pull failure at that point takes the running containers
down with it.

A version bump is also required for a compose-only change — umbreld renders its
own copy of `docker-compose.yml` into `app-data/` at install time, and only an
update regenerates it.

## Photo Frame Dashboard

A family wall dashboard. One Node 22 service serving both its API and its
frontend, on host port **8790**.

### How it differs from Finance Casa

| | Finance Casa | Photo Frame Dashboard |
|---|---|---|
| Image source | `localhost:5000` mirror | **`ghcr.io` directly** |
| Why | private package; umbreld's Engine API cannot authenticate | public repo, public package, anonymous pull works |
| Services | 4 | 1 |
| Secrets | `TELEGRAM_BOT_TOKEN` in `.env` | none in the environment — calendar feeds live in `config.json` |
| Login | the app's own | **none at all** |

The whole `localhost:5000` mirror mechanism exists only for private packages.
This app does not touch it, so a release here is just a tag, a version bump and
Update. Confirm the package is still anonymously pullable with:

```sh
curl -s https://ghcr.io/v2/sportnoi/photo-frame-dashboard-dashboard/tags/list
```

If that ever needs a token, the source repo has been made private and
`finance-photoframe/docker-compose.yml` must switch to the mirror.

### Installing

Create the data directory **before** installing. The server checks it is
writable at startup and exits with `DATA_DIR /data is not writable by uid 1000`
if Docker created it root-owned:

```sh
sudo mkdir -p /home/umbrel/umbrel/app-data/finance-photoframe/data/photos
sudo chown -R 1000:1000 /home/umbrel/umbrel/app-data/finance-photoframe/data
```

Then install from the store. On first start the server writes `config.json`,
`state.json` and `photos-meta.json` into that directory itself.

### Then fix the defaults — this is not optional

The app is a fork, and its defaults are the upstream project's: timezone
`Pacific/Auckland`, Auckland weather, New Zealand supermarkets, and people
called "Parent 1", "Parent 2" and "Kid 1". It comes up working but wrong.

```sh
sudo nano /home/umbrel/umbrel/app-data/finance-photoframe/data/config.json
```

Set `timezone`, `location` (name, lat, lon), `people`, `stores`, and add your
calendars. Then restart the app from the dashboard — `config.json` is read once
at startup.

> **`config.json` holds secrets.** A Google Calendar "secret address in iCal
> format" is a credential: anyone with the URL can read that calendar. The file
> is created mode 644, so tighten it:
>
> ```sh
> sudo chmod 600 /home/umbrel/umbrel/app-data/finance-photoframe/data/config.json
> sudo chown 1000:1000 /home/umbrel/umbrel/app-data/finance-photoframe/data/config.json
> ```
>
> Note this also means the config is **not** covered by the Finance Casa backup
> script, which only backs up `finance.db`. Keep a copy of `config.json`
> somewhere if rebuilding those feeds by hand would annoy you.

Timezone is deliberately not passed as an environment variable: the server sets
`process.env.TZ` from `config.json` on startup, so anything compose passes is
overwritten.

### Photos

Drop files into the `photos` subdirectory:

```sh
sudo rsync -a --chown=1000:1000 /path/to/photos/ \
  /home/umbrel/umbrel/app-data/finance-photoframe/data/photos/
```

Nested directories are walked. Orientation comes from EXIF, and derived sizes
are cached under `data/cache/`, which is safe to delete — it regenerates.

Deleting it is worth doing after a release that changes how photos are
rendered, because the cache is keyed by filename rather than invalidated:
0.1.4 switched from cropped to uncropped thumbnails and writes them under new
names, so the old cropped files stay on disk forever without ever being read
again. Check the size, then clear it:

```sh
sudo du -sh /home/umbrel/umbrel/app-data/finance-photoframe/data/cache
sudo rm -rf /home/umbrel/umbrel/app-data/finance-photoframe/data/cache
```

Safe with the app running — the directory is recreated on the next photo
request, and the first slideshow load afterwards is slower while thumbnails
are regenerated. `photos-meta.json` is a different thing and should be left
alone: it holds each photo's date and orientation, and is re-derived
automatically when its own format changes.

### No login, by choice

`PROXY_AUTH_ADD` is `"false"` in the compose file so a wall tablet comes back up
unattended after a power cut. This app ships no login of its own, so **anyone
on the LAN who reaches `http://<umbrel-ip>:8790` sees the whole dashboard** —
calendars, photos, shopping lists, chores. Your network is the only boundary.

Set it to `"true"` and bump the version to put Umbrel's auth back in front.

### Releasing

Simpler than Finance Casa, because there is no mirror step:

1. Tag the app repo (`git tag v0.2.0 && git push origin v0.2.0`) and let the
   `publish` workflow go green.
2. Confirm the tag is live: `curl -s https://ghcr.io/v2/sportnoi/photo-frame-dashboard-dashboard/tags/list`
3. Bump `image:` in `finance-photoframe/docker-compose.yml` and `version:` plus
   `releaseNotes:` in `finance-photoframe/umbrel-app.yml`. Push to `main`.
4. `sudo systemctl restart umbrel`, then click **Update**.

The version bump is still mandatory for a compose-only change — umbreld renders
its own copy of the compose file at install time and only an update regenerates
it. And as with any release here: **never re-point a tag that has already been
published.** Move to the next version instead.

## Recovering from an umbrelOS update

umbrelOS manages its own root filesystem and **replaces it on update**, so
everything placed under `/etc` and `/root` is gone afterwards. `/home/umbrel`
survives, so `registry-data`, `finance.db` and existing backups are intact —
only the wiring is lost.

```sh
sudo sh /home/umbrel/scripts/post-umbrelos-update.sh          # repair
sudo sh /home/umbrel/scripts/post-umbrelos-update.sh --check  # report only
```

Idempotent, so run it whenever anything is in doubt. It exits non-zero and
lists what still needs a human.

| What the update deletes | How it shows up |
|---|---|
| `/etc/systemd/system/local-registry.service` | `Unit local-registry.service not found`, then every app update fails with `connection refused` on `localhost:5000` |
| `/etc/systemd/system/finance-casa-backup.{service,timer}` | **nothing at all** — the nightly backup simply stops running |
| `/root/.docker/config.json` | `sudo docker pull` from GHCR fails with `unauthorized` |

The backup timer is the dangerous one, because its failure is silent. A
registry that is missing announces itself at the next release; a backup that
stopped three weeks ago announces itself only when you need the backup. That
is why the script reports the newest backup's filename and date rather than
just the timer's state.

The GHCR credential is the confusing one. `sudo docker login` writes to
`/root/.docker/config.json`, which is on the OS partition, so after an update
root has no credentials. An image already in the local cache still pulls
("up to date", no auth needed), while the new tag you actually want fails with
`unauthorized` — which reads as "that tag does not exist" when in fact the
credential is simply gone. Check the registry, not the tag:

```sh
# Did the workflow publish it? (needs read:packages on the token)
curl -s -u sportnoi:$GHCR_PAT \
  "https://ghcr.io/token?scope=repository:sportnoi/home-finance-tracker-backend:pull&service=ghcr.io"
```

The script cannot re-run `docker login` for you — that needs the PAT — so it
reports the missing credential and tells you the command.

Keep the script at `/home/umbrel/scripts/`, not in the store clone under
`app-stores/`, which is overwritten on every store refresh.

## Adding another app to this store

**[ONBOARDING-A-NEW-APP.md](ONBOARDING-A-NEW-APP.md)** is a prompt to hand to an
agent working in a *new application's* repository. It specifies the
containerisation that repo has to deliver — Dockerfiles, a GHCR publish
workflow, the state and first-run contract, the healthcheck — and ends with a
handover table carrying everything needed to write the app's
`docker-compose.yml` and `umbrel-app.yml` here. The app repo never edits this
one.

### The id prefix constrains what can live here

umbrelOS requires every app's `id` to be prefixed with the store's `id`, and
this store's is `finance`. So a second app here must be called
`finance-<something>`, which only reads sensibly if it is finance-adjacent.

For an unrelated app there are three options, in order of preference:

1. **A second community store repository.** umbrelOS accepts any number of them,
   and this one stays as it is. Cheapest by a wide margin.
2. **Live with the prefix** — `finance-notes` is ugly but costs nothing.
3. **Rename this store's `id`** to something neutral. This changes
   `finance-casa` to a new app id, which means the app-data directory path
   changes, which means uninstalling and reinstalling Finance Casa and moving
   `/home/umbrel/umbrel/app-data/finance-casa/` by hand. Only worth it before
   there is data to lose.

## Open items

Deferred work, recorded so it isn't lost between sessions.

- **Encrypt backups automatically.** `scripts/backup-finance-casa.sh` writes
  plain gzipped SQLite. When the destination is a cloud-synced folder the
  database leaves the machine readable. Extend the script to encrypt with
  `gpg --symmetric --passphrase-file` (or `age`) using a keyfile at
  `/home/umbrel/.finance-casa-backup.key` (mode 600), so the nightly systemd
  timer produces `.gpg` files without prompting. Keep the passphrase somewhere
  that is not the backup destination.

- **Rotate the Telegram bot token.** The token was exposed in plaintext during
  setup. It is also written to the container log on every poll, because
  python-telegram-bot logs the full request URL at INFO level. Revoke via
  BotFather (`/mybots` -> the bot -> API Token -> Revoke current token), update
  `.env`, restart, then truncate the old container log. Separately, add
  `logging.getLogger("httpx").setLevel(logging.WARNING)` to `telegram_bot.py`
  so a credential is not logged every ten seconds.

- **Gallery images are branded cards, not screenshots.** Replace
  `finance-casa/gallery/1.jpg`-`3.jpg` with real screenshots if the UI is ever
  safe to photograph. Same filenames, no other change needed.

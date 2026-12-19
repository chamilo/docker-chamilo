# Setup

First-run and production notes for the `docker-chamilo` image.

## What's in the image

- **PHP-FPM**, 8.3 by default (the `www` pool on `127.0.0.1:9000`)
- **nginx** (HTTP on `:80`) — the web tier
- The **Chamilo LMS** source, fetched at build time at a pinned ref
  (`CHAMILO_LMS_REF` in the `Dockerfile`)
- The LMS front-end assets (`public/build/`), built at image build time
- Composer dependencies + the Symfony `assets:install` step, already run

The container starts both PHP-FPM and nginx via `entrypoint.sh`, and stops
if either one exits, so the restart policy brings the pair back. Any other
command runs instead of the web tier, e.g.
`docker compose run --rm chamilo php bin/console list`.

## What persists

Everything the LMS writes at runtime lives in one volume, mounted at
`/var/lib/chamilo` (`chamilo_data` in the compose file): the `.env` and
config files the web installer writes, the JWT keys, uploads, themes and
logs. The rest of the app stays in the image, so rebuilding or upgrading the
image keeps the installation. Back up `chamilo_data` together with
`db_data`.

## Bring up the full stack

```bash
# 1. Provide a local .env (gitignored; template in .env.example)
cp .env.example .env

# 2. Start the full stack (app + MariaDB)
docker compose up -d --build
```

This starts two services (see `docker-compose.yml`):

- `chamilo` — the app (HTTP :80)
- `db` — MariaDB 11

**Upgrading from a version with Redis:** run
`docker compose up -d --build --remove-orphans` to remove the old Redis
container. Its `redis_data` volume is kept; Chamilo never used it by default,
so you can delete it if you didn't use Redis yourself.

Then open **http://localhost/** — the LMS **first-run installer** walks you
through creating the database, the admin account, and completing the install.

> The app reads `DATABASE_*` environment variables (see `.env.dist` of the
> LMS), **not** `DB_*`. The compose file sets `DATABASE_HOST=db`, etc.

## Database

The `db` service pre-creates a database and user (values read from `.env` —
template in `.env.example`, gitignored):

| Item | Value |
|------|-------|
| Root password | `chamilo` (dev default) |
| Database | `chamilo` |
| User | `chamilo` |
| Password | `chamilo` (dev default) |

The compose uses `${VAR:?required in .env}`, so a missing `.env` fails at parse
time instead of silently using a weak default. For a real deployment, set
strong values in `.env`.

For an existing database, point `DATABASE_*` at it instead.

## Production checklist

- Set a strong `APP_SECRET` (32+ chars).
- Terminate TLS **in front of** this container (a reverse proxy / load
  balancer) — this image speaks plain HTTP on :80.
- Use a real `DATABASE_PASSWORD` and a non-root DB user.
- Back up the `db_data` and `chamilo_data` volumes together.
- Behind a TLS-terminating reverse proxy, set `TRUSTED_PROXIES` in `.env`
  (the proxy's address, or `PRIVATE_SUBNETS`) so the app builds `https://`
  links.
- Pin `CHAMILO_LMS_REF` to a release tag (not a moving SHA) for
  reproducible builds.
- Consider `APP_ENV=prod` (default) and disabling the debug error handler.

## Choosing the PHP version

PHP 8.3 is the default; 8.4 is tested too. Set it in `.env`, then rebuild:

```bash
echo 'PHP_VER=8.4' >> .env
docker compose up -d --build
```

The installation is kept. See the README for the status of each version.

## Releasing a new LMS version

The version lives in one place — the `CHAMILO_LMS_REF` build arg in the
`Dockerfile`:

```bash
# ship a stable release
docker build --build-arg CHAMILO_LMS_REF=v3.0.0 -t chamilo-lms .

# or pin an exact commit
docker build --build-arg CHAMILO_LMS_REF=<full-40-char-sha> -t chamilo-lms .
```

Rebuild and re-run `docker compose up -d --build`. The pinned ref changes
what source is fetched; everything else (PHP, extensions, nginx config) is
unchanged.

## Troubleshooting

- **Container keeps restarting** — PHP-FPM or nginx exited; the entrypoint
  logs which one. Check `docker compose logs chamilo`.
- **DB connection errors** — confirm the `chamilo` service can reach `db`
  (same compose network) and that `DATABASE_*` matches the `db` service.
- **`memory_limit` OOM during build** — the Dockerfile sets
  `memory_limit=-1`; if you override it, `assets:install` will OOM on the
  128 M default.
- **Slow first build** (~6 min; ~9 with podman unless you pass `--jobs 2`)
  — the source is downloaded at build time (~88 MB tarball), the front-end
  is built with yarn + webpack, and Composer deps are fetched. Later builds
  reuse cached layers unless the LMS version changes.

# docker-chamilo

Single-container Docker image for the [Chamilo LMS](https://www.chamilo.org).

This image bundles **PHP-FPM** (8.3 by default) and **nginx** in one container and serves the
LMS over HTTP on port **80** (nginx → PHP-FPM on `127.0.0.1:9000`).

## How it works

The repo is **docker-only**: the LMS source is *not* vendored here. At build
time the `Dockerfile` downloads the LMS at a **pinned ref** of
[`chamilo/chamilo-lms`](https://github.com/chamilo/chamilo-lms) (a tag or a
full commit SHA, set by the `CHAMILO_LMS_REF` build arg), builds its
front-end assets (yarn + webpack Encore, in a separate Node build stage) and
installs its Composer dependencies. The image is therefore fully
reproducible, and this repo stays small.

The container runs two processes:

| Process | Listens on      | Role |
|---------|----------------|------|
| PHP-FPM | `127.0.0.1:9000` | runs the Symfony front controller |
| nginx   | `0.0.0.0:80`     | serves static files + proxies `.php` to FPM |

## Quick start

```bash
# 1. Provide a local .env (gitignored; template in .env.example)
cp .env.example .env

# 2. Build the image and start the full stack (app + MariaDB)
docker compose up -d --build

# Open the LMS
#   http://localhost/  →  first-run installer (create the DB, then install)
```

See [SETUP.md](SETUP.md) for first-run and production notes.

## Configuration

Environment variables (read by the Symfony app — see `.env.dist` of the LMS):

| Variable           | Default | Notes |
|--------------------|---------|-------|
| `DATABASE_HOST`    | `db`    | FQDN of the database service |
| `DATABASE_PORT`    | `3306`  | |
| `DATABASE_NAME`    | `chamilo` | |
| `DATABASE_USER`    | `chamilo` | |
| `DATABASE_PASSWORD`| from `.env` | required in `.env` |
| `APP_ENV`          | `prod`  | `dev` for verbose error pages |
| `APP_SECRET`       | from `.env` | required in `.env`, 32+ chars |

> **Note:** the app reads `DATABASE_*`, not `DB_*`. Earlier compose examples
> used `DB_*`, which the LMS ignores.
>
> **Secrets:** the 4 sensitive values (`DATABASE_PASSWORD`, `MARIADB_ROOT_PASSWORD`,
> `MARIADB_PASSWORD`, `APP_SECRET`) come from a gitignored `.env`
> (template in `.env.example`). The compose uses `${VAR:?required in .env}`,
> so a missing value fails at parse time instead of silently using a weak
> default.

## Choosing the PHP version

The image uses PHP 8.3 by default. To use another version, set `PHP_VER` in
`.env` and run `docker compose up -d --build`, or without compose:

```bash
docker build --build-arg PHP_VER=8.4 -t chamilo-lms .
```

| PHP | Security fixes until | Status |
|-----|----------------------|--------|
| 8.3 | end of 2027 | Default. The version Chamilo's own CI runs. Tested here on every change. |
| 8.4 | end of 2028 | Tested here on every change. Chamilo lists it as supported, but its own CI does not run it yet (as of v3.0.2). |
| 8.5 | end of 2029 | Experimental: built and tested in CI, but failures don't block changes. Chamilo is packaged and locked for PHP 8.3, and two locked packages exclude 8.5 (`phpoffice/phpspreadsheet`, `lcobucci/clock`). |
| 8.6 | — | Experimental, same as 8.5. |

Chamilo 3 needs PHP 8.3 or later.

## Releasing a new LMS version

The version is pinned in one place — the `CHAMILO_LMS_REF` build arg in the
`Dockerfile`. To ship a new LMS version, change it to a release tag
(e.g. `v3.0.0`) or a full commit SHA, and rebuild:

```bash
docker build --build-arg CHAMILO_LMS_REF=<tag-or-sha> -t chamilo-lms .
```

## Requirements

- A MariaDB/MySQL database (provided by `docker-compose.yml` as the `db` service)
- Port 80 (HTTP)
- **Redis is not included.** Chamilo doesn't use it by default: cache and locks
  work without it. The image has no PHP Redis extension and compose starts no
  Redis service, so setting `LOCK_DSN=redis://…` will not work as is. If you
  need Redis, for example to run several Chamilo servers, add the extension in
  your own image and run your own Redis server.

## Tests

`tests/smoke.sh <image>` runs a built image without a database and checks the
web tier, PHP settings, the state volume, command handling and supervision.
`tests/install.sh <image> [mariadb|mysql|postgres|sqlite]` installs the LMS
against a throwaway database (MariaDB by default), checks that pages render
and that the admin can log in, and checks that a new container keeps the
installation. PostgreSQL and SQLite are beta in Chamilo's `master`; v3.0.2
supports only MariaDB and MySQL. CI runs both on every push and pull request,
for each tested PHP version. For an image built with a non-default version,
run `PHP_VER=8.4 tests/smoke.sh <image>`.

## Image size

~1.3 GB (LMS source + built front-end assets + prod-only vendor + PHP +
nginx). Node and `node_modules` stay in the build stage. Dev-only Composer
packages are stripped at build time (see the
Dockerfile's two-step `composer install`), and the nested `.git` of the LMS
source is excluded at build time — the old 1.2 GiB `.git` from the previous
approach is gone.

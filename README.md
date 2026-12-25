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
| `DATABASE_HOST`    | `db`    | in compose, only settable with `docker-compose.external-db.yml` |
| `DATABASE_PORT`    | `3306`  | same |
| `DATABASE_NAME`    | `chamilo` | can be set in `.env` |
| `DATABASE_USER`    | `chamilo` | can be set in `.env` |
| `DATABASE_PASSWORD`| from `.env` | required in `.env` |
| `DATABASE_DRIVER`  | `pdo_mysql` | see [Choosing the database](#choosing-the-database) |
| `APP_ENV`          | `prod`  | `dev` for verbose error pages |
| `APP_SECRET`       | from `.env` | required in `.env`, 32+ chars |

> **Note:** the app reads `DATABASE_*`, not `DB_*`. Earlier compose examples
> used `DB_*`, which the LMS ignores.
>
> **Secrets:** the 3 sensitive values (`DATABASE_PASSWORD`,
> `DATABASE_ROOT_PASSWORD`, `APP_SECRET`) come from a gitignored `.env`
> (template in `.env.example`). The compose uses `${VAR:?required in .env}`,
> so a missing value fails at parse time instead of silently using a weak
> default. `DATABASE_ROOT_PASSWORD` is only used by the `db` service, not by
> the app.

## Choosing the PHP version

The image uses PHP 8.3 by default. To use another version, set `PHP_VER` in
`.env` and run `docker compose up -d --build`, or without compose:

```bash
docker build --build-arg PHP_VER=8.4 -t chamilo-lms .
```

| PHP | Security fixes until | Status |
|-----|----------------------|--------|
| 8.3 | end of 2027 | Default. The version Chamilo's own CI runs. Tested here on every change to the image. |
| 8.4 | end of 2028 | Tested here when the `Dockerfile` changes. Chamilo lists it as supported, but its own CI does not run it yet (as of v3.0.2). |
| 8.5 | end of 2029 | Experimental: built and tested in CI like 8.4, but failures don't block changes. Chamilo is packaged and locked for PHP 8.3, and two locked packages exclude 8.5 (`phpoffice/phpspreadsheet`, `lcobucci/clock`). |
| 8.6 | — | Experimental, same as 8.5. |

Chamilo 3 needs PHP 8.3 or later.

## Debian or Alpine

The image is based on Debian. An experimental Alpine version takes about 0.84 GB
instead of 0.95 GB. Set `PHP_OS=alpine` in `.env` and run
`docker compose up -d --build`, or without compose:

```bash
docker build --build-arg PHP_OS=alpine -t chamilo-lms:alpine .
```

Both use the same volume, so you can switch from one to the other.

**Known problems on Alpine:**

- Accented names of some downloaded files come out differently ("Évaluation
  élève" becomes "'Evaluation 'el`eve"), and a name written only in Greek or
  Cyrillic becomes empty. PHP in the official Alpine images uses GNU libiconv
  instead of glibc's iconv, and Chamilo makes these names with `iconv()`, which
  each library handles its own way. The fix belongs in Chamilo:
  [chamilo-lms#10052](https://github.com/chamilo/chamilo-lms/issues/10052).
- Lists that Chamilo sorts by language rules (with `strcoll()`) are sorted by
  byte value instead: capitals first, accented letters last. Alpine's C library
  (musl) has no language rules for sorting. Chamilo does this in one place: the
  courses of each session on a learner's progress page. The fix also belongs in Chamilo:
  sorting with the intl extension's `Collator`, which gives the same order on
  both: [chamilo-lms#10282](https://github.com/chamilo/chamilo-lms/issues/10282).

## Choosing the database

The image supports three backends, chosen **when the container starts** with
`DATABASE_DRIVER` (the Doctrine driver name). One image serves all of them;
no rebuild is needed.

| `DATABASE_DRIVER` | Backend | Notes |
|---|---|---|
| `pdo_mysql` (default) | MySQL and MariaDB | Configured by `DATABASE_HOST`, `_PORT`, `_NAME`, `_USER`, `_PASSWORD`. This is what `docker-compose.yml` runs (MariaDB 11). |
| `pdo_pgsql` | PostgreSQL | Beta in the LMS. Same `DATABASE_*` variables, port 5432. |
| `pdo_sqlite` | SQLite | Beta in the LMS. A file on the state volume (`/var/lib/chamilo/data/`); no database server. |

`DATABASE_SERVER_VERSION` (optional) tells Doctrine the server version, as it
appears in `config/packages/doctrine.yaml` (default `8.0.32`; the web installer
detects and pins the real one). Examples: `11.4.2-MariaDB`, `8.0.32`, or the
major version for PostgreSQL (`17`).

The LMS's `doctrine.yaml` hardcodes `pdo_mysql` and lets a `DATABASE_URL`
override it. For `pdo_pgsql` and `pdo_sqlite` the entrypoint therefore builds
that `DATABASE_URL` from the `DATABASE_*` variables, in the format the web
installer writes. A `DATABASE_URL` you set yourself is left alone.

```bash
# SQLite: one container, no database service
docker run -d -p 80:80 -v chamilo:/var/lib/chamilo \
  -e DATABASE_DRIVER=pdo_sqlite -e APP_SECRET=... chamilo-lms
```

With compose, add one of these files to `docker-compose.yml` (see
[SETUP.md](SETUP.md#choosing-the-database)):

| Database | Extra compose file |
|---|---|
| MariaDB 11 (default) | none |
| MySQL 8.4 | `docker-compose.mysql.yml` |
| PostgreSQL 17 (beta in the LMS) | `docker-compose.postgresql.yml` |
| Your own server | `docker-compose.external-db.yml` |

In the web installer, pick the same backend in the database step: the setting
does not preselect it, because the installer's form cannot be set from outside.

**Needs a newer LMS than the pinned `v3.0.2`.** `v3.0.2` only supports
MySQL/MariaDB; SQLite and PostgreSQL exist on the LMS's `master`. On a build
that cannot do it, the container refuses to start with a message saying so.
Until a release has them, build from a `master` commit:

```bash
docker build --build-arg CHAMILO_LMS_REF=<full-40-char-sha> -t chamilo-lms .
```

MSSQL and Oracle are not supported: the LMS has no code for them yet, and
their PHP drivers are proprietary downloads this image does not ship.

## Releasing a new LMS version

The version is pinned in one place — the `CHAMILO_LMS_REF` build arg in the
`Dockerfile`. To ship a new LMS version, change it to a release tag
(e.g. `v3.0.0`) or a full commit SHA, and rebuild:

```bash
docker build --build-arg CHAMILO_LMS_REF=<tag-or-sha> -t chamilo-lms .
```

## Developing, and sending a patch

The image is a read-only build of one commit: the LMS source comes from GitHub's
archive of the ref, so there is **no `.git` in the container**. Do the work in a
normal clone of the LMS and use the container to reproduce the problem.

1. Note the commit the image was built from (`CHAMILO_LMS_REF`; a full SHA or tag).
2. Check out that commit in your clone of `chamilo/chamilo-lms` and make the fix there.
3. To try it in a container without rebuilding, bind-mount just the files you
   changed over the image's copies (the code is in `/app/chamilo-lms`):
   `-v ~/chamilo-lms/src/CoreBundle/Foo.php:/app/chamilo-lms/src/CoreBundle/Foo.php`.
   Don't mount `vendor/` or `public/build/`: the image builds those itself
   (`composer install` and webpack, from that commit's lock files).
   After each change, restart the container, so that it sees files replaced on
   the host, and clear the cache as `www-data` (as root, the site would fail
   with error 500). Run commands in a running container through `chamilo-exec`:
   a plain `docker exec` skips the entrypoint, which sets the database
   configuration the app needs (PostgreSQL/SQLite URL, no empty server version).

   ```bash
   docker restart <container>
   docker exec -u www-data <container> chamilo-exec php bin/console cache:clear
   ```
4. Send the patch from your clone (`git diff`, `git format-patch`, or a pull request).

A file you edited inside a container can be recovered with
`docker cp <container>:/app/chamilo-lms/<path> .`, then compared with
`git show <sha>:<path>` in your clone.

To build an image from a fix you pushed to your fork, before it is merged
(`CHAMILO_LMS_REF` can be a full SHA, a tag, or a branch name; a branch that has
moved since your last build is not fetched again unless you add `--no-cache`,
so prefer the SHA):

```bash
docker build --build-arg CHAMILO_LMS_REPO=<you>/chamilo-lms \
             --build-arg CHAMILO_LMS_REF=<full-40-char-sha> -t chamilo-lms .
```

## Developing Chamilo itself

`dev/chamilo-dev up`, run from a Chamilo working tree, starts that tree in the
container with its own database and port, so several trees run side by side.
It works with Docker Compose, on Docker or podman, rootless or not.
See "Developing Chamilo" in [SETUP.md](SETUP.md).

## Requirements

- A MariaDB or MySQL database (compose provides one as the `db` service), or
  PostgreSQL or SQLite with a Chamilo version that supports them
- Port 80 (HTTP)
- **Redis is not included.** Chamilo doesn't use it by default: cache and locks
  work without it. The image has no PHP Redis extension and compose starts no
  Redis service, so setting `LOCK_DSN=redis://…` will not work as is. If you
  need Redis, for example to run several Chamilo servers, add the extension in
  your own image and run your own Redis server.

## Tests

`tests/smoke.sh <image>` runs a built image without a database and checks the
web tier, PHP settings, the state volume, command handling and supervision.
`tests/smoke-dev.sh <image>` checks the development image
(`docker build --target dev`).
`tests/install.sh <image>` installs the LMS against a throwaway MariaDB,
checks that pages render and that the admin can log in, and checks that a new
container keeps the installation. CI runs all three when a change can affect the
image: on every tested PHP version if the `Dockerfile` changes, on PHP 8.3
otherwise. The MySQL installation runs on PHP 8.3. For an image built with a non-default version,
run `PHP_VER=8.4 tests/smoke.sh <image>`.
`DATABASE_DRIVER=pdo_pgsql tests/install.sh <image>` (or `pdo_sqlite`) runs the
install against another backend; the image's LMS must support it.
`DB_SERVER=mysql tests/install.sh <image>` uses MySQL instead of MariaDB.

## Image size

~0.9 GB, or ~0.8 GB on Alpine (LMS source + built front-end assets + production-only Composer
packages + PHP + nginx). Node, `node_modules` and the front-end's sources
(`assets/`) stay in the build stage, and so do the compilers of the official PHP
image. The nested `.git` of the LMS
source is excluded at build time — the old 1.2 GiB `.git` from the previous
approach is gone.

### Adding a PHP extension

The compilers must be installed first, for the time of the build. For example,
for `gmp`:

```dockerfile
FROM chamilo-lms
RUN apt-get update \
    && apt-get install -y --no-install-recommends $PHPIZE_DEPS libgmp-dev \
    && docker-php-ext-install gmp \
    && apt-mark manual libgmp10 \
    && apt-get purge -y --auto-remove $PHPIZE_DEPS libgmp-dev \
    && rm -rf /var/lib/apt/lists/*
```

`apt-mark manual` keeps the library that the extension needs at runtime.

On Alpine, `dpkg` is needed too:

```dockerfile
FROM chamilo-lms:alpine
RUN apk add --no-cache gmp \
    && apk add --no-cache --virtual .phpize-deps $PHPIZE_DEPS dpkg gmp-dev \
    && docker-php-ext-install gmp \
    && apk del --no-network .phpize-deps
```

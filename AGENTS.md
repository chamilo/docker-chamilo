# AGENTS.md

Playbook for AI agents (and humans) working in this repo. Read this before
touching the Dockerfile, compose, the entrypoint or the LMS ref.

## What this repo is

A **docker-only** repo: it ships a `Dockerfile` that builds a single
**PHP-FPM + nginx** container (PHP 8.3 by default) for the Chamilo LMS. The LMS source is
**not** vendored — it is **fetched at build time** at a pinned ref of
`chamilo/chamilo-lms` (the `CHAMILO_LMS_REF` build arg; `CHAMILO_LMS_REPO` swaps
the repository, e.g. for a fork). Do **not** commit
the LMS source tree here; that bloats the repo and defeats the slim design.

## Key files

| File | Purpose |
|------|---------|
| `Dockerfile` | `assets` (Node): fetches the LMS at `CHAMILO_LMS_REF`, builds the front-end (`public/build/`). `php`: the official PHP image, plus the extensions and nginx, minus the compilers (`php-debian` or `php-alpine`, chosen with `PHP_OS`). `base` (`FROM scratch`): copies the files of `php`, adds Composer. `settings`: `base` plus the vhost, the PHP settings and the scripts. `dev`: `settings` plus git and pcov, without the LMS (`dev-debian` or `dev-alpine`). Final, the default: `base`, then the LMS tree and its Composer deps, then the settings. |
| `nginx.conf` | The vhost: serves `public/` statics, proxies `.php` to FPM `127.0.0.1:9000`, passes the client's port in `HTTP_HOST`. |
| `entrypoint.sh` | Links the persistent state into the app tree, then runs the command. Default `web`: FPM + nginx, container stops if either dies. |
| `chamilo-env`, `chamilo-exec` | Database settings shared by the entrypoint and `chamilo-exec`, the wrapper for commands in a running container (gotcha 11). |
| `healthcheck.sh` | Healthy = nginx answers and reaches FPM (fails on no answer, 502, 504). |
| `docker-compose.yml` | `chamilo` + `db` (MariaDB 11). |
| `docker-compose.postgresql.yml` | Override: PostgreSQL instead of MariaDB (`DATABASE_DRIVER=pdo_pgsql`). Needs Compose 2.24+; CI only checks that it parses. |
| `docker-compose.mysql.yml`, `docker-compose.external-db.yml` | Overrides of `docker-compose.yml`: MySQL 8.4 as `db`, or no `db` at all. |
| `docker-compose.dev.yml`, `dev/chamilo-dev` | Development: mounts a Chamilo working tree over `/app/chamilo-lms`, one isolated stack (database, cache, port) per tree. See "Developing Chamilo" in `SETUP.md`. |
| `tests/smoke.sh` | Image checks without a DB: web tier, the host PHP sees, PHP settings, state volume, supervision, commands, development switches. |
| `tests/smoke-dev.sh` | The same kind of checks for the `dev` image, with a minimal tree mounted. |
| `tests/install.sh` | Full install against MariaDB (or MySQL, PostgreSQL, SQLite); pages render, Chamilo's older `/main/*.php` pages too, the admin can log in; a new container keeps the install. |
| `.dockerignore` | Keeps the build context lean (docs, VCS, logs, tests). |

## Build

```bash
# Default: pinned ref from the Dockerfile
docker build -t chamilo-lms .

# Override the LMS ref (tag or full 40-char SHA)
docker build --build-arg CHAMILO_LMS_REF=v3.0.0 -t chamilo-lms .

# Another PHP version (8.3 is the default, 8.4 is tested too)
docker build --build-arg PHP_VER=8.4 -t chamilo-lms .

# Alpine instead of Debian (experimental)
docker build --build-arg PHP_OS=alpine -t chamilo-lms:alpine .

# podman: docker format (or HEALTHCHECK is silently dropped), and --jobs 2 to
# build the Node and PHP stages in parallel (docker does that by default)
podman build --format docker --jobs 2 -t chamilo-lms .

# The development image (dev/chamilo-dev builds it itself)
docker build --target dev -t chamilo-lms-dev .
```

A cold build takes ~6 min with docker or `podman --jobs 2` (~9 min with
plain podman); the Node front-end build is the bulk of it. After that:

- Editing `nginx.conf`, the PHP runtime settings, `entrypoint.sh` or
  `healthcheck.sh` rebuilds only small layers (seconds): the Dockerfile keeps
  them **after** the Composer layer (the final stage copies them from the
  `settings` stage). Keep it that way — anything added above that layer, so in
  the `base` stage, reruns Composer on every edit.
- Changing `CHAMILO_LMS_REF` reruns the Node and Composer steps (~5-6 min).
  Build cache mounts for the yarn/Composer downloads were measured and left
  out: ~45 s saved per LMS version change, for ~660 MB of permanent cache.
- CI keeps its layer cache in the GitHub Actions cache (`cache-from/to:
  type=gha`).

## Test

Run both after any change to the Dockerfile, entrypoint, nginx or PHP settings.
CI runs them on pull requests and on `master`, when the change can affect the
image (see "PHP versions").

Locally, build and test **one** PHP version: the default, or the one your
change is about. Don't build them all: that is CI's job.

```bash
tests/smoke.sh chamilo-lms     # ~1 min, no DB
tests/install.sh chamilo-lms   # ~2 min, starts its own MariaDB
tests/smoke-dev.sh chamilo-lms-dev   # a few seconds, the image built with --target dev
DB_SERVER=mysql tests/install.sh chamilo-lms   # the same against MySQL

PHP_VER=8.4 tests/smoke.sh chamilo-lms   # image built with a non-default PHP
```

`tests/install.sh` drives the web installer with a single POST to its last
step (`step6`, with `?running=1`). If an LMS upgrade renames the installer's
form fields, it fails at "installer finished": compare against
`public/main/install/index.php`.

The test's database server keeps its files in memory (`--tmpfs`), which makes
the installer much faster locally. They are lost if that container stops, so a
test that restarts the database would need a volume instead.

## Run

```bash
cp .env.example .env
docker compose up -d --build
# → http://localhost/  (first-run installer)
```

Compose names the container `<project>-chamilo-1` (e.g.
`docker-chamilo-chamilo-1`), so address it through compose:

```bash
docker compose ps                                  # health of both services
docker compose exec chamilo /usr/local/bin/healthcheck.sh && echo healthy
docker compose exec chamilo nginx -t               # vhost is valid
docker compose run --rm chamilo php bin/console list   # any command instead of the web tier
docker compose exec chamilo chamilo-exec php bin/console list   # in the running container: NOT plain `exec php ...`
```

## Gotchas (do not re-learn these the hard way)

1. **The front-end must be built.** The LMS's yarn + webpack build produces
   `public/build/`. The installer works without it, so an image without it
   looks fine — until an install finishes and every page returns 500
   ("Could not find the entrypoints file from Webpack"). Only
   `tests/install.sh` catches this. The Node stage needs corepack (Node ≤ 24)
   and git (the LMS's `yarn.lock` may contain git dependencies), hence the full
   `node` image, not `-slim`.
2. **`memory_limit` — split by context.** On the **command line** (the
   build and `bin/console`), `zz-memory.ini` sets `4G`. The 128M default is too
   little, even with `APP_ENV=prod`: Composer's `assets:install` script boots the
   Symfony kernel in a child `php` and peaks at about 180 MB, `cache:clear` at
   about 600 MB (it fails at 512M). 4G is what the LMS's updater sets for the
   migrations. For **web requests**, the FPM pool sets
   `php_value[memory_limit] = 256M` (it outranks the ini). It must be
   `php_value`, **not** `php_admin_value`: the installer raises its own limit
   with `ini_set('memory_limit', -1)` and the updater asks for 4G;
   `php_admin_value` blocks that and a fresh install dies at 256M.
3. **Persistent state lives in `/var/lib/chamilo`, nothing else.** The
   entrypoint links exactly what the LMS writes at runtime into that volume:
   `.env`, `config/{authentication,settings_overrides,plugin}.yaml`,
   `config/jwt/`, `config/storage_keys/`, `var/upload/`, `var/themes/`,
   `var/log/`, `var/data/` (the SQLite file). Everything else — code, the rest of `config/` and `var/`,
   `var/cache` — stays in the image so that an upgrade really upgrades it.
   Don't mount all of `var/` or `config/`: a named volume freezes the files it
   was first seeded with. If a new LMS version writes somewhere new at
   runtime, add it to the `link_file`/`link_dir` list in `entrypoint.sh`.
4. **One RUN for copy + Composer + chown.** `chown -R` on files written in an
   *earlier* layer makes overlayfs copy every file up, adding a ~600 MB
   phantom layer. The final stage therefore copies the source in through a
   `RUN --mount=type=bind,from=assets` (not a `COPY`) inside the same RUN that
   installs Composer deps and chowns. Don't split it. The `ARG` lines just above
   it look unused but must stay: podman doesn't notice that the mounted stage
   changed, and would reuse the layer with the previous LMS version.
5. **Env var names.** The app reads **`DATABASE_*`** (see `.env.dist` of the
   LMS), **not** `DB_*`. The compose sets `DATABASE_HOST=db` etc. The `db`
   service gets the same values under its image's own names (`MARIADB_*`,
   `MYSQL_*`, `POSTGRES_*`). The 3 sensitive values (`DATABASE_PASSWORD`,
   `DATABASE_ROOT_PASSWORD`, `APP_SECRET`) are read from a gitignored `.env`
   (template in `.env.example`) via `${VAR:?required in .env}`, so a missing
   value fails at parse time. **Do not commit `.env` or hard-code the values
   back into `docker-compose.yml`.** Real environment variables override the
   `.env` the installer writes, so compose's values win.
6. **FPM is on `9000`, nginx on `80`.** If you change the FPM port, update
   **both** `nginx.conf` (`fastcgi_pass`) and the readiness check in
   `entrypoint.sh`. Keep `fastcgi_read_timeout` (300s) in `nginx.conf`: the
   installer fills the database in one request, and nginx's default of 60s
   ends it with a 504 on a slow server.
7. **The entrypoint runs as root** (it creates the links and fixes volume
   ownership); FPM workers run as `www-data`, which owns the app tree and the
   volume. Files created by hand as root under the volume will not be writable
   by the LMS.
   It is plain POSIX `sh` (dash on Debian), like `healthcheck.sh`, `chamilo-env`
   and `chamilo-exec`: no
   `wait -n`, `${!var}`, `local` or `[[ ]]`. After editing any of them, run
   `checkbashisms --posix --extra` and `shellcheck -s sh` on it. CI runs both
   (`shellcheck` from warnings up) on every script in the repo, found by its
   first line: start a file that is only sourced with `# shellcheck shell=sh`.
8. **MariaDB's first start.** The image initialises the database with a
   temporary server that answers `mariadb-admin ping` but refuses network
   connections. Wait with the image's `healthcheck.sh --connect
   --innodb_initialized` (as compose does), not with ping.
9. **Only Docker Compose is supported, 2.24 or later, on Docker or podman.**
   On podman it uses `podman.socket` (see "With podman" in `SETUP.md`). Not
   podman-compose: it merges the files differently, and Debian 13's version
   misreads them. In an override, lists such as `ports` and `volumes` are added
   to the base file's, and `environment` is merged by key: use `!override` to
   replace them, `!reset` to remove. `healthcheck.test` is always replaced. After
   changing a compose file, check the result of `docker compose ... config` for
   each override; CI only checks that they parse.
10. **No TLS.** The image speaks plain HTTP on :80. Terminate TLS in front of
    it and set `TRUSTED_PROXIES` (the proxy's address or `PRIVATE_SUBNETS`) so
    the app trusts `X-Forwarded-Proto` and builds `https://` links.
    To refuse other host names, `SYMFONY_TRUSTED_HOSTS` (Symfony reads it
    itself; the LMS's `.env.dist` suggests `TRUSTED_HOSTS`, which nothing
    reads). Empty means no check, which is what compose passes when `.env`
    doesn't set it.
11. **Database backend = `DATABASE_DRIVER`, applied by the entrypoint.** The
    LMS's `config/packages/doctrine.yaml` hardcodes `driver: pdo_mysql` and
    lets `DATABASE_URL` override it, so for `pdo_pgsql`/`pdo_sqlite` the
    entrypoint exports a `DATABASE_URL` built from `DATABASE_*` (same format
    as the LMS's `InstallerDatabase::buildUrl`). Real env vars beat the `.env`
    the installer writes, so this stays in force. Empty
    `DATABASE_SERVER_VERSION`/`DATABASE_URL` are unset first: compose passes
    `VAR=` for an unset `${VAR:-}`, and an empty value would count as set.
    The entrypoint refuses the non-MySQL drivers when the LMS's
    `doctrine.yaml` has no `DATABASE_URL` (v3.0.2). `var/data/` is linked into
    the volume for the SQLite file. The installer's form cannot be preselected
    from outside; users pick the backend there. MSSQL/Oracle: the LMS has no
    code for them, so they are not accepted.
    `exec` skips the entrypoint, so what it computes (the `DATABASE_URL`, the
    unset of empty variables) lives in `chamilo-env`, which both the entrypoint
    and `chamilo-exec` source. Run commands in a running container through
    `chamilo-exec` (`dev/chamilo-dev console` does); compose passes
    `DATABASE_SERVER_VERSION` key-only so an unset one never arrives empty.
    Test: `DATABASE_DRIVER=pdo_pgsql tests/install.sh <image built from an LMS
    master SHA>`; the default pin (v3.0.2) can only run `pdo_mysql`.

12. **Development mode is entrypoint switches, plus an image without the LMS.**
    The `dev` stage of the `Dockerfile` has the PHP, nginx, settings and scripts
    of the production image (both are built from the same stages), but no LMS:
    the mounted tree would hide it. Building it needs neither Node nor the
    front-end. The switches work in both images:
    `CHAMILO_UID`/`CHAMILO_GID` renumber `www-data` to the host user (and make
    any other command run as it, via `setpriv`, not as root);
    `CHAMILO_LINK_STATE=0` skips the state links, so `.env`, uploads and logs
    stay in the mounted tree. Both are unset in production: the default path
    is unchanged. The dev stack is `APP_ENV=dev` with debug, so it is published on
    `127.0.0.1` only (`ports` in `docker-compose.dev.yml`). In a rootless
    engine the script sets `CHAMILO_UID=0`, as the container's root is the host
    user there; on a rootful one that would be the real root. CI
    checks the merged files, but does not start the stack. Several agents or sessions
    must each use their own `git worktree`: the stacks are isolated, the tree is
    not. On a remote host, run the script there, next to the tree: a local client
    with a remote engine can't mount it. Over SSH the script prints the tunnel
    command, on stderr because `url` must output only the address.

13. **Locale and `poppler-utils` are in the first `apt-get install`, on purpose.**
    The base image has only `C`/`POSIX`, and the LMS's `utf8_sort()` leaves a
    list unsorted unless one of `<lang>.utf8`, `en.utf8`, `en_US.utf8`,
    `en_GB.utf8` exists. The image generates `en_US.UTF-8` and sets
    `LANG=en_US.UTF-8`. `LANG` must be in the **`base`** stage's `ENV`: that stage
    is `FROM scratch` and inherits nothing. `locales` and `poppler-utils`
    (`pdftotext`) must be installed before `keep=$(apt-mark showmanual)`, or the
    cleanup that follows purges them. `tests/smoke.sh` checks the sort order and
    runs `pdftotext` on a PDF.

## Releasing a new LMS version

Change **one** thing — the `CHAMILO_LMS_REF` build arg in the `Dockerfile`
(to a tag like `v3.0.2` or a full commit SHA), run both test scripts, commit.
Prefer a release **tag** for reproducible public builds; a moving SHA is fine
for pinning "our exact current tree". The weekly `dep-drift` workflow opens
this bump itself when a new stable release appears, after building the image
and running both tests.

## PHP versions

The `changes` job of `.github/workflows/build.yml` lists the tested versions, and
picks what CI builds from the files changed:

| Changed | CI builds |
|---------|-----------|
| `Dockerfile` or `build.yml` | every tested PHP version, and Alpine |
| anything else in the image or `tests/` | the default version, on Debian and Alpine |
| only compose files, `dev/`, `.env.example` or other files outside the image | nothing (the compose files and the scripts are still checked) |
| only `*.md` | CI doesn't run |

A file that CI doesn't know counts as part of the image. To build every version
for any branch, start the workflow by hand (`gh workflow run build.yml --ref
<branch>`). Pushes to other branches than `master` don't start it.

To change the **default**, update all of:
`ARG PHP_VER` in the `Dockerfile`, the fallback in `docker-compose.yml`,
`default` in the `changes` job, the MySQL step's condition in `build.yml`, the
cache scope in `.github/workflows/dep-drift.yml`, and the docs (`README.md`,
`SETUP.md`, `.env.example`, this file). Keep the default on a version
Chamilo's own CI runs.

PHP 8.5, PHP 8.6 and Alpine are experimental (`continue-on-error`).
Chamilo is packaged and locked for PHP 8.3; Composer doesn't complain on
newer PHP because the LMS's `composer.json` sets `config.platform.php` to 8.3,
so what the tests check is that the 8.3-locked code runs on the newer
runtime. The Dockerfile skips the `opcache` extension from 8.5 (built into
core). The `php:8.6-fpm` image is ZTS and ships no `pecl`, which is one more
reason the image no longer installs the Redis extension (Chamilo doesn't
need it).

## Repo hygiene

- Update the docs in the same PR as the change: `README.md` (overview),
  `SETUP.md` (setup and use), `.env.example` (settings), and this file (how the
  repo works, gotchas). Check the comments in the changed files too.
- Keep it **slim**: no LMS source, no `vendor/`, no `node_modules/`, no build
  artifacts.
- The `assets` stage deletes the LMS's `assets/` after the front-end build, except
  `assets/locales/en_US.json`: the LMS reads its keys at runtime, and without it
  the terms of a sublanguage silently disappear from the Vue pages
  (`tests/install.sh` checks one). If an LMS upgrade reads another file of
  `assets/`, keep it too.
- The `-dev` packages that compile the PHP extensions, and the compilers of the
  official PHP image, are purged at the end of the `php` stage. The `base` stage
  copies the result into an empty image: the compilers are in a layer of the
  official image, so it must not be built `FROM` that image or the `php` stage.
  `FROM scratch` inherits no `ENV` or `STOPSIGNAL`: the Dockerfile sets them. To add an
  extension, add its `-dev` package to the second `apt-get install` of that
  `RUN`: the libraries it links to are found with `ldd` and kept. A library
  that is only loaded at runtime (`dlopen`) isn't found that way: add its
  package to the first `apt-get install`, which is kept whole.
- The extensions are listed once (`ARG PHP_EXTENSIONS`), but the `php-debian`
  and `php-alpine` stages each have their own package list: change both. The same goes for
  `dev-debian` and `dev-alpine`.
- Keep `.dockerignore` covering `.git`, `.github`, `*.log`, `tmp/`, `tests/`,
  and a blanket `*.md` for the docs (they're for humans, not the build).
- The old `000-default.conf` (Apache vhost) was removed — this image is
  nginx + FPM, not Apache mod_php. Don't reintroduce Apache.
- Commits to chamilo/docker-chamilo must be **signed** (verified signatures
  are required to merge).
- **No AI model self-advertisement.** Commit messages, pull requests, issues
  and comments on GitHub *cannot* include a signature promoting a particular AI
  model. We consider them to be the responsibility of the one *person*
  submitting them, and AI to be a tool in the hands of that person.

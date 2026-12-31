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
image keeps the installation. Back up `chamilo_data` together with the
database (`db_data`, or `mysql_data` / `postgres_data`).

## Bring up the full stack

```bash
# 1. Provide a local .env (gitignored; template in .env.example)
cp .env.example .env

# 2. Start the full stack (app + MariaDB)
docker compose up -d --build
```

This starts two services (see `docker-compose.yml`):

- `chamilo` — the app (HTTP :80)
- `db` — MariaDB 11 (or another one, see [Choosing the database](#choosing-the-database))

**Upgrading with an older `.env`:** compose now stops with an error until
`DATABASE_ROOT_PASSWORD` is set. Rename `MARIADB_ROOT_PASSWORD` to
`DATABASE_ROOT_PASSWORD`, keeping its value, and remove `MARIADB_PASSWORD`:
`DATABASE_PASSWORD` is now used for both the app and the database. The existing
database is kept.

**Upgrading from a version with Redis:** run
`docker compose up -d --build --remove-orphans` to remove the old Redis
container. Its `redis_data` volume is kept; Chamilo never used it by default,
so you can delete it if you didn't use Redis yourself.

Then open **http://localhost/** — the LMS **first-run installer** walks you
through creating the database, the admin account, and completing the install.

> The app reads `DATABASE_*` environment variables (see `.env.dist` of the
> LMS), **not** `DB_*`. The compose file sets `DATABASE_HOST=db`, etc.

## Choosing the database

By default, the `db` service runs MariaDB 11. On its first start it creates a
database and a user from the values in `.env`:

| Item | Setting | Default |
|------|---------|---------|
| Database | `DATABASE_NAME` | `chamilo` |
| User | `DATABASE_USER` | `chamilo` |
| Password | `DATABASE_PASSWORD` | none; `chamilo` in `.env.example` |
| Root password | `DATABASE_ROOT_PASSWORD` | none; `chamilo` in `.env.example` |

Set them before the first start: changing them later doesn't change an
existing database. For a real deployment, use strong passwords.

### MySQL

`docker-compose.mysql.yml` replaces MariaDB with MySQL 8.4. Add this to `.env`, then
run `docker compose` as usual:

```bash
COMPOSE_FILE=docker-compose.yml:docker-compose.mysql.yml
```

### PostgreSQL

`docker-compose.postgresql.yml` replaces MariaDB with PostgreSQL 17. This needs
a newer Chamilo than v3.0.2 (see the README). Add this to `.env`:

```bash
COMPOSE_FILE=docker-compose.yml:docker-compose.postgresql.yml
DATABASE_DRIVER=pdo_pgsql
```

### Your own database server

`docker-compose.external-db.yml` starts no `db` service. Create an empty database and
a user with all rights on it, then set in `.env`:

```bash
COMPOSE_FILE=docker-compose.yml:docker-compose.external-db.yml
DATABASE_HOST=db.example.com
DATABASE_PORT=3306
DATABASE_NAME=chamilo
DATABASE_USER=chamilo
DATABASE_PASSWORD=...
```

For a PostgreSQL server, also set `DATABASE_DRIVER=pdo_pgsql` and the port
(usually 5432).

`DATABASE_ROOT_PASSWORD` isn't used here, but must still have a value.
`localhost` won't work as the host: it means the container itself.

### Good to know

- These files need Docker Compose 2.24 or later.
- **Switching an existing site** to another database doesn't move its data.
  Each one has its own volume (`db_data`, `mysql_data`, `postgres_data`), so
  the site would start with an empty database. Between MariaDB and MySQL, dump
  the old database and import it into the new one first.

## Developing Chamilo

To work on Chamilo itself, run a working tree (a clone, or a git worktree)
in this container instead of a pinned release. `dev/chamilo-dev` does it, one
isolated stack per tree: its own database volume, cache and port. So several
trees, for example one per branch or per Claude Code session, run at the same
time without sharing state.

```bash
cd /path/to/chamilo-lms-worktree
/path/to/docker-chamilo/dev/chamilo-dev up   # first run: image, composer, yarn
# → http://localhost:<port>/  (printed; derived from the tree's path, or set HTTP_PORT)
```

The image has the PHP, nginx and settings of the production one, without Chamilo.
It adds `git`, and `pcov` for the code coverage of PHPUnit, which is off unless
you ask for it: `php -d pcov.enabled=1 bin/phpunit --coverage-text`.

The code comes from the tree, so edits show at once. `vendor/` and
`public/build/` are in the tree too (both are gitignored). Other commands:

```bash
chamilo-dev yarn watch              # rebuild the front-end on change
chamilo-dev console cache:clear     # bin/console in the running stack
chamilo-dev composer require ...    # composer in the container's PHP
chamilo-dev down                    # stop; `destroy` also drops the database
```

It runs with `APP_ENV=dev` and debug on, so it listens on `127.0.0.1` only.
Without a `.env`, the database passwords and `APP_SECRET` are the template's
defaults. The installer's `.env`, uploads and logs stay in
the tree (gitignored), not on the state volume, and the container runs as your
uid, so you can edit every file it writes. The first start shows the web
installer, as in the standard setup.

Always start it with `dev/chamilo-dev`, which gives each tree its own project and
port. It only listens on `127.0.0.1`, as debug is on.

### Oracle and SQL Server

Chamilo supports both as a beta, for new installations only. Their drivers are
not in the normal images: `CHAMILO_DB` builds a development image that has them,
and starts that database instead of MariaDB. Give it on every command:

```bash
CHAMILO_DB=oracle chamilo-dev up
MSSQL_ACCEPT_EULA=Y CHAMILO_DB=mssql chamilo-dev up
```

The first `up` downloads the client library and the database image (several GB);
later ones reuse them. `MSSQL_ACCEPT_EULA=Y` accepts Microsoft's licence terms
for [SQL Server](https://www.microsoft.com/content/dam/microsoft/usetm/documents/sql-server/sql-server-2022-developer-express-evaluation/retail-packaged/SQLServer2022_SQLServer2022DeveloperExpressEvaluation_English.pdf) and for the
[ODBC driver](https://aka.ms/odbc18eula), and `up` reminds you of it. The
Developer edition is not for production. Put the setting in this repo's `.env` to
give it once. Oracle's images and
Instant Client have their own terms. Both are amd64 only, and each database
wants 2 GB of memory or more.

In the web installer, the host is `db`:

| Database | Port | Name | User | Password |
|----------|------|------|------|----------|
| Oracle | 1521 | service `FREEPDB1` | `DATABASE_USER` (`chamilo`) | `DATABASE_PASSWORD` (`chamilo`) |
| SQL Server | 1433 | `chamilo` | `sa` | `MSSQL_SA_PASSWORD` (`Chamilo_Dev_2026`) |

For SQL Server, also tick the option to trust the server certificate.
Creating the schema takes much longer on Oracle: leave the installer's last page
open until it finishes.

Each database has its own stack, data volume and port. A tree runs on one at a
time: `up` with another `CHAMILO_DB` swaps the tree's `.env` (the others wait in
`~/.local/state/chamilo-dev/`) and clears Symfony's cache, once you have stopped the
running stack with `down`. The tree needs a Chamilo version that supports the
database, newer than v3.0.2.

### With podman

Use Docker Compose there too: it talks to podman through podman's API socket. The
distribution's packages are enough, on Debian 13 for example:

```bash
sudo apt install podman podman-docker docker-compose uidmap passt aardvark-dns dbus-user-session
systemctl --user enable --now podman.socket     # as yourself, not root
chamilo-dev up
```

`podman-docker` provides the `docker` command, so `docker compose` works as
usual. It conflicts with Docker's own packages; without it, set
`COMPOSE="podman compose"` for every `chamilo-dev` command. "Cannot connect to the
Docker daemon" means that the socket isn't enabled.

podman-compose, a separate project, is not supported, for the production setup
either: it merges the compose files differently.

Rootless engines work, and the script detects them: the stack then runs as the
container's root, which is your own user on the host, so the files it writes are
still yours.

### Several sessions

The stacks are isolated, the tree itself is not: two sessions editing the same
tree still conflict. Give each its own `git worktree`.

### On a remote host

A more powerful machine can run the stacks for you, which helps when you need
several at once, or long sessions that outlive your laptop's battery. A single
build may not be faster: much of it runs on one core.

Put **everything** there: the working trees, this repo and the container engine.
Only your browser and editor stay local. Pointing a local `docker` or `podman` at
the remote engine (`DOCKER_HOST`, `podman system connection`) doesn't work: the
engine looks for the working tree on its own disk, and the scripts in `tests/`
call `127.0.0.1`.

Once, on the remote host:

- Use an ordinary account, without `sudo` or membership of the `docker` group
  (which amounts to root), and a rootless engine.
- Run `loginctl enable-linger <user>` as root, or the containers of a rootless
  engine may stop when you log out.
- Allow for several GB of images, plus `vendor/` and `node_modules/` in every tree.

Then, for each tree:

```bash
ssh <host>
tmux                                         # keeps your session if the connection drops
cd /path/to/chamilo-lms-worktree
/path/to/docker-chamilo/dev/chamilo-dev up   # prints the port and the tunnel command
```

and on your own machine, with the port it printed:

```bash
ssh -L <port>:127.0.0.1:<port> <host>
# → http://localhost:<port>/
```

The port is derived from the tree's path, so the tunnel command stays the same.

- **Always use the tunnel**, never publish the port on the network: debug is on
  and the passwords are well known. Other users of the remote host can reach the
  port too, so don't do this on a machine you share with people you don't trust.
- **Git:** pushing and signing need your keys. SSH agent forwarding (`ssh -A`)
  avoids copying them, but it ends with the connection, and the host's root can
  use your keys while it lasts.

## Production checklist

- Set a strong `APP_SECRET` (32+ chars).
- Terminate TLS **in front of** this container (a reverse proxy / load
  balancer) — this image speaks plain HTTP on :80.
- Use a real `DATABASE_PASSWORD` and a non-root DB user.
- Back up the database and the `chamilo_data` volume together.
- Behind a TLS-terminating reverse proxy, set `TRUSTED_PROXIES` in `.env`
  (the proxy's address, or `PRIVATE_SUBNETS`) so the app builds `https://`
  links.
- Set `SYMFONY_TRUSTED_HOSTS` in `.env` to the site's host names (see
  `.env.example`), so that requests for any other host are refused instead of
  getting links and redirects to it. Not `TRUSTED_HOSTS`, which Chamilo's
  `.env.dist` suggests but nothing reads
  ([chamilo-lms#10054](https://github.com/chamilo/chamilo-lms/issues/10054)).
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
  `memory_limit=4G` for the command line; if you override it,
  `assets:install` will OOM on the 128 M default, and `cache:clear` below about
  600 MB.
- **Slow first build** (~6 min; ~9 with podman unless you pass `--jobs 2`)
  — the source is downloaded at build time (~88 MB tarball), the front-end
  is built with yarn + webpack, and Composer deps are fetched. Later builds
  reuse cached layers unless the LMS version changes.

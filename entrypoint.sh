#!/bin/sh
# Container entrypoint. Plain POSIX sh: the image's /bin/sh is dash, not bash.
#
# 1. Link the LMS's persistent state into the app tree (every start, any
#    command), so `bin/console` sees the same .env, config and uploads as the
#    web tier.
# 2. With the default command (`web`): run PHP-FPM and nginx side by side and
#    stop the container as soon as either one exits, so the restart policy can
#    bring it back instead of leaving a container that answers only 502s.
#    Any other command runs as-is: `docker run <image> php -v`.
set -eu

APP=/app/chamilo-lms
STATE=${CHAMILO_STATE_DIR:-/var/lib/chamilo}

# --- Development: run as the host user, keep the state in the source tree ----
#
# Used by docker-compose.dev.yml, which mounts a Chamilo working tree over $APP.
#   CHAMILO_UID / CHAMILO_GID   renumber www-data to the host user, so files the
#                               LMS writes into the mounted tree stay editable
#                               from the host, and any command runs as that user.
#                               0 is for rootless engines, where the container's
#                               root is the host user.
#   CHAMILO_LINK_STATE=0        skip the links below: .env, uploads, logs, ...
#                               stay in the mounted tree (per working tree).
if [ -n "${CHAMILO_UID:-}" ]; then
    groupmod -o -g "${CHAMILO_GID:-$CHAMILO_UID}" www-data
    usermod -o -u "$CHAMILO_UID" www-data
    chown -R www-data:www-data /var/lib/nginx /var/log/nginx 2>/dev/null || true
fi

# --- Persistent state -------------------------------------------------------
#
# Only what the LMS writes at runtime lives on the volume; the rest of the
# tree (code, config/packages, var/templates, ...) stays in the image, so an
# image upgrade really upgrades it.
#
#   .env                               written by the web installer
#   config/{authentication,settings_overrides,plugin}.yaml
#                                      written by the web installer
#   config/jwt/                        JWT key pair (installer)
#   config/storage_keys/               key files for external storage (admin)
#   var/upload/                        uploaded files (Flysystem)
#   var/themes/                        themes, incl. ones made by admins
#   var/log/                           application logs
#   var/data/                          the SQLite database file (DATABASE_DRIVER=pdo_sqlite)

# link_dir <path in app> <name in state dir>
#   First start: the directory moves onto the volume. Later starts: files that
#   a newer image ships and the volume lacks are added; files already on the
#   volume are never overwritten (cp -n).
link_dir() {
    src="$APP/$1" dst="$STATE/$2"
    [ -L "$src" ] && return 0            # already linked (container restart)
    mkdir -p "$dst"
    if [ -d "$src" ]; then
        cp -an "$src/." "$dst/"
        rm -rf "$src"
    fi
    chown www-data:www-data "$dst"
    ln -s "$dst" "$src"
}

# link_file <path in app> <name in state dir>
#   First start: the image's copy (if any) seeds the volume. If neither has
#   it, the link dangles until the installer writes through it; until then the
#   app sees no file, exactly as without the volume.
link_file() {
    src="$APP/$1" dst="$STATE/$2"
    [ -L "$src" ] && return 0
    if [ ! -e "$dst" ] && [ -e "$src" ]; then
        cp -a "$src" "$dst"
    fi
    rm -f "$src"
    ln -s "$dst" "$src"
}

if [ "${CHAMILO_LINK_STATE:-1}" != 0 ]; then
    mkdir -p "$STATE/config"
    chown www-data:www-data "$STATE" "$STATE/config"

    link_file .env                             .env
    link_file config/authentication.yaml       config/authentication.yaml
    link_file config/settings_overrides.yaml   config/settings_overrides.yaml
    link_file config/plugin.yaml               config/plugin.yaml
    link_dir  config/jwt                       config/jwt
    link_dir  config/storage_keys              config/storage_keys
    link_dir  var/upload                       upload
    link_dir  var/themes                       themes
    link_dir  var/log                          log
    link_dir  var/data                         data
fi

# --- Database backend ---------------------------------------------------------
#
# DATABASE_DRIVER picks the backend (Doctrine driver names):
#   pdo_mysql    MySQL and MariaDB (default). Doctrine's own default in the LMS's
#                config/packages/doctrine.yaml, configured by DATABASE_HOST,
#                _PORT, _NAME, _USER and _PASSWORD.
#   pdo_pgsql    PostgreSQL (beta in the LMS).
#   pdo_sqlite   SQLite, a file on the state volume (beta in the LMS).
# The LMS's doctrine.yaml hardcodes pdo_mysql and lets a DATABASE_URL override
# it, so for the other two this builds that DATABASE_URL, in the same format
# as the web installer's. A DATABASE_URL given by the operator is left alone.
#
# DATABASE_SERVER_VERSION is read by doctrine.yaml itself ("8.0.32" if unset,
# the installer pins the real one). Optional here; for PostgreSQL give the
# major version (16), for MariaDB e.g. 11.4.2-MariaDB.
#
# An empty variable (compose passes `VAR=` for an unset ${VAR:-}) would count as
# set and defeat those defaults, so unset the empty ones.
[ -n "${DATABASE_SERVER_VERSION:-}" ] || unset DATABASE_SERVER_VERSION
[ -n "${DATABASE_URL:-}" ] || unset DATABASE_URL

DATABASE_DRIVER=${DATABASE_DRIVER:-pdo_mysql}
export DATABASE_DRIVER
case "$DATABASE_DRIVER" in
    pdo_mysql) ;;
    pdo_pgsql | pdo_sqlite)
        # The LMS must know DATABASE_URL, or the variable would be ignored and
        # the installer would quietly set up MySQL.
        if ! grep -q DATABASE_URL "$APP/config/packages/doctrine.yaml" 2>/dev/null; then
            echo "entrypoint: DATABASE_DRIVER=$DATABASE_DRIVER needs a Chamilo version with SQLite/PostgreSQL support; this image's LMS only supports MySQL/MariaDB (rebuild with another CHAMILO_LMS_REF)" >&2
            exit 1
        fi
        if [ -z "${DATABASE_URL:-}" ]; then
            if [ "$DATABASE_DRIVER" = pdo_sqlite ]; then
                DATABASE_URL="sqlite:///$APP/var/data/chamilo.sqlite"
            else
                DATABASE_URL=$(php -r '
                    $e = static fn (string $k): string => (string) getenv($k);
                    $q = ["charset" => "utf8"];
                    if ($e("DATABASE_SERVER_VERSION") !== "") { $q = ["serverVersion" => $e("DATABASE_SERVER_VERSION")] + $q; }
                    $cred = rawurlencode($e("DATABASE_USER"));
                    if ($e("DATABASE_PASSWORD") !== "") { $cred .= ":" . rawurlencode($e("DATABASE_PASSWORD")); }
                    echo "postgresql://", $cred, "@", $e("DATABASE_HOST"), ":", $e("DATABASE_PORT") ?: "5432",
                        "/", rawurlencode($e("DATABASE_NAME")), "?", http_build_query($q, "", "&", PHP_QUERY_RFC3986);
                ')
            fi
            export DATABASE_URL
        fi
        ;;
    *)
        echo "entrypoint: unsupported DATABASE_DRIVER '$DATABASE_DRIVER' (use pdo_mysql, pdo_pgsql or pdo_sqlite)" >&2
        exit 1
        ;;
esac

# --- Run ---------------------------------------------------------------------

if [ "${1:-web}" != "web" ]; then
    # With CHAMILO_UID set (development), run as www-data rather than root.
    if [ -n "${CHAMILO_UID:-}" ]; then
        exec setpriv --reuid=www-data --regid=www-data --init-groups "$@"
    fi
    exec "$@"
fi

# FPM refuses to run its workers as root without -R (CHAMILO_UID=0, see above).
fpm_root=
[ "${CHAMILO_UID:-}" != 0 ] || fpm_root=-R
php-fpm -F $fpm_root &
fpm=$!
nginx_pid=

# Called by the trap below.
# shellcheck disable=SC2329
stop() {
    # Graceful stop for both (QUIT), then wait for them to finish.
    kill -s QUIT "$fpm" ${nginx_pid:+"$nginx_pid"} 2>/dev/null || true
    wait "$fpm" ${nginx_pid:+"$nginx_pid"} || true
    exit 0
}
trap stop TERM INT QUIT

# Wait until FPM accepts connections before nginx starts proxying to it.
for _ in $(seq 1 150); do
    if php -r 'exit((@fsockopen("127.0.0.1", 9000) !== false) ? 0 : 1);' 2>/dev/null; then
        break
    fi
    kill -s 0 "$fpm" 2>/dev/null || { echo "entrypoint: php-fpm exited during startup" >&2; exit 1; }
    sleep 0.2
done
php -r 'exit((@fsockopen("127.0.0.1", 9000) !== false) ? 0 : 1);' 2>/dev/null \
    || { echo "entrypoint: php-fpm not listening on 127.0.0.1:9000 after 30s" >&2; exit 1; }

nginx -g 'daemon off;' &
nginx_pid=$!

# Whichever exits first takes the container down with it (non-zero), so the
# restart policy restarts the whole pair. sh has no `wait -n`, so check both
# every second. The sleep runs in the background because a signal interrupts
# `wait` at once, but not a command in the foreground.
while kill -s 0 "$fpm" 2>/dev/null && kill -s 0 "$nginx_pid" 2>/dev/null; do
    sleep 1 &
    wait $! || true
done
if kill -s 0 "$fpm" 2>/dev/null; then
    name=nginx dead=$nginx_pid alive=$fpm
else
    name=php-fpm dead=$fpm alive=$nginx_pid
fi
code=0
wait "$dead" || code=$?
echo "entrypoint: $name exited (status $code); stopping" >&2
kill -s QUIT "$alive" 2>/dev/null || true
wait "$alive" || true
[ "$code" -ne 0 ] || code=1
exit "$code"

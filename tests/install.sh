#!/bin/bash
# End-to-end test: install the LMS with its web installer against a real
# database, check that pages (new and older ones) render and that the admin can
# log in, then replace the container (same volume) and check that the
# installation is still there.
#
#   tests/install.sh <image>          (docker or podman, whichever `docker` is)
#   DATABASE_DRIVER=pdo_pgsql tests/install.sh <image>
#                                     (also pdo_sqlite; default pdo_mysql, run
#                                     against MariaDB. The image's LMS must
#                                     support the backend: see README.md.)
#   DB_SERVER=mysql tests/install.sh <image>
#                                     (MySQL instead of MariaDB, for pdo_mysql)
#
# The installer is driven with one POST to its final step (`step6`): the
# installer turns every POSTed field into a variable, and `?running=1` makes it
# use them. If a future LMS release renames those fields, this test fails at
# "installer finished" — check public/main/install/index.php for the new names.
set -euo pipefail

IMAGE=${1:?usage: tests/install.sh <image>}
DRIVER=${DATABASE_DRIVER:-pdo_mysql}
DB_SERVER=${DB_SERVER:-mariadb}
ID=chamilo-install-$$
NET=$ID-net DB=$ID-db APP=$ID-app VOL=$ID-state
PORT=${INSTALL_PORT:-18081}
URL="http://127.0.0.1:$PORT"
WORK=$(mktemp -d)
fails=0

cleanup() {
    docker rm -f -v "$APP" "$DB" >/dev/null 2>&1 || true
    docker volume rm -f "$VOL" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

ok()  { echo "ok   - $1"; }
bad() { echo "FAIL - $1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1: expected '$2', got '$3'"; fi; }
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 60 "$URL$1"; }
title() { python3 -c 'import re,sys,html; m=re.search(r"<title>(.*?)</title>", sys.stdin.read(), re.S); print(html.unescape(m.group(1)).strip()[:200] if m else "")'; }

start_app() {
    docker run -d --name "$APP" --network "$NET" -p "127.0.0.1:$PORT:80" \
        -e DATABASE_DRIVER="$DRIVER" -e DATABASE_HOST="$DB" -e DATABASE_PORT="$DBPORT" \
        -e DATABASE_NAME=chamilo \
        -e DATABASE_USER=chamilo -e DATABASE_PASSWORD=install-test \
        -e APP_ENV=prod -e APP_DEBUG=0 -e APP_SECRET=install-test-secret-0123456789abcdef \
        -v "$VOL:/var/lib/chamilo" "$IMAGE" >/dev/null
    for _ in $(seq 1 60); do
        docker exec "$APP" /usr/local/bin/healthcheck.sh >/dev/null 2>&1 && return 0
        sleep 1
    done
    echo "app never became healthy"; docker logs "$APP" 2>&1 | tail -20; return 1
}

docker network create "$NET" >/dev/null
# The database server, and the installer's own name for the backend. Its files
# stay in memory (--tmpfs): the installer is much faster that way, and this
# container is never replaced during the test.
DBPORT=3306 DBFIELDS=()
case "$DRIVER:$DB_SERVER" in
    pdo_mysql:mysql)
        docker run -d --name "$DB" --network "$NET" \
            --tmpfs /var/lib/mysql \
            -e MYSQL_ROOT_PASSWORD=install-test-root -e MYSQL_DATABASE=chamilo \
            -e MYSQL_USER=chamilo -e MYSQL_PASSWORD=install-test \
            docker.io/library/mysql:8.4 >/dev/null
        # Over TCP: the image's first-start temporary server only has a socket.
        for _ in $(seq 1 60); do
            docker exec "$DB" mysql -h 127.0.0.1 -uchamilo -pinstall-test chamilo -e 'select 1' >/dev/null 2>&1 && break
            sleep 2
        done
        ;;
    pdo_mysql:mariadb)
        docker run -d --name "$DB" --network "$NET" \
            --tmpfs /var/lib/mysql \
            -e MARIADB_ROOT_PASSWORD=install-test-root -e MARIADB_DATABASE=chamilo \
            -e MARIADB_USER=chamilo -e MARIADB_PASSWORD=install-test \
            docker.io/library/mariadb:11 >/dev/null
        # --connect: the image's first-start temporary server answers ping but not TCP.
        for _ in $(seq 1 60); do
            docker exec "$DB" healthcheck.sh --connect --innodb_initialized >/dev/null 2>&1 && break
            sleep 2
        done
        ;;
    pdo_pgsql:*)
        DBPORT=5432
        DBFIELDS=(--data-urlencode dbDriverForm=postgresql)
        docker run -d --name "$DB" --network "$NET" \
            --tmpfs /var/lib/postgresql/data \
            -e POSTGRES_USER=chamilo -e POSTGRES_PASSWORD=install-test -e POSTGRES_DB=chamilo \
            docker.io/library/postgres:17 >/dev/null
        # The image's first-start temporary server answers pg_isready too, then
        # restarts: wait for a real login over TCP.
        for _ in $(seq 1 60); do
            docker exec "$DB" psql -h 127.0.0.1 -U chamilo -d chamilo -c 'select 1' >/dev/null 2>&1 && break
            sleep 2
        done
        ;;
    pdo_sqlite:*)
        # No server: the database is a file on the state volume.
        DBFIELDS=(--data-urlencode dbDriverForm=sqlite --data-urlencode dbSqlitePathForm=var/data/chamilo.sqlite)
        ;;
    *) echo "unsupported DATABASE_DRIVER '$DRIVER' or DB_SERVER '$DB_SERVER'"; exit 2 ;;
esac
start_app

# --- Install -------------------------------------------------------------------
# languageForm is a locale (en_US, fr_FR...), as the installer's own form sends:
# the platform language is set to it, and dates are formatted with it.
check "fresh site redirects to the installer" 302 "$(http /)"
curl -s -c "$WORK/jar" -b "$WORK/jar" -o /dev/null "$URL/main/install/index.php"
code=$(curl -s -c "$WORK/jar" -b "$WORK/jar" -o "$WORK/install.html" -w '%{http_code}' --max-time 900 \
    "$URL/main/install/index.php?running=1" \
    --data-urlencode step6=1 --data-urlencode installType=new \
    "${DBFIELDS[@]}" \
    --data-urlencode dbHostForm="$DB" --data-urlencode dbPortForm="$DBPORT" \
    --data-urlencode dbUsernameForm=chamilo --data-urlencode dbPassForm=install-test \
    --data-urlencode dbNameForm=chamilo --data-urlencode urlForm="$URL/" \
    --data-urlencode emailForm=admin@example.test --data-urlencode loginForm=admin \
    --data-urlencode passForm=Install-Test-Admin-1 --data-urlencode adminFirstName=Ad \
    --data-urlencode adminLastName=Min --data-urlencode adminPhoneForm=000 \
    --data-urlencode languageForm=en_US --data-urlencode campusForm=Test \
    --data-urlencode institutionForm=Test --data-urlencode institutionUrlForm=https://example.test \
    --data-urlencode encryptPassForm=bcrypt --data-urlencode allowSelfReg=1 \
    --data-urlencode allowSelfRegProf=1 --data-urlencode installationProfile=)
if [ "$code" = 200 ] && docker exec "$APP" grep -q "^APP_INSTALLED='1'" /app/chamilo-lms/.env; then
    ok "installer finished"
else
    bad "installer finished: HTTP $code — $(title < "$WORK/install.html")"
    docker logs "$APP" 2>&1 | grep "PHP message" | tail -5
    exit 1
fi

# --- The data went into the chosen backend ------------------------------------------
case "$DRIVER" in
    pdo_mysql)  n=$(docker exec "$DB" "$DB_SERVER" -uchamilo -pinstall-test chamilo -Nse "SHOW TABLES LIKE 'settings'" 2>/dev/null | wc -l) ;;
    pdo_pgsql)  n=$(docker exec "$DB" psql -h 127.0.0.1 -U chamilo -d chamilo -tAc "SELECT 1 FROM information_schema.tables WHERE table_name='settings'" 2>/dev/null | wc -l) ;;
    pdo_sqlite) n=$(docker exec "$APP" sh -c '[ -s /var/lib/chamilo/data/chamilo.sqlite ] && echo 1' 2>/dev/null | wc -l) ;;
esac
check "installed in the $DRIVER backend" 1 "$n"
# Commands in the running container go through chamilo-exec (exec skips the
# entrypoint). One that opens the database proves it has the right settings: the
# DATABASE_URL for PostgreSQL/SQLite, no empty server version.
want=
case "$DRIVER" in pdo_pgsql) want=postgresql:// ;; pdo_sqlite) want=sqlite:// ;; esac
if [ -n "$want" ]; then
    check "chamilo-exec sees the DATABASE_URL" yes \
        "$(docker exec "$APP" chamilo-exec sh -c 'case "$DATABASE_URL" in '"$want"'*) echo yes;; esac')"
fi
check "console reaches the database through chamilo-exec" 0 \
    "$(docker exec -u www-data "$APP" chamilo-exec php bin/console dbal:run-sql 'SELECT 1' >/dev/null 2>&1; echo $?)"

# --- Installed site renders ------------------------------------------------------
verify_site() { # verify_site <label>
    # Not a file under public/: nginx must pass it to the LMS.
    check "$1: theme stylesheet" 200 "$(http /themes/chamilo/colors.css)"
    check "$1: home page"  200 "$(http /)"
    check "$1: login page" 200 "$(http /login)"
    check "$1: admin can log in" 200 "$(curl -s -c "$WORK/admin" -o /dev/null -w '%{http_code}' --max-time 60 \
        -H 'Content-Type: application/json' \
        -d '{"username":"admin","password":"Install-Test-Admin-1"}' "$URL/login_json")"
    # Older pages: PHP files run directly, not through public/index.php. If a
    # new LMS release moves one of them, pick another under public/main/admin/.
    check "$1: older page redirects to its new address" "302 $URL/admin" \
        "$(curl -s -b "$WORK/admin" -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 60 "$URL/main/admin/index.php")"
    check "$1: older page renders" 200 "$(curl -s -b "$WORK/admin" -o /dev/null -w '%{http_code}' --max-time 60 "$URL/main/admin/statistics.php")"
    # This one formats dates with the platform language (IntlDateFormatter),
    # which fails if the installer was given a language that isn't a locale.
    check "$1: older page with dates renders" 200 "$(curl -s -b "$WORK/admin" -o /dev/null -w '%{http_code}' --max-time 60 "$URL/main/admin/user_information.php?user_id=1")"
    local js
    js=$(curl -s --max-time 30 "$URL/build/entrypoints.json" | python3 -c 'import json,sys; e=json.load(sys.stdin)["entrypoints"]; print(next(f for v in e.values() for f in v.get("js", [])))' 2>/dev/null || true)
    if [ -n "$js" ]; then check "$1: built JS asset" 200 "$(http "$js")"; else bad "$1: built JS asset: no entrypoints.json"; fi
}
verify_site "installed"

# --- Terms of a sublanguage --------------------------------------------------------
# The LMS serves the terms that a .po file of var/translations/ redefines, if they
# are in assets/locales/en_US.json: the only file of assets/ kept in the image.
# var/translations/ is on the volume, as administrators edit these terms.
docker exec -u www-data "$APP" sh -c 'printf "%s\n" \
    "msgid \"\"" "msgstr \"Content-Type: text/plain; charset=UTF-8\\n\"" "" \
    "msgid \"Last name\"" "msgstr \"Install test term\"" > var/translations/messages.en_US.po'
check_term() { # check_term <label>
    check "$1: a redefined term reaches the Vue pages" '{"Last name":"Install test term"}' \
        "$(curl -s --max-time 60 "$URL/locales/en_US.json")"
}
check_term "installed"

# --- A new container keeps the installation --------------------------------------
docker rm -f "$APP" >/dev/null
start_app
verify_site "new container"
check "new container: .env still says installed" 1 "$(docker exec "$APP" grep -c "^APP_INSTALLED='1'" /app/chamilo-lms/.env)"
check "new container: JWT keys kept" yes "$(docker exec "$APP" sh -c '[ -s config/jwt/private.pem ] && echo yes')"
check_term "new container"

echo
if [ "$fails" -eq 0 ]; then echo "install: all checks passed"; else echo "install: $fails check(s) failed"; exit 1; fi

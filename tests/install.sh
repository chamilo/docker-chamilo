#!/bin/bash
# End-to-end test: install the LMS with its web installer against a real
# database, check that pages render and the admin can log in, then replace the
# container (same volume) and check that the installation is still there.
#
#   tests/install.sh <image> [mariadb|mysql|postgres|sqlite]
#                                     (docker or podman, whichever `docker` is)
#
# The default is mariadb. DB_IMAGE overrides the database image. postgres and
# sqlite need an LMS that supports them (beta in chamilo-lms master; v3.0.2
# and older only support mariadb and mysql).
#
# The installer is driven with one POST to its final step (`step6`): the
# installer turns every POSTed field into a variable, and `?running=1` makes it
# use them. If a future LMS release renames those fields, this test fails at
# "installer finished" — check public/main/install/index.php for the new names.
set -euo pipefail

IMAGE=${1:?usage: tests/install.sh <image> [mariadb|mysql|postgres|sqlite]}
ENGINE=${2:-mariadb}
ID=chamilo-install-$$
NET=$ID-net DB=$ID-db APP=$ID-app VOL=$ID-state
PORT=${INSTALL_PORT:-18081}
URL="http://127.0.0.1:$PORT"
WORK=$(mktemp -d)
fails=0

# Per engine: the image, the port, the installer's name for it (dbDriverForm),
# the readiness check and how to count the tables. The readiness checks use TCP
# because the images' first-start temporary servers only answer on a socket.
TABLES_SQL="SELECT COUNT(*) FROM information_schema.tables WHERE table_schema="
case $ENGINE in
    mariadb)
        DB_IMAGE=${DB_IMAGE:-docker.io/library/mariadb:11} DB_PORT=3306 DRIVER=mysql
        DB_ENV=(-e MARIADB_ROOT_PASSWORD=install-test-root -e MARIADB_DATABASE=chamilo
                -e MARIADB_USER=chamilo -e MARIADB_PASSWORD=install-test)
        db_ready() { docker exec "$DB" healthcheck.sh --connect --innodb_initialized; }
        db_tables() { docker exec "$DB" mariadb -uchamilo -pinstall-test -N -e "$TABLES_SQL'chamilo'"; } ;;
    mysql)
        DB_IMAGE=${DB_IMAGE:-docker.io/library/mysql:8.4} DB_PORT=3306 DRIVER=mysql
        DB_ENV=(-e MYSQL_ROOT_PASSWORD=install-test-root -e MYSQL_DATABASE=chamilo
                -e MYSQL_USER=chamilo -e MYSQL_PASSWORD=install-test)
        db_ready() { docker exec "$DB" mysqladmin ping -h 127.0.0.1 -uchamilo -pinstall-test; }
        db_tables() { docker exec "$DB" mysql -uchamilo -pinstall-test -N -e "$TABLES_SQL'chamilo'"; } ;;
    postgres)
        DB_IMAGE=${DB_IMAGE:-docker.io/library/postgres:17} DB_PORT=5432 DRIVER=postgresql
        DB_ENV=(-e POSTGRES_DB=chamilo -e POSTGRES_USER=chamilo -e POSTGRES_PASSWORD=install-test)
        db_ready() { docker exec "$DB" pg_isready -h 127.0.0.1 -U chamilo -d chamilo; }
        db_tables() { docker exec "$DB" psql -U chamilo -d chamilo -tAc "$TABLES_SQL'public'"; } ;;
    sqlite)
        DB_IMAGE="" DB_PORT="" DRIVER=sqlite
        db_tables() { docker exec "$APP" php -r 'echo (new PDO("sqlite:/var/lib/chamilo/data/chamilo.sqlite"))->query("SELECT COUNT(*) FROM sqlite_master WHERE type = \"table\"")->fetchColumn();'; } ;;
    *)  echo "unknown engine: $ENGINE" >&2; exit 2 ;;
esac
# SQLite has no server: the installer leaves these settings empty.
if [ "$ENGINE" = sqlite ]; then DB_HOST="" DB_NAME="" DB_USER="" DB_PASS=""
else DB_HOST=$DB DB_NAME=chamilo DB_USER=chamilo DB_PASS=install-test; fi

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
        -e DATABASE_HOST="$DB_HOST" -e DATABASE_PORT="$DB_PORT" -e DATABASE_NAME="$DB_NAME" \
        -e DATABASE_USER="$DB_USER" -e DATABASE_PASSWORD="$DB_PASS" \
        -e APP_ENV=prod -e APP_DEBUG=0 -e APP_SECRET=install-test-secret-0123456789abcdef \
        -v "$VOL:/var/lib/chamilo" "$IMAGE" >/dev/null
    for _ in $(seq 1 60); do
        docker exec "$APP" /usr/local/bin/healthcheck.sh >/dev/null 2>&1 && return 0
        sleep 1
    done
    echo "app never became healthy"; docker logs "$APP" 2>&1 | tail -20; return 1
}

docker network create "$NET" >/dev/null
if [ -n "$DB_IMAGE" ]; then
    echo "database: $DB_IMAGE"
    docker run -d --name "$DB" --network "$NET" "${DB_ENV[@]}" "$DB_IMAGE" >/dev/null
    ready=
    for _ in $(seq 1 60); do
        if db_ready >/dev/null 2>&1; then ready=1; break; fi
        sleep 2
    done
    [ -n "$ready" ] || { echo "database never became ready"; docker logs "$DB" 2>&1 | tail -20; exit 1; }
else
    echo "database: SQLite file"
fi
start_app

# --- Install -------------------------------------------------------------------
check "fresh site redirects to the installer" 302 "$(http /)"
curl -s -c "$WORK/jar" -b "$WORK/jar" -o /dev/null "$URL/main/install/index.php"
code=$(curl -s -c "$WORK/jar" -b "$WORK/jar" -o "$WORK/install.html" -w '%{http_code}' --max-time 900 \
    "$URL/main/install/index.php?running=1" \
    --data-urlencode step6=1 --data-urlencode installType=new \
    --data-urlencode dbDriverForm="$DRIVER" \
    --data-urlencode dbHostForm="$DB_HOST" --data-urlencode dbPortForm="$DB_PORT" \
    --data-urlencode dbUsernameForm="$DB_USER" --data-urlencode dbPassForm="$DB_PASS" \
    --data-urlencode dbNameForm="$DB_NAME" --data-urlencode urlForm="$URL/" \
    --data-urlencode emailForm=admin@example.test --data-urlencode loginForm=admin \
    --data-urlencode passForm=Install-Test-Admin-1 --data-urlencode adminFirstName=Ad \
    --data-urlencode adminLastName=Min --data-urlencode adminPhoneForm=000 \
    --data-urlencode languageForm=english --data-urlencode campusForm=Test \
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

# --- Installed site renders ------------------------------------------------------
verify_site() { # verify_site <label>
    check "$1: home page"  200 "$(http /)"
    check "$1: login page" 200 "$(http /login)"
    check "$1: admin can log in" 200 "$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 \
        -H 'Content-Type: application/json' \
        -d '{"username":"admin","password":"Install-Test-Admin-1"}' "$URL/login_json")"
    local js
    js=$(curl -s --max-time 30 "$URL/build/entrypoints.json" | python3 -c 'import json,sys; e=json.load(sys.stdin)["entrypoints"]; print(next(f for v in e.values() for f in v.get("js", [])))' 2>/dev/null || true)
    if [ -n "$js" ]; then check "$1: built JS asset" 200 "$(http "$js")"; else bad "$1: built JS asset: no entrypoints.json"; fi
}
verify_site "installed"
# The tables must be in the engine under test, not in some fallback.
tables=$(db_tables 2>/dev/null | tr -d '[:space:]' || true)
if [ "${tables:-0}" -gt 100 ] 2>/dev/null; then ok "tables are in $ENGINE ($tables)"; else bad "tables are in $ENGINE: found '${tables:-none}'"; fi

# --- A new container keeps the installation --------------------------------------
docker rm -f "$APP" >/dev/null
start_app
verify_site "new container"
check "new container: .env still says installed" 1 "$(docker exec "$APP" grep -c "^APP_INSTALLED='1'" /app/chamilo-lms/.env)"
check "new container: JWT keys kept" yes "$(docker exec "$APP" sh -c '[ -s config/jwt/private.pem ] && echo yes')"

echo
if [ "$fails" -eq 0 ]; then echo "install: all checks passed"; else echo "install: $fails check(s) failed"; exit 1; fi

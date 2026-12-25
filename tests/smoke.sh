#!/bin/bash
# Smoke test for a built image: run it, check the web tier, the PHP settings,
# the state volume, the command handling and the supervision.
#
#   tests/smoke.sh <image>          (docker or podman, whichever `docker` is)
#   PHP_VER=8.4 tests/smoke.sh <image>   (image built with another PHP version)
#
# No database needed: an LMS that is not installed yet still has to redirect
# to its installer, which proves nginx -> PHP-FPM -> Symfony works.
set -euo pipefail

IMAGE=${1:?usage: tests/smoke.sh <image>}
NAME=chamilo-smoke-$$
VOL=chamilo-smoke-$$
PORT=${SMOKE_PORT:-18080}
# The PHP version the image must run: the Dockerfile's default unless given.
PHP_VER=${PHP_VER:-$(sed -n 's/^ARG PHP_VER=//p' "$(dirname "$0")/../Dockerfile")}
fails=0

run()  { docker run -d --name "$NAME" -p "127.0.0.1:$PORT:80" \
           -e APP_ENV=prod -e APP_DEBUG=0 -e APP_SECRET=smoke-test-secret-0123456789abcdef \
           -v "$VOL:/var/lib/chamilo" "$IMAGE" >/dev/null; }
cleanup() { docker rm -f "$NAME" "$NAME-exec" >/dev/null 2>&1 || true; docker volume rm -f "$VOL" >/dev/null 2>&1 || true; }
trap cleanup EXIT

ok()   { echo "ok   - $1"; }
bad()  { echo "FAIL - $1"; fails=$((fails + 1)); }
check() { # check <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1: expected '$2', got '$3'"; fi
}
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT$1"; }
in_app() { docker exec "$NAME" "$@"; }

wait_healthy() {
    for _ in $(seq 1 60); do
        in_app /usr/local/bin/healthcheck.sh 2>/dev/null && return 0
        sleep 1
    done
    return 1
}

# --- Web tier ----------------------------------------------------------------
run
if wait_healthy; then ok "healthcheck passes once started"; else bad "healthcheck never passed"; docker logs "$NAME" | tail -20; exit 1; fi

check "/ redirects to the installer"      302 "$(http /)"
check "installer page"                    200 "$(http /main/install/index.php)"
check "static file"                       200 "$(http /favicon.ico)"
check "front-end build present"           200 "$(http /build/entrypoints.json)"
check "dotfiles denied"                   403 "$(http /.env)"
check "no X-Powered-By header"            "" "$(curl -sI "http://127.0.0.1:$PORT/" | grep -i '^x-powered-by' || true)"

# The host PHP sees: with the client's port (Chamilo builds its addresses from
# it), but from the request line when a request has both (Debian's precaution).
in_app sh -c 'echo "<?php echo \$_SERVER[\"HTTP_HOST\"];" > public/smoke-host.php'
check "PHP gets the port of the Host header" "chamilo.test:8080" \
    "$(curl -s -H 'Host: chamilo.test:8080' "http://127.0.0.1:$PORT/smoke-host.php")"
check "PHP gets the host of an absolute address" "good.test" \
    "$(curl -s -H 'Host: evil.test' --request-target 'http://good.test/smoke-host.php' "http://127.0.0.1:$PORT/")"
in_app rm -f public/smoke-host.php

# --- PHP settings, as the web tier (FPM) sees them ---------------------------
in_app sh -c 'echo "<?php foreach ([\"upload_max_filesize\",\"post_max_size\",\"display_errors\",\"memory_limit\"] as \$k) echo \$k, \"=\", ini_get(\$k), \"\n\";" > public/smoke-ini.php'
ini=$(curl -s "http://127.0.0.1:$PORT/smoke-ini.php")
in_app rm -f public/smoke-ini.php
check "FPM upload_max_filesize" "upload_max_filesize=64M" "$(grep upload_max_filesize <<<"$ini")"
check "FPM post_max_size"       "post_max_size=64M"       "$(grep post_max_size <<<"$ini")"
check "FPM display_errors"      "display_errors="         "$(grep display_errors <<<"$ini")"
check "FPM memory_limit"        "memory_limit=256M"       "$(grep memory_limit <<<"$ini")"

# --- Image formats: the installer only checks that gd is there ----------------
check "gd writes and reads JPEG, WebP, PNG" "jpeg webp png" "$(in_app php -r '
    foreach (["jpeg", "webp", "png"] as $f) {
        if (!function_exists("image$f")) continue;
        ob_start(); ("image$f")(imagecreatetruecolor(8, 8)); $data = ob_get_clean();
        if (@imagecreatefromstring($data)) $ok[] = $f;
    }
    echo implode(" ", $ok ?? []);' 2>/dev/null || true)"
check "gd draws text with fonts (FreeType)" yes "$(in_app php -r 'echo function_exists("imagettftext") ? "yes" : "no";')"

# --- Persistent state ----------------------------------------------------------
for p in .env config/jwt config/storage_keys config/settings_overrides.yaml var/upload var/themes var/log; do
    check "$p links into the volume" "/var/lib/chamilo" "$(in_app readlink "/app/chamilo-lms/$p" | cut -d/ -f1-4)"
done
# The installer creates config/*.yaml through a dangling link: it must land on the volume.
in_app su -s /bin/sh www-data -c 'php -r "file_put_contents(\"/app/chamilo-lms/config/plugin.yaml\", \"# smoke\n\");"'
in_app su -s /bin/sh www-data -c 'echo "SMOKE_MARKER=1" >> /app/chamilo-lms/.env'
docker rm -f "$NAME" >/dev/null
run
wait_healthy || true
check ".env edits survive a new container"        1 "$(in_app grep -c '^SMOKE_MARKER=1' /app/chamilo-lms/.env)"
check "installer-written yaml survives"           "# smoke" "$(in_app cat /app/chamilo-lms/config/plugin.yaml)"
check "shipped themes seeded into the volume"     yes "$(in_app sh -c '[ -d /var/lib/chamilo/themes/chamilo ] && echo yes')"
check "uploads writable by the FPM user"          ok "$(in_app su -s /bin/sh www-data -c 'touch /app/chamilo-lms/var/upload/.w && echo ok')"

# --- Supervision: if PHP-FPM or nginx dies, the container must stop, with an error
for proc in php-fpm nginx; do
    if [ "$proc" = nginx ]; then run; wait_healthy || bad "healthcheck never passed before stopping nginx"; fi
    in_app sh -c 'kill $(cat /proc/[0-9]*/stat | awk -v p="($1)" "\$2==p && \$4==1 {print \$1}")' sh "$proc"
    for _ in $(seq 1 20); do
        [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = "false" ] && break
        sleep 0.5
    done
    check "container stops when $proc dies" "false, with an error" \
        "$(docker inspect -f '{{.State.Running}}, {{if .State.ExitCode}}with an error{{else}}without error{{end}}' "$NAME")"
    docker rm -f "$NAME" >/dev/null
done

# --- docker stop: a clean end, well before docker would kill the container -------
run
wait_healthy || bad "healthcheck never passed before docker stop"
docker stop -t 30 "$NAME" >/dev/null
check "docker stop ends the container cleanly" 0 "$(docker inspect -f '{{.State.ExitCode}}' "$NAME")"
docker rm -f "$NAME" >/dev/null

# --- Other commands run instead of the web tier ------------------------------
out=$(timeout 60 docker run --rm -v "$VOL:/var/lib/chamilo" "$IMAGE" php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;' 2>/dev/null || true)
check "custom command runs, expected PHP version" "$PHP_VER" "$out"

# --- Development switches (docker-compose.dev.yml) -------------------------------
dev=(-e CHAMILO_UID=12345 -e CHAMILO_GID=12346 -e CHAMILO_LINK_STATE=0)
out=$(timeout 60 docker run --rm "${dev[@]}" "$IMAGE" sh -c 'echo "$(id -un) $(id -u):$(id -g)"' 2>/dev/null || true)
check "CHAMILO_UID/GID: commands run as that user" "www-data 12345:12346" "$out"
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:80" "${dev[@]}" "$IMAGE" >/dev/null
wait_healthy || bad "healthcheck never passed with the development switches"
in_app sh -c 'echo "<?php echo posix_geteuid(), \":\", posix_getegid();" > public/smoke-uid.php'
check "CHAMILO_UID/GID: PHP runs as that user" "12345:12346" "$(curl -s "http://127.0.0.1:$PORT/smoke-uid.php")"
check "CHAMILO_LINK_STATE=0: state stays in the tree" "no links" \
    "$(in_app sh -c 'for p in .env config/jwt var/upload var/log; do [ ! -L "$p" ] || { echo "$p is a link"; exit; }; done; echo "no links"')"
docker rm -f "$NAME" >/dev/null
# As in a rootless engine, where the container's root is the host user.
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:80" -e CHAMILO_UID=0 -e CHAMILO_GID=0 "$IMAGE" >/dev/null
wait_healthy || bad "healthcheck never passed with CHAMILO_UID=0"
in_app sh -c 'echo "<?php echo posix_geteuid(), \":\", posix_getegid();" > public/smoke-uid.php'
check "CHAMILO_UID=0: PHP runs as root" "0:0" "$(curl -s "http://127.0.0.1:$PORT/smoke-uid.php")"
docker rm -f "$NAME" >/dev/null

# --- Database backend setting --------------------------------------------------
out=$(timeout 60 docker run --rm "$IMAGE" sh -c 'echo "$DATABASE_DRIVER"' 2>/dev/null || true)
check "DATABASE_DRIVER defaults to pdo_mysql" "pdo_mysql" "$out"
out=$(timeout 60 docker run --rm -e DATABASE_DRIVER=oracle "$IMAGE" true 2>&1 >/dev/null || true)
check "unknown DATABASE_DRIVER is refused" "yes" "$(case $out in *"unsupported DATABASE_DRIVER"*) echo yes;; esac)"
out=$(timeout 60 docker run --rm "$IMAGE" php -r 'echo extension_loaded("pdo_mysql") && extension_loaded("pdo_pgsql") && extension_loaded("pdo_sqlite") ? "yes" : "no";' 2>/dev/null || true)
check "PDO drivers for MySQL, PostgreSQL and SQLite are present" "yes" "$out"

# --- Commands run in a running container (exec skips the entrypoint) ----------
# Compose used to pass DATABASE_SERVER_VERSION= (empty) when unset; `docker exec`
# then handed it to Doctrine ("Invalid platform version"). chamilo-exec applies
# the entrypoint's database settings first.
x=$NAME-exec
docker run -d --name "$x" -e DATABASE_SERVER_VERSION= "$IMAGE" sleep 120 >/dev/null
check "plain exec sees the empty DATABASE_SERVER_VERSION (why chamilo-exec exists)" "[]" \
    "[$(docker exec "$x" sh -c 'echo ${DATABASE_SERVER_VERSION-UNSET}')]"
check "chamilo-exec unsets an empty DATABASE_SERVER_VERSION" "UNSET" \
    "$(docker exec "$x" chamilo-exec sh -c 'echo ${DATABASE_SERVER_VERSION-UNSET}')"
check "chamilo-exec passes the command's exit status" "3" \
    "$(docker exec "$x" chamilo-exec sh -c 'exit 3' >/dev/null 2>&1; echo $?)"
docker rm -f "$x" >/dev/null

# --- Locale and PDF text extraction --------------------------------------------
# The LMS's utf8_sort() sorts with the first of <lang>.utf8, en.utf8, en_US.utf8,
# en_GB.utf8 that setlocale() accepts, and leaves the list as is if none exists.
check "default LANG is en_US.UTF-8" "en_US.UTF-8" \
    "$(timeout 60 docker run --rm "$IMAGE" sh -c 'echo "$LANG"' 2>/dev/null || true)"
# Alpine's C library (musl) accepts any locale name, but sorts by byte value
# (see "Debian or Alpine" in README.md).
if docker run --rm "$IMAGE" test -f /etc/alpine-release 2>/dev/null; then
    label="locale en_US.utf8 is accepted (Alpine: sorted by byte, A B a b)" sorted="A,B,a,b"
else
    label="locale en_US.utf8 exists, so collation sorts (a A b B, not A B a b)" sorted="a,A,b,B"
fi
check "$label" "$sorted" \
    "$(timeout 60 docker run --rm "$IMAGE" php -r '
        $a = ["b", "A", "a", "B"];
        if (!setlocale(LC_COLLATE, "en_US.utf8")) { echo "no en_US.utf8"; exit; }
        uasort($a, "strcoll"); echo implode(",", $a);' 2>/dev/null || true)"
check "PHP's default locale follows LANG (intl)" "en_US" \
    "$(timeout 60 docker run --rm "$IMAGE" php -r 'echo Locale::getDefault();' 2>/dev/null || true)"
# A one-page PDF written here (its xref table is left for pdftotext to rebuild).
pdf='%PDF-1.1
1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj
2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj
3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 100]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>endobj
4 0 obj<</Length 44>>stream
BT /F1 18 Tf 20 50 Td (Poppler works) Tj ET
endstream
endobj
5 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj
trailer<</Root 1 0 R/Size 6>>
%%EOF'
check "pdftotext extracts the text of a PDF" "Poppler works" \
    "$(printf '%s\n' "$pdf" | timeout 60 docker run --rm -i "$IMAGE" sh -c 'cat > /tmp/t.pdf && pdftotext /tmp/t.pdf -' 2>/dev/null | tr -d '\f' | sed '/^$/d' || true)"

echo
if [ "$fails" -eq 0 ]; then echo "smoke: all checks passed"; else echo "smoke: $fails check(s) failed"; exit 1; fi

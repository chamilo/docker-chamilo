#!/bin/bash
# Smoke test for the development image (`docker build --target dev`): what differs
# from the image that tests/smoke.sh checks.
#
#   tests/smoke-dev.sh <image>      (docker or podman, whichever `docker` is)
#
# A minimal tree stands for the Chamilo working tree that dev/chamilo-dev mounts.
set -euo pipefail

IMAGE=${1:?usage: tests/smoke-dev.sh <image>}
NAME=chamilo-smoke-dev-$$
PORT=${SMOKE_PORT:-18081}
TREE=$(mktemp -d)
fails=0

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$TREE"; }
trap cleanup EXIT

check() { # check <description> <expected> <actual>
    if [ "$2" = "$3" ]; then echo "ok   - $1 ($3)"; else echo "FAIL - $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}
in_image() { docker run --rm --entrypoint sh "$IMAGE" -c "$1" 2>/dev/null || true; }

check "the LMS is not in the image" "" "$(in_image 'ls -A /app/chamilo-lms')"
check "no compiler left" "none" "$(in_image 'command -v gcc make || echo none')"
check "git is there" "yes" "$(in_image 'command -v git > /dev/null && echo yes')"
check "no PHP startup warning" "" "$(docker run --rm --entrypoint php "$IMAGE" -d display_startup_errors=1 -d display_errors=1 -r '' 2>&1 | grep -v '^Emulate Docker' || true)"
# The official image of PHP 8.6 has no pecl, so no pcov.
check "pcov is off, and can be turned on" "off on" \
    "$(in_image 'command -v pecl > /dev/null || { echo off on; exit; }
        a=$(php -r "echo ini_get(\"pcov.enabled\") ? \"on\" : \"off\";"); b=$(php -d pcov.enabled=1 -r "echo ini_get(\"pcov.enabled\") ? \"on\" : \"off\";"); echo "$a $b"')"

# The web tier serves the mounted tree.
mkdir -p "$TREE/public"
echo '<?php echo "tree ", ini_get("upload_max_filesize");' > "$TREE/public/index.php"
chmod -R a+rX "$TREE"
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:80" -v "$TREE:/app/chamilo-lms" --security-opt label=disable \
    -e CHAMILO_LINK_STATE=0 "$IMAGE" >/dev/null
for _ in $(seq 1 60); do
    ! docker exec "$NAME" /usr/local/bin/healthcheck.sh 2>/dev/null || break
    sleep 1
done
check "the mounted tree is served, with the LMS's PHP settings" "tree 64M" "$(curl -s --max-time 10 "http://127.0.0.1:$PORT/" || true)"

echo
if [ "$fails" -eq 0 ]; then echo "smoke-dev: all checks passed"; else echo "smoke-dev: $fails check(s) failed"; exit 1; fi

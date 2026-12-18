#!/bin/sh
# Healthy = nginx answers AND reaches PHP-FPM.
#
# Any HTTP status counts as "up" (a fresh LMS answers 3xx/5xx until the
# installer has run), except:
#   000      no HTTP answer at all (nginx down / hung)
#   502/504  nginx is up but cannot reach PHP-FPM
code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/)
case "$code" in
    000|502|504) echo "unhealthy: HTTP $code" >&2; exit 1 ;;
    *) exit 0 ;;
esac

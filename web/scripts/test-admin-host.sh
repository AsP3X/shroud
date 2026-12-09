#!/bin/sh
# Checks nginx.conf.template's ADMIN_HOST split in the nginx image the web container runs.
#
# Human: With ADMIN_HOST set the console answers only on its own host and the messenger's host
# answers 404 on /admin and /api/admin, so a script on the messenger's origin can never reach the
# operator's console session (security audit M10, re-raised as A3 on 2026-12-09). Without it the
# console stays the site's /admin. The upstreams are stubbed inside the same container: an answer
# of "api" or "admin" shows where nginx sent the request.
# Agent: Needs Docker; exits 0 with a note when it is not running. Strips brotli_static, whose
# module is built in the web Dockerfile and absent from the stock image. Run: npm run test:nginx.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
image="nginx:alpine@sha256:713fc2ebfd92e8217db451477182ee91944b123d2b1ee9fd5a8c6e91ca6c3a11"

if ! docker info >/dev/null 2>&1; then
    echo "skipping test-admin-host: Docker is not running"
    exit 0
fi

work="$(mktemp -d)"
container=""
cleanup() {
    if [ -n "$container" ]; then
        docker rm -f "$container" >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

grep -v 'brotli_static' "$here/nginx.conf.template" > "$work/default.conf.template"
cat > "$work/stubs.conf" <<'EOF'
server { listen 127.0.0.1:8081; location / { return 200 "api\n"; } }
server { listen 127.0.0.1:8082; location / { return 200 "admin\n"; } }
EOF

failures=0

# start <ADMIN_HOST value>: runs nginx with the template rendered for it, sets $port.
start() {
    if [ -n "$container" ]; then
        docker rm -f "$container" >/dev/null
    fi
    container="$(docker run -d --rm \
        -e ADMIN_HOST="$1" \
        -e API_UPSTREAM=http://127.0.0.1:8081 \
        -e ADMIN_UPSTREAM=http://127.0.0.1:8082 \
        -e MAX_UPLOAD_BYTES=1m \
        -v "$work/default.conf.template:/etc/nginx/templates/default.conf.template:ro" \
        -v "$work/stubs.conf:/etc/nginx/conf.d/zz-stubs.conf:ro" \
        -v "$here/nginx-http-map.conf:/etc/nginx/conf.d/00-http-map.conf:ro" \
        -v "$here/security-headers.conf:/etc/nginx/security-headers.conf:ro" \
        -v "$here/api-proxy.conf:/etc/nginx/api-proxy.conf:ro" \
        -v "$here/admin-proxy.conf:/etc/nginx/admin-proxy.conf:ro" \
        -p 127.0.0.1::80 "$image")"
    port="$(docker port "$container" 80/tcp | head -n1 | sed 's/.*://')"
    tries=0
    until curl -s -o /dev/null "http://127.0.0.1:$port/api/v1/health" -H "Host: probe.test"; do
        tries=$((tries + 1))
        if [ "$tries" -gt 50 ]; then
            echo "nginx did not start:" >&2
            docker logs "$container" >&2
            exit 1
        fi
        sleep 0.1
    done
}

# expect <host> <path> <status> [body]: one request, compared with what nginx must answer.
expect() {
    got="$(curl -s -o "$work/body" -w '%{http_code}' -H "Host: $1" "http://127.0.0.1:$port$2")"
    body="$(cat "$work/body")"
    if [ "$got" != "$3" ] || { [ $# -ge 4 ] && [ "$body" != "$4" ]; }; then
        echo "FAIL Host: $1 $2 -> $got ${body:+($body)}, wanted $3 ${4:+($4)}"
        failures=$((failures + 1))
    else
        echo "ok   Host: $1 $2 -> $got"
    fi
}

echo "ADMIN_HOST=admin.shroud.test"
start admin.shroud.test
# The messenger's host: no console, no console API, in any spelling nginx normalizes.
expect shroud.test /admin 404
expect shroud.test /admin/ 404
expect shroud.test /admin/index.html 404
expect shroud.test //admin/ 404
expect shroud.test /%61dmin/ 404
expect shroud.test /api/admin/session 404
expect shroud.test /api/admin/operators 404
expect shroud.test /api//admin/session 404
expect shroud.test /api/v1/health 200 api
# The console's host: only the console.
expect admin.shroud.test / 308
expect admin.shroud.test /admin/ 200 admin
expect admin.shroud.test /api/admin/session 200 admin
expect ADMIN.Shroud.Test /api/admin/session 200 admin
expect admin.shroud.test:443 /admin/ 200 admin
expect admin.shroud.test /api/v1/health 404
expect admin.shroud.test /index.html 404

echo "ADMIN_HOST unset"
start ""
expect shroud.test /admin/ 200 admin
expect shroud.test /api/admin/session 200 admin
expect shroud.test /api/v1/health 200 api

if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"

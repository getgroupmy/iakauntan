#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Checks that a server of the web app answers the way the Vercel deploy
# does: every route of deploy/vercel-output-config.json, with the security
# headers that file names, value for value.
#
#   scripts/ci/web_image_check.sh BASE_URL [COMMIT]
#
# BASE_URL is the image (deploy/web/Dockerfile) running somewhere, e.g.
# http://127.0.0.1:8080. With COMMIT, build-info.json has to name it.
#
# Used by .github/workflows/web-image.yml against a fresh container, and by
# hand against GET.host before DNS is pointed at it (deploy/web/README.md).
# Needs curl and python3.
#
# Two optional settings, for iakauntan.com's failover Worker
# (cloudflare/web-fallback):
#   CHECK_HEADER="x-iakauntan-copy: 1"   sent with every request -- asks
#                                         for the Cloudflare copy
#   EXPECT_SERVED_BY=cloudflare-copy     every response must say it came
#                                         from the copy; =origin, that none
#                                         did. Unset, either is accepted.
# ---------------------------------------------------------------------------
set -uo pipefail

base="${1:?usage: web_image_check.sh BASE_URL [COMMIT]}"
base="${base%/}"
want_commit="${2:-}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
config="$root/deploy/vercel-output-config.json"

failed=0
fail() { echo "FAIL  $*"; failed=1; }
ok() { echo "ok    $*"; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# get PATH -> $work/body, $work/headers (lower-cased names), $status
get() {
  local extra=()
  [ -n "${CHECK_HEADER:-}" ] && extra=(-H "$CHECK_HEADER")
  # --compressed: ask like a browser does. Through a Worker the origin's
  # gzip comes back as it was sent, and only a browser-like client (and
  # Cloudflare's edge) undoes it.
  status="$(curl -sS --compressed --max-time 30 ${extra[@]+"${extra[@]}"} -o "$work/body" -D "$work/raw" -w '%{http_code}' "$base$1" || echo 000)"
  # Split at the FIRST ': ' only: the CSP itself holds `data: blob:`.
  tr -d '\r' < "$work/raw" | sed -n 's/^\([A-Za-z0-9-]*\): \(.*\)$/\1: \2/p' \
    | awk '{ i = index($0, ": "); print tolower(substr($0, 1, i - 1)) substr($0, i) }' > "$work/headers"
}
hdr() { grep -i "^$1: " "$work/headers" | head -1 | sed 's/^[^:]*: //'; }

expect_status() { [ "$status" = "$2" ] && ok "$1 is $2" || fail "$1 is $status, not $2"; }
expect_header() {
  local got; got="$(hdr "$2")"
  [ "$got" = "$3" ] && ok "$1 $2: $3" || fail "$1 $2 is '$got', not '$3'"
}

# The security headers every response carries, from route 0 itself.
security() {
  python3 - "$config" <<'EOF'
import json, sys
h = json.load(open(sys.argv[1]))["routes"][0]["headers"]
for k, v in h.items():
    if k != "Cache-Control":
        print(f"{k}\t{v}")
EOF
}
mapfile -t SECURITY < <(security)
[ "${#SECURITY[@]}" -ge 6 ] || { echo "FAIL  could not read the security headers from $config"; exit 1; }
default_cache="public, max-age=0, must-revalidate"
year="public, max-age=31536000, immutable"

expect_security() {
  local line name value
  for line in "${SECURITY[@]}"; do
    name="${line%%$'\t'*}"
    value="${line#*$'\t'}"
    local got; got="$(hdr "$name")"
    [ "$got" = "$value" ] || fail "$1 $name is '${got:0:80}', not the one in deploy/vercel-output-config.json"
  done
}

expect_served_by() {
  [ -z "${EXPECT_SERVED_BY:-}" ] && return 0
  local got; got="$(hdr x-iakauntan-served-by)"
  if [ "$EXPECT_SERVED_BY" = origin ]; then
    [ -z "$got" ] || fail "$1 came from '$got', not the origin"
  else
    [ "$got" = "$EXPECT_SERVED_BY" ] || fail "$1 came from '${got:-the origin}', not $EXPECT_SERVED_BY"
  fi
}

check() { # PATH STATUS CACHE CONTENT-TYPE-PREFIX
  get "$1"
  expect_status "$1" "$2"
  expect_security "$1"
  expect_served_by "$1"
  [ -n "$3" ] && expect_header "$1" cache-control "$3"
  if [ -n "$4" ]; then
    # Alternatives separated by |, each a prefix.
    local ct want matched=0; ct="$(hdr content-type)"
    IFS='|' read -ra want <<< "$4"
    for w in "${want[@]}"; do case "$ct" in "$w"*) matched=1 ;; esac; done
    [ "$matched" = 1 ] && ok "$1 content-type: $ct" || fail "$1 content-type is '$ct', not $4"
  fi
}

# The build itself.
check /build-info.json 200 "$default_cache" application/json
if [ -n "$want_commit" ]; then
  got="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("commit",""))' "$work/body" 2>/dev/null)"
  [ "$got" = "$want_commit" ] && ok "build-info.json names $want_commit" || fail "build-info.json names '$got', not $want_commit"
fi

# The app: at the root and at any address that is not a file (route 8).
check / 200 "$default_cache" text/html
grep -q "flutter_bootstrap.js" "$work/body" && ok "/ is the app" || fail "/ is not the app's index.html"
check /companies/sinar/invoices 200 "$default_cache" text/html
grep -q "flutter_bootstrap.js" "$work/body" && ok "a deep link is the app" || fail "a deep link is not the app"

# The custom bootstrap, which registers no caching service worker.
# Either JavaScript type: nginx and Vercel say application/javascript,
# Cloudflare's asset store the newer text/javascript (RFC 9239); browsers
# run both under nosniff.
check /flutter_bootstrap.js 200 "$default_cache" "application/javascript|text/javascript"
grep -q "iakauntan:no-service-worker" "$work/body" \
  && ok "the custom bootstrap is served" || fail "flutter_bootstrap.js is Flutter's default"
check /canvaskit/canvaskit.wasm 200 "$default_cache" application/wasm

# Routes 1 and 2: Tesseract.
check /tesseract/tesseract-core-lstm.wasm 200 "$year" application/wasm
check /tesseract/lang/eng.traineddata 200 "$year" ""

# Route 3: pdf.js.
check /pdfjs/pdf.js 200 "$year" "text/javascript; charset=utf-8"

# Routes 4 and 5: the app-link files.
check /.well-known/apple-app-site-association 200 "public, max-age=3600" application/json
check /.well-known/assetlinks.json 200 "public, max-age=3600" application/json

# Route 7: what looks like a file and is not one is a 404, not the app.
check /main.dart.js.missing.js 404 "" ""
check /tesseract/lang/xxx.traineddata 404 "" ""
check /icons/nope.png 404 "" ""

if [ "$failed" -ne 0 ]; then
  echo "web_image_check.sh: $base does not answer like the Vercel deploy"
  exit 1
fi
echo "web_image_check.sh: $base answers like the Vercel deploy"

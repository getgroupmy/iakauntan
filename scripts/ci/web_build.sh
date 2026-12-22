#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Builds the web app the way the "Build and deploy to Vercel" job in
# .github/workflows/ci.yml does, for a host that serves it with nginx
# (deploy/web/Dockerfile, GET.host):
#
#   scripts/ci/web_build.sh OUT_DIR
#
# leaves
#
#   OUT_DIR/site        the files to serve: app/build/web plus build-info.json
#   OUT_DIR/nginx.conf  the server configuration, made by
#                       scripts/ci/nginx_conf.py from
#                       deploy/vercel-output-config.json, so both hosts answer
#                       the same routes with the same headers
#
# Reads the same optional settings as the Vercel build, from the environment:
# SUPABASE_URL, SUPABASE_ANON_KEY, DEMO_MODE and WEB_PUSH_PUBLIC_KEY, each
# compiled into the app only when set (the app has its own defaults for the
# first two, and so does scripts/ci/branding_icon.sh).
#
# build-info.json names the build as the Vercel job's does, and CI's "is the
# domain serving this commit" check reads its `commit`. WEB_BUILD_COMMIT
# overrides the commit, which is otherwise the one checked out; WEB_BUILD_REF
# and WEB_BUILD_RUN name the branch and the build (default: gethost).
#
# Needs flutter, dart, python3, curl and git on the PATH.
# ---------------------------------------------------------------------------
set -euo pipefail

out="${1:?usage: web_build.sh OUT_DIR}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

commit="${WEB_BUILD_COMMIT:-}"
if [ -z "$commit" ]; then
  commit="$(git rev-parse HEAD 2>/dev/null || true)"
fi
# It goes into JSON below.
if ! [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]]; then
  echo "web_build.sh: no commit to name the build by (WEB_BUILD_COMMIT, or a .git to read it from)" >&2
  exit 1
fi
ref="${WEB_BUILD_REF:-gethost}"
run="${WEB_BUILD_RUN:-gethost}"
for v in "$ref" "$run"; do
  if ! [[ "$v" =~ ^[A-Za-z0-9._/-]{1,100}$ ]]; then
    echo "web_build.sh: WEB_BUILD_REF and WEB_BUILD_RUN are letters, digits, '.', '_', '/' or '-'" >&2
    exit 1
  fi
done
echo "Building the web app at $commit"

# The platform's own icon, as on Vercel. It never fails the build: without
# it the shipped icons stay (the script says so).
(cd app && flutter pub get)
scripts/ci/branding_icon.sh

defines=()
[ -n "${SUPABASE_URL:-}" ] && defines+=("--dart-define=SUPABASE_URL=$SUPABASE_URL")
[ -n "${SUPABASE_ANON_KEY:-}" ] && defines+=("--dart-define=SUPABASE_ANON_KEY=$SUPABASE_ANON_KEY")
[ -n "${DEMO_MODE:-}" ] && defines+=("--dart-define=DEMO_MODE=$DEMO_MODE")
if [ -n "${WEB_PUSH_PUBLIC_KEY:-}" ]; then
  defines+=("--dart-define=WEB_PUSH_PUBLIC_KEY=$WEB_PUSH_PUBLIC_KEY")
else
  echo "web_build.sh: WEB_PUSH_PUBLIC_KEY is not set, so web push is off in this build" >&2
fi

(cd app && flutter build web --release --no-web-resources-cdn \
  --pwa-strategy=none ${defines[@]+"${defines[@]}"})

# The same refusal as the Vercel job: Flutter's default bootstrap registers
# a caching service worker, which strands every visitor on an old build.
if ! grep -q "iakauntan:no-service-worker" app/build/web/flutter_bootstrap.js; then
  echo "web_build.sh: the custom web/flutter_bootstrap.js is not in the build" >&2
  exit 1
fi
for f in index.html canvaskit/canvaskit.wasm captcha.html captcha.js \
         .well-known/apple-app-site-association .well-known/assetlinks.json; do
  test -f "app/build/web/$f" || { echo "web_build.sh: app/build/web/$f is missing" >&2; exit 1; }
done

mkdir -p "$out"
rm -rf "$out/site"
cp -r app/build/web "$out/site"
printf '{"commit":"%s","ref":"%s","run":"%s","built_at":"%s"}\n' \
  "$commit" "$ref" "$run" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$out/site/build-info.json"

python3 scripts/ci/nginx_conf.py deploy/vercel-output-config.json "$out/nginx.conf"
echo "Built $out/site and $out/nginx.conf"

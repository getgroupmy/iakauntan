# The web app (iakauntan.com) as an nginx image, built from this repository
# by GET.host (host.getcdn.link) or by hand:
#
#   docker build -f deploy/web/Dockerfile -t iakauntan-web .
#   docker run --rm -p 8080:80 iakauntan-web
#
# The build is scripts/ci/web_build.sh, the same steps as the "Build and
# deploy to Vercel" job in .github/workflows/ci.yml; the nginx configuration
# is generated from deploy/vercel-output-config.json by
# scripts/ci/nginx_conf.py, so both hosts send the same headers. Every
# setting is an optional build argument, as GET.host passes its build
# variables (deploy/web/README.md). Builds on arm64 (the Mac mini) and amd64
# alike.

# Keep in step with flutter-version in .github/workflows/ci.yml.
ARG FLUTTER_VERSION=3.47.4

FROM debian:trixie-slim AS flutter
ARG FLUTTER_VERSION
RUN apt-get update \
 && apt-get install -y --no-install-recommends bash ca-certificates curl git python3 unzip xz-utils \
 && rm -rf /var/lib/apt/lists/*
# Flutter publishes no Linux arm64 archive, so its repository is cloned at
# the release tag.
RUN git clone --depth 1 --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git /opt/flutter \
 && git config --global --add safe.directory '*'
ENV PATH=/opt/flutter/bin:$PATH PUB_CACHE=/opt/pub-cache
RUN flutter config --no-analytics --no-cli-animations \
 && flutter precache --web \
 && flutter --version

FROM flutter AS build
WORKDIR /src
# Dependencies first, so a change to the code alone reuses them.
COPY app/pubspec.yaml app/pubspec.lock app/
COPY app/packages app/packages
RUN cd app && flutter pub get
COPY . .
# Each compiled into the app only when set, as on Vercel.
ARG SUPABASE_URL= SUPABASE_ANON_KEY= DEMO_MODE= WEB_PUSH_PUBLIC_KEY=
# The commit is read from .git, which GET.host's checkout has; these
# override it and name the branch and the build in build-info.json.
ARG WEB_BUILD_COMMIT= WEB_BUILD_REF= WEB_BUILD_RUN=
RUN scripts/ci/web_build.sh /out

FROM nginx:1.30-alpine
COPY --from=build /out/site /usr/share/nginx/html
COPY --from=build /out/nginx.conf /etc/nginx/conf.d/default.conf
EXPOSE 80

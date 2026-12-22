#!/usr/bin/env python3
"""The nginx configuration that serves the web app the way Vercel does.

    python3 scripts/ci/nginx_conf.py deploy/vercel-output-config.json OUT.conf

Made from the same file Vercel reads, so the security headers -- the
Content-Security-Policy above all -- are written down once and both hosts
send the same ones. Used by scripts/ci/web_build.sh when
deploy/web/Dockerfile builds the image GET.host serves.

What the routes DO is written out by hand below. `check_routes` refuses a
config whose routes are not the nine this file was written for, so a route
added to the JSON cannot be silently missing on GET.host:
scripts/ci/nginx_conf_test.py runs it on every push. Header VALUES may
change freely; they are carried across as they are.

The routes, as Vercel runs them:

  0. every response gets the security headers, and
     `Cache-Control: public, max-age=0, must-revalidate` unless a later
     route says otherwise;
  1. /tesseract/*.wasm is application/wasm,
  2. and everything under /tesseract/ is cached for a year;
  3. /pdfjs/*.js is text/javascript, cached for a year;
  4. /.well-known/apple-app-site-association and
  5. /.well-known/assetlinks.json are JSON, cached for an hour;
  6. a file that exists is served;
  7. an address that looks like a file (by its extension) and is not one
     is a 404 -- not the app, which would hand a missing main.dart.js
     back as HTML and fail somewhere far from the cause;
  8. any other address is the app (index.html).

A later route's header replaces an earlier one's of the same name, which is
how /tesseract/ ends up immutable over route 0's revalidation.
"""

from __future__ import annotations

import json
import re
import sys

# The header names route 0 must set. A new one is fine to add to the JSON
# only together with this list, so the check below sees it was thought about.
SECURITY = [
    "Cache-Control",
    "Content-Security-Policy",
    "Strict-Transport-Security",
    "X-Content-Type-Options",
    "X-Frame-Options",
    "Referrer-Policy",
    "Permissions-Policy",
]

WELL_KNOWN = ["apple-app-site-association", "assetlinks.json"]

# What the routes must look like, header values aside.
SHAPES = [
    {"src": "^/(.*)$", "headers": SECURITY, "continue": True},
    {"src": "^/tesseract/.*\\.wasm$", "headers": ["Cache-Control", "Content-Type"], "continue": True},
    {"src": "^/tesseract/.*$", "headers": ["Cache-Control"], "continue": True},
    {"src": "^/pdfjs/.*\\.js$", "headers": ["Cache-Control", "Content-Type"], "continue": True},
    {"src": "^/\\.well-known/apple-app-site-association$", "headers": ["Cache-Control", "Content-Type"], "continue": True},
    {"src": "^/\\.well-known/assetlinks\\.json$", "headers": ["Cache-Control", "Content-Type"], "continue": True},
    {"handle": "filesystem"},
    {"src": None, "status": 404},  # the extension list is read, see missing_extensions
    {"src": "/.*", "dest": "/index.html"},
]


class RouteError(Exception):
    pass


def shape(route: dict) -> dict:
    out = {}
    for key in ("src", "dest", "handle", "status", "continue"):
        if key in route:
            out[key] = route[key]
    if "headers" in route:
        out["headers"] = sorted(route["headers"])
    extra = set(route) - {"src", "dest", "handle", "status", "continue", "headers"}
    if extra:
        out["other"] = sorted(extra)
    return out


def missing_extensions(src: str) -> list[str]:
    """`^/.*\\.(js|mjs|...)$` -> ["js", "mjs", ...]."""
    m = re.fullmatch(r"\^/\.\*\\\.\(([a-z0-9|]+)\)\$", src)
    if not m:
        raise RouteError(f"route 7 ({src}) is not a list of file extensions")
    exts = m.group(1).split("|")
    if not all(re.fullmatch(r"[a-z0-9]+", e) for e in exts):
        raise RouteError(f"route 7 names something that is not an extension: {src}")
    return exts


def check_routes(config: dict) -> None:
    routes = config.get("routes")
    if config.get("version") != 3 or not isinstance(routes, list) or len(routes) != len(SHAPES):
        raise RouteError(
            f"expected {len(SHAPES)} routes of build output API version 3, found "
            f"{len(routes) if isinstance(routes, list) else 'none'} (version {config.get('version')})"
        )
    for i, (route, want) in enumerate(zip(routes, SHAPES)):
        got = shape(route)
        expect = dict(want)
        if i == 7:
            missing_extensions(route.get("src", ""))
            expect["src"] = route.get("src")
        if "headers" in expect:
            expect["headers"] = sorted(expect["headers"])
        if got != expect:
            raise RouteError(
                f"route {i} of deploy/vercel-output-config.json is not the one "
                f"scripts/ci/nginx_conf.py serves:\n  found {got}\n  want  {expect}\n"
                "Change the nginx configuration in scripts/ci/nginx_conf.py to match, "
                "then the shapes it checks."
            )


def header(name: str, value: str) -> str:
    """One add_header line, refusing what nginx would not keep as it is."""
    if not re.fullmatch(r"[A-Za-z0-9-]+", name):
        raise RouteError(f"header name {name!r}")
    if re.search(r'["$\\\r\n{}]', value):
        raise RouteError(f"the {name} header holds a character nginx would not keep as it is: {value}")
    return f'add_header {name} "{value}" always;'


def content_type(value: str) -> str:
    if not re.fullmatch(r"[a-z]+/[a-z0-9.+-]+(; charset=[a-z0-9-]+)?", value):
        raise RouteError(f"content type {value!r}")
    return value


def render(config: dict) -> str:
    check_routes(config)
    r = config["routes"]
    security = {k: v for k, v in r[0]["headers"].items() if k != "Cache-Control"}
    default_cache = r[0]["headers"]["Cache-Control"]

    def headers(cache: str, indent: str = "    ") -> str:
        # nginx drops a level's add_header lines as soon as a location has
        # one of its own, so every location carries the whole set.
        lines = [header(k, v) for k, v in security.items()] + [header("Cache-Control", cache)]
        return "\n".join(indent + line for line in lines)

    def typed(ctype: str, indent: str = "    ") -> str:
        # `types {}` empties the extension table here, so default_type is
        # what every file in the location is sent as.
        return f"{indent}types {{ }}\n{indent}default_type \"{content_type(ctype)}\";\n{indent}charset off;"

    wasm_type = r[1]["headers"]["Content-Type"]
    tesseract_cache = r[2]["headers"]["Cache-Control"]
    # Route 1 continues into route 2, whose Cache-Control replaces route 1's.
    tesseract_wasm_cache = tesseract_cache
    pdfjs_type = r[3]["headers"]["Content-Type"]
    pdfjs_cache = r[3]["headers"]["Cache-Control"]
    extensions = "|".join(missing_extensions(r[7]["src"]))

    well_known = []
    for i, name in enumerate(WELL_KNOWN):
        h = r[4 + i]["headers"]
        well_known.append(f"""  location = /.well-known/{name} {{
{typed(h["Content-Type"])}
{headers(h["Cache-Control"])}
    try_files $uri @missing;
  }}""")
    well_known_block = "\n\n".join(well_known)

    return f"""# Made by scripts/ci/nginx_conf.py from deploy/vercel-output-config.json:
# do not edit; change those instead.

server {{
  listen 80 default_server;
  server_name _;
  root /usr/share/nginx/html;
  server_tokens off;
  absolute_redirect off;
  charset utf-8;
  charset_types text/css text/plain text/xml application/javascript application/json;
  include /etc/nginx/mime.types;
  # Two that nginx's own table lacks (it has wasm).
  types {{
    application/javascript mjs;
    application/manifest+json webmanifest;
  }}
  gzip on;
  gzip_vary on;
  gzip_types application/javascript application/json application/wasm text/css text/plain text/javascript image/svg+xml;

  # Routes 1 and 2: Tesseract, cached for a year, its WASM typed as such.
  location ^~ /tesseract/ {{
{headers(tesseract_cache)}
    location ~ \\.wasm$ {{
{typed(wasm_type, "      ")}
{headers(tesseract_wasm_cache, "      ")}
      try_files $uri @missing;
    }}
    try_files $uri @missing;
  }}

  # Route 3: pdf.js scripts.
  location ^~ /pdfjs/ {{
{headers(default_cache)}
    location ~ \\.js$ {{
{typed(pdfjs_type, "      ")}
{headers(pdfjs_cache, "      ")}
      try_files $uri @missing;
    }}
    try_files $uri @missing;
  }}

  # Routes 4 and 5: the app-link files.
{well_known_block}

  # Route 6, and the app at the root.
  location = / {{
{headers(default_cache)}
    try_files /index.html =404;
  }}
  location / {{
{headers(default_cache)}
    try_files $uri @missing;
  }}

  # Routes 7 and 8: what looks like a file and is not one is a 404; any
  # other address is the app.
  location @missing {{
{headers(default_cache)}
    if ($uri ~* "\\.({extensions})$") {{
      return 404;
    }}
    rewrite ^ /index.html last;
  }}
}}
"""


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: nginx_conf.py deploy/vercel-output-config.json OUT.conf", file=sys.stderr)
        return 2
    with open(argv[1]) as f:
        config = json.load(f)
    try:
        text = render(config)
    except RouteError as e:
        print(f"nginx_conf.py: {e}", file=sys.stderr)
        return 1
    with open(argv[2], "w") as f:
        f.write(text)
    print(f"wrote {argv[2]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

/**
 * iakauntan.com: the app from GET.host, and a copy of it when GET.host
 * cannot answer.
 *
 * Runs on the route `iakauntan.com/*`. Every request goes to the origin
 * first -- the Mac mini, through its tunnel, exactly as without this
 * Worker -- and that answer is passed on untouched whenever the app's own
 * nginx gave it (`failover.js` says how that is told). Otherwise the
 * request is answered from this Worker's static assets: the same Flutter
 * build, made by CI from the same commit, with the same headers and
 * routes.
 *
 * ## The routes are Vercel's, read rather than retyped
 *
 * `deploy/vercel-output-config.json` is what Vercel served by, and what
 * `scripts/ci/nginx_conf.py` turns into the nginx configuration on the
 * Mac. This reads the same file, so the three agree by construction.
 * `compileRoutes` accepts only the shape that file has today -- header
 * routes, then `filesystem`, then the 404 for missing assets, then the
 * fallback to index.html -- and throws on anything else, at module
 * scope, so a routing change it was not written for fails the tests and
 * the deploy instead of quietly serving something different.
 *
 * ## Undoing it
 *
 * Delete the route `iakauntan.com/*` (Workers Routes in the Cloudflare
 * dashboard, zone iakauntan.com). Requests then go straight to the
 * origin again, as before this existed. Nothing else depends on the
 * route; `workspace-proxy` reaches this Worker by service binding.
 */
import config from "../../deploy/vercel-output-config.json" with { type: "json" };
import {
  askOrigin,
  canFallBack,
  COPY_HEADER,
  SERVED_BY_COPY,
  SERVED_BY_HEADER,
} from "./failover.js";

/** The routing file, checked and turned into what `serveCopy` needs. */
export function compileRoutes(cfg) {
  const fail = (why) => {
    throw new Error(`deploy/vercel-output-config.json: ${why}`);
  };
  if (!cfg || cfg.version !== 3) fail("expected version 3");
  const routes = cfg.routes;
  if (!Array.isArray(routes)) fail("expected a routes list");
  const fs = routes.findIndex((r) => r.handle === "filesystem");
  if (fs < 0) fail("no { handle: filesystem } route");

  const anchored = (src) => new RegExp(`^(?:${src})$`);
  const headerRoutes = routes.slice(0, fs).map((r, i) => {
    const keys = Object.keys(r).sort().join(",");
    if (keys !== "continue,headers,src" || r.continue !== true) {
      fail(`route ${i} is not a { src, headers, continue: true } route`);
    }
    return { match: anchored(r.src), headers: r.headers };
  });

  const after = routes.slice(fs + 1);
  if (after.length !== 2) fail(`expected 2 routes after filesystem, found ${after.length}`);
  const [missing, fallback] = after;
  if (Object.keys(missing).sort().join(",") !== "src,status" || missing.status !== 404) {
    fail("the route after filesystem is not { src, status: 404 }");
  }
  if (Object.keys(fallback).sort().join(",") !== "dest,src" || fallback.dest !== "/index.html") {
    fail("the last route is not { src, dest: /index.html }");
  }
  return {
    headerRoutes,
    missing: anchored(missing.src),
    fallback: anchored(fallback.src),
  };
}

export const ROUTES = compileRoutes(config);

/** The headers Vercel would set for a path: every match, later ones winning. */
export function headersFor(pathname, routes = ROUTES) {
  const out = new Headers();
  for (const r of routes.headerRoutes) {
    if (!r.match.test(pathname)) continue;
    for (const [name, value] of Object.entries(r.headers)) out.set(name, value);
  }
  return out;
}

/** The file a path names. `/` is index.html; nothing else is renamed. */
export function assetPath(pathname) {
  return pathname === "/" ? "/index.html" : pathname;
}

/**
 * What to serve for a path, given whether a file by that name exists:
 * `{ asset }` to serve a file, `{ status: 404 }` for a missing asset.
 */
export function resolve(pathname, exists, routes = ROUTES) {
  if (exists) return { asset: assetPath(pathname) };
  if (routes.missing.test(pathname)) return { status: 404 };
  if (routes.fallback.test(pathname)) return { asset: "/index.html" };
  return { status: 404 };
}

/** The conditional headers worth passing to the asset store. */
function conditional(headers) {
  const out = new Headers();
  for (const name of ["if-none-match", "if-modified-since"]) {
    const v = headers.get(name);
    if (v) out.set(name, v);
  }
  return out;
}

/** A request answered from the copy, with Vercel's routes and headers. */
export async function serveCopy(request, env, routes = ROUTES) {
  if (!canFallBack(request.method)) {
    return new Response(null, { status: 405, headers: { allow: "GET, HEAD" } });
  }
  const url = new URL(request.url);
  const method = request.method;
  const ask = (path) =>
    env.ASSETS.fetch(new Request(new URL(path, url), {
      method,
      headers: conditional(request.headers),
    }));

  let found = await ask(assetPath(url.pathname));
  const plan = resolve(url.pathname, found.status !== 404, routes);

  let headers, status, body;
  if (plan.status === 404) {
    headers = new Headers({ "content-type": "text/plain; charset=utf-8" });
    status = 404;
    body = method === "HEAD" ? null : "Not Found";
  } else {
    if (plan.asset !== assetPath(url.pathname)) found = await ask(plan.asset);
    headers = new Headers(found.headers);
    status = found.status;
    body = found.body;
  }
  for (const [name, value] of headersFor(url.pathname, routes)) headers.set(name, value);
  headers.set(SERVED_BY_HEADER, SERVED_BY_COPY);
  return new Response(body, { status, headers });
}

/**
 * The request to send to the origin. In production that is the request
 * itself: on a route, `fetch(request)` goes to the origin behind it.
 * `ORIGIN` exists only for running this locally (`wrangler dev`), where
 * there is no origin behind the route to go to.
 */
export function originRequest(request, env) {
  if (!env?.ORIGIN) return request;
  const url = new URL(request.url);
  return new Request(`${env.ORIGIN}${url.pathname}${url.search}`, request);
}

export default {
  async fetch(request, env) {
    if (request.headers.get(COPY_HEADER) !== "1") {
      // Nothing to fall back to for a request with a body; the app sends
      // none to this host, so this is a passthrough for completeness.
      if (!canFallBack(request.method)) return fetch(request);
      const origin = await askOrigin(originRequest(request, env), {
        init: { redirect: "manual" },
      });
      if (origin) return origin;
    }
    return serveCopy(request, env);
  },
};

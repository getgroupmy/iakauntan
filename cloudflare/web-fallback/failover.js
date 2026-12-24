/**
 * When to stop waiting for the Mac -- shared by the two Workers that
 * stand in front of it: `web-fallback` on iakauntan.com and
 * `workspace-proxy` on every company's subdomain.
 *
 * ## Why this exists
 *
 * The web app is served by GET.host on the office Mac mini, through a
 * Cloudflare tunnel (`deploy/web/README.md`). On 22 December that Mac
 * went down nine times between 18:20 and 23:50 UTC, for one to sixteen
 * minutes at a time: first `502` from its proxy, then `530` from
 * Cloudflare once the tunnel itself dropped. Between outages it was
 * sometimes slow enough -- five to nineteen seconds -- to be an outage
 * in all but name.
 *
 * So both Workers ask the Mac first, and fall back to a copy of the same
 * build stored on Cloudflare (`web-fallback`'s static assets) whenever
 * the Mac's answer is not one our own server gave.
 *
 * ## How "our own server" is recognised
 *
 * Every response the app's nginx sends -- 200, 304, and the 404 it gives
 * for a missing asset -- carries the Content-Security-Policy that
 * `scripts/ci/nginx_conf.py` puts on every location, `always`. Nothing
 * else on the way does: not Traefik's `502` or its plain-text
 * `404 page not found` (what GET.host answers when the container is
 * gone but the proxy is up), not Cloudflare's `530`. So the header is
 * the test, and no list of failure codes is needed -- a list would miss
 * the first status nobody thought of.
 */

/** A request carrying this, set to "1", is answered from the copy. */
export const COPY_HEADER = "x-iakauntan-copy";

/** Set on every response the copy gives, to tell the two apart. */
export const SERVED_BY_HEADER = "x-iakauntan-served-by";
export const SERVED_BY_COPY = "cloudflare-copy";

/**
 * How long to wait for the Mac to START answering. Its own nginx sends
 * headers in well under a second; through the tunnel about one. Six is
 * room for a slow moment without making a visitor wait out a dead one.
 * Only the headers are timed: once they arrive the body streams for as
 * long as it takes, so a 7 MB wasm on a slow line is not cut off.
 */
export const ORIGIN_TIMEOUT_MS = 6000;

/** True when a response came from the app's own nginx. */
export function fromOurServer(response) {
  return response.headers.has("content-security-policy");
}

/** Only these can be answered again from a copy: they carry no body. */
export function canFallBack(method) {
  return method === "GET" || method === "HEAD";
}

/**
 * The origin's answer, or `null` when it gave none worth passing on --
 * not ours, an error, or nothing within `timeoutMs`.
 *
 * `fetchImpl` is injectable for the tests; in a Worker it is the global
 * `fetch`, called through an arrow so it is never invoked as a method of
 * something else (workerd refuses that as an illegal invocation).
 */
export async function askOrigin(request, {
  timeoutMs = ORIGIN_TIMEOUT_MS,
  fetchImpl = (r, i) => fetch(r, i),
  init = {},
} = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  let response;
  try {
    response = await fetchImpl(request, { ...init, signal: controller.signal });
  } catch {
    return null;
  } finally {
    // Cleared the moment the headers are in, so the abort can never fire
    // on a body that is still streaming.
    clearTimeout(timer);
  }
  if (fromOurServer(response)) return response;
  try {
    await response.body?.cancel();
  } catch {
    // Nothing to free.
  }
  return null;
}

/**
 * What iakauntan.com's Worker serves, and when it stops waiting for the
 * Mac.
 *
 * Run with no permission flags: `worker.js` reads the routing file as a
 * JSON module, not from disk, and opens no socket at module scope.
 *
 * The failures worth catching are the quiet ones. A copy that answers
 * when the Mac is fine serves stale builds with nobody noticing; a copy
 * that never answers is a fallback that does nothing on the day it is
 * needed; a copy with different headers -- a missing CSP, a missing
 * `immutable`, index.html served for a missing `.js` -- is a second site
 * that behaves differently from the first.
 */
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1.0.19";
import config from "../../deploy/vercel-output-config.json" with { type: "json" };
import {
  askOrigin,
  canFallBack,
  COPY_HEADER,
  fromOurServer,
  SERVED_BY_COPY,
  SERVED_BY_HEADER,
} from "./failover.js";
import worker, {
  assetPath,
  compileRoutes,
  headersFor,
  originRequest,
  resolve,
  ROUTES,
  serveCopy,
} from "./worker.js";

const CSP = (config.routes[0] as unknown as { headers: Record<string, string> })
  .headers["Content-Security-Policy"];

// ---------------------------------------------------------------- routes

Deno.test("the routing file compiles as it is today", () => {
  assertEquals(ROUTES.headerRoutes.length, 6);
});

Deno.test("a routing file of another shape is refused, not guessed at", () => {
  const clone = () => JSON.parse(JSON.stringify(config));
  const cases: Array<[string, (c: any) => void]> = [
    ["version", (c) => (c.version = 2)],
    ["no filesystem", (c) => (c.routes = c.routes.filter((r: any) => !r.handle))],
    ["a header route without continue", (c) => delete c.routes[1].continue],
    ["a header route with a dest", (c) => (c.routes[2].dest = "/x")],
    ["a route added after filesystem", (c) => c.routes.push({ src: "/x", dest: "/y" })],
    ["the 404 turned into a 410", (c) => (c.routes[7].status = 410)],
    ["the fallback sent elsewhere", (c) => (c.routes[8].dest = "/app.html")],
  ];
  for (const [name, change] of cases) {
    const c = clone();
    change(c);
    assertThrows(() => compileRoutes(c), Error, "vercel-output-config", name);
  }
});

Deno.test("every path gets the security headers, with Vercel's values", () => {
  for (const path of ["/", "/main.dart.js", "/companies/sinar", "/tesseract/x.wasm"]) {
    const h = headersFor(path);
    assertEquals(h.get("content-security-policy"), CSP, path);
    assert(h.get("strict-transport-security"), path);
    assertEquals(h.get("x-content-type-options"), "nosniff", path);
  }
});

Deno.test("the app itself revalidates; tesseract and pdfjs are kept a year", () => {
  assertEquals(headersFor("/main.dart.js").get("cache-control"), "public, max-age=0, must-revalidate");
  assertEquals(headersFor("/index.html").get("cache-control"), "public, max-age=0, must-revalidate");
  assertEquals(headersFor("/tesseract/lang/eng.traineddata").get("cache-control"), "public, max-age=31536000, immutable");
  assertEquals(headersFor("/pdfjs/pdf.js").get("cache-control"), "public, max-age=31536000, immutable");
});

Deno.test("later routes win: the tesseract wasm is typed, the pdfjs script too", () => {
  assertEquals(headersFor("/tesseract/tesseract-core-lstm.wasm").get("content-type"), "application/wasm");
  assertEquals(headersFor("/pdfjs/pdf.worker.js").get("content-type"), "text/javascript; charset=utf-8");
  // ...and only where their routes say
  assertEquals(headersFor("/canvaskit/canvaskit.wasm").get("content-type"), null);
});

Deno.test("the app-links are JSON for an hour", () => {
  for (const p of ["/.well-known/apple-app-site-association", "/.well-known/assetlinks.json"]) {
    assertEquals(headersFor(p).get("content-type"), "application/json", p);
    assertEquals(headersFor(p).get("cache-control"), "public, max-age=3600", p);
  }
});

Deno.test("a file that exists is served as itself; / is index.html", () => {
  assertEquals(resolve("/main.dart.js", true), { asset: "/main.dart.js" });
  assertEquals(resolve("/", true), { asset: "/index.html" });
  assertEquals(assetPath("/"), "/index.html");
  assertEquals(assetPath("/a/"), "/a/");
});

Deno.test("a missing asset is a 404, never the app", () => {
  for (const p of ["/main.dart.js.missing.js", "/icons/nope.png", "/tesseract/lang/xxx.traineddata", "/x.wasm"]) {
    assertEquals(resolve(p, false), { status: 404 }, p);
  }
});

Deno.test("any other missing path is the app, for its own router", () => {
  for (const p of ["/companies/sinar/invoices", "/sign-in", "/a/b/c", "/report.pdf"]) {
    assertEquals(resolve(p, false), { asset: "/index.html" }, p);
  }
});

// -------------------------------------------------------------- failover

const ours = (status = 200, body: string | null = "ours") =>
  new Response(body, { status, headers: { "content-security-policy": CSP } });
const theirs = (status: number, body = "not ours") =>
  new Response(body, { status, headers: { "content-type": "text/plain" } });

Deno.test("our nginx is told apart by its CSP, whatever the status", () => {
  assert(fromOurServer(ours(200)));
  assert(fromOurServer(ours(404)));
  assert(fromOurServer(ours(304, null)));
  assert(!fromOurServer(theirs(502)));
  assert(!fromOurServer(theirs(530)));
  // GET.host's proxy with the container gone: a 404 that is not ours
  assert(!fromOurServer(theirs(404, "404 page not found")));
  assert(!fromOurServer(theirs(200)));
});

Deno.test("only bodiless requests can be answered again from the copy", () => {
  assert(canFallBack("GET"));
  assert(canFallBack("HEAD"));
  assert(!canFallBack("POST"));
  assert(!canFallBack("PUT"));
});

Deno.test("the origin's own answer is passed on, a 404 of its own included", async () => {
  const r = await askOrigin(new Request("https://iakauntan.com/x"), { fetchImpl: () => Promise.resolve(ours(404)) });
  assertEquals(r?.status, 404);
});

Deno.test("an answer that is not ours, an error and a silence all mean 'use the copy'", async () => {
  const req = () => new Request("https://iakauntan.com/");
  assertEquals(await askOrigin(req(), { fetchImpl: () => Promise.resolve(theirs(530)) }), null);
  assertEquals(await askOrigin(req(), { fetchImpl: () => Promise.reject(new Error("refused")) }), null);
  const hang = (_r: Request, init?: RequestInit) =>
    new Promise<Response>((_, reject) => init?.signal?.addEventListener("abort", () => reject(new Error("aborted"))));
  const t0 = Date.now();
  assertEquals(await askOrigin(req(), { fetchImpl: hang, timeoutMs: 50 }), null);
  assert(Date.now() - t0 < 2000, "the timeout did not cut the wait");
});

Deno.test("the timeout is on the headers only: a slow body is not cut off", async () => {
  let enqueue: (c: Uint8Array) => void = () => {};
  let close = () => {};
  let abortBody: (e: Error) => void = () => {};
  const body = new ReadableStream<Uint8Array>({
    start(c) { enqueue = (x) => c.enqueue(x); close = () => c.close(); abortBody = (e) => c.error(e); },
  });
  // As a real fetch does: aborting the signal after the headers kills the body.
  const fetchImpl = (_r: Request, init?: RequestInit) => {
    init?.signal?.addEventListener("abort", () => abortBody(new Error("aborted mid-body")));
    return Promise.resolve(new Response(body, { headers: { "content-security-policy": CSP } }));
  };
  const res = await askOrigin(new Request("https://iakauntan.com/big.wasm"), { timeoutMs: 30, fetchImpl });
  assert(res, "headers arrived in time, so the origin's answer stands");
  setTimeout(() => { enqueue(new Uint8Array([1, 2, 3])); close(); }, 120);
  assertEquals(new Uint8Array(await res.arrayBuffer()), new Uint8Array([1, 2, 3]));
});

Deno.test("ORIGIN redirects the origin request only when set (local runs)", () => {
  const req = new Request("https://iakauntan.com/a?b=1");
  assertEquals(originRequest(req, {}), req);
  assertEquals(originRequest(req, { ORIGIN: "http://127.0.0.1:8099" }).url, "http://127.0.0.1:8099/a?b=1");
});

// ------------------------------------------------------------- the copy

/** A stand-in for the ASSETS binding: a file map, 404 for the rest. */
function assets(files: Record<string, string>) {
  const seen: string[] = [];
  return {
    seen,
    ASSETS: {
      fetch(req: Request) {
        const p = new URL(req.url).pathname;
        seen.push(p);
        if (!(p in files)) return Promise.resolve(new Response("nope", { status: 404 }));
        if (req.headers.get("if-none-match") === `"${p}"`) {
          return Promise.resolve(new Response(null, { status: 304, headers: { etag: `"${p}"` } }));
        }
        return Promise.resolve(new Response(req.method === "HEAD" ? null : files[p], {
          headers: { "content-type": "application/octet-stream", etag: `"${p}"`, "cache-control": "max-age=999" },
        }));
      },
    },
  };
}

const FILES = {
  "/index.html": "<html>app</html>",
  "/main.dart.js": "main()",
  "/tesseract/tesseract-core-lstm.wasm": "wasm",
};

Deno.test("the copy serves a file with Vercel's headers over the store's", async () => {
  const env = assets(FILES);
  const r = await serveCopy(new Request("https://iakauntan.com/tesseract/tesseract-core-lstm.wasm"), env);
  assertEquals(r.status, 200);
  assertEquals(await r.text(), "wasm");
  assertEquals(r.headers.get("content-type"), "application/wasm");
  assertEquals(r.headers.get("cache-control"), "public, max-age=31536000, immutable");
  assertEquals(r.headers.get("content-security-policy"), CSP);
  assertEquals(r.headers.get(SERVED_BY_HEADER), SERVED_BY_COPY);
});

Deno.test("the copy answers a deep link with the app, and / with index.html", async () => {
  const env = assets(FILES);
  const deep = await serveCopy(new Request("https://iakauntan.com/companies/sinar/invoices"), env);
  assertEquals([deep.status, await deep.text()], [200, "<html>app</html>"]);
  assertEquals(deep.headers.get("cache-control"), "public, max-age=0, must-revalidate");
  const root = await serveCopy(new Request("https://iakauntan.com/"), env);
  assertEquals([root.status, await root.text()], [200, "<html>app</html>"]);
  assertEquals(env.seen, ["/companies/sinar/invoices", "/index.html", "/index.html"]);
});

Deno.test("the copy answers a missing asset with a 404 that still carries the CSP", async () => {
  const env = assets(FILES);
  const r = await serveCopy(new Request("https://iakauntan.com/main.dart.js.missing.js"), env);
  assertEquals(r.status, 404);
  assertEquals(r.headers.get("content-security-policy"), CSP);
  assertEquals(env.seen, ["/main.dart.js.missing.js"], "and it does not fetch index.html for it");
});

Deno.test("the copy passes revalidation through: 304 with no body", async () => {
  const env = assets(FILES);
  const r = await serveCopy(new Request("https://iakauntan.com/main.dart.js", { headers: { "if-none-match": '"/main.dart.js"' } }), env);
  assertEquals(r.status, 304);
  assertEquals(r.body, null);
  assertEquals(r.headers.get("cache-control"), "public, max-age=0, must-revalidate");
});

Deno.test("the copy refuses a request with a body rather than pretend", async () => {
  const r = await serveCopy(new Request("https://iakauntan.com/", { method: "POST", body: "x" }), assets(FILES));
  assertEquals(r.status, 405);
});

// --------------------------------------------------- the Worker as a whole

/** Replaces the global fetch for one test, recording what it was asked. */
async function withFetch(stub: (r: Request) => Promise<Response>, body: (asked: string[]) => Promise<void>) {
  const real = globalThis.fetch;
  const asked: string[] = [];
  globalThis.fetch = ((r: Request) => { asked.push(new Request(r).url); return stub(new Request(r)); }) as typeof fetch;
  try { await body(asked); } finally { globalThis.fetch = real; }
}

Deno.test("the Worker serves the copy at once when asked to, without asking the origin", async () => {
  await withFetch(() => Promise.reject(new Error("the origin must not be asked")), async (asked) => {
    const r = await worker.fetch(new Request("https://iakauntan.com/main.dart.js", { headers: { [COPY_HEADER]: "1" } }), assets(FILES));
    assertEquals(await r.text(), "main()");
    assertEquals(r.headers.get(SERVED_BY_HEADER), SERVED_BY_COPY);
    assertEquals(asked, []);
  });
});

Deno.test("without the header the origin is asked first, and its own answer stands", async () => {
  await withFetch(() => Promise.resolve(ours(200, "from the Mac")), async (asked) => {
    const env = assets(FILES);
    const r = await worker.fetch(new Request("https://iakauntan.com/main.dart.js"), env);
    assertEquals(await r.text(), "from the Mac");
    assertEquals(r.headers.get(SERVED_BY_HEADER), null);
    assertEquals(asked, ["https://iakauntan.com/main.dart.js"]);
    assertEquals(env.seen, [], "and the copy is not touched");
  });
});

Deno.test("without the header, an origin that is not ours gets the copy", async () => {
  await withFetch(() => Promise.resolve(theirs(530)), async (asked) => {
    const r = await worker.fetch(new Request("https://iakauntan.com/main.dart.js"), assets(FILES));
    assertEquals(await r.text(), "main()");
    assertEquals(r.headers.get(SERVED_BY_HEADER), SERVED_BY_COPY);
    assertEquals(asked.length, 1);
  });
});

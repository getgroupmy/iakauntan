/**
 * What a company's subdomain does when the apex's origin cannot answer.
 *
 * `route_test.ts` covers where a request goes; this covers what happens
 * when it gets there and the Mac is down. The request from here to the
 * apex goes straight to the origin -- a route cannot be the target of a
 * same-zone fetch -- so the fallback to the Cloudflare copy has to be
 * made here, over the service binding, or sinar.iakauntan.com stays down
 * while iakauntan.com itself is fine.
 *
 * No permission flags: the global fetch is replaced for each test.
 */
import { assertEquals } from "jsr:@std/assert@1.0.19";
import { COPY_HEADER } from "../web-fallback/failover.js";
import worker from "./worker.js";

const OURS = { "content-security-policy": "default-src 'self'" };

async function withFetch(
  stub: (r: Request) => Promise<Response>,
  body: (asked: string[]) => Promise<void>,
) {
  const real = globalThis.fetch;
  const asked: string[] = [];
  globalThis.fetch = ((r: Request) => {
    const req = new Request(r);
    asked.push(req.url);
    return stub(req);
  }) as typeof fetch;
  try {
    await body(asked);
  } finally {
    globalThis.fetch = real;
  }
}

/** A stand-in for the WEB binding that records what it was asked. */
function web() {
  const asked: Array<{ url: string; copy: string | null; method: string }> = [];
  return {
    asked,
    WEB: {
      fetch(r: Request) {
        asked.push({ url: r.url, copy: r.headers.get(COPY_HEADER), method: r.method });
        return Promise.resolve(new Response("the copy", { headers: { "x-iakauntan-served-by": "cloudflare-copy" } }));
      },
    },
  };
}

Deno.test("the origin's own answer stands, and the copy is not asked", async () => {
  await withFetch(() => Promise.resolve(new Response("from the Mac", { headers: OURS })), async (asked) => {
    const env = web();
    const r = await worker.fetch(new Request("https://sinar.iakauntan.com/main.dart.js"), env);
    assertEquals(await r.text(), "from the Mac");
    assertEquals(asked, ["https://iakauntan.com/main.dart.js"]);
    assertEquals(env.asked, []);
  });
});

Deno.test("an origin that is not ours sends the subdomain to the copy, for the same path", async () => {
  for (const failure of [530, 502, 404]) {
    await withFetch(() => Promise.resolve(new Response("not ours", { status: failure })), async () => {
      const env = web();
      const r = await worker.fetch(new Request("https://sinar.iakauntan.com/companies/sinar?x=1"), env);
      assertEquals(await r.text(), "the copy", String(failure));
      assertEquals(env.asked, [{ url: "https://iakauntan.com/companies/sinar?x=1", copy: "1", method: "GET" }]);
    });
  }
});

Deno.test("an origin that cannot be reached at all sends it to the copy too", async () => {
  await withFetch(() => Promise.reject(new Error("530: the tunnel is down")), async () => {
    const env = web();
    const r = await worker.fetch(new Request("https://sinar.iakauntan.com/"), env);
    assertEquals(await r.text(), "the copy");
    assertEquals(env.asked.length, 1);
  });
});

Deno.test("an absolute redirect from the origin still lands on the company's host", async () => {
  await withFetch(
    () => Promise.resolve(new Response(null, { status: 302, headers: { ...OURS, location: "https://iakauntan.com/sign-in" } })),
    async () => {
      const r = await worker.fetch(new Request("https://sinar.iakauntan.com/x"), web());
      assertEquals(r.status, 302);
      assertEquals(r.headers.get("location"), "https://sinar.iakauntan.com/sign-in");
    },
  );
});

Deno.test("a request with a body is passed through and never answered by the copy", async () => {
  await withFetch(() => Promise.resolve(new Response("gone", { status: 502 })), async (asked) => {
    const env = web();
    const r = await worker.fetch(new Request("https://sinar.iakauntan.com/x", { method: "POST", body: "a" }), env);
    assertEquals(r.status, 502);
    assertEquals(asked.length, 1);
    assertEquals(env.asked, []);
  });
});

Deno.test("without the binding it behaves as before: the origin's answer, whatever it is", async () => {
  await withFetch(() => Promise.resolve(new Response("gone", { status: 502 })), async () => {
    const r = await worker.fetch(new Request("https://sinar.iakauntan.com/"), {});
    assertEquals(r.status, 502);
  });
});

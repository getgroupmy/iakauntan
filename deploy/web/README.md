# The web app on GET.host

`deploy/web/Dockerfile` builds the web app (iakauntan.com) into an nginx
image, served by [GET.host](https://github.com/getgroupmy/get.host) on the
office Mac mini (the dashboard is <https://host.getcdn.link>), the way
getride.my moved there on 16 December 2026.

**Why now.** From December 2026 Vercel answers every request to
iakauntan.com -- and so every company subdomain, which the workspace proxy
fetches from it -- with `402 Payment required`, `x-vercel-error:
DEPLOYMENT_DISABLED`. Measured on 22 December: `/`, `/build-info.json`,
`https://sinar.iakauntan.com/`, all 402. Vercel's own commit status on the
first commit pushed after that (cd2de0b) says why: *Account is blocked.*
The last deploy that worked was run 49337917012, 14 December.

- The build is `scripts/ci/web_build.sh`: the same steps, flags and settings
  as the Vercel job in `.github/workflows/ci.yml` -- the platform icon
  (`scripts/ci/branding_icon.sh`), `flutter build web --release
  --no-web-resources-cdn --pwa-strategy=none`, the refusal of Flutter's
  caching service worker, and `build-info.json` naming the commit.
- nginx answers like Vercel did. Its configuration is generated from
  `deploy/vercel-output-config.json` by `scripts/ci/nginx_conf.py`, so both
  hosts send the same Content-Security-Policy and the rest. A routing change
  to that file fails `scripts/ci/nginx_conf_test.py` until the generator
  learns it.
- `.github/workflows/web-image.yml` builds the image on arm64, like the Mac
  mini, and checks every route and header against a running container
  (`scripts/ci/web_image_check.sh`). The same check runs against any URL,
  production included.

## The GET.host application

In GET.host, **Projects → New project → + New resource → Application from
Git**:

| Setting | Value |
| --- | --- |
| Repository URL | `https://github.com/getgroupmy/iakauntan` (public: no key) |
| Branch or tag | `claude/iakauntan-accounting-crm-8snun0` (the default branch) |
| Build pack | Dockerfile |
| Dockerfile path | `deploy/web/Dockerfile` |
| Port | `80` |
| Health check path | `/build-info.json` |
| Domains | `http://iakauntan.com` and the test address `http://iakauntan.getcdn.link` |
| Deploy automatically on push | off: CI deploys once the tests pass and the migrations are applied (below) |
| Preview deployments for pull requests | off: this repository works on its default branch |

The domains are `http://` because Cloudflare serves HTTPS and the tunnel
brings requests to GET.host's proxy in plain HTTP. `iakauntan.getcdn.link`
needs no DNS: `*.getcdn.link` already points at the GET.host tunnel.

**A changed domain list takes effect at the next deploy** (GET.host routes by
labels on the running container): click **Deploy** after saving, then check
on the Mac that the proxy routes the name:

```bash
curl -s -H 'Host: iakauntan.com' http://localhost/build-info.json
```

It should print the build, not `404 page not found`.

**Build variables** (Environment tab; tick *Build* on each). Production
needs exactly one:

- `DEMO_MODE` = `true` -- what the last Vercel build (14 December, run
  49337917012) was built with, read from that job's log.

The rest are optional, and the same log says what they were:

- `SUPABASE_URL` was empty there, so the app's own default (production)
  was compiled in. Leave it unset.
- `SUPABASE_ANON_KEY` was set, but the log masks it. Unset, the app
  compiles in its own default, `app/lib/src/core/env.dart`, which is the
  project's publishable key and was enabled on 22 December. Set it only
  to rotate that key without a commit.
- `WEB_PUSH_PUBLIC_KEY` was empty there, so web push was already off.
  Set it to the VAPID public key to turn it on.

**Deploys to production.** On the Webhooks tab, copy the URL under *Any CI
job*. Save it in this repository as the Actions secret `GETHOST_DEPLOY_URL`.
After the tests pass and the migrations are applied, the `gethost` job in
`ci.yml` posts the commit to it, and GET.host builds and switches over once
the new container answers `/build-info.json`. It skips when the branch has
already moved on, so an older commit is never put back. Without the secret
it skips with a notice.

**The job waits for GET.host's answer.** GET.host is connected to GitHub
(*Settings -> GitHub*, as getgroupmy), so each deployment puts a commit
status on the commit it built: `GET.host: <application name>`, pending
while it builds, then a tick ("Live at ...") or a cross linking to the
deployment's log. `scripts/ci/gethost_status.py` reads it, and the job is
red if the build failed, or was cancelled while the commit was still the
newest -- before the domain points at GET.host, this is the only place a
broken build on the Mac shows in CI. If no status comes within 20 minutes
the job warns and passes: that means GET.host's GitHub token does not
cover this repository (it needs *Commit statuses: Read and write* on
`getgroupmy/iakauntan`), not that the build broke. Preview deployments are
ignored; set the step's `GETHOST_STATUS_CONTEXT` to the exact context if
this repository ever feeds a second application.

Check the first deploy at the test address before touching DNS:

```bash
scripts/ci/web_image_check.sh https://iakauntan.getcdn.link
```

## How iakauntan.com reaches GET.host

In Cloudflare, zone `iakauntan.com` (the same account as `getcdn.link`, whose
tunnel this uses). **Switched on 22 December 2026 at 11:53 UTC**, once the
application at `https://iakauntan.getcdn.link` passed every check of
`web_image_check.sh` on 56d2abd:

| Name | Was | Is |
| --- | --- | --- |
| `iakauntan.com` | CNAME `e3fc46b4ef678505.vercel-dns-017.com`, DNS only | CNAME `794f4533-25b1-49ef-9ea0-4e8aaa214dd5.cfargotunnel.com`, **proxied** |
| `*.iakauntan.com` | CNAME `cname.vercel-dns.com`, proxied | unchanged: the `workspace-proxy` worker answers every subdomain by fetching the apex, which is now GET.host |
| `call.iakauntan.com` | A, DNS only (the call server) | unchanged |
| mail records | MX, SPF, DKIM, DMARC | unchanged |

And two zone settings, changed just before the record, because Vercel used
to do both and a proxied apex hands them to Cloudflare:

- **SSL/TLS → Edge Certificates → Always Use HTTPS: on** (was off). Vercel
  redirected `http://` itself; Cloudflare would otherwise serve the app over
  plain HTTP.
- **Caching → Configuration → Browser Cache TTL: Respect Existing Headers**
  (was 4 hours). Otherwise Cloudflare rewrites the app's `max-age=0,
  must-revalidate` to four hours, and every visitor keeps the old
  `index.html` for up to four hours after a deploy.

Then set the repository variable **`WEB_HOST` = `gethost`**. That turns the
Vercel job off and turns on the `gethost` job's check that iakauntan.com
serves each new commit.

To check after the switch (what it found on 22 December, a minute after):

- `scripts/ci/web_image_check.sh https://iakauntan.com` passes -- 36 of 36,
  naming 56d2abd;
- `https://sinar.iakauntan.com/` answers 200 with the app (the worker), deep
  links too, and its `build-info.json` names the same commit;
- `http://iakauntan.com/...` and `http://sinar.iakauntan.com/` redirect to
  `https://` with 301, path and query kept (Vercel used 308);
- `cache-control: public, max-age=0, must-revalidate`, the CSP and HSTS reach
  the browser unchanged, `cf-cache-status: DYNAMIC`;
- signing in works, and so does a passkey -- for a person to try; not checked
  from here.

**Going back to Vercel**, once its account is enabled again: point
`iakauntan.com` at `e3fc46b4ef678505.vercel-dns-017.com` again, **DNS only**,
and delete the `WEB_HOST` variable (the Vercel job runs again on the next
push). The two zone settings can stay as they are.

## When the Mac cannot answer: the Cloudflare copy

On 22 December the Mac went down nine times between 18:20 and 23:50 UTC,
for one to sixteen minutes each (`502` from its proxy, then `530` once the
tunnel dropped), and was sometimes five to nineteen seconds slow between.
So iakauntan.com now has a copy of the app on Cloudflare, served only when
the Mac fails:

- **`cloudflare/web-fallback`** is a Worker on the route `iakauntan.com/*`
  with the built app as its static assets. Every request goes to the Mac
  first, as before; the Mac's answer is passed on untouched whenever the
  app's own nginx gave it -- recognised by the Content-Security-Policy it
  puts on everything, 404s included. A `502`, a `530`, GET.host's bare
  `404 page not found` (proxy up, container gone), an error, or no headers
  within six seconds: the copy answers instead, with the same routes and
  headers, read from the same `deploy/vercel-output-config.json`. A copy
  response carries `x-iakauntan-served-by: cloudflare-copy`.
- **Company subdomains** go through `cloudflare/workspace-proxy`, whose
  fetch of the apex goes straight to the Mac (a route cannot be the
  target of a same-zone fetch). It makes the same test and asks the copy
  itself, over the service binding `WEB`.
- **CI keeps the copy current**: the `webcopy` job builds every pushed
  commit with the Vercel job's settings, deploys it, and then checks
  production twice with `web_image_check.sh` -- the copy itself, asked
  for with `x-iakauntan-copy: 1`, and iakauntan.com as visitors get it.
  The `worker` job waits for it.

To look at the copy by hand while the Mac is up:

```bash
CHECK_HEADER="x-iakauntan-copy: 1" EXPECT_SERVED_BY=cloudflare-copy \
  scripts/ci/web_image_check.sh https://iakauntan.com
```

**Taking it out of the way**: delete the route `iakauntan.com/*`
(Cloudflare -> iakauntan.com -> Workers Routes). Requests then go straight
to the Mac, exactly as before. Subdomains keep falling back until the
`WEB` binding is removed from `cloudflare/workspace-proxy/wrangler.toml`.

**Mixed versions.** While the Mac lags behind the branch, a page loaded
from the Mac can fetch a later file from the copy if the Mac fails in the
middle. Both are the same Flutter version, and the app has no service
worker to pin a stale set, but deploys that change the app should still
reach the Mac promptly -- which is what `GETHOST_DEPLOY_URL` is for.

## Building by hand

```bash
docker build -f deploy/web/Dockerfile -t iakauntan-web .
docker run --rm -d --name iakauntan-web -p 8080:80 iakauntan-web
scripts/ci/web_image_check.sh http://127.0.0.1:8080
```

Any setting above can be passed as `--build-arg NAME=value`.

# Deployment lessons learned

What practice on the Fold taught us while putting a real app live — SPA + API
Node + Postgres + SSE + AI agent + Android app (Capacitor) — and that applies to
any next project on this kit.

Format of each item: **what shows up → why → what to do**. At the end there is
a checklist to copy and a symptom → cause table.

> The cases mentioned (a finance app, `app.example.com`,
> `auth.example.com`) are just concrete examples; the principles belong to the kit,
> not to the app.

---

## 1. Edge and tunnel

### 1.1 Streaming (SSE) goes through the tunnel — if you don't get in the way

Measured on a real app: along the path browser → Cloudflare → tunnel → Caddy → app, the
chunks of an SSE stream arrived every ~20 ms (the first token took ~5 s
because of the model's reasoning, not the network). In other words: **you don't need
WebSocket or any hack** for streaming behind the tunnel.

What makes it work:

- The kit's Caddy already uses `flush_interval -1` and 20 min timeouts in
  `reverse_proxy`. Without `flush_interval -1`, Caddy holds the body until the end.
- In the app response, avoid any layer that batches chunks:

```http
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache, no-transform
Connection: keep-alive
X-Accel-Buffering: no
```

- Each event is `event: <name>` + `data: {json}` separated by a blank line:

```
event: delta
data: {"text":"Hello"}

event: done
data: {"content":[...],"stop_reason":"end_turn"}
```

- In Hono (or `node:http`), return the `ReadableStream` straight in the body with
  status 200; don't `await` completion before responding.
- **An error after the header has been sent** can't become an HTTP status. The status is already
  200; send an `error` event with the real status in the payload and let the client
  decide (`401`/`429` give up, `5xx` can be retried).

```json
event: error
data: {"status":502,"body":{"error":"ia"}}
```

- A long idle connection around ~100 s may be cut by Cloudflare:
  send a `: ping` comment every 25 s on idle streams.

### 1.2 A second name for the same app (`EXTRA_HOSTS`)

The case that asked for this: Google login in the Android app needs to open an
**origin different** from the app's (the WebView only hands URLs from another host to the
system browser). The kit solves it with `EXTRA_HOSTS` in `global.env`:

```bash
# ~/vps/etc/global.env
EXTRA_HOSTS="auth.example.com=9004"
```

```bash
vpsctl edge restart       # regenerates cloudflared.yml and restarts the tunnel
# DNS: create the CNAME auth → <uuid>.<tunnel>.cfargotunnel.com once
# (cloudflared tunnel route dns <tunnel> auth.example.com)
```

- The extra host points **straight to the app port**, without going through Caddy or
  the `remote_ip` guard. The app sees the same cookie and the same session (same
  port, same database).
- Remember to restart the tunnel: `global.env` is only read when generating
  `cloudflared.yml` (`vpsctl edge restart` does both).
- Use it only when the hostname really needs to exist outside the app (OAuth,
  payment return page). The default remains: a single domain through Caddy.

---

## 2. Own authentication (no Firebase)

### 2.1 Three doors, one session

The design that stuck:

| entry | how it works | where it runs |
|---|---|---|
| email + password | `scrypt` on the server, compared in constant time | any browser/WebView |
| passkey (WebAuthn) | system WebAuthn (Face ID / fingerprint) | browser/WebView |
| Google | **identity only**: signed ID token → server validates → issues our session | GIS in the browser, system browser in the app |

A rule that applies to any external provider: **it attests who the person is; the
app's data never passes through it.** On the first Google login the account is born with an
unusable random password (access stays via Google or passkey).

Session: `httpOnly` cookie, `SameSite=Lax`, `Secure`, sliding (~180 days).
Since everything runs on the same origin (app + `/api`), there is no CORS and no third-party
cookie.

### 2.2 Validate the Google ID token on the server

```ts
import { createRemoteJWKSet, jwtVerify } from "jose";

const GOOGLE_JWKS = createRemoteJWKSet(new URL("https://www.googleapis.com/oauth2/v3/certs"));

const { payload } = await jwtVerify(credential, GOOGLE_JWKS, {
  issuer: ["https://accounts.google.com", "accounts.google.com"],
  audience: GOOGLE_CLIENT_ID,
});
if (payload.email_verified !== true) throw new Error("email not verified");
const email = String(payload.email).toLowerCase();
```

- Always check **issuer, audience and `email_verified`**. Never trust the token
  without checking Google's public keys.
- **Web-type OAuth client** (not Desktop) for GIS in the browser, with
  `https://<your-domain>` in *Authorized JavaScript origins*. The Desktop client that
  rclone uses **does not work** for GIS.
- The server exposes `/api/auth/google/config` with the `client_id`; swapping the
  client doesn't require rebuilding the app.
- On an existing login, refresh the photo and name from the `id_token` (`coalesce`), otherwise the
  Google photo never shows up:

```sql
update users set photo_url = coalesce($2, photo_url),
                 name = case when coalesce(name,'') = '' then coalesce($3,'') else name end
where id = $1
```

- Secrets (`GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REDIRECT_URI`)
  go in `/srv/secrets.env`. A deploy that rewrites `app.env` doesn't erase them.

### 2.3 Android: Google **does not** log in inside a WebView

Two facts that cost time:

1. Google blocks the OAuth flow inside a WebView.
2. Capacitor's WebView **doesn't have the Capacitor bridge** — a plugin that opens an
   in-app browser doesn't help.

The way out was to move login out of the WebView, with no deep link and no bridge:

```
App (WebView)
  └─ window.open("https://auth.example.com/api/auth/google/start?flow=<id>")
        └─ host different from server.url → Capacitor opens the system browser
Google → /api/auth/google/callback (exchanges code for token, validates ID token)
       → marks the flow as ready and shows "you can return to the app"
App (which kept polling /api/auth/google/flow/<id> every 2 s)
       → receives 200 with the session cookie → reloads
```

- `/start?flow=ID` stores `state → {flow, exp: 10 min}` in memory; `/callback`
  exchanges `code` for `id_token` at Google's token endpoint and stores
  `flow → {userId, exp: 5 min}`; `/flow/:id` returns `202` while pending and
  `200` (with `Set-Cookie`) when ready.
- The app identifies itself with `appendUserAgent: "MyApp"` in
  `capacitor.config.json` and picks the flow via
  `navigator.userAgent.includes("MyApp")`.
- In a regular browser, the button remains the usual GIS.
- The flow's set of keys/secrets is the same as GIS (Web client).

---

## 3. Cache, service worker and the famous "the deploy doesn't arrive"

**Symptom:** you deploy, reload, and the user (sometimes you yourself)
stays on the old version. The server is new; the browser didn't request the new one.

**Cause:** the SPA with a service worker (PWA) discovers that a new version exists via
`/index.html` and `/sw.js`. If those files fall into the default 1-hour cache
(`public, max-age=3600`), the old SW keeps serving the old bundle. The
same goes for `registerSW.js`, `workbox-*.js` and `manifest.webmanifest`.

**Header rule for SPAs:**

| file | Cache-Control |
|---|---|
| `index.html` and route fallback (SPA) | `no-store` |
| `sw.js`, `registerSW.js`, `workbox-*`, `manifest.webmanifest` | `no-cache, no-store, must-revalidate` |
| `/assets/*` (Vite hashed name) | `public, max-age=31536000, immutable` |
| other public files | `public, max-age=3600` |

```ts
const nome = file.split("/").pop() ?? "";
const ehSw =
  nome === "sw.js" ||
  nome === "registerSW.js" ||
  nome === "manifest.webmanifest" ||
  nome.startsWith("workbox-");
const cache = ehSw
  ? "no-cache, no-store, must-revalidate"
  : ext === ".html"
    ? "no-store"
    : file.includes("/assets/")
      ? "public, max-age=31536000, immutable"
      : "public, max-age=3600";
```

**Validate a deploy with SW (always do this when testing):** before reloading, clear the
SW and caches out of the way:

```js
const rs = await navigator.serviceWorker.getRegistrations();
for (const r of rs) await r.unregister();
const ks = await caches.keys();
for (const k of ks) await caches.delete(k);
location.reload();
```

- The HTTP cache for `/api/*` should be `no-store` by default (data changes).
- A SW that caches the API is a headache; prefer caching only assets with
  hashes or network-first.

---

## 4. Android app (Capacitor) pointing at your own server

- `server.url` = `https://your-domain` directly. That way the WebView loads the app
  like a browser: same origin for `/api`, `httpOnly` cookie persists between
  openings, no CORS.
- The app **has no** `localhost` or `file://`: everything the app does needs to
  exist on the server (including login).
- `appendUserAgent` in `capacitor.config.json` is the cheapest way for the app to
  recognize itself (`MyApp`) and switch behavior (e.g. Google flow).
- Own login (password/passkey) works inside the WebView; only Google
  requires the system browser (section 2.3).
- Build with the same variable the rest of the app uses in own mode
  (`VITE_DATA_MODE=http pnpm build`) and bump `versionCode`/`versionName` on
  every APK; the debug path is
  `apps/mobile/android/app/build/outputs/apk/debug/`.

---

## 5. Database and data

- **Postgres and Redis native in Termux** (outside the container). Inside proot,
  `initdb` fails with "wrong ownership" — the emulated owner view doesn't match the
  `postgres` uid. The kit already sets up one database and one user per project.
- **Start the VPS through the Termux app**, never through `adb shell run-as`: a process born
  in `runas_app` hangs `initdb` forever (no error, no CPU).
- Migration from another provider: **archive everything first** (e.g. full dump of
  Firestore into a `legacy_docs` table), import only what's missing and **don't
  destroy the source** until the migration has completed a cycle. The dump was useful
  later for backfill (profile photos, old documents).
- Schema evolution: idempotent migration run on deploy; never alter a
  table by hand directly on the phone without recording it in SQL in the repository.
- Money in **integer cents** in the database/domain and formatting only on the screen;
  floats accumulate error and break balance tests.

---

## 6. AI agent inside the app

The design that worked and why each piece is where it is.

### 6.1 Model on the server, tools on the client

- The app never sees the AI key: it talks to `/api/eden`, which authenticates (cookie),
  validates the request, controls monthly spend and calls the provider.
- **Tools run on the client**, against local state (the app's store).
  Advantages: data doesn't leave the phone, works with the user's login, and the
  server doesn't keep a copy of the financial state. Cost: the loop is a round
  trip per tool round and the server doesn't cache state.
- **Never trust the client for expensive parameters**: model, token ceiling,
  effort and `cache_control` are pinned/rebuilt on the server. The server
  also validates body size, number of messages (e.g. 80), number of tools
  (40) and instruction size (20 thousand characters) before calling the provider.
- A tool result goes back to the model as `tool_result` with JSON; the
  `thinking` block returned by the provider must come back **unchanged** in the
  next round (signature).

### 6.2 AI budget: reserve → settle

1. Before calling: `reserve(month, estimatedMaxCost, monthlyLimit)`; if it doesn't
   fit, 429 `limite_mensal`.
2. After: `settle(month, reserved, actualCost)` with the returned `usage`.
3. An error with the provider's status isn't charged; a drop midway charges the
   whole reservation.
4. Per-minute limit (token bucket) in addition to the monthly limit.

This prevents two simultaneous requests from blowing the ceiling and gives visibility
(`/api/eden/uso`).

### 6.3 Prompt cache: 3 breakpoints, in this order

The provider charges ~10% to read from cache and ~125% to write (TTL ~5 min).
The cached prefix is **tools → instruction → messages**. Maximize the
prefix that doesn't change:

```ts
// 1) end of the tools
tools: tools.map((t, i) =>
  i === tools.length - 1 ? { ...t, cache_control: { type: "ephemeral" } } : t,
),
// 2) instruction (single block or last block of system)
system: [{ type: "text", text: system, cache_control: { type: "ephemeral" } }],
// 3) automatic top: marks the last message block
cache_control: { type: "ephemeral" },
```

- **Stable instruction first, mutable context last**: today's date,
  names, categories and accounts go at the end of the system text. If everything comes
  together from the start, any change (a new category) invalidates the rules
  too.
- The order of `tools` and messages must be deterministic, otherwise the cache
  misses the prefix at the first difference.
- Each round of the tool loop reads the previous round from cache; what changes
  is only the new `tool_result`.

### 6.4 Context management

- History doesn't go whole to the model. Example budget: **~24 thousand
  characters and 24 messages** (the server refuses >80; the API has a window).
- Old history: each tool call becomes a short summary (lists
  with up to 5 items, texts up to 160 chars, **drop duplicate fields**
  like `*Centavos` when the formatted value already exists).
- What falls out of the budget becomes a one-line summary per turn:
  `- question → start of the response (tools used)`. Keeping only the
  question makes the model forget what it already answered.
- Always start the list with `user`, merge messages from the same role and remove
  `assistant` from the start — the API requires alternation and starting with a person.
- The current conversation includes a summary of old turns; the model doesn't need
  to see yesterday's whole JSON.

### 6.5 Tool loop: parallel for reads

- Classify tools as **read** (`consultar_*`, `resumo_*`) and
  **write** (`adicionar_*`, `editar_*`, `excluir_*`).
- Independent reads in the same round run with `Promise.all`; writes
  run in order, one at a time. Preserve the **original index** of the
  `tool_result` (the API matches by `tool_use_id`; the response order matters).
- Measure `durationMs` per tool and show it in the UI — the user sees that "1 step"
  took 0.4 s; and you find out which tool is slow.
- A tool that fails **by returning** `{ erro }`/`{ sucesso: false }` is also a
  failure in the UI. Don't rely only on exceptions (`status === "error"`).
- Maximum rounds (e.g. 8) so the loop doesn't become an infinite loop; if cut
  by the token ceiling with a `tool_use` in the middle, **don't execute** the tool
  (incomplete arguments).

### 6.6 Streaming and resilience

- Server: a streaming mode (SSE) and a JSON mode. The `done` event carries the
  same body as JSON mode (so the loop continues the same way); the client reads `delta`
  to show the text being written and `done` for the final message.
- Client: **retry** the round on a temporary failure — network error, 5xx or
  stream that closes without `done`. Retrying is safe because tools only run
  after `done`.
- **Don't retry** 4xx (401/429/400) nor when the user aborted. While
  waiting, listen to the `AbortSignal` so "Stop" doesn't get stuck in the timer.
- Before retrying, clear the text draft on screen (`onTextReset`) so the
  partial text from the failed attempt doesn't mix with the successful one.
- Stop: `AbortController` across the fetch; keep the partial text already written
  (with an ellipsis if cut mid-word) instead of discarding it.
- The server limits time per call (e.g. 100 s) and logs usage/cost in
  JSON (`severity`, `event`, `uid`, `usd`).

### 6.7 Destructive action: ask for real confirmation

- Have a `solicitar_exclusao_*` tool that **doesn't delete**: it creates an
  approval request with the item already resolved; the screen shows a card with the
  data and only the person's click executes the deletion.
- The model instruction needs to say **when** to use the confirmation tool
  and when it can delete directly — otherwise it never uses it. E.g.:
  > If the person asked to delete something you found by search, or there is
  > more than one similar item, use `solicitar_exclusao_lancamento`; if they pointed to the
  > item clearly, use `excluir_lancamento`.
- Never instruct "never say the deletion failed"; instruct "if it fails,
  explain the reason and the next step".
- In the UI, the confirmation card shows description, signed amount, date,
  category and payer; buttons with hierarchy (discreet Cancel × highlighted Delete)
  and an outcome once resolved.

---

## 7. Operations, backup and diagnostics

- **restic** on Drive (`RESTIC_REPOSITORY`): dedup + 7/4/6 retention. On
  Android, `restic backup` exits with **code 3** (xattr denied) even while saving —
  treat it as success. `--no-xattrs` doesn't exist in Termux's restic 0.20.
  `prune` only on Sundays.
- **rclone with your own `client_id`** (OAuth Desktop → publish app): rclone's
  shared client_id is on borrowed time, and the token expires in 7 days
  if the app isn't published.
- **Recovery copy outside the repository** (`BACKUP_RECOVERY_REMOTE`):
  restic password + `COMO-RESTAURAR.txt`. A lost phone without this = unreadable
  backup. `doctor` flags if the last snapshot is older than 48 h.
- App logs as **JSON per line** (`severity`, `event`, ...): you can
  filter with `vpsctl logs <name> | grep evento`; never log a key or sensitive
  data.
- `doctor` + `curl /__vps/health` + `curl /` + `curl /api/health` +
  `vpsctl backup status` before saying you're done.
- `vpsctl ls` shows the real state (ports, domains, RAM/disk) — don't invent a
  port or assume the app is up.

---

## 8. Verification that catches what "looks ok"

- **Measure, don't guess.** Instead of "the contrast looks good", a WCAG contrast
  test on both palettes (light/dark): `-ink` tokens (text over `soft`),
  `-on` (text over solid pastel, fixed in both themes), `link` separate from
  `action`. The dark theme requires separating those roles, otherwise one breaks the other.
- **Touch area and overflow:** test at 390 px (e.g. a same-origin iframe of
  390×844 injected into the page) and look for `scrollWidth > clientWidth`; fix the
  layout, don't hide the overflow.
- **Structural accessibility:** one `h1` per screen, button/link with a name,
  `input` with a label, `img` with `alt`, and a "skip to content" shortcut
  (in an app that navigates by `#hash`, don't change the hash — move focus).
- **Service worker:** unregister + clear caches before validating a deploy
  (see section 3).
- **SSE:** integration test with a fake `ReadableStream` (deltas, `done`,
  truncated stream, mid-stream error) and check the draft reset.
- **Tools:** test each one with `createMemoryStore` and a minimal
  `LedgerData` scenario; check the resulting state, not the text format.
- **Minimized window:** screenshot from an automated browser fails; use
  `open -a` to restore or measure the DOM/inject an iframe. Don't take the absence of a
  screenshot as verification.
- **Server logs in testing:** `vpsctl logs <name>` before assuming.

---

## 9. Checklist for the next project

1. `vpsctl new <name> --tipo node` (or python) → database and port allocated.
2. App listens on `127.0.0.1:$PORT`; `/api/health` responds `{ ok: true }`.
3. Secrets in `/srv/secrets.env` (chmod 600), never in `app.env`.
4. SPA + API on the same origin: route fallback, explicit MIME and
   **correct Cache-Control** (HTML/SW `no-store`, hashed assets immutable).
5. Session: `httpOnly`/`SameSite=Lax` cookie; password with `scrypt`; passkey
   optional; external provider only as identity (JWKS + issuer + audience).
6. Google login: Web client (not Desktop) + authorized JS origins; in the
   Android app, flow through the system browser with `EXTRA_HOSTS` + polling.
7. Streaming: SSE with `flush_interval -1` in Caddy (already included), headers
   `no-cache, no-transform`, `X-Accel-Buffering: no`, `error` event inside the
   200 and a ping every ~25 s.
8. AI (if any): key only on the server; validate body/limits; reserve→settle the
   cost; cache with 3 breakpoints (tools → instruction → top); stable instruction
   before mutable context; history with budget and summary.
9. Tools: parallel reads, ordered writes; duration; failure by result;
   confirmation for deletion.
10. Resilience: retry only for temporary failures (network/5xx/stream without `done`); never
    4xx nor abort; clear the draft before retrying.
11. `vpsctl expose <name> <sub>.<domain>` → valid HTTPS; `vpsctl doctor`.
12. Backup: `vpsctl backup status`; confirm a recent snapshot; copy the
    recovery outside the repo.
13. Verify with a clean SW (section 3) and measure at 390 px and in both themes.

---

## 10. Symptom → probable cause → fix

| symptom | probable cause | fix |
|---|---|---|
| new deploy doesn't show up on the phone | SW/HTML cached with `max-age=3600` | HTML/SW/manifest `no-store`; unregister SW when testing |
| stream only appears at the end (or nothing) | proxy without flush / response without `text/event-stream` | Caddy `flush_interval -1` (kit already has it); correct `Content-Type` and headers |
| local SSH/API works, public gives 403 | Caddy `remote_ip` guard (localhost/tailnet only) | use the domain via tunnel/Caddy; for an extra host use `EXTRA_HOSTS` |
| Google login doesn't open in the Android app | Google blocks WebView / same host doesn't leave the WebView | `auth.<domain>` in `EXTRA_HOSTS` + `window.open` + polling |
| Google photo doesn't show up | only saved on the first login | refresh `photo_url`/`name` from the `id_token` on every login |
| `initdb` hangs (0% CPU) | process born in `runas_app` (adb) | start through the Termux app; `cat /proc/self/attr/current` |
| `initdb` fails "wrong ownership" | Postgres inside proot | Postgres/Redis native in Termux (kit already does it) |
| backup "failed" but snapshot exists | restic exits with code 3 (xattr) | treat 3 as success; no `--no-xattrs` |
| Drive token expires in 7 days | OAuth app in testing / rclone client_id | own client + **Publish app** |
| `pedido` 400 in the agent | history > 80 messages or invalid format | context budget on the client; validate on the server |
| agent slow on a question with 2 queries | tools in series | independent reads with `Promise.all` |
| agent "forgets" what it answered before | old summary only keeps questions | summary with question → response → tools |
| agent insists on not asking for confirmation | instruction doesn't mention the approval tool | explicit rule for when to use `solicitar_exclusao_*` |
| `vpsctl doctor` flags an old backup | routine stopped / snapshot > 48 h | `vpsctl backup status`, `vpsctl logs …` |

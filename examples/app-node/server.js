// Minimal server: serves the frontend build (dist/) and the API on the SAME port.
// No dependencies: copy, replace what is between "YOUR API HERE" and you are done.
//
// Why this way: same origin = no CORS, session cookie works in the browser
// and in the app WebView, and only one domain.
const { createServer } = require("node:http");
const { readFile, stat } = require("node:fs/promises");
const { join, normalize, extname } = require("node:path");

const PORT = Number(process.env.PORT ?? 9001);
const DIST = process.env.DIST_DIR ?? "/srv/www";

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".webp": "image/webp",
  ".ico": "image/x-icon",
  ".woff2": "font/woff2",
  ".webmanifest": "application/manifest+json",
};

async function serveStatic(pathname) {
  const safe = normalize(pathname).replace(/^(\.\.[/\\])+/, "");
  const file = join(DIST, safe);
  try {
    const info = await stat(file);
    if (!info.isFile()) return null;
    const body = await readFile(file);
    return { body, type: MIME[extname(file)] ?? "application/octet-stream" };
  } catch {
    return null;
  }
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "localhost"}`);

  // ---------------------------------------------------------------- API
  if (url.pathname.startsWith("/api/")) {
    res.setHeader("content-type", "application/json; charset=utf-8");

    if (url.pathname === "/api/health") {
      res.end(JSON.stringify({ ok: true }));
      return;
    }

    // YOUR API HERE: routes, database (db.env already provides DATABASE_URL), session.
    // Example of reading the database with the driver installed in the project:
    //   const { Pool } = require("pg");
    //   const db = new Pool({ connectionString: process.env.DATABASE_URL });
    //   const { rows } = await db.query("select now() as now");

    res.statusCode = 404;
    res.end(JSON.stringify({ error: "route not found" }));
    return;
  }

  // ------------------------------------------------------------ static files
  const found = await serveStatic(url.pathname);
  if (found) {
    res.setHeader("content-type", found.type);
    res.end(found.body);
    return;
  }

  // SPA fallback: without this, F5 on an internal route gives 404.
  const index = await serveStatic("/index.html");
  if (!index) {
    res.statusCode = 503;
    res.setHeader("content-type", "text/plain; charset=utf-8");
    res.end("frontend not built yet (DIST_DIR empty)");
    return;
  }
  res.setHeader("content-type", "text/html; charset=utf-8");
  res.end(index.body);
});

// 127.0.0.1: Caddy/the tunnel exposes it, not the app.
server.listen(PORT, "127.0.0.1", () => {
  console.log(`app on http://127.0.0.1:${PORT} (dist: ${DIST})`);
});

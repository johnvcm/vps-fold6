// Minimal server: serves the frontend build (dist/) and the API on the SAME port.
// No dependencies: copy, replace what is between "YOUR API HERE" and you are done.
//
// Why this way: same origin = no CORS, session cookie works in the browser
// and in the app WebView, and only one domain.
const { createServer } = require("node:http");
const { readFile, stat } = require("node:fs/promises");
const { join, normalize, extname } = require("node:path");

const PORTA = Number(process.env.PORT ?? 9001);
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

async function estatico(pathname) {
  const seguro = normalize(pathname).replace(/^(\.\.[/\\])+/, "");
  const arquivo = join(DIST, seguro);
  try {
    const info = await stat(arquivo);
    if (!info.isFile()) return null;
    const corpo = await readFile(arquivo);
    return { corpo, tipo: MIME[extname(arquivo)] ?? "application/octet-stream" };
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

    // YOUR API HERE: routes, database (banco.env already provides DATABASE_URL), session.
    // Example of reading the database with the driver installed in the project:
    //   const { Pool } = require("pg");
    //   const db = new Pool({ connectionString: process.env.DATABASE_URL });
    //   const { rows } = await db.query("select now() as agora");

    res.statusCode = 404;
    res.end(JSON.stringify({ error: "route not found" }));
    return;
  }

  // ------------------------------------------------------------ static files
  const achado = await estatico(url.pathname);
  if (achado) {
    res.setHeader("content-type", achado.tipo);
    res.end(achado.corpo);
    return;
  }

  // SPA fallback: without this, F5 on an internal route gives 404.
  const index = await estatico("/index.html");
  if (!index) {
    res.statusCode = 503;
    res.setHeader("content-type", "text/plain; charset=utf-8");
    res.end("frontend not built yet (DIST_DIR empty)");
    return;
  }
  res.setHeader("content-type", "text/html; charset=utf-8");
  res.end(index.corpo);
});

// 127.0.0.1: Caddy/the tunnel exposes it, not the app.
server.listen(PORTA, "127.0.0.1", () => {
  console.log(`app on http://127.0.0.1:${PORTA} (dist: ${DIST})`);
});

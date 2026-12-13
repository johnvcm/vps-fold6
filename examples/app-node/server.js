// Servidor mínimo: serve o build do front (dist/) e a API na MESMA porta.
// Sem dependências: copie, troque o que está entre "SUA API AQUI" e pronto.
//
// Por que assim: mesma origem = sem CORS, cookie de sessão funciona no navegador
// e no WebView do app, e um domínio só.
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

    // SUA API AQUI: rotas, banco (banco.env já traz DATABASE_URL), sessão.
    // Exemplo de leitura do banco com o driver instalado no projeto:
    //   const { Pool } = require("pg");
    //   const db = new Pool({ connectionString: process.env.DATABASE_URL });
    //   const { rows } = await db.query("select now() as agora");

    res.statusCode = 404;
    res.end(JSON.stringify({ error: "rota não encontrada" }));
    return;
  }

  // ------------------------------------------------------------ estáticos
  const achado = await estatico(url.pathname);
  if (achado) {
    res.setHeader("content-type", achado.tipo);
    res.end(achado.corpo);
    return;
  }

  // Fallback de SPA: sem isso, F5 numa rota interna dá 404.
  const index = await estatico("/index.html");
  if (!index) {
    res.statusCode = 503;
    res.setHeader("content-type", "text/plain; charset=utf-8");
    res.end("front ainda não buildado (DIST_DIR vazio)");
    return;
  }
  res.setHeader("content-type", "text/html; charset=utf-8");
  res.end(index.corpo);
});

// 127.0.0.1: quem expõe é o Caddy/túnel, não o app.
server.listen(PORTA, "127.0.0.1", () => {
  console.log(`app em http://127.0.0.1:${PORTA} (dist: ${DIST})`);
});

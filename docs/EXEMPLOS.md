# Exemplos reais

Receitas prontas. Cada uma assume o kit instalado e `vpsctl doctor` verde.

---

## 1. SMA-LAI (Python + FastAPI + SSE)

O caso mais completo: processo Python que carrega um CSV de 17 MB e monta um índice BM25 em memória (~1,5–2,5 GB de RSS), com streaming de resposta.

```bash
vpsctl new sma --tipo python --repo https://github.com/voce/projeto-sma.git
```

Ajustes em `vpsctl env sma`:

```bash
PORT=9001
BUILD_CMD=uv sync --extra api
START_CMD=uv run uvicorn sma_lai.api:app --host 127.0.0.1 --port $PORT --proxy-headers --timeout-keep-alive 75
ANTHROPIC_API_KEY=sk-ant-...
SMA_BASE=/srv/data/pedidos_ies_anonimizados.csv.xz
```

Coloque a base (não versionada no git) e suba:

```bash
vpsctl cp sma ~/storage/downloads/pedidos_ies_anonimizados.csv.xz /srv/data/
vpsctl deploy sma
vpsctl logs sma -f
```

> `vpsctl cp` usa o `proot-distro copy`: copia do Termux para dentro do container.
> Se você deu `termux-setup-storage`, `/sdcard` também aparece dentro do container
> (o proot-distro monta esse caminho) — mas copiar pelo `vpsctl cp` é mais previsível.

O frontend: se a API já serve o build estático, nada mais é preciso. Se preferir separar:

```bash
vpsctl new sma-site --tipo static
# copie web/dist para ~/vps/apps/sma-site/site/
vpsctl expose sma-site sma.seudominio.com
```

Cuidados específicos:

- **RSS alto** — não rode `--workers 2`; o índice é duplicado por worker.
- **SSE atrás da Cloudflare** — mande `: ping\n\n` a cada 10 s no stream, senão o túnel corta em 100 s.
- **Cold start** — o índice é montado no boot do processo (30–60 s). Como o app fica residente, isso acontece uma vez. Se quiser zero espera após restart, serializar o índice com `joblib.dump` e carregar no startup.

---

## 2. API Node + Postgres

```bash
vpsctl new api --tipo node --repo https://github.com/voce/api.git
```

`vpsctl env api`:

```bash
PORT=9002
BUILD_CMD=pnpm install --frozen-lockfile && pnpm build
START_CMD=node dist/index.js
DATABASE_URL=postgresql://api:SENHA@127.0.0.1:5432/apidb
SESSION_SECRET=troque-isto
```

`DATABASE_URL` já existe em `/etc/vps/banco.env` com a porta correta — o `start.sh` carrega esse arquivo automaticamente, então normalmente não precisa declarar.

Migrations no deploy:

```bash
vpsctl ssh api
# dentro do container, uma vez:
cd /srv/app && pnpm prisma migrate deploy
# ou crie /srv/migrate.sh e rode manualmente após cada deploy
```

Health check e restart:

```bash
vpsctl restart api
vpsctl logs api -f
```

---

## 2b. App com API + SPA na mesma origem (o padrão mais comum)

Quando o projeto tem front (React/Vite) **e** API, o mais simples é **um
processo só** servindo os dois na mesma porta. Ganhos: sem CORS, cookie de
sessão funciona no navegador e no WebView, um domínio só.

```bash
vpsctl new meuapp --tipo node
```

Estrutura dentro do container:

```
/srv/www/            build do front (dist)
/srv/app/index.js    servidor: /api/* + arquivos estáticos com fallback de SPA
/srv/app.env         PORT, DIST_DIR, START_CMD
/srv/secrets.env     chaves (nunca em app.env)
```

O servidor precisa fazer três coisas:

1. **`/api/*`** → sua API;
2. **arquivo existente** → servir com MIME certo;
3. **qualquer outra rota** → devolver `index.html` (senão F5 numa rota interna
   dá 404).

Esqueleto mínimo (Node, sem framework):

```js
const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  if (url.pathname.startsWith("/api/")) { /* ... */ return; }
  const arquivo = await servirEstatico(url.pathname);   // tenta o arquivo
  if (arquivo) return arquivo;
  return servirIndex();                                  // fallback de SPA
});
server.listen(Number(process.env.PORT), "127.0.0.1");
```

Detalhes que já quebraram na prática:

- **Escute em `127.0.0.1`**, não em `0.0.0.0`: quem expõe é o Caddy/túnel.
- **MIME explícito** para `.js`, `.css`, `.svg`, `.woff2` — sem isso o navegador
  recusa o módulo e a página fica branca.
- **Tempo real**: SSE (`text/event-stream`) é mais simples que WebSocket atrás de
  túnel; mande um `: ping` a cada 25 s para o Cloudflare não cortar em ~100 s.
  Resposta SSE precisa de `Cache-Control: no-cache, no-transform` e
  `X-Accel-Buffering: no`; erro depois do 200 vira evento `error` (ver
  `docs/LICOES.md` §1.1 e §6.6).
- **Cache de SPA**: `index.html`, `sw.js`/`registerSW.js`/`workbox-*` e o
  manifest **nunca** podem ir para cache (`no-store`); só `/assets/*` com hash
  é `immutable`. Sem isso o deploy não chega ao usuário (ver `docs/LICOES.md` §3).
- **Sessão**: cookie `httpOnly` + `SameSite=Lax`. No app Android (WebView) o
  cookie persiste entre aberturas.
- **Deploy**: `rsync` do `dist/` e do bundle do servidor; reinicie com
  `vpsctl restart`. Não reescreva o `app.env` (ver `docs/AGENTES.md`).

Publicar:

```bash
vpsctl expose meuapp app.seudominio.com
curl -s https://app.seudominio.com/api/health
```

---

## 3. Site estático (sem container, sem processo)

```bash
vpsctl new site --tipo static
rsync -av --delete ./dist/ u0_aXXX@100.x.y.z:~/vps/apps/site/site/
vpsctl expose site initiumcrm.com
```

Zero RAM, zero processo. O Caddy serve direto da pasta, com `try_files` para SPA.

Build automatizado (se você tiver Node no Termux):

```bash
# em ~/vps/apps/site/app.env
BUILD_CMD=pnpm install && pnpm build && rm -rf site && cp -r dist site
```

Depois `vpsctl deploy site`.

---

## 4. Imagem Docker pronta (n8n, Gitea, MinIO, Uptime Kuma...)

Não precisa de `udocker` nem de daemon: o `proot-distro` 5 instala a imagem
direto do registry e o kit roda o **entrypoint da própria imagem**.

```bash
vpsctl new n8n --imagem n8nio/n8n:latest --porta 5678
```

`--porta` é a porta que a **imagem** escuta (o padrão é 80). O `vpsctl` calcula
a porta correspondente no host (80 → 2080, 443 → 2443) e já aponta o Caddy.

Configuração em `~/vps/apps/n8n/app.env`:

```bash
IMAGE_PORT=5678
IMAGE_ARGS=
IMAGE_ENV="N8N_HOST=n8n.seudominio.com N8N_PORT=5678 N8N_PROTOCOL=https"
IMAGE_BINDS="$HOME/vps/apps/n8n/data:/home/node/.n8n"
```

```bash
vpsctl restart n8n
vpsctl logs n8n -f
vpsctl expose n8n n8n.seudominio.com
```

Mais exemplos:

```bash
vpsctl new gitea  --imagem gitea/gitea:latest          --porta 3000
vpsctl new minio  --imagem minio/minio:latest          --porta 9000
vpsctl new uptime --imagem louislam/uptime-kuma:1      --porta 3001
vpsctl new pg     --imagem postgres:16                 --porta 5432
vpsctl new redis  --imagem redis:7-alpine              --porta 6379
```

Cuidados:

- **Persistência** — sem `IMAGE_BINDS`, os dados vivem dentro do container e
  somem no `destroy`. Aponte um volume para a pasta de dados da imagem; o
  `vpsctl backup` arquiva `~/vps/apps/<nome>/` (incluindo esses volumes).
- **Portas** — cada imagem só pode usar a porta que ela realmente expõe; o
  `--porta` precisa bater com o `EXPOSE`/config da aplicação.
- **Sem `compose`** — uma imagem = um processo. Bancos e cache não precisam estar
  na imagem: **Postgres e Redis já rodam nativos no Termux**, com um banco/usuário
  por projeto (`--tipo python` sem `--sem-db`).

---

## 5. Bot / worker sem porta HTTP

```bash
vpsctl new bot --tipo python --sem-db --sem-redis
```

```bash
START_CMD=uv run python -m bot.main
```

O Supervisor reinicia sozinho. Sem porta, sem domínio, sem Caddy — só processo.

---

## 6. Chromium headless (Playwright)

Debian 12 instala `chromium` nativo ARM64 — mas **não** use o download do Playwright:

```bash
vpsctl ssh scraper
apt-get update && apt-get install -y chromium fonts-liberation
# em /srv/app.env
PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=/usr/bin/chromium-browser
```

No código: `chromium.launch({ executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH, args: ['--no-sandbox','--disable-dev-shm-usage','--disable-gpu'] })`.

`--no-sandbox` é obrigatório (sem user namespace) e `--disable-dev-shm-usage` evita crash por `/dev/shm` pequeno.

---

## Checklist de qualquer projeto novo

1. O app escuta em `127.0.0.1:$PORT` (nunca em `0.0.0.0` sem necessidade).
2. Toda configuração vem de `app.env` — nada hard-coded.
3. O `START_CMD` não faz daemonize (`&`), `nohup` ou `systemctl`: o Supervisor já é o supervisor.
4. Logs vão para stdout/stderr (o Supervisor captura em `/srv/logs/`).
5. Um worker/single process — RAM é o recurso escasso.
6. Streams longos têm heartbeat.
7. `GET /api/health` responde 200 rápido, sem auth: é o que o painel OLED usa
   para estado e latência (`vpsctl tela`).
8. Publicado com `vpsctl expose` (`DOMAIN` no `meta.env`): é o que faz as
   requisições do projeto serem contadas no painel, por `Host` no log do Caddy.
9. Roda dentro do container, sem daemonizar: é assim que CPU e memória entram
   na conta do projeto no painel (árvore do proot `ALIAS=vps-<nome>`).

# Aprendizados de implantação

O que a prática no Fold ensinou ao colocar um app de verdade no ar — SPA + API
Node + Postgres + SSE + agente de IA + app Android (Capacitor) — e que vale para
qualquer próximo projeto neste kit.

Formato de cada item: **o que aparece → por que → o que fazer**. No fim há um
checklist para copiar e uma tabela de sintoma → causa.

> Os casos citados (um app de finanças, `app.seudominio.com`,
> `auth.seudominio.com`) são só exemplos concretos; os princípios são do kit,
> não do app.

---

## 1. Borda e túnel

### 1.1 Streaming (SSE) atravessa o túnel — se você não atrapalhar

Medido num app real: pelo caminho navegador → Cloudflare → túnel → Caddy → app, os
pedaços de um stream SSE chegaram a cada ~20 ms (o primeiro token levou ~5 s
por causa do raciocínio do modelo, não da rede). Ou seja: **não precisa de
WebSocket nem de gambiarra** para streaming atrás do túnel.

O que faz funcionar:

- O Caddy do kit já usa `flush_interval -1` e timeouts de 20 min no
  `reverse_proxy`. Sem `flush_interval -1`, o Caddy segura o corpo até o fim.
- Na resposta do app, evite qualquer camada que junte pedaços:

```http
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache, no-transform
Connection: keep-alive
X-Accel-Buffering: no
```

- Cada evento é `event: nome` + `data: {json}` separados por linha em branco:

```
event: delta
data: {"text":"Olá"}

event: done
data: {"content":[...],"stop_reason":"end_turn"}
```

- Em Hono (ou `node:http`), devolva o `ReadableStream` direto no corpo com
  status 200; não `await` completo antes de responder.
- **Erro depois do cabeçalho enviado** não pode virar status HTTP. O status já
  é 200; mande um evento `error` com o status real no payload e o cliente
  decide (`401`/`429` desistem, `5xx` podem ser repetidos).

```json
event: error
data: {"status":502,"body":{"error":"ia"}}
```

- Conexão longa parada por volta de ~100 s pode ser cortada pelo Cloudflare:
  mande um comentário `: ping` a cada 25 s em streams ociosos.

### 1.2 Um segundo nome para o mesmo app (`EXTRA_HOSTS`)

O caso que pediu isso: login com Google no app Android precisa abrir uma
**origem diferente** da do app (o WebView só entrega URLs de outro host ao
navegador do sistema). O kit resolve com `EXTRA_HOSTS` no `global.env`:

```bash
# ~/vps/etc/global.env
EXTRA_HOSTS="auth.seudominio.com=9004"
```

```bash
vpsctl edge restart       # regenera o cloudflared.yml e reinicia o túnel
# DNS: crie uma vez o CNAME auth → <uuid>.<tunel>.cfargotunnel.com
# (cloudflared tunnel route dns <tunel> auth.seudominio.com)
```

- O host extra aponta **direto para a porta do app**, sem passar pelo Caddy nem
  pelo guard de `remote_ip`. O app vê o mesmo cookie e a mesma sessão (mesma
  porta, mesmo banco).
- Lembre de reiniciar o túnel: `global.env` só é lido na geração do
  `cloudflared.yml` (`vpsctl edge restart` faz as duas coisas).
- Use apenas quando o hostname realmente precisa existir fora do app (OAuth,
  página de retorno de pagamento). O padrão continua: um domínio só pelo Caddy.

---

## 2. Autenticação própria (sem Firebase)

### 2.1 Três portas, uma sessão só

O desenho que ficou:

| entrada | como funciona | onde roda |
|---|---|---|
| e-mail + senha | `scrypt` no servidor, comparing em tempo constante | qualquer navegador/WebView |
| passkey (WebAuthn) | WebAuthn do sistema (Face ID / digital) | navegador/WebView |
| Google | só **identidade**: ID token assinado → servidor valida → emite a nossa sessão | GIS no navegador, navegador do sistema no app |

Regra que vale para qualquer provedor externo: **ele atesta quem é a pessoa; os
dados do app nunca passam por ele.** No primeiro login Google a conta nasce com
senha aleatória inutilizável (acesso fica por Google ou passkey).

Sessão: cookie `httpOnly`, `SameSite=Lax`, `Secure`, deslizante (~180 dias).
Como tudo roda na mesma origem (app + `/api`), não existe CORS nem cookie de
terceiros.

### 2.2 Validar o ID token do Google no servidor

```ts
import { createRemoteJWKSet, jwtVerify } from "jose";

const GOOGLE_JWKS = createRemoteJWKSet(new URL("https://www.googleapis.com/oauth2/v3/certs"));

const { payload } = await jwtVerify(credential, GOOGLE_JWKS, {
  issuer: ["https://accounts.google.com", "accounts.google.com"],
  audience: GOOGLE_CLIENT_ID,
});
if (payload.email_verified !== true) throw new Error("e-mail não verificado");
const email = String(payload.email).toLowerCase();
```

- Confira sempre **issuer, audience e `email_verified`**. Nunca confie no token
  sem checar as chaves públicas do Google.
- **Cliente OAuth tipo Web** (não Desktop) para o GIS no navegador, com
  `https://<seu-dominio>` nas *origens JavaScript autorizadas*. O cliente
  Desktop que o rclone usa **não serve** para o GIS.
- O servidor expõe `/api/auth/google/config` com o `client_id`; trocar o
  cliente não exige rebuild do app.
- No login existente, renove foto e nome do `id_token` (`coalesce`), senão a
  foto do Google nunca aparece:

```sql
update users set photo_url = coalesce($2, photo_url),
                 name = case when coalesce(name,'') = '' then coalesce($3,'') else name end
where id = $1
```

- Segredos (`GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REDIRECT_URI`)
  vão em `/srv/secrets.env`. Um deploy que reescreve `app.env` não os apaga.

### 2.3 Android: Google **não** faz login dentro do WebView

Dois fatos que custaram tempo:

1. O Google bloqueia fluxo OAuth dentro de WebView.
2. O WebView do Capacitor **não tem o bridge** do Capacitor — plugin que abre
   navegador in-app não ajuda.

A saída foi tirar o login do WebView, sem deep link e sem bridge:

```
App (WebView)
  └─ window.open("https://auth.seudominio.com/api/auth/google/start?flow=<id>")
        └─ host diferente do server.url → Capacitor abre o navegador do sistema
Google → /api/auth/google/callback (troca code por token, valida ID token)
       → marca o flow como pronto e mostra "pode voltar ao app"
App (que ficou consultando /api/auth/google/flow/<id> a cada 2 s)
       → recebe 200 com o cookie de sessão → recarrega
```

- `/start?flow=ID` guarda `state → {flow, exp: 10 min}` em memória; `/callback`
  troca `code` por `id_token` no endpoint de token do Google e guarda
  `flow → {userId, exp: 5 min}`; `/flow/:id` devolve `202` enquanto pendente e
  `200` (com `Set-Cookie`) quando pronto.
- O app se identifica com `appendUserAgent: "MeuApp"` no
  `capacitor.config.json` e escolhe o fluxo por
  `navigator.userAgent.includes("MeuApp")`.
- No navegador comum, o botão continua sendo o GIS de sempre.
- O mapa de chaves/segredos do fluxo é o mesmo do GIS (Web client).

---

## 3. Cache, service worker e o famoso "o deploy não chega"

**Sintoma:** você faz deploy, recarrega, e o usuário (às vezes você mesmo)
continua na versão antiga. O servidor está novo; o navegador não pediu o novo.

**Causa:** a SPA com service worker (PWA) descobre que existe versão nova por
`/index.html` e `/sw.js`. Se esses arquivos caem no cache padrão de 1 hora
(`public, max-age=3600`), o SW antigo continua servindo o bundle antigo. O
mesmo vale para `registerSW.js`, `workbox-*.js` e `manifest.webmanifest`.

**Regra de cabeçalhos para SPA:**

| arquivo | Cache-Control |
|---|---|
| `index.html` e fallback de rota (SPA) | `no-store` |
| `sw.js`, `registerSW.js`, `workbox-*`, `manifest.webmanifest` | `no-cache, no-store, must-revalidate` |
| `/assets/*` (nome com hash do Vite) | `public, max-age=31536000, immutable` |
| demais arquivos públicos | `public, max-age=3600` |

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

**Validar deploy com SW (faça sempre ao testar):** antes de recarregar, tire o
SW e os caches do caminho:

```js
const rs = await navigator.serviceWorker.getRegistrations();
for (const r of rs) await r.unregister();
const ks = await caches.keys();
for (const k of ks) await caches.delete(k);
location.reload();
```

- O cache HTTP do `/api/*` deve ser `no-store` por padrão (dados mudam).
- Um SW que faz cache de API dá dor de cabeça; prefira cache só de assets com
  hash ou network-first.

---

## 4. App Android (Capacitor) apontando para o servidor próprio

- `server.url` = `https://seu-dominio` direto. Assim o WebView carrega o app
  como navegador: mesma origem para `/api`, cookie `httpOnly` persiste entre
  aberturas, sem CORS.
- O app **não** tem `localhost` nem `file://`: tudo que o app faz precisa
  existir no servidor (inclusive login).
- `appendUserAgent` no `capacitor.config.json` é a forma mais barata de o app
  se reconhecer (`MeuApp`) e trocar comportamento (ex.: fluxo Google).
- O login próprio (senha/passkey) funciona dentro do WebView; só o Google
  exige o navegador do sistema (seção 2.3).
- Build com a mesma variável que o resto usa no modo próprio
  (`VITE_DATA_MODE=http pnpm build`) e bump de `versionCode`/`versionName` a
  cada APK; o caminho do debug fica em
  `apps/mobile/android/app/build/outputs/apk/debug/`.

---

## 5. Banco e dados

- **Postgres e Redis nativos no Termux** (fora do container). Dentro do proot,
  `initdb` falha com "wrong ownership" — visão de dono emulado não bate com o
  uid do `postgres`. O kit já configura um banco e um usuário por projeto.
- **Suba o VPS pelo app Termux**, nunca por `adb shell run-as`: processo nascido
  em `runas_app` trava o `initdb` para sempre (sem erro, sem CPU).
- Migração de outro provedor: **arquive tudo antes** (ex.: dump integral do
  Firestore em uma tabela `legacy_docs`), importe só o que falta e **não
  destrua a origem** enquanto a migração não completar um ciclo. O dump serviu
  depois para backfill (fotos de perfil, documentos antigos).
- Evolução de schema: migração idempotente rodada no deploy; jamais altere
  tabela na mão direto no aparelho sem registrar em SQL no repositório.
- Dinheiro em **centavos inteiros** no banco/domínio e formatação só na tela;
  floats acumulam erro e quebram testes de saldo.

---

## 6. Agente de IA dentro do app

O desenho que funcionou e por que cada peça está onde está.

### 6.1 Modelo no servidor, ferramentas no cliente

- O app nunca vê a chave da IA: fala com `/api/eden`, que autentica (cookie),
  valida o pedido, controla o gasto mensal e chama o provedor.
- As **ferramentas rodam no cliente**, contra o estado local (store do app).
  Vantagens: dados não saem do aparelho, funcionam com login do usuário, e o
  servidor não guarda cópia do estado financeiro. Custo: o laço é uma ida e
  volta por rodada de ferramenta e o servidor não faz cache de estado.
- **Nunca confie no cliente para parâmetros caros**: modelo, teto de tokens,
  esforço e `cache_control` são fixados/reconstruídos no servidor. O servidor
  também valida tamanho do corpo, nº de mensagens (ex.: 80), nº de ferramentas
  (40) e tamanho da instrução (20 mil caracteres) antes de chamar o provedor.
- Resultado de ferramenta volta pro modelo como `tool_result` com JSON; o
  bloco `thinking` devolvido pelo provedor precisa voltar **igual** na rodada
  seguinte (assinatura).

### 6.2 Orçamento de IA: reserve → settle

1. Antes de chamar: `reserve(mês, custoMáximoEstimado, limiteMensal)`; se não
   couber, 429 `limite_mensal`.
2. Depois: `settle(mês, reservado, custoReal)` com o `usage` devolvido.
3. Erro com status do provedor não é cobrado; queda no meio do caminho conta a
   reserva inteira.
4. Limite por minuto (token bucket) além do limite mensal.

Isso impede dois pedidos simultâneos de estourarem o teto e dá visibilidade
(`/api/eden/uso`).

### 6.3 Cache de prompt: 3 breakpoints, nesta ordem

O provedor cobra ~10% para ler do cache e ~125% para escrever (TTL ~5 min).
O prefixo cacheado é **ferramentas → instrução → mensagens**. Maximize o
prefixo que não muda:

```ts
// 1) fim das ferramentas
tools: tools.map((t, i) =>
  i === tools.length - 1 ? { ...t, cache_control: { type: "ephemeral" } } : t,
),
// 2) instrução (bloco único ou último bloco do system)
system: [{ type: "text", text: system, cache_control: { type: "ephemeral" } }],
// 3) topo automático: marca o último bloco de mensagem
cache_control: { type: "ephemeral" },
```

- **Instrução estável primeiro, contexto mutável por último**: data de hoje,
  nomes, categorias e caixinhas ficam no fim do texto do system. Se tudo vem
  junto do começo, qualquer mudança (uma categoria nova) invalida as regras
  também.
- A ordem dos `tools` e das mensagens precisa ser determinística, senão o cache
  erra o prefixo na primeira diferença.
- Cada rodada do laço de ferramentas lê do cache a rodada anterior; o que muda
  é só o `tool_result` novo.

### 6.4 Gestão de contexto

- O histórico não vai inteiro pro modelo. Orçamento exemplo: **~24 mil
  caracteres e 24 mensagens** (o servidor recusa >80; a API tem janela).
- Histórico antigo: cada chamada de ferramenta vira um resumo curto (listas
  com até 5 itens, textos com até 160 chars, **descarte campos duplicados**
  como `*Centavos` quando já há o valor formatado).
- O que sai do orçamento vira uma linha resumida por turno:
  `- pergunta → começo da resposta (ferramentas usadas)`. Guardar só a
  pergunta faz o modelo esquecer o que já respondeu.
- Sempre comece a lista por `user`, junte mensagens do mesmo papel e remova
  `assistant` do início — a API exige alternância e início por pessoa.
- A conversa atual inclui um resumo de turnos antigos; o modelo não precisa
  ver o JSON inteiro de ontem.

### 6.5 Laço de ferramentas: paralelo no que é leitura

- Classifique ferramentas em **leitura** (`consultar_*`, `resumo_*`) e
  **escrita** (`adicionar_*`, `editar_*`, `excluir_*`).
- Leituras independentes da mesma rodada rodam com `Promise.all`; escritas
  rodam em ordem, uma de cada vez. Preserve o **índice original** dos
  `tool_result` (a API casa por `tool_use_id`; a ordem da resposta importa).
- Meça `durationMs` por ferramenta e mostre na UI — o usuário vê que “1 etapa”
  levou 0,4 s; e você descobre qual ferramenta está lenta.
- Ferramenta que falha **retornando** `{ erro }`/`{ sucesso: false }` também é
  falha na UI. Não confie só em exceção (`status === "error"`).
- Máximo de rodadas (ex.: 8) para o laço não virar loop infinito; se cortar
  por teto de tokens com `tool_use` no meio, **não execute** a ferramenta
  (argumentos incompletos).

### 6.6 Streaming e resiliência

- Servidor: um modo streaming (SSE) e um modo JSON. O evento `done` carrega o
  mesmo corpo do modo JSON (para o laço continuar igual); o cliente lê `delta`
  para mostrar o texto sendo escrito e `done` para a mensagem final.
- Cliente: **repita** a rodada em falha temporária — erro de rede, 5xx ou
  stream que fecha sem `done`. Repetir é seguro porque ferramentas só rodam
  depois do `done`.
- **Não repita** 4xx (401/429/400) nem quando o usuário abortou. Durante a
  espera, escute o `AbortSignal` para o “Parar” não ficar preso no timer.
- Antes de repetir, limpe o rascunho de texto da tela (`onTextReset`) para o
  texto parcial da tentativa que caiu não se misturar ao da que deu certo.
- Parar: `AbortController` atravessando o fetch; guarde o parcial já escrito
  (com reticência se cortou no meio da palavra) em vez de descartar.
- O servidor limita o tempo por chamada (ex.: 100 s) e registra uso/custo em
  log JSON (`severity`, `event`, `uid`, `usd`).

### 6.7 Ação destrutiva: peça confirmação de verdade

- Tenha uma ferramenta `solicitar_exclusao_*` que **não exclui**: cria um
  pedido de aprovação com o item já resolvido; a tela mostra um cartão com os
  dados e só o clique da pessoa executa a exclusão.
- A instrução do modelo precisa dizer **quando** usar a ferramenta com
  confirmação e quando pode excluir direto — senão ele nunca usa. Ex.:
  > Se a pessoa pediu para excluir algo que você localizou por busca, ou há
  > mais de um parecido, use `solicitar_exclusao_lancamento`; se ela apontou o
  > item com clareza, use `excluir_lancamento`.
- Nunca instrua “nunca diga que a exclusão falhou”; instrua “se falhar,
  explique o motivo e o próximo passo”.
- Na UI, o cartão de confirmação mostra descrição, valor com sinal, data,
  categoria e pagador; botões com hierarquia (Cancelar discreto × Excluir em
  destaque) e um desfecho depois de resolvido.

---

## 7. Operação, backup e diagnóstico

- **restic** no Drive (`RESTIC_REPOSITORY`): dedup + retenção 7/4/6. No
  Android, `restic backup` sai com **código 3** (xattr negado) mesmo salvando —
  trate como sucesso. `--no-xattrs` não existe no restic 0.20 do Termux.
  `prune` só aos domingos.
- **rclone com `client_id` próprio** (OAuth Desktop → publicar app): o
  client_id compartilhado do rclone está com prazo, e o token expira em 7 dias
  se o app não estiver publicado.
- **Cópia de recuperação fora do repositório** (`BACKUP_RECOVERY_REMOTE`):
  senha do restic + `COMO-RESTAURAR.txt`. Aparelho perdido sem isso = backup
  ilegível. O `doctor` acusa se o último snapshot passar de 48 h.
- Logs do app em **JSON por linha** (`severity`, `event`, ...): dá para
  filtrar com `vpsctl logs <nome> | grep evento`; nunca logue chave nem dado
  sensível.
- `doctor` + `curl /__vps/health` + `curl /` + `curl /api/health` +
  `vpsctl backup status` antes de dizer que acabou.
- `vpsctl ls` mostra o estado real (portas, domínios, RAM/disco) — não invente
  porta nem suponha que o app está de pé.

---

## 8. Verificação que pega o que “parece ok”

- **Meça, não ache.** Em vez de “o contraste parece bom”, um teste de contraste
  WCAG nas duas paletas (claro/escuro): tokens `-ink` (texto sobre `soft`),
  `-on` (texto sobre pastel sólido, fixo nos dois temas), `link` separado de
  `action`. O tema escuro exige separar esses papéis, senão um quebra o outro.
- **Área de toque e overflow:** teste a 390 px (ex.: iframe da mesma origem de
  390×844 injetado na página) e procure `scrollWidth > clientWidth`; resolva o
  layout, não esconda o overflow.
- **Acessibilidade estrutural:** um `h1` por tela, botão/link com nome,
  `input` com rótulo, `img` com `alt`, e um atalho “pular para o conteúdo”
  (em app que navega por `#hash`, não mude o hash — mova o foco).
- **Service worker:** desregistrar + limpar caches antes de validar deploy
  (ver seção 3).
- **SSE:** teste de integração com `ReadableStream` falso (deltas, `done`,
  stream truncado, erro no meio) e verifique o reset de rascunho.
- **Ferramentas:** teste cada uma com `createMemoryStore` e um cenário mínimo
  de `LedgerData`; verifique o estado resultado, não o formato do texto.
- **Janela minimizada:** screenshot do navegador automatizado falha; use
  `open -a` para restaurar ou meça o DOM/injete iframe. Não tome ausência de
  screenshot como verificação.
- **Logs do servidor em teste:** `vpsctl logs <nome>` antes de supor.

---

## 9. Checklist para o próximo projeto

1. `vpsctl new <nome> --tipo node` (ou python) → banco e porta alocados.
2. App escuta em `127.0.0.1:$PORT`; `/api/health` responde `{ ok: true }`.
3. Segredos em `/srv/secrets.env` (chmod 600), nunca em `app.env`.
4. SPA + API na mesma origem: fallback de rota, MIME explícito e
   **Cache-Control correto** (HTML/SW `no-store`, assets com hash imutáveis).
5. Sessão: cookie `httpOnly`/`SameSite=Lax`; senha com `scrypt`; passkey
   opcional; provedor externo só como identidade (JWKS + issuer + audience).
6. Login Google: Web client (não Desktop) + origens JS autorizadas; no app
   Android, fluxo pelo navegador do sistema com `EXTRA_HOSTS` + polling.
7. Streaming: SSE com `flush_interval -1` no Caddy (já vem), headers
   `no-cache, no-transform`, `X-Accel-Buffering: no`, evento `error` dentro do
   200 e ping a cada ~25 s.
8. IA (se houver): chave só no servidor; valide corpo/limites; reserve→settle o
   custo; cache com 3 breakpoints (ferramentas → instrução → topo); instrução
   estável antes do contexto mutável; histórico com orçamento e resumo.
9. Ferramentas: leitura em paralelo, escrita em ordem; duração; falha por
   resultado; confirmação para exclusão.
10. Resiliência: retry só para falha temporária (rede/5xx/stream sem `done`); nunca
    4xx nem aborto; limpe o rascunho antes de repetir.
11. `vpsctl expose <nome> <sub>.<dominio>` → HTTPS válido; `vpsctl doctor`.
12. Backup: `vpsctl backup status`; confirme snapshot recente; copie a
    recuperação para fora do repo.
13. Verifique com SW limpo (seção 3) e meça em 390 px e nos dois temas.

---

## 10. Sintoma → causa provável → correção

| sintoma | causa provável | correção |
|---|---|---|
| deploy novo não aparece no celular | SW/HTML guardados com `max-age=3600` | HTML/SW/manifest `no-store`; desregistrar SW ao testar |
| stream aparece só no fim (ou nada) | proxy sem flush / resposta sem `text/event-stream` | Caddy `flush_interval -1` (kit já tem); `Content-Type` e headers certos |
| SSH/API local funciona, público dá 403 | Caddy guard `remote_ip` (só localhost/tailnet) | use o domínio via túnel/Caddy; para host extra use `EXTRA_HOSTS` |
| login Google não abre no app Android | Google bloqueia WebView / host igual não sai do WebView | `auth.<dominio>` em `EXTRA_HOSTS` + `window.open` + polling |
| foto do Google não aparece | só gravada no primeiro login | renovar `photo_url`/`name` do `id_token` a cada login |
| `initdb` trava (0% CPU) | processo nascido em `runas_app` (adb) | suba pelo app Termux; `cat /proc/self/attr/current` |
| `initdb` falha "wrong ownership" | Postgres dentro do proot | Postgres/Redis nativos no Termux (kit já faz) |
| backup "falhou" mas snapshot existe | restic sai com código 3 (xattr) | tratar 3 como sucesso; sem `--no-xattrs` |
| token do Drive expira em 7 dias | app OAuth em testes / client_id do rclone | cliente próprio + **Publicar app** |
| `pedido` 400 no agente | histórico > 80 mensagens ou formato inválido | orçamento de contexto no cliente; validar no servidor |
| agente lento em pergunta com 2 consultas | ferramentas em série | leituras independentes com `Promise.all` |
| agente “esquece” o que respondeu antes | resumo antigo só guarda perguntas | resumo com pergunta → resposta → ferramentas |
| agente insiste em não pedir confirmação | instrução não menciona a ferramenta de aprovação | regra explícita de quando usar `solicitar_exclusao_*` |
| `vpsctl doctor` aponta backup velho | rotina parada / snapshot > 48 h | `vpsctl backup status`, `vpsctl logs …` |

# Exemplo: API + SPA numa porta só

Esqueleto mínimo (sem dependências) do formato que funciona bem atrás de túnel:
um processo Node serve o build do front e a API na **mesma origem**.

## Subir no Fold

```bash
vpsctl new meuapp --tipo node
```

Depois copie estes arquivos para dentro do container:

```bash
# do seu Mac, para o celular
scp -P 8022 server.js package.json start.sh \
  u0_aXXX@<celular>:/data/data/com.termux/files/home/staging/

# no celular, para o container
RF=$PREFIX/var/lib/proot-distro/containers/vps-meuapp/rootfs
cp ~/staging/server.js ~/staging/package.json "$RF/srv/app/"
cp ~/staging/start.sh "$RF/srv/app/" && chmod +x "$RF/srv/app/start.sh"
```

`/srv/app.env` (o `vpsctl new` já cria; ajuste o `START_CMD`):

```
PORT="9001"
DIST_DIR="/srv/www"
START_CMD="node /srv/app/server.js"
```

Build do front (feito no Mac, não no celular):

```bash
pnpm build                     # gera dist/
rsync -av dist/ u0_aXXX@<celular>:~/staging/dist/
# no celular: cp -R ~/staging/dist/. "$RF/srv/www/"
```

Publique e verifique:

```bash
vpsctl restart meuapp
vpsctl expose meuapp app.seudominio.com
curl -s https://app.seudominio.com/api/health    # {"ok":true}
```

## O que trocar

- `server.js`: procure `SUA API AQUI`. O banco do projeto já chega pronto em
  `/etc/vps/banco.env` (`DATABASE_URL`), carregado pelo `start.sh`.
- `start.sh`: deixe como está — é o arquivo que faz os segredos chegarem ao
  processo.
- Segredos nunca no `app.env`: use `/srv/secrets.env` (ver `docs/AGENTES.md`).

# Como contribuir

Obrigado por querer melhorar o kit! Este documento diz como o repositório é
organizado e o que um PR precisa ter para ser aceito sem ida e volta.

Ao participar, você concorda com o [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).
Problemas de segurança seguem o [`SECURITY.md`](SECURITY.md), não uma issue
pública.

## O que dá para contribuir

- **Documentação e receitas**: erros, trechos confusos, novos exemplos em
  `docs/EXEMPLOS.md`, sintomas novos na tabela de diagnóstico.
- **Bugs nos scripts**: `bin/vpsctl`, `bin/vps-lib.sh`, `bin/vps-runner.sh`,
  `install.sh`, `etc/*`, `examples/*`.
- **Melhorias no kit**: comandos novos, suporte a outro tipo de app, mais
  checagens no `vpsctl doctor`, melhorias no painel OLED (`bin/vps-tela.*`).
- **Traduções**: o repositório é em português do Brasil; correções de escrita
  são bem-vindas.

## Antes de abrir um PR

1. **Sintaxe**: rode as checagens que o CI roda:
   ```bash
   for f in install.sh bin/vpsctl bin/vps-lib.sh bin/vps-boot.sh \
            bin/vps-runner.sh etc/provision-project.sh \
            etc/termux-boot-90-vps.sh examples/app-node/start.sh; do
     bash -n "$f"
   done
   python3 -m py_compile bin/vps-tela.py && rm -rf bin/__pycache__
   ```
   (o workflow `.github/workflows/checks.yml` repete isso em cada push/PR).
2. **No aparelho, quando der**: mudanças em `vpsctl`, runner ou Caddy precisam
   de um teste real num Termux — `vpsctl doctor` tem que fechar "tudo certo",
   app responde 200 e, se mexeu no painel, os 4 layouts (capa e dobrável
   aberto) seguem sem corte nem rolagem.
3. **Sem dados pessoais nem segredos**: domínios nos exemplos usam
   `seudominio.com`, IPs/ids reais ficam de fora, e nunca commite
   `global.env`, `app.env`, `secrets.env`, `restic.pass`, tokens ou chaves
   (nem em print de log!). O `.gitignore` já ignora os principais.
4. **Documentação junto**: mudou comportamento? atualize `README.md` e o
   `CHANGELOG.md` (bloco `[Não lançado]` ou o próximo número). Mudança que
   quebra compatibilidade ganha destaque em "Mudado".
5. **Commits** em Conventional Commits, em português, no imperativo e com
   corpo explicando o *porquê* (não o *o quê*). Exemplos:
   `fix(backup): ...`, `feat(tela): ...`, `docs(agentes): ...`.
   Branches `feat/…`, `fix/…`, `docs/…`; merge na `main` com `--no-ff`.
   O histórico é a documentação de decisões do projeto.
6. **PR pequeno e focado**: um assunto por PR. Descreva o problema, o que
   mudou, como testou e o que ficou fora (se ficou).

## Estilo de código

- **Shell**: `#!/data/data/com.termux/files/usr/bin/bash` nos scripts do
  aparelho (é o bash do Termux), `set -euo pipefail`, funções em
  `vps-lib.sh` reutilizadas pelo `vpsctl` e pelo runner, sem dependência nova
  sem necessidade. Prefira `shellcheck` limpo.
- **Python** (painel): só biblioteca padrão; o coletor não pode morrer se uma
  fonte de dados sumir — degrade com `null` e siga.
- **HTML/CSS** do painel: preto puro para OLED, sem dependências externas, sem
  `fetch` para fora do host local. Teste em 360×780, 412×968, 673×841 e
  841×673 (veja `docs/LICOES.md` §8 para dicas de medição).
- **Docs**: português do Brasil, frases diretas, `sintoma → causa → correção`.
  Mantenha o tom de "o que quebrou de verdade" em vez de teoria.

## Fluxo do repositório

- `main` é o que roda no aparelho; o que não foi testado num Termux fica em
  branch até ser.
- Commits em `main` por merge `--no-ff` de branches temáticas.
- Tags `vX.Y.Z` marcam versões que rodaram no aparelho; o `CHANGELOG.md`
  registra cada uma.
- `docs/AGENTES.md` é um contrato para agentes de IA que operam o kit — se
  mudar um invariante, mude o documento junto.

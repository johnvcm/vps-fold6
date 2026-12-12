# Hardware, energia e backends alternativos

Este documento existe para uma pergunta só: **vale trocar o `proot-distro` por
outra coisa?** A resposta curta é *não para produção*, e aqui está o porquê —
com os números dos próprios projetos, não com promessas de fórum.

## 1. Rodar 24/7 sem estufar a bateria

O risco real de um celular como servidor não é CPU: é **energia e temperatura**.
Uma bateria a 100% e 40 °C, parada por meses, degrada rápido (e pode inchar).

Ordem de eficácia, do mais simples ao mais completo:

| Nível | O que fazer | Risco |
|---|---|---|
| 1. Base | Configurações → Bateria → **Proteção da bateria → Máximo** (trava em 80%) | zero |
| 2. Térmica | apoiar o aparelho em dissipador passivo de alumínio / base ventilada; não deixar no sol | zero |
| 3. Bypass | **`pass_through`**: a placa é alimentada pelo carregador e a bateria **para de carregar** (~40–50%) | baixo, exige Shizuku |

### Bypass de verdade (`pass_through`)

É o antigo "Pause USB Power Delivery" do Game Booster, mas fora dos jogos:

```bash
settings put system pass_through 1     # liga (bateria parada, placa alimentada)
settings get system pass_through       # 1 = ligado
```

Precisa de **Shizuku** (sem root) e de um carregador **USB-C PD com PPS** — o
carregador original Samsung 25 W/45 W serve; hubs baratos costumam não repassar
PPS e o bypass não ativa. O app da comunidade que automatiza isso com histerese,
auto-recuperação do Shizuku e autostart é o
[`ONDER1E/usbpdbs`](https://github.com/ONDER1E/usbpdbs) (o `tbp`, em shell, é o
antecessor).

> **Não** é obrigatório. O nível 1 + nível 2 já resolvem 90% do problema; o
> bypass é para quem vai deixar o aparelho ligado na tomada por meses.

### O que o kit já faz

- `vps-runner.sh` chama `termux-wake-lock` (sem ele o Android suspende a CPU).
- `vpsctl doctor` mostra bateria, temperatura (se `termux-api` instalado) e
  avisa acima de 42 °C.
- O README lista o "phantom process killer" e o "Não restrito" do Termux —
  sem isso o Android mata os processos filhos em horas.

## 2. Backends possíveis (e o veredito)

| Backend | Root? | Docker? | Núcleos | Overhead de syscall | Estado |
|---|---|---|---|---|---|
| **proot-distro 5** (padrão do kit) | não | imagens OCI ✅ / daemon ❌ | todos (8) | ~2× no I/O de arquivos | estável, no Termux |
| Termux nativo (sem proot) | não | não | todos | 1× | estável, mas sem isolamento |
| **UML ARM64** (`linux-um-arm64`) | não | `dockerd` + overlay2 | **1 (uniprocessor)** | ~12× (pior que proot) | experimental |
| Root por exploit + chroot | sim, por boot | parcial | todos | 1× | frágil/arriscado |

### UML ARM64 — o que é verdade e o que não é

O projeto [`zalexdev/linux-um-arm64`](https://github.com/zalexdev/linux-um-arm64)
é real e tecnicamente sério: roda um kernel Linux de verdade como processo de
usuário, com `dockerd`/overlay2, `passt` e módulos. Mas os números do próprio
README mostram o trade-off:

| µs/op (mediana, Poco F3) | nativo | proot | UML |
|---|---|---|---|
| `syscall` (getppid) | 0,079 | 0,166 | **2,0** |
| `openat` | 2,5 | 28,0 | **4,5** |
| `fork+exec` | 3196 | **516** | 1187 |

Ou seja: UML ganha no I/O de arquivos (~6× melhor que proot), mas **perde em
syscall puro (~12× pior) e em fork/exec**. Para servir HTTP (muitos syscalls
curtos), isso não é vantagem.

E há três limitações que decidem contra:

1. **É uniprocessor.** O README diz explicitamente que UML é UP e que não há
   controlador `cpuset`. Você perde 7 dos 8 núcleos do Snapdragon 8 Gen 3.
2. **Não é upstream e não é mantido**: "I am not maintaining this and I am not
   planning to shepherd it through review".
3. **Kernel fora da árvore** rodando 24/7 = superfície de bug que ninguém vai
   corrigir. O próprio README lista três bugs graves achados só ao rodar em
   celular (PAC em `fork`, estado FP/SIMD em sinal, `PTRS_PER_PTE`).

**Veredito:** ótimo laboratório, péssimo alicerce para o VPS do dia a dia. E o
motivo original de querer UML — Docker — **deixou de existir**: o `proot-distro`
5 instala imagens OCI direto (`vpsctl new <nome> --imagem <ref>`).

### Root (GhostLock / CVE-2026-43499)

Os repositórios existem (`wxxsfxyzm/GhostLock-Galaxy`,
`BuSung-dev/Root-My-Galaxy-Payloads`) e a CVE é real (rtmutex/futex no kernel).
Mas, ao contrário do que circula:

- A tabela de perfis do `GhostLock-Galaxy` registra **SM-F9560** (variante
  chinesa). O seu é **SM-F956B**; o exploit casa o `uname -r` exato e
  **rejeita kernel não listado**. O próprio README diz que o alvo Snapdragon
  "must be validated separately".
- É root **por boot**: reiniciou, voltou a stock. Para um servidor que precisa
  voltar sozinho depois de atualização/crash, isso é uma regressão.
- Exige patch de segurança anterior a outubro/2026.

**Veredito:** só faz sentido se você aceitar re-root manual a cada reboot e
tiver um perfil de kernel para o seu firmware. Para 24/7, não.

## 3. Se você quiser trocar de backend depois

O kit foi desenhado para que a camada de aplicação não saiba onde roda. Só três
pontos são específicos do Android:

1. `proot-distro login/run` → viraria `systemd-run`, `docker run` ou `chroot`
2. `vps-runner.sh` → viraria systemd ou restart policy do Docker
3. `termux-wake-lock` / Termux:Boot → somem

`app.env`, `srv/app/start.sh`, o `Caddyfile` e os comandos do `vpsctl` são Linux
puro. Migrar para um N100 é trocar essas três peças — não reescrever os apps.

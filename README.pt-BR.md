# Provisionamento de EC2 — Docker + GitHub Self-Hosted Runners + Disco /app

[English](README.md) | 📖 **Português (pt-BR)**

Conjunto de scripts para preparar uma instância **Amazon Linux (2 ou 2023)**
para rodar **GitHub Actions self-hosted runners** com Docker e um disco EBS
dedicado montado em `/app`.

> Use sempre os arquivos **`_v2`**. Os arquivos sem sufixo são os originais,
> mantidos apenas para referência/histórico e **não** devem ser usados
> (têm bugs conhecidos — ver seção "Por que \_v2").

| Script | Função | Como rodar |
|---|---|---|
| `install_docker_v2.sh` | Instala Docker + Docker Compose; coloca `ec2-user` e `github-runner` no grupo `docker` | `bash install_docker_v2.sh` (como **ec2-user**) |
| `install_github_runner_v2.sh` | Instala/Adiciona/Remove runners self-hosted (multi-instância) | `bash install_github_runner_v2.sh` (como **ec2-user**) |
| `mount_ebs_app_v2.sh` | Cria PV/VG/LV (LVM), formata e monta um EBS em `/app` com persistência | `sudo bash mount_ebs_app_v2.sh [/dev/xxx]` |

---

## Pré-requisitos

- Instância **Amazon Linux 2** ou **Amazon Linux 2023** (x86_64 ou arm64/Graviton).
- Logado como **`ec2-user`** com `sudo` disponível.
- Saída de internet para `github.com` e `api.github.com`.
- Para o runner: **URL da organização** e um **token de registro** do GitHub
  (GitHub → Settings → Actions → Runners → *New runner*; o token expira em ~1h).
- Para o `/app`: um **volume EBS adicional** já anexado à instância (ex: `/dev/xvdf`
  ou `/dev/nvme1n1`), **vazio**.

---

## Ordem recomendada de execução

```
1) mount_ebs_app_v2.sh        # opcional, se for usar /app para os jobs
2) install_docker_v2.sh
3) install_github_runner_v2.sh
```

Por que essa ordem: o `install_docker_v2.sh` cria o usuário `github-runner`
(se ainda não existir) e o coloca no grupo `docker`. Quando o runner sobe
depois, já tem acesso ao `docker.sock`.

**A ordem não é obrigatória** — os scripts se protegem mutuamente:
- Se o Docker rodar **depois** do runner, ele adiciona o `github-runner` ao
  grupo `docker` **e reinicia** os serviços `github-runner-*` para aplicar.
- Se o runner rodar **depois** do Docker, ele se autoinclui no grupo `docker`
  e ainda declara `SupplementaryGroups=docker` no serviço systemd.

---

## 1. `mount_ebs_app_v2.sh` — disco EBS em /app

```bash
sudo bash mount_ebs_app_v2.sh            # lista discos vazios/seguros
sudo bash mount_ebs_app_v2.sh /dev/xvdf  # ou informe o device direto
```

O que faz: instala `lvm2`/`xfsprogs` se faltar → cria PV → VG `vg_app` →
LV `lv_app` (100% do espaço) → formata `xfs` → monta em `/app` → adiciona ao
`/etc/fstab` (`nofail`) e **valida remontando pelo mountpoint** (com rollback
do fstab se falhar).

Proteções de segurança:
- O **disco do sistema operacional** nunca aparece na lista e é **bloqueado**.
- Discos **montados** ou **com partições** não são listados; usá-los exige
  digitar o caminho exato do device para confirmar.
- Idempotente: rodar de novo no mesmo disco reaproveita PV/VG/LV/FS/fstab.

---

## 2. `install_docker_v2.sh` — Docker + Compose

```bash
bash install_docker_v2.sh
```

O que faz: detecta AL2/AL2023, instala Docker pelo gerenciador correto,
instala o plugin **Docker Compose** (versão fixada, arquitetura detectada
automaticamente x86_64/arm64), habilita/inicia o serviço, e **garante** que
`ec2-user` e `github-runner` estejam no grupo `docker` (criando o usuário
`github-runner` se necessário e reiniciando runners ativos).

> Após a primeira execução, para usar `docker` sem `sudo` na sessão atual:
> `newgrp docker` ou logout/login.

---

## 3. `install_github_runner_v2.sh` — runners self-hosted

```bash
bash install_github_runner_v2.sh
```

Menu interativo:

| Opção | Ação |
|---|---|
| **1) Instalar** | Provisiona do zero. Pergunta org URL, token, diretório base, **quantas instâncias**, prefixo, labels e grupo. Baixa **sempre a última versão** do runner (API do GitHub; fallback fixo se a API falhar). |
| **2) Adicionar instâncias** | Lista os runners já rodando e pergunta **quantos novos** adicionar. Continua a numeração sem colidir (`<prefixo>-runner-N`). |
| **3) Remover** | Para o serviço → desabilita → remove o unit → desregistra no GitHub (precisa de um token de remoção) → apaga o diretório. Permite remover todos ou selecionar. |
| **4) Listar** | Mostra os serviços `github-runner-*` com estado `active/enabled`. |

Detalhes:
- O runner roda como o usuário **`github-runner`** (nunca root).
- Cada instância vira um serviço systemd `github-runner-<prefixo>-runner-<N>`.
- Diretório base default: `/home/github-runner/github-runners`
  (informe **o mesmo** base nas opções 2 e 3 se tiver customizado na 1).
- O token de registro do GitHub vale ~1h e é reutilizável para várias
  instâncias dentro desse período.

### Comandos úteis (pós-instalação)

```bash
systemctl status  github-runner-<nome>
sudo systemctl restart github-runner-<nome>
journalctl -u github-runner-<nome> -f
sudo su - github-runner
```

---

## ⚠️ Nota de segurança importante

O usuário `github-runner` recebe **`sudo NOPASSWD:ALL`** e entra no grupo
**`docker`**. Na prática isso equivale a **root** para qualquer job que rode
no runner. É aceitável para runners de repositórios/organização **confiáveis**,
mas é **risco crítico** se algum dia rodar workflow de Pull Request de
repositório público/externo. Reveja o `sudoers` (`/etc/sudoers.d/github-runner`)
restringindo comandos caso esse cenário se aplique.

---

## Por que `_v2` (resumo das correções sobre os originais)

**Docker:** detecção de arquitetura para o Compose (não quebra mais em
Graviton); leitura segura do `/etc/os-release` sob `set -u`; passou a
**garantir** o `github-runner` no grupo `docker` independente da ordem.

**Runner:** versão resolvida dinamicamente (sempre a mais nova);
`KillMode=mixed` (não deixa `Runner.Listener` órfão no stop/restart);
detecção de arquitetura; `sudo -H`; expansão de array segura no bash 4.2
(AL2); **novo menu "Adicionar instâncias"**; integração automática com o
grupo `docker`.

**Mount EBS:** o disco do SO/discos em uso não são mais oferecidos
(evita destruir a instância); a persistência do `/etc/fstab` é **validada
de fato** (com rollback); `udevadm settle` evita corrida ao formatar;
instala `xfsprogs`; idempotência do fstab robusta (ignora comentários).

> Os `_v2` foram validados com `bash -n` e smoke tests das partes puras
> (parser de versão, cálculo de índice, idempotência do fstab). Os fluxos
> que dependem de `sudo`/`systemd`/`lvm` precisam ser testados numa EC2 real
> antes de promover para produção.

#!/bin/bash
###############################################################################
# Script: install_docker_v2.sh
# Descricao: Instala Docker + Docker Compose em Amazon Linux
#            Adiciona ec2-user e github-runner ao grupo docker
# Uso: bash install_docker_v2.sh   (como ec2-user)
#
# v2 - Correcoes em relacao ao install_docker.sh original:
#   - Deteccao de arquitetura para o binario do Docker Compose
#     (suporta x86_64 e arm64/Graviton; o original era fixo em x86_64)
#   - Leitura segura do /etc/os-release sob 'set -u' (evita erro de
#     "unbound variable" e evita poluir o shell com as variaveis do arquivo)
#   - GARANTE github-runner no grupo docker independente da ordem: cria o
#     usuario se nao existir e reinicia runners ativos para aplicar o grupo
###############################################################################

set -euo pipefail

###############################################################################
# Bloqueia execucao como root
###############################################################################
if [[ $EUID -eq 0 ]]; then
  echo "ERRO: NAO execute como root. Execute como ec2-user: bash $0"
  exit 1
fi

###############################################################################
# Detecta Amazon Linux 2 ou 2023
###############################################################################
detect_al_version() {
  if [[ -f /etc/os-release ]]; then
    local os_id os_ver
    os_id=$(. /etc/os-release; echo "${ID:-}")
    os_ver=$(. /etc/os-release; echo "${VERSION_ID:-}")
    if [[ "$os_id" == "amzn" ]]; then
      echo "${os_ver:-unknown}"
    else
      echo "unknown"
    fi
  else
    echo "unknown"
  fi
}

AL_VERSION=$(detect_al_version)
echo ""
echo "============================================="
echo "  Docker - Instalacao em Amazon Linux"
echo "  (Amazon Linux ${AL_VERSION})"
echo "  (executando como: $(whoami))"
echo "============================================="
echo ""

###############################################################################
# Instala Docker
###############################################################################
if command -v docker &>/dev/null; then
  echo ">>> Docker ja esta instalado: $(docker --version)"
  echo ""
  read -rp "Deseja reinstalar/atualizar? (s/N): " REINSTALL
  if [[ "$REINSTALL" != "s" && "$REINSTALL" != "S" ]]; then
    echo "Pulando instalacao do Docker."
    DOCKER_INSTALLED=true
  else
    DOCKER_INSTALLED=false
  fi
else
  DOCKER_INSTALLED=false
fi

if [[ "$DOCKER_INSTALLED" == false ]]; then
  echo ">>> Instalando Docker ..."

  case "$AL_VERSION" in
    2)
      # Amazon Linux 2
      sudo yum update -y
      sudo amazon-linux-extras install docker -y
      ;;
    2023|2023.*)
      # Amazon Linux 2023
      sudo dnf update -y
      sudo dnf install -y docker
      ;;
    *)
      echo "AVISO: Versao do Amazon Linux nao identificada. Tentando dnf ..."
      if command -v dnf &>/dev/null; then
        sudo dnf install -y docker
      elif command -v yum &>/dev/null; then
        sudo yum install -y docker
      else
        echo "ERRO: Gerenciador de pacotes nao encontrado."
        exit 1
      fi
      ;;
  esac

  echo ">>> Docker instalado: $(docker --version)"
fi

###############################################################################
# Instala Docker Compose plugin
###############################################################################
echo ""
if docker compose version &>/dev/null; then
  echo ">>> Docker Compose ja instalado: $(docker compose version)"
else
  echo ">>> Instalando Docker Compose plugin ..."

  COMPOSE_VERSION="v2.32.4"
  case "$(uname -m)" in
    x86_64)         COMPOSE_ARCH="x86_64" ;;
    aarch64|arm64)  COMPOSE_ARCH="aarch64" ;;
    *)
      echo "ERRO: Arquitetura $(uname -m) nao suportada para Docker Compose."
      exit 1
      ;;
  esac
  COMPOSE_URL="https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-${COMPOSE_ARCH}"
  DOCKER_CLI_PLUGINS="/usr/local/lib/docker/cli-plugins"

  sudo mkdir -p "$DOCKER_CLI_PLUGINS"
  sudo curl -fSL -o "${DOCKER_CLI_PLUGINS}/docker-compose" "$COMPOSE_URL"
  sudo chmod +x "${DOCKER_CLI_PLUGINS}/docker-compose"

  echo ">>> Docker Compose instalado: $(docker compose version)"
fi

###############################################################################
# Habilita e inicia o servico Docker
###############################################################################
echo ""
echo ">>> Habilitando e iniciando Docker ..."
sudo systemctl enable docker.service
sudo systemctl start docker.service

sleep 2
if systemctl is-active --quiet docker.service; then
  echo ">>> Docker esta ATIVO."
else
  echo "ERRO: Docker nao iniciou. Verificando logs ..."
  sudo journalctl -u docker.service -n 30 --no-pager || true
  exit 1
fi

###############################################################################
# Adiciona usuarios ao grupo docker
###############################################################################
echo ""
echo ">>> Configurando grupo docker ..."

# ec2-user (usuario atual)
CURRENT_USER="$(whoami)"
if id -nG "$CURRENT_USER" | grep -qw docker; then
  echo "  $CURRENT_USER ja esta no grupo docker."
else
  echo "  Adicionando $CURRENT_USER ao grupo docker ..."
  sudo usermod -aG docker "$CURRENT_USER"
fi

# github-runner: GARANTIDO no grupo docker, independente da ordem de
# execucao. Os jobs do runner rodam como github-runner (NAO ec2-user),
# entao e esse usuario que precisa de acesso ao docker.sock.
RUNNER_USER="github-runner"

# Cria o usuario se ainda nao existir (mesmos parametros do script do
# runner: home + shell, senha travada). Idempotente: o install do runner
# detecta que ja existe e segue normalmente.
if ! id "$RUNNER_USER" &>/dev/null; then
  echo "  Usuario $RUNNER_USER nao existe. Criando ..."
  sudo useradd -m -s /bin/bash "$RUNNER_USER"
  sudo passwd -l "$RUNNER_USER" &>/dev/null || true
fi

if id -nG "$RUNNER_USER" | grep -qw docker; then
  echo "  $RUNNER_USER ja esta no grupo docker."
else
  echo "  Adicionando $RUNNER_USER ao grupo docker ..."
  sudo usermod -aG docker "$RUNNER_USER"
fi

# Se ja houver runners rodando, eles NAO pegam o grupo novo ate reiniciar
# (o processo mantem os grupos que tinha ao subir). Reinicia para aplicar.
RUNNER_SERVICES=$(systemctl list-unit-files --type=service --no-legend 2>/dev/null \
  | awk '/^github-runner-/ {print $1}' || true)
if [[ -n "$RUNNER_SERVICES" ]]; then
  echo ""
  echo "  Runners existentes detectados. Reiniciando para aplicar o grupo docker:"
  while IFS= read -r svc; do
    [[ -z "$svc" ]] && continue
    echo "    >>> systemctl restart $svc"
    sudo systemctl restart "$svc" || echo "    AVISO: falha ao reiniciar $svc"
  done <<< "$RUNNER_SERVICES"
fi

###############################################################################
# Resumo
###############################################################################
echo ""
echo "============================================="
echo "  INSTALACAO CONCLUIDA"
echo "============================================="
echo ""
echo "  Docker:          $(docker --version)"
echo "  Docker Compose:  $(docker compose version 2>/dev/null || echo 'N/A')"
echo "  Servico:         $(systemctl is-active docker.service)"
echo "  Boot:            $(systemctl is-enabled docker.service)"
echo ""
echo "  Grupo docker:    $(getent group docker | cut -d: -f4)"
echo ""
echo "  IMPORTANTE: Para usar docker sem sudo na sessao atual,"
echo "  faca logout/login ou execute:"
echo ""
echo "    newgrp docker"
echo ""
echo "  Teste com: docker run hello-world"
echo ""

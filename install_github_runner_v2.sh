#!/bin/bash
###############################################################################
# Script: install_github_runner_v2.sh
# Descricao: Instala/Adiciona/Remove GitHub Actions Self-Hosted Runner
#            em Amazon Linux. Suporta multiplas instancias no mesmo servidor.
#            Executa como ec2-user, cria usuario github-runner sem senha
#            com NOPASSWD no sudoers, e roda o runner nesse usuario.
# Uso: bash install_github_runner_v2.sh   (como ec2-user)
#
# v2 - Mudancas em relacao ao original (install_github_runner 3.sh):
#   - Versao do runner resolvida dinamicamente via API do GitHub
#     (releases/latest); cai em RUNNER_VERSION_FALLBACK se a API falhar.
#   - Deteccao de arquitetura (x64 / arm64) - original era fixo em x64.
#   - systemd: KillMode=mixed (evita Runner.Listener orfao no stop/restart).
#   - Expansao segura de arrays sob 'set -u' (bash 4.2 do Amazon Linux 2).
#   - run_as_runner usa 'sudo -H' (HOME correto do github-runner).
#   - EXEC_SCRIPT agora e 'local'; config usa --replace.
#   - NOVO menu: "Adicionar instancias" - lista os runners ativos e
#     pergunta quantos novos criar, continuando a numeracao sem colidir.
###############################################################################

set -euo pipefail

RUNNER_VERSION_FALLBACK="2.334.0"   # usado apenas se a API do GitHub falhar
RUNNER_USER="github-runner"

# Resolvidos em prepare_download():
RUNNER_VERSION=""
RUNNER_PLATFORM=""
RUNNER_TAR=""
RUNNER_URL=""
DOWNLOAD_PATH=""

###############################################################################
# Bloqueia execucao como root (o runner recusa rodar como root)
###############################################################################
if [[ $EUID -eq 0 ]]; then
  echo "ERRO: NAO execute este script como root."
  echo "Execute como ec2-user: bash $0"
  exit 1
fi

###############################################################################
# Helpers genericos
###############################################################################
header() {
  echo ""
  echo "============================================="
  echo "  $1"
  echo "============================================="
  echo ""
}

list_runner_services() {
  systemctl list-unit-files --type=service --no-legend 2>/dev/null \
    | awk '/^github-runner-/ {print $1}' || true
}

###############################################################################
# Funcao: retorna o home do github-runner de forma segura
###############################################################################
get_runner_home() {
  local home
  home=$(getent passwd "$RUNNER_USER" 2>/dev/null | cut -d: -f6)
  if [[ -z "$home" ]]; then
    echo "/home/${RUNNER_USER}"
  else
    echo "$home"
  fi
}

###############################################################################
# Funcao: detecta plataforma e resolve a ultima versao do runner no GitHub.
#         Define RUNNER_VERSION / RUNNER_PLATFORM / RUNNER_TAR / RUNNER_URL
#         e baixa o tarball para /tmp (DOWNLOAD_PATH).
###############################################################################
prepare_download() {
  # Arquitetura
  case "$(uname -m)" in
    x86_64)         RUNNER_PLATFORM="x64" ;;
    aarch64|arm64)  RUNNER_PLATFORM="arm64" ;;
    armv7l|armhf)   RUNNER_PLATFORM="arm" ;;
    *)
      echo "ERRO: Arquitetura $(uname -m) nao suportada pelo runner."
      exit 1
      ;;
  esac

  # Ultima versao via API do GitHub (sem depender de jq)
  echo ">>> Consultando a ultima versao do runner no GitHub ..."
  local api ver
  api=$(curl -fsSL -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/actions/runner/releases/latest" 2>/dev/null || true)
  # Parser robusto sem jq: divide por aspas; o valor de tag_name e o campo
  # logo apos "tag_name". 'exit' garante que pegamos a PRIMEIRA ocorrencia.
  ver=$(printf '%s\n' "$api" | awk -F'"' '
    { for (i = 1; i < NF; i++)
        if ($i == "tag_name") { v = $(i+2); sub(/^v/, "", v); print v; exit } }')

  if [[ -z "$ver" ]]; then
    ver="$RUNNER_VERSION_FALLBACK"
    echo ">>> AVISO: nao foi possivel consultar a API do GitHub."
    echo ">>>        Usando versao de fallback: v${ver}"
  else
    echo ">>> Ultima versao disponivel: v${ver}"
  fi

  RUNNER_VERSION="$ver"
  RUNNER_TAR="actions-runner-linux-${RUNNER_PLATFORM}-${RUNNER_VERSION}.tar.gz"
  RUNNER_URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${RUNNER_TAR}"
  DOWNLOAD_PATH="/tmp/${RUNNER_TAR}"

  if [[ -f "$DOWNLOAD_PATH" ]]; then
    echo ">>> Pacote ja existe em $DOWNLOAD_PATH. Reutilizando."
  else
    echo ">>> Baixando GitHub Actions Runner v${RUNNER_VERSION} (${RUNNER_PLATFORM}) ..."
    curl -fSL -o "$DOWNLOAD_PATH" "$RUNNER_URL"
  fi
}

###############################################################################
# Funcao: cria usuario github-runner sem senha + sudoers NOPASSWD
###############################################################################
ensure_runner_user() {
  if ! id "$RUNNER_USER" &>/dev/null; then
    echo ">>> Criando usuario $RUNNER_USER (sem senha) ..."
    sudo useradd -m -s /bin/bash "$RUNNER_USER"
    sudo passwd -l "$RUNNER_USER" &>/dev/null || true
  else
    echo ">>> Usuario $RUNNER_USER ja existe."
  fi

  local SUDOERS_FILE="/etc/sudoers.d/github-runner"
  if [[ ! -f "$SUDOERS_FILE" ]]; then
    echo ">>> Configurando sudoers NOPASSWD para $RUNNER_USER ..."
    sudo tee "$SUDOERS_FILE" > /dev/null <<EOF
# GitHub Actions Runner - sudo sem senha
${RUNNER_USER} ALL=(ALL) NOPASSWD:ALL
EOF
    sudo chmod 0440 "$SUDOERS_FILE"
    if ! sudo visudo -cf "$SUDOERS_FILE" &>/dev/null; then
      echo "ERRO: Arquivo sudoers invalido. Removendo ..."
      sudo rm -f "$SUDOERS_FILE"
      exit 1
    fi
    echo ">>> Sudoers configurado com sucesso."
  else
    echo ">>> Sudoers para $RUNNER_USER ja existe."
  fi

  local CURRENT_USER
  CURRENT_USER="$(whoami)"
  local EC2_SUDOERS="/etc/sudoers.d/${CURRENT_USER}-to-${RUNNER_USER}"
  if [[ ! -f "$EC2_SUDOERS" ]]; then
    echo ">>> Permitindo ${CURRENT_USER} executar como $RUNNER_USER sem senha ..."
    sudo tee "$EC2_SUDOERS" > /dev/null <<EOF
# Permite ${CURRENT_USER} rodar comandos como ${RUNNER_USER}
${CURRENT_USER} ALL=(${RUNNER_USER}) NOPASSWD:ALL
EOF
    sudo chmod 0440 "$EC2_SUDOERS"
    if ! sudo visudo -cf "$EC2_SUDOERS" &>/dev/null; then
      echo "ERRO: Arquivo sudoers invalido. Removendo ..."
      sudo rm -f "$EC2_SUDOERS"
      exit 1
    fi
  fi

  # Se o Docker estiver instalado, garante que o github-runner esteja no
  # grupo 'docker' (jobs rodam como github-runner, NAO como ec2-user).
  # Resolve o caso em que o Docker foi instalado antes deste usuario existir.
  if getent group docker &>/dev/null; then
    if id -nG "$RUNNER_USER" 2>/dev/null | grep -qw docker; then
      echo ">>> $RUNNER_USER ja esta no grupo docker."
    else
      echo ">>> Adicionando $RUNNER_USER ao grupo docker ..."
      sudo usermod -aG docker "$RUNNER_USER"
    fi
  else
    echo ">>> Grupo 'docker' nao existe (Docker nao instalado?)."
    echo ">>> Se for usar Docker nos jobs, rode o install_docker_v2.sh"
    echo ">>> e depois reinicie os runners: sudo systemctl restart 'github-runner-*'"
  fi
}

###############################################################################
# Funcao: executa comando como github-runner (HOME correto, sem pedir senha)
###############################################################################
run_as_runner() {
  sudo -H -u "$RUNNER_USER" -- bash -c "$1"
}

###############################################################################
# Funcao: instala dependencias (ec2-user tem sudo NOPASSWD)
###############################################################################
install_deps() {
  echo ""
  echo ">>> Instalando dependencias ..."
  if command -v dnf &>/dev/null; then
    sudo dnf install -y curl tar gzip libicu jq || true
  elif command -v yum &>/dev/null; then
    sudo yum install -y curl tar gzip libicu jq || true
  fi
}

###############################################################################
# Funcao: maior indice ja usado para um prefixo no diretorio base
#         (ex: prefixo "ip-10-0-0-1" -> procura ip-10-0-0-1-runner-N)
###############################################################################
max_instance_index() {
  local base="$1" prefix="$2" max=0 d n
  shopt -s nullglob
  for d in "${base}/${prefix}-runner-"*/; do
    d="${d%/}"
    n="${d##*-runner-}"
    if [[ "$n" =~ ^[0-9]+$ ]] && (( n > max )); then
      max="$n"
    fi
  done
  shopt -u nullglob
  printf '%s' "$max"
}

###############################################################################
# Funcao: configura UMA instancia (extrai, registra, cria/inicia o servico)
# Args: nome  dir  org_url  token  grupo  labels
###############################################################################
configure_instance() {
  local INSTANCE_NAME="$1"
  local INSTANCE_DIR="$2"
  local ORG_URL="$3"
  local TOKEN="$4"
  local GROUP="$5"
  local LABELS="$6"

  echo "---------------------------------------------"
  echo "  Instancia:  $INSTANCE_NAME"
  echo "  Diretorio:  $INSTANCE_DIR"
  echo "---------------------------------------------"

  if [[ -d "$INSTANCE_DIR" && -f "$INSTANCE_DIR/.runner" ]]; then
    echo "  AVISO: Instancia ja configurada. Pulando."
    echo ""
    return 0
  fi

  sudo mkdir -p "$INSTANCE_DIR"
  sudo chown "${RUNNER_USER}:${RUNNER_USER}" "$INSTANCE_DIR"

  echo "  >>> Extraindo runner ..."
  run_as_runner "tar xzf '${DOWNLOAD_PATH}' -C '${INSTANCE_DIR}'"

  echo "  >>> Ajustando permissoes ..."
  sudo chmod +x "${INSTANCE_DIR}"/*.sh 2>/dev/null || true
  sudo chmod +x "${INSTANCE_DIR}"/bin/* 2>/dev/null || true

  local EXEC_SCRIPT="${INSTANCE_DIR}/run.sh"
  if [[ ! -f "$EXEC_SCRIPT" ]]; then
    echo "  ERRO: run.sh nao encontrado em $INSTANCE_DIR"
    ls -la "$INSTANCE_DIR"
    exit 1
  fi

  echo "  >>> Configurando runner (como $RUNNER_USER) ..."
  local CONFIGURE_CMD="${INSTANCE_DIR}/config.sh --unattended"
  CONFIGURE_CMD+=" --url '${ORG_URL}'"
  CONFIGURE_CMD+=" --token '${TOKEN}'"
  CONFIGURE_CMD+=" --name '${INSTANCE_NAME}'"
  CONFIGURE_CMD+=" --runnergroup '${GROUP}'"
  CONFIGURE_CMD+=" --work '${INSTANCE_DIR}/_work'"
  CONFIGURE_CMD+=" --replace"
  if [[ -n "$LABELS" ]]; then
    CONFIGURE_CMD+=" --labels '${LABELS}'"
  fi
  run_as_runner "$CONFIGURE_CMD"

  local SERVICE_NAME="github-runner-${INSTANCE_NAME}"
  local SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

  # Inclui o grupo docker no servico apenas se o grupo existir
  # (SupplementaryGroups com grupo inexistente impede o servico de subir).
  local DOCKER_GROUP_LINE=""
  if getent group docker &>/dev/null; then
    DOCKER_GROUP_LINE="SupplementaryGroups=docker"
  fi

  echo "  >>> Criando servico systemd: ${SERVICE_NAME} ..."
  sudo tee "$SERVICE_FILE" > /dev/null <<UNIT
[Unit]
Description=GitHub Actions Runner (${INSTANCE_NAME})
After=network.target network-online.target
Wants=network-online.target

[Service]
ExecStart=/bin/bash ${EXEC_SCRIPT}
User=${RUNNER_USER}
Group=${RUNNER_USER}
${DOCKER_GROUP_LINE}
WorkingDirectory=${INSTANCE_DIR}
KillMode=mixed
KillSignal=SIGTERM
TimeoutStopSec=5min
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

  echo "  >>> Habilitando e iniciando servico ..."
  sudo systemctl daemon-reload
  sudo systemctl enable "${SERVICE_NAME}.service"
  sudo systemctl start "${SERVICE_NAME}.service"

  sleep 2
  if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
    echo "  Instancia $INSTANCE_NAME ATIVA e rodando!"
  else
    echo "  AVISO: Servico nao iniciou. Verificando logs ..."
    sudo journalctl -u "${SERVICE_NAME}.service" -n 20 --no-pager || true
  fi
  echo ""
}

###############################################################################
# Funcao: coleta parametros comuns de registro (org, token, dirs, labels...)
# Define as globais: ORG_URL RUNNER_TOKEN BASE_DIR RUNNER_PREFIX
#                     RUNNER_LABELS RUNNER_GROUP
###############################################################################
ask_registration_params() {
  local default_base="$1"

  read -rp "URL da organizacao (ex: https://github.com/minha-org): " ORG_URL
  if [[ -z "$ORG_URL" ]]; then
    echo "ERRO: URL da organizacao e obrigatoria."
    exit 1
  fi

  read -rp "Token de registro do runner: " RUNNER_TOKEN
  if [[ -z "$RUNNER_TOKEN" ]]; then
    echo "ERRO: Token e obrigatorio."
    exit 1
  fi

  read -rp "Diretorio base para os runners [${default_base}]: " BASE_DIR
  BASE_DIR="${BASE_DIR:-${default_base}}"

  read -rp "Prefixo do nome do runner [$(hostname)]: " RUNNER_PREFIX
  RUNNER_PREFIX="${RUNNER_PREFIX:-$(hostname)}"

  read -rp "Labels adicionais (separados por virgula, ou Enter para pular): " RUNNER_LABELS
  RUNNER_LABELS="${RUNNER_LABELS:-}"

  read -rp "Grupo do runner (Enter para default): " RUNNER_GROUP
  RUNNER_GROUP="${RUNNER_GROUP:-Default}"
}

###############################################################################
# Funcao: instala runners (do zero)
###############################################################################
install_runners() {
  header "GitHub Actions Runner - Instalacao"

  install_deps
  ensure_runner_user

  local RUNNER_HOME DEFAULT_BASE
  RUNNER_HOME="$(get_runner_home)"
  DEFAULT_BASE="${RUNNER_HOME}/github-runners"

  ask_registration_params "$DEFAULT_BASE"

  local NUM_INSTANCES
  read -rp "Quantas instancias do runner deseja criar? [1]: " NUM_INSTANCES
  NUM_INSTANCES="${NUM_INSTANCES:-1}"
  if ! [[ "$NUM_INSTANCES" =~ ^[0-9]+$ ]] || [[ "$NUM_INSTANCES" -lt 1 ]]; then
    echo "ERRO: Numero de instancias invalido."
    exit 1
  fi

  sudo mkdir -p "$BASE_DIR"
  sudo chown "${RUNNER_USER}:${RUNNER_USER}" "$BASE_DIR"

  prepare_download

  header "Criando $NUM_INSTANCES instancia(s) do runner"

  local i INSTANCE_NAME INSTANCE_DIR
  for i in $(seq 1 "$NUM_INSTANCES"); do
    INSTANCE_NAME="${RUNNER_PREFIX}-runner-${i}"
    INSTANCE_DIR="${BASE_DIR}/${INSTANCE_NAME}"
    configure_instance "$INSTANCE_NAME" "$INSTANCE_DIR" \
      "$ORG_URL" "$RUNNER_TOKEN" "$RUNNER_GROUP" "$RUNNER_LABELS"
  done

  header "INSTALACAO CONCLUIDA"
  echo "Organizacao:     $ORG_URL"
  echo "Diretorio base:  $BASE_DIR"
  echo "Usuario runner:  $RUNNER_USER"
  echo "Versao runner:   v${RUNNER_VERSION} (${RUNNER_PLATFORM})"
  echo "Instancias:      $NUM_INSTANCES"
  echo ""
  echo "--- Status dos servicos ---"
  echo ""
  for i in $(seq 1 "$NUM_INSTANCES"); do
    INSTANCE_NAME="${RUNNER_PREFIX}-runner-${i}"
    printf "  %-35s %s\n" "$INSTANCE_NAME" \
      "$(systemctl is-active "github-runner-${INSTANCE_NAME}.service" 2>/dev/null || echo 'N/A')"
  done
  echo ""
}

###############################################################################
# Funcao: adiciona novas instancias a um servidor que ja tem runners
###############################################################################
add_instances() {
  header "GitHub Actions Runner - Adicionar Instancias"

  if ! id "$RUNNER_USER" &>/dev/null; then
    echo "ERRO: Usuario $RUNNER_USER nao existe."
    echo "Use a opcao 1 (Instalar) primeiro."
    return
  fi

  local SERVICES COUNT
  SERVICES="$(list_runner_services)"
  if [[ -n "$SERVICES" ]]; then
    COUNT=$(printf '%s\n' "$SERVICES" | grep -c . || true)
    echo "Runners atualmente instalados neste servidor (${COUNT}):"
    echo ""
    while IFS= read -r svc; do
      [[ -z "$svc" ]] && continue
      printf "  - %-45s %s\n" "$svc" \
        "$(systemctl is-active "$svc" 2>/dev/null || echo 'inactive')"
    done <<< "$SERVICES"
  else
    COUNT=0
    echo "Nenhum runner instalado ainda neste servidor."
  fi
  echo ""

  install_deps
  ensure_runner_user

  local RUNNER_HOME DEFAULT_BASE
  RUNNER_HOME="$(get_runner_home)"
  DEFAULT_BASE="${RUNNER_HOME}/github-runners"

  ask_registration_params "$DEFAULT_BASE"

  local START
  START=$(( $(max_instance_index "$BASE_DIR" "$RUNNER_PREFIX") + 1 ))

  echo ""
  echo "Maior indice existente para o prefixo '${RUNNER_PREFIX}' em ${BASE_DIR}:"
  echo "  proxima instancia comecara em: ${RUNNER_PREFIX}-runner-${START}"
  echo ""

  local ADD_N
  read -rp "Quantas NOVAS instancias deseja adicionar? [1]: " ADD_N
  ADD_N="${ADD_N:-1}"
  if ! [[ "$ADD_N" =~ ^[0-9]+$ ]] || (( ADD_N < 1 )); then
    echo "ERRO: Numero de instancias invalido."
    exit 1
  fi

  sudo mkdir -p "$BASE_DIR"
  sudo chown "${RUNNER_USER}:${RUNNER_USER}" "$BASE_DIR"

  prepare_download

  header "Adicionando $ADD_N instancia(s) (indice inicial: $START)"

  local k i INSTANCE_NAME INSTANCE_DIR
  for (( k=0; k<ADD_N; k++ )); do
    i=$(( START + k ))
    INSTANCE_NAME="${RUNNER_PREFIX}-runner-${i}"
    INSTANCE_DIR="${BASE_DIR}/${INSTANCE_NAME}"
    configure_instance "$INSTANCE_NAME" "$INSTANCE_DIR" \
      "$ORG_URL" "$RUNNER_TOKEN" "$RUNNER_GROUP" "$RUNNER_LABELS"
  done

  header "ADICAO CONCLUIDA"
  echo "Foram adicionadas $ADD_N instancia(s). Total de runners no servidor:"
  echo ""
  list_runner_services | nl -ba || true
  echo ""
}

###############################################################################
# Funcao: remove runners existentes
###############################################################################
remove_runners() {
  header "GitHub Actions Runner - Remocao"

  if ! id "$RUNNER_USER" &>/dev/null; then
    echo "ERRO: Usuario $RUNNER_USER nao encontrado."
    echo "Nenhum runner foi instalado por este script."
    return
  fi

  local RUNNER_HOME DEFAULT_BASE
  RUNNER_HOME="$(get_runner_home)"
  DEFAULT_BASE="${RUNNER_HOME}/github-runners"

  local SERVICES
  SERVICES="$(list_runner_services)"
  if [[ -n "$SERVICES" ]]; then
    echo "Runners encontrados via systemd:"
    echo ""
    echo "$SERVICES" | nl -ba
    echo ""
  else
    echo "Nenhum runner encontrado via systemd."
    echo ""
  fi

  local REMOVE_TOKEN
  read -rp "Token para desregistrar os runners do GitHub: " REMOVE_TOKEN
  if [[ -z "$REMOVE_TOKEN" ]]; then
    echo "ERRO: Token e obrigatorio para desregistrar."
    exit 1
  fi

  local BASE_DIR
  read -rp "Diretorio base dos runners [${DEFAULT_BASE}]: " BASE_DIR
  BASE_DIR="${BASE_DIR:-${DEFAULT_BASE}}"

  if [[ ! -d "$BASE_DIR" ]]; then
    echo "Diretorio $BASE_DIR nao encontrado. Nada a remover."
    return
  fi

  echo ""
  echo "Selecione o que deseja remover:"
  echo "  1) Todos os runners"
  echo "  2) Escolher quais remover"
  local REMOVE_OPTION
  read -rp "Opcao [1]: " REMOVE_OPTION
  REMOVE_OPTION="${REMOVE_OPTION:-1}"

  local RUNNER_DIRS=()
  local dir
  shopt -s nullglob
  for dir in "$BASE_DIR"/*/; do
    dir="${dir%/}"
    [[ -d "$dir" ]] && RUNNER_DIRS+=("$dir")
  done
  shopt -u nullglob

  if [[ ${#RUNNER_DIRS[@]} -eq 0 ]]; then
    echo "Nenhum runner encontrado em $BASE_DIR."
    return
  fi

  local SELECTED_DIRS=()
  if [[ "$REMOVE_OPTION" == "2" ]]; then
    echo ""
    echo "Runners disponiveis:"
    local idx
    for idx in "${!RUNNER_DIRS[@]}"; do
      echo "  $((idx+1))) $(basename "${RUNNER_DIRS[$idx]}")"
    done
    echo ""
    local CHOICES=()
    read -rp "Informe os numeros separados por espaco (ex: 1 3): " -a CHOICES
    local c
    for c in "${CHOICES[@]:-}"; do
      [[ -z "$c" ]] && continue
      if [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#RUNNER_DIRS[@]} )); then
        SELECTED_DIRS+=("${RUNNER_DIRS[$((c-1))]}")
      else
        echo "AVISO: Opcao invalida '$c', ignorando."
      fi
    done
  else
    SELECTED_DIRS=("${RUNNER_DIRS[@]}")
  fi

  if [[ ${#SELECTED_DIRS[@]} -eq 0 ]]; then
    echo "Nenhum runner selecionado. Abortando."
    return
  fi

  echo ""
  echo "Serao removidos ${#SELECTED_DIRS[@]} runner(s):"
  for dir in "${SELECTED_DIRS[@]}"; do
    echo "  - $(basename "$dir")"
  done
  echo ""
  local CONFIRM
  read -rp "Confirma a remocao? (s/N): " CONFIRM
  if [[ "$CONFIRM" != "s" && "$CONFIRM" != "S" ]]; then
    echo "Abortado."
    return
  fi

  for dir in "${SELECTED_DIRS[@]}"; do
    local INSTANCE_NAME SERVICE_NAME SERVICE_FILE
    INSTANCE_NAME=$(basename "$dir")
    SERVICE_NAME="github-runner-${INSTANCE_NAME}"
    SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

    echo ""
    echo "---------------------------------------------"
    echo "  Removendo: $INSTANCE_NAME"
    echo "---------------------------------------------"

    if systemctl is-active --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
      echo "  >>> Parando servico ${SERVICE_NAME} ..."
      sudo systemctl stop "${SERVICE_NAME}.service"
    fi

    if systemctl is-enabled --quiet "${SERVICE_NAME}.service" 2>/dev/null; then
      echo "  >>> Desabilitando servico ${SERVICE_NAME} ..."
      sudo systemctl disable "${SERVICE_NAME}.service"
    fi

    if [[ -f "$SERVICE_FILE" ]]; then
      echo "  >>> Removendo unit file ..."
      sudo rm -f "$SERVICE_FILE"
    fi

    if [[ -f "${dir}/config.sh" ]]; then
      echo "  >>> Desregistrando runner do GitHub ..."
      run_as_runner "${dir}/config.sh remove --unattended --token '${REMOVE_TOKEN}'" || \
        echo "  AVISO: Falha ao desregistrar. Remova manualmente no GitHub."
    fi

    echo "  >>> Removendo diretorio ..."
    sudo rm -rf "$dir"

    echo "  Runner $INSTANCE_NAME removido!"
  done

  sudo systemctl daemon-reload

  header "REMOCAO CONCLUIDA"
  echo "Runners removidos: ${#SELECTED_DIRS[@]}"

  local REMAINING
  REMAINING="$(list_runner_services)"
  if [[ -n "$REMAINING" ]]; then
    echo ""
    echo "Runners ainda ativos:"
    echo "$REMAINING"
  else
    echo "Nenhum runner restante no servidor."
  fi
  echo ""
}

###############################################################################
# Funcao: lista runners instalados
###############################################################################
list_runners() {
  echo ""
  echo "--- Runners instalados (servicos systemd) ---"
  echo ""
  local SERVICES
  SERVICES="$(list_runner_services)"
  if [[ -z "$SERVICES" ]]; then
    echo "Nenhum runner encontrado."
  else
    local svc STATUS ENABLED
    while IFS= read -r svc; do
      [[ -z "$svc" ]] && continue
      STATUS=$(systemctl is-active "$svc" 2>/dev/null || echo "inactive")
      ENABLED=$(systemctl is-enabled "$svc" 2>/dev/null || echo "disabled")
      printf "  %-45s  %s  %s\n" "$svc" "$STATUS" "($ENABLED)"
    done <<< "$SERVICES"
  fi
  echo ""
}

###############################################################################
# Menu principal
###############################################################################
header "GitHub Actions Self-Hosted Runner
  (executando como: $(whoami))
  (runner roda como: ${RUNNER_USER})"

echo "  1) Instalar novos runners (do zero)"
echo "  2) Adicionar instancias a este servidor"
echo "  3) Remover runners existentes"
echo "  4) Listar runners instalados"
echo ""
read -rp "Escolha uma opcao [1]: " MENU_OPTION
MENU_OPTION="${MENU_OPTION:-1}"

case "$MENU_OPTION" in
  1) install_runners ;;
  2) add_instances ;;
  3) remove_runners ;;
  4) list_runners ;;
  *)
    echo "Opcao invalida."
    exit 1
    ;;
esac

echo "--- Comandos uteis ---"
echo "  Status:    systemctl status github-runner-<nome>"
echo "  Parar:     sudo systemctl stop github-runner-<nome>"
echo "  Iniciar:   sudo systemctl start github-runner-<nome>"
echo "  Reiniciar: sudo systemctl restart github-runner-<nome>"
echo "  Logs:      journalctl -u github-runner-<nome> -f"
echo "  Shell:     sudo su - ${RUNNER_USER}"
echo ""
echo "Pronto!"

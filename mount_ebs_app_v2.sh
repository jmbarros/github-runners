#!/bin/bash
###############################################################################
# Script: mount_ebs_app_v2.sh
# Descricao: Instala LVM (se necessario), cria PV, VG, LV e monta em /app
# Uso: sudo bash mount_ebs_app_v2.sh [dispositivo]
#   Ex: sudo bash mount_ebs_app_v2.sh /dev/xvdf
#   Sem argumento, lista apenas discos SEGUROS (vazios) para escolher.
#
# v2 - Correcoes em relacao ao mount_ebs_app 1 1.sh original:
#   - Protege o disco do SO / discos montados / com particoes: NUNCA
#     entram na lista e o uso e bloqueado (root) ou exige confirmacao.
#   - Valida a entrada do fstab de fato (remonta pelo mountpoint); faz
#     rollback do fstab se falhar. 'nofail' nao mascara mais o erro.
#   - 'udevadm settle' apos pvcreate/vgcreate/lvcreate (evita race do
#     /dev/<vg>/<lv> nao existir ao formatar).
#   - Instala xfsprogs junto do lvm2; ordem de gerenciador: dnf->yum->apt.
#   - Detecta PV pertencente a outro VG e aborta com mensagem clara.
###############################################################################

set -euo pipefail

MOUNT_POINT="/app"
FS_TYPE="xfs"
VG_NAME="vg_app"
LV_NAME="lv_app"

# Verifica execucao como root
if [[ $EUID -ne 0 ]]; then
  echo "ERRO: Execute este script como root (sudo)."
  exit 1
fi

###############################################################################
# 1. Instala dependencias (LVM2 + xfsprogs) se necessario
###############################################################################
need_pkg=()
command -v pvcreate &>/dev/null || need_pkg+=("lvm2")
if [[ "$FS_TYPE" == "xfs" ]]; then
  command -v mkfs.xfs &>/dev/null || need_pkg+=("xfsprogs")
fi

if [[ ${#need_pkg[@]} -gt 0 ]]; then
  echo ">>> Instalando dependencias: ${need_pkg[*]} ..."
  if command -v dnf &>/dev/null; then
    dnf install -y "${need_pkg[@]}"
  elif command -v yum &>/dev/null; then
    yum install -y "${need_pkg[@]}"
  elif command -v apt-get &>/dev/null; then
    apt-get update -y && apt-get install -y "${need_pkg[@]}"
  else
    echo "ERRO: Gerenciador de pacotes nao suportado. Instale: ${need_pkg[*]}"
    exit 1
  fi
  echo "Dependencias instaladas com sucesso."
else
  echo ">>> Dependencias (LVM2/xfsprogs) ja presentes."
fi

###############################################################################
# Helpers de seguranca de disco
###############################################################################
# Disco que hospeda a raiz "/"
get_root_disk() {
  local src parent
  src=$(findmnt -no SOURCE / 2>/dev/null || true)
  [[ -z "$src" ]] && return 0
  parent=$(lsblk -no PKNAME "$src" 2>/dev/null | awk 'NF{print; exit}')
  if [[ -n "$parent" ]]; then
    echo "/dev/$parent"
  else
    echo "$src"
  fi
}

ROOT_DISK="$(get_root_disk)"

# REASON e preenchido com o motivo quando o disco NAO e seguro
REASON=""
device_is_safe() {
  local dev="$1"
  REASON=""
  if [[ -n "$ROOT_DISK" && "$dev" == "$ROOT_DISK" ]]; then
    REASON="disco do sistema operacional (raiz '/' esta nele)"
    return 1
  fi
  # Algum ponto de montagem no disco ou em filhos (inclui [SWAP])?
  if lsblk -no MOUNTPOINT "$dev" 2>/dev/null | grep -q '[^[:space:]]'; then
    REASON="possui ponto(s) de montagem ativos"
    return 1
  fi
  # Tem particoes/filhos? (a propria linha do disco conta como 1)
  local kids
  kids=$(lsblk -no NAME "$dev" 2>/dev/null | grep -c . || true)
  if [[ "${kids:-0}" -gt 1 ]]; then
    REASON="possui particoes/volumes filhos"
    return 1
  fi
  return 0
}

# VG ao qual um device ja pertence (vazio se nao for PV)
pv_vg_of() {
  pvs --noheadings -o vg_name "$1" 2>/dev/null | tr -d ' ' || true
}

# Idempotencia do fstab: ignora comentarios/linhas vazias e compara o
# CAMPO exato (device na col 1 ou mountpoint na col 2). Evita falso
# positivo quando o caminho aparece dentro de um comentario.
LV_PATH="/dev/$VG_NAME/$LV_NAME"
MAPPER_PATH="/dev/mapper/${VG_NAME}-${LV_NAME}"
fstab_has_entry() {
  awk -v lv="$LV_PATH" -v mp="$MAPPER_PATH" -v mnt="$MOUNT_POINT" '
    { l=$0; sub(/^[[:space:]]+/,"",l); if (l ~ /^#/ || l=="") next;
      if ($1==lv || $1==mp || $2==mnt) { f=1; exit } }
    END { exit f?0:1 }' /etc/fstab
}

###############################################################################
# 2. Seleciona o disco (lista apenas discos SEGUROS e vazios)
###############################################################################
list_available_disks() {
  local name size dtype
  while read -r name size dtype; do
    [[ "$dtype" == "disk" ]] || continue
    [[ "$name" == *loop* ]] && continue
    pvs "$name" &>/dev/null && continue          # ja e PV, nao lista
    if device_is_safe "$name"; then
      echo "$name  ($size)"
    fi
  done < <(lsblk -dpno NAME,SIZE,TYPE)
}

if [[ $# -ge 1 ]]; then
  DEVICE="$1"
else
  echo ""
  echo "=== Discos disponiveis (vazios e seguros) ==="
  available=$(list_available_disks)
  if [[ -z "$available" ]]; then
    echo "Nenhum disco vazio/seguro encontrado."
    echo "(Disco do SO detectado: ${ROOT_DISK:-desconhecido} - protegido)"
    echo ""
    read -rp "Informe o dispositivo manualmente (ex: /dev/xvdf): " DEVICE
  else
    echo "$available"
    echo ""
    read -rp "Informe o dispositivo a usar (ex: /dev/xvdf): " DEVICE
  fi
fi

# Valida se o dispositivo existe
if [[ ! -b "$DEVICE" ]]; then
  echo "ERRO: Dispositivo $DEVICE nao encontrado (nao e um block device)."
  exit 1
fi

###############################################################################
# 2b. GUARDA DE SEGURANCA antes de qualquer operacao destrutiva
###############################################################################
EXISTING_VG="$(pv_vg_of "$DEVICE")"

if [[ -n "$EXISTING_VG" && "$EXISTING_VG" != "$VG_NAME" ]]; then
  echo "ERRO: $DEVICE ja e um PV do Volume Group '$EXISTING_VG'."
  echo "      Usar este disco aqui pode destruir dados desse VG. Abortando."
  exit 1
fi

if [[ -n "$EXISTING_VG" && "$EXISTING_VG" == "$VG_NAME" ]]; then
  echo "AVISO: $DEVICE ja e PV do VG '$VG_NAME' (re-execucao). Reutilizando."
elif device_is_safe "$DEVICE"; then
  echo ">>> $DEVICE validado: vazio e seguro para uso."
else
  # Nao e PV e NAO e seguro: root = bloqueio total; resto = confirmacao forte
  if [[ -n "$ROOT_DISK" && "$DEVICE" == "$ROOT_DISK" ]]; then
    echo "ERRO: $DEVICE e o disco do sistema operacional. Operacao BLOQUEADA."
    exit 1
  fi
  echo ""
  echo "############################################################"
  echo "# PERIGO: $DEVICE $REASON."
  echo "# Continuar pode DESTRUIR dados/sistema neste disco."
  echo "############################################################"
  echo ""
  echo "lsblk de $DEVICE:"
  lsblk "$DEVICE" || true
  echo ""
  read -rp "Para confirmar, digite EXATAMENTE o caminho do device: " CONFIRM_DEV
  if [[ "$CONFIRM_DEV" != "$DEVICE" ]]; then
    echo "Confirmacao nao corresponde. Abortado por seguranca."
    exit 1
  fi
fi

###############################################################################
# 3. Cria o Physical Volume (PV)
###############################################################################
if ! pvs "$DEVICE" &>/dev/null; then
  echo ">>> Criando Physical Volume (PV) em $DEVICE ..."
  pvcreate "$DEVICE"
  command -v udevadm &>/dev/null && udevadm settle || true
  echo "PV criado com sucesso."
else
  echo ">>> PV em $DEVICE ja existe. Pulando criacao."
fi

###############################################################################
# 4. Cria o Volume Group (VG)
###############################################################################
if ! vgs "$VG_NAME" &>/dev/null; then
  echo ">>> Criando Volume Group ($VG_NAME) ..."
  vgcreate "$VG_NAME" "$DEVICE"
else
  echo ">>> VG $VG_NAME ja existe. Adicionando disco ao VG ..."
  vgextend "$VG_NAME" "$DEVICE" 2>/dev/null || echo "    Disco ja faz parte do VG."
fi
command -v udevadm &>/dev/null && udevadm settle || true

###############################################################################
# 5. Cria o Logical Volume (LV) usando 100% do espaco livre
###############################################################################
if ! lvs "$VG_NAME/$LV_NAME" &>/dev/null; then
  echo ">>> Criando Logical Volume ($LV_NAME) com 100% do espaco livre ..."
  lvcreate -l 100%FREE -n "$LV_NAME" "$VG_NAME"
  echo "LV criado com sucesso."
else
  echo ">>> LV $LV_NAME ja existe. Pulando criacao."
fi

# Garante o LV ativo e o no de device presente antes de formatar/montar
vgchange -ay "$VG_NAME" &>/dev/null || true
command -v udevadm &>/dev/null && udevadm settle || true

# LV_PATH / MAPPER_PATH ja definidos junto dos helpers (topo do script).
# Aguarda o nó aparecer (ate ~10s) - evita race em instancias lentas
for _ in $(seq 1 20); do
  [[ -e "$LV_PATH" ]] && break
  sleep 0.5
done
if [[ ! -e "$LV_PATH" ]]; then
  echo "ERRO: $LV_PATH nao apareceu apos criar o LV. Verifique o LVM."
  exit 1
fi

###############################################################################
# 6. Cria o filesystem no LV (somente se nao houver um)
###############################################################################
EXISTING_FS=$(blkid -o value -s TYPE "$LV_PATH" 2>/dev/null || true)
if [[ -z "$EXISTING_FS" ]]; then
  echo ">>> Criando filesystem $FS_TYPE em $LV_PATH ..."
  mkfs -t "$FS_TYPE" "$LV_PATH"
  echo "Filesystem criado com sucesso."
else
  echo ">>> Filesystem $EXISTING_FS ja existe em $LV_PATH. Pulando formatacao."
  FS_TYPE="$EXISTING_FS"
fi

###############################################################################
# 7. Cria o ponto de montagem
###############################################################################
if [[ ! -d "$MOUNT_POINT" ]]; then
  echo ">>> Criando diretorio $MOUNT_POINT ..."
  mkdir -p "$MOUNT_POINT"
fi

###############################################################################
# 8. Atualiza /etc/fstab e VALIDA a persistencia de fato
###############################################################################
# Idempotencia robusta (ignora comentarios; compara campo exato)
if fstab_has_entry; then
  echo ">>> Entrada para o LV ja existe no /etc/fstab."
  FSTAB_CHANGED=false
else
  echo ">>> Adicionando entrada no /etc/fstab ..."
  FSTAB_BAK="/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
  cp /etc/fstab "$FSTAB_BAK"
  echo "$LV_PATH  $MOUNT_POINT  $FS_TYPE  defaults,nofail  0  2" >> /etc/fstab
  echo "Backup criado em $FSTAB_BAK e nova entrada adicionada."
  FSTAB_CHANGED=true
fi

# Validacao real: desmonta (se montado) e remonta PELO mountpoint, o que
# obriga o uso da entrada do fstab. 'nofail' faz 'mount -a' mascarar erros,
# por isso validamos explicitamente pelo mountpoint.
echo ">>> Validando a entrada do fstab (remontando $MOUNT_POINT) ..."
umount "$MOUNT_POINT" 2>/dev/null || true
if ! mount "$MOUNT_POINT"; then
  echo "ERRO: Falha ao montar $MOUNT_POINT pela entrada do fstab."
  if [[ "${FSTAB_CHANGED:-false}" == true ]]; then
    echo ">>> Revertendo /etc/fstab a partir de $FSTAB_BAK ..."
    cp "$FSTAB_BAK" /etc/fstab
  fi
  exit 1
fi

if ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERRO: $MOUNT_POINT nao ficou montado apos a validacao."
  exit 1
fi
echo ">>> Persistencia validada: $MOUNT_POINT monta corretamente pelo fstab."

###############################################################################
# 9. Resumo final
###############################################################################
echo ""
echo "============================================="
echo "  CONFIGURACAO LVM CONCLUIDA"
echo "============================================="
echo ""
echo "--- Physical Volume ---"
pvs "$DEVICE" || true
echo ""
echo "--- Volume Group ---"
vgs "$VG_NAME" || true
echo ""
echo "--- Logical Volume ---"
lvs "$VG_NAME/$LV_NAME" || true
echo ""
echo "--- Montagem ---"
df -h "$MOUNT_POINT" || true
echo ""
echo "--- Entrada fstab ---"
grep -nE -- "${LV_NAME}|${MOUNT_POINT}" /etc/fstab || true
echo ""
echo "Pronto! $LV_PATH montado em $MOUNT_POINT e validado para apos reboot."

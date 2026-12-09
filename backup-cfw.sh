#!/usr/bin/env bash
# Backup criptografado do conector CFW (VPS) para o Google Drive.
# Roda como root na VPS. Nao imprime nem grava segredos em log.
#
#   bash backup-cfw.sh instalar          prepara pacotes, chave de criptografia e agendamento diario (03:10)
#   bash backup-cfw.sh agora             faz um backup agora e envia ao Drive
#   bash backup-cfw.sh testar-restauracao  baixa o ultimo backup do Drive e confere se abre (nao mexe no conector)
#   bash backup-cfw.sh estado            mostra como esta
#
# O que entra no backup: .env, pasta data (tokens, auditoria, avisos) e arquivos docker-compose do conector.
# Tudo e criptografado (AES-256) ANTES de sair da VPS. Sem a chave, o arquivo no Drive nao abre.
set -Eeuo pipefail

APP="${APP:-/docker/mcp-cfw}"
DADOS="${DADOS:-}"   # pasta dos dados; se vazio, o script descobre (pasta data ou volume do Docker)
LOCAL="${LOCAL:-/root/backups-cfw}"
CHAVE="${CHAVE:-/root/.backup-cfw.chave}"
REMOTE="${REMOTE:-gdrive}"
PASTA="${PASTA:-BACKUP - Conector MCP CFW (VPS)}"
MANTER_LOCAL="${MANTER_LOCAL:-7}"
MANTER_DRIVE_DIAS="${MANTER_DRIVE_DIAS:-30}"
TTY="${TTY:-/dev/tty}"
SELF="/root/backup-cfw.sh"
LOG="/var/log/backup-cfw.log"
MODO="${1:-ajuda}"

ok()    { printf '[OK] %s\n' "$*"; }
info()  { printf '[..] %s\n' "$*"; }
falha() { printf '[ERRO] %s\n' "$*" >&2; exit 1; }
WORK=""
limpar() { if [ -n "$WORK" ]; then rm -rf "$WORK"; fi; }
trap limpar EXIT
trap 'printf "[ERRO] parou na linha %s. Nada foi apagado. Mostre esta mensagem ao Claude.\n" "$LINENO" >&2' ERR

[ "$(id -u)" -eq 0 ] || falha "Rode como root (no terminal da Hostinger voce ja esta como root)."

remoto_ok() { rclone listremotes 2>/dev/null | grep -qx "${REMOTE}:"; }

cmd_instalar() {
  info "Instalando pacotes (gnupg, rclone, cron)..."
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gnupg rclone cron >/dev/null
  ok "Pacotes instalados."

  if [ "$0" != "$SELF" ]; then cp "$0" "$SELF"; fi
  chmod 700 "$SELF"
  mkdir -p "$LOCAL"; chmod 700 "$LOCAL"

  if [ ! -s "$CHAVE" ]; then
    (umask 077; openssl rand -base64 48 > "$CHAVE")
    chmod 600 "$CHAVE"
    {
      printf '\n==================== CHAVE DO BACKUP ====================\n'
      printf 'Guarde esta chave AGORA no seu gerenciador de senhas.\n'
      printf 'Sem ela o backup nao abre. Ela so aparece nesta tela, esta vez.\n\n'
      cat "$CHAVE"
      printf '\n=========================================================\n'
    } > "$TTY"
    printf 'Quando tiver guardado, digite SALVEI e Enter: ' > "$TTY"
    read -r resp < "$TTY"
    [ "$resp" = "SALVEI" ] || { rm -f "$CHAVE"; falha "Nao confirmou. Apaguei a chave; rode 'instalar' de novo."; }
  else
    ok "Chave de criptografia ja existe (nao vou mostrar de novo)."
  fi

  printf '10 3 * * * root %s agora >> %s 2>&1\n' "$SELF" "$LOG" > /etc/cron.d/backup-cfw
  chmod 644 /etc/cron.d/backup-cfw
  ok "Agendado: todo dia as 03:10 (horario do servidor)."

  if remoto_ok; then
    ok "Google Drive ja configurado (remoto '$REMOTE')."
    printf 'Proximo passo: bash %s agora\n' "$SELF"
  else
    printf '\nFalta ligar o Google Drive. Proximo passo: configurar o remoto "%s" (o Claude te guia).\n' "$REMOTE"
  fi
}

# Descobre onde estao os dados do conector: $DADOS, $APP/data ou o volume do Docker montado em /app/data.
achar_dados() {
  if [ -z "$DADOS" ]; then
    if [ -d "$APP/data" ]; then DADOS="$APP/data"
    elif command -v docker >/dev/null 2>&1; then
      DADOS="$(docker inspect mcp-cfw --format '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Source}}{{end}}{{end}}' 2>/dev/null || true)"
    fi
  fi
  [ -n "$DADOS" ] && [ -d "$DADOS" ] || falha "Nao achei a pasta de dados do conector (tentei $APP/data e o volume do Docker). Rode: DADOS=/caminho bash $SELF agora"
  DADOS="${DADOS%/}"
}

ARQ=""
montar_pacote() { # define ARQ com o caminho do arquivo .gpg criado
  [ -f "$APP/.env" ] || falha "Nao achei $APP/.env"
  achar_dados
  [ -s "$CHAVE" ] || falha "Sem chave de criptografia. Rode: bash $SELF instalar"
  local stamp arqs=() f
  stamp="$(date +%Y-%m-%d_%H%M)"
  WORK="$(mktemp -d)"
  arqs=(.env)
  for f in "$APP"/docker-compose*.yml "$APP"/docker-compose*.yaml; do
    [ -f "$f" ] && arqs+=("$(basename "$f")")
  done
  # os dados entram no pacote sempre com o nome "data", venham de onde vierem
  # a pasta img (fotos, ~1 GB) nao entra no backup diario criptografado: tem copia propria (modo "imagens")
  tar -czf "$WORK/cfw.tar.gz" -C "$APP" "${arqs[@]}" \
      --exclude "$(basename "$DADOS")/img" \
      --transform "s,^$(basename "$DADOS"),data," \
      -C "$(dirname "$DADOS")" "$(basename "$DADOS")"
  mkdir -p "$LOCAL"; chmod 700 "$LOCAL"
  local saida="$LOCAL/cfw-$stamp.tar.gz.gpg"
  gpg --batch --yes --quiet --pinentry-mode loopback --passphrase-file "$CHAVE" \
      --symmetric --cipher-algo AES256 -o "$saida" "$WORK/cfw.tar.gz"
  chmod 600 "$saida"
  # confere que abre e que tem o .env dentro
  local lista
  lista="$(gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$CHAVE" -d "$saida" 2>/dev/null | tar -tzf - 2>/dev/null || true)"
  grep -qx '\./\.env\|\.env' <<<"$lista" || falha "O backup criado nao abriu direito. Nao enviei nada."
  grep -q '^\(\./\)\?data/' <<<"$lista" || falha "O backup criado nao tem a pasta data. Nao enviei nada."
  rm -rf "$WORK"; WORK=""
  ARQ="$saida"
}

cmd_agora() {
  remoto_ok || falha "Google Drive ainda nao esta configurado (remoto '$REMOTE')."
  local arq nome local_size remoto_size
  montar_pacote; arq="$ARQ"; nome="$(basename "$arq")"
  info "Backup criptografado criado: $nome"
  rclone copyto "$arq" "${REMOTE}:${PASTA}/${nome}"
  local_size="$(stat -c %s "$arq")"
  remoto_size="$(rclone lsf --format s --files-only --include "$nome" "${REMOTE}:${PASTA}/" | head -1)"
  [ "$local_size" = "$remoto_size" ] || falha "Tamanho no Drive ($remoto_size) diferente do local ($local_size). Tente de novo."
  ok "Enviado ao Drive e conferido ($local_size bytes): $PASTA/$nome"
  # retencao
  { ls -1t "$LOCAL"/cfw-*.gpg 2>/dev/null || true; } | tail -n +"$((MANTER_LOCAL + 1))" | xargs -r rm -f
  rclone delete "${REMOTE}:${PASTA}" --include "cfw-*.gpg" --min-age "${MANTER_DRIVE_DIAS}d" >/dev/null 2>&1 || true
  date -u +%Y-%m-%dT%H:%M:%SZ > "$LOCAL/ultimo-ok.txt"
}

cmd_testar_restauracao() {
  remoto_ok || falha "Google Drive ainda nao esta configurado."
  [ -s "$CHAVE" ] || falha "Sem chave de criptografia em $CHAVE"
  local nome work
  nome="$(rclone lsf --files-only --include 'cfw-*.gpg' "${REMOTE}:${PASTA}/" | sort | tail -1)"
  [ -n "$nome" ] || falha "Nao ha backup no Drive ainda."
  WORK="$(mktemp -d)"; work="$WORK"
  info "Baixando o mais recente do Drive: $nome"
  rclone copyto "${REMOTE}:${PASTA}/${nome}" "$work/$nome"
  gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$CHAVE" -d "$work/$nome" > "$work/cfw.tar.gz"
  mkdir "$work/restaurado"
  tar -xzf "$work/cfw.tar.gz" -C "$work/restaurado"
  [ -s "$work/restaurado/.env" ] || falha "O .env nao veio no backup."
  [ -d "$work/restaurado/data" ] || falha "A pasta data nao veio no backup."
  local n; n="$(find "$work/restaurado/data" -type f | wc -l)"
  ok "Restauracao de teste OK: .env presente e $n arquivos em data. Nada foi alterado no conector (extraido em pasta temporaria, ja apagada)."
}

cmd_imagens() { # copia as fotos (pasta img) para o Drive; so envia o que e novo
  remoto_ok || falha "Google Drive ainda nao esta configurado (remoto '$REMOTE')."
  achar_dados
  [ -d "$DADOS/img" ] || falha "Nao achei a pasta de fotos em $DADOS/img"
  info "Enviando as fotos ao Drive (so as novas; a primeira vez demora)..."
  rclone copy "$DADOS/img" "${REMOTE}:${PASTA}/imagens" --transfers 4 --stats-one-line --stats 30s
  local n; n="$(find "$DADOS/img" -type f | wc -l)"
  ok "Fotos copiadas para o Drive: $n arquivos locais em ${PASTA}/imagens"
}

cmd_estado() {
  printf 'Pasta do conector : %s\n' "$([ -d "$APP" ] && echo ok || echo AUSENTE)"
  printf 'Chave             : %s\n' "$([ -s "$CHAVE" ] && echo presente || echo AUSENTE)"
  printf 'Agendamento       : %s\n' "$([ -f /etc/cron.d/backup-cfw ] && echo 'diario 03:10' || echo AUSENTE)"
  printf 'Google Drive      : %s\n' "$(remoto_ok && echo configurado || echo NAO-CONFIGURADO)"
  printf 'Ultimo envio ok   : %s\n' "$(cat "$LOCAL/ultimo-ok.txt" 2>/dev/null || echo nunca)"
  printf 'Copias locais     : %s\n' "$({ find "$LOCAL" -maxdepth 1 -name 'cfw-*.gpg' 2>/dev/null || true; } | wc -l)"
}

case "$MODO" in
  instalar)            cmd_instalar ;;
  agora)               cmd_agora ;;
  testar-restauracao)  cmd_testar_restauracao ;;
  imagens)             cmd_imagens ;;
  estado)              cmd_estado ;;
  *) sed -n '2,12p' "$0" ;;
esac

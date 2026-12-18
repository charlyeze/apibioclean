#!/usr/bin/env bash
# =============================================================================
# deploy.sh - Actualiza esta API en el VPS desde GitHub y reinicia pm2.
#
# Uso (desde la carpeta de la API en el VPS):
#   ./deploy.sh --init      Primera vez: convierte la carpeta copiada a mano en
#                           un checkout de git (muestra diferencias y pide OK).
#   ./deploy.sh             Trae lo último de la rama, instala dependencias si
#                           cambiaron, reinicia pm2 y verifica que levante.
#                           Si no levanta, vuelve solo a la versión anterior.
#   ./deploy.sh --check     Solo muestra qué commits se aplicarían.
#   ./deploy.sh --rollback  Vuelve a la versión previa al último deploy.
#   ./deploy.sh --force     Actualiza aunque haya cambios locales o ya esté al día.
#
# Nunca borra archivos que no están en el repo (uploads, public/, logs,
# backups): no se usa `git clean`. Antes de tocar nada hace un backup .tgz.
# =============================================================================
set -euo pipefail

# ---------------------------- Configuración ----------------------------------
# Se pueden pisar con variables de entorno: PM2_NAME=otro ./deploy.sh
PM2_NAME="${PM2_NAME:-index}"
REPO_URL="${REPO_URL:-https://github.com/charlyeze/apibioclean.git}"
BRANCH="${BRANCH:-master}"
HEALTH_URL="${HEALTH_URL:-http://localhost:3002/}"
BACKUP_DIR="${BACKUP_DIR:-/root/deploy-backups/apibioclean}"
KEEP_BACKUPS="${KEEP_BACKUPS:-10}"
# Archivos que se conservan SIEMPRE con la versión del servidor
# (ej. certificado renovado en el VPS) aunque el repo tenga otra.
PRESERVE=()
# Carpetas/archivos que no van al backup .tgz (pesados o regenerables).
BACKUP_EXCLUDES=(node_modules public uploads mongo-backups logs '*.log' 'log.txt*')
# -----------------------------------------------------------------------------

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$APP_DIR"

MODE="update"; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --init) MODE="init" ;;
    --check) MODE="check" ;;
    --rollback) MODE="rollback" ;;
    --force) FORCE=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "Opción desconocida: $arg"; exit 2 ;;
  esac
done

log()  { echo "[$(date '+%F %T')] $*"; }
fail() { log "ERROR: $*"; exit 1; }

for cmd in git npm pm2 tar curl node; do
  command -v "$cmd" >/dev/null 2>&1 || fail "falta '$cmd' en el servidor (ej: apt install -y git curl)"
done

mkdir -p "$BACKUP_DIR"
LOG_FILE="$BACKUP_DIR/deploy.log"
exec > >(tee -a "$LOG_FILE") 2>&1

# Un solo deploy a la vez
exec 9>"$BACKUP_DIR/.lock"
command -v flock >/dev/null 2>&1 && { flock -n 9 || fail "ya hay un deploy corriendo"; }

PREV_FILE="$BACKUP_DIR/previous_commit"

# Refspec explícito: git < 1.8.4 (CentOS 7) no crea origin/<rama> con un
# `git fetch origin <rama>` simple.
fetch_branch() {
  git fetch -q origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
}
PRESERVE_TMP=""

backup() {
  local file="$BACKUP_DIR/$(date +%Y%m%d-%H%M%S).tgz"
  local ex=()
  for e in "${BACKUP_EXCLUDES[@]}"; do ex+=(--exclude="./$e" --exclude="$e"); done
  tar czf "$file" "${ex[@]}" -C "$APP_DIR" .
  log "Backup: $file ($(du -h "$file" | cut -f1))"
  ls -1t "$BACKUP_DIR"/*.tgz 2>/dev/null | tail -n +"$((KEEP_BACKUPS + 1))" | xargs -r rm -f
  LAST_BACKUP="$file"
}

SELF="$(basename "${BASH_SOURCE[0]}")"

save_preserved() {
  PRESERVE_TMP="$(mktemp -d)"
  cp -p "$SELF" "$PRESERVE_TMP/__self__"
  for f in ${PRESERVE[@]+"${PRESERVE[@]}"}; do
    [ -e "$f" ] && cp -p "$f" "$PRESERVE_TMP/$(echo "$f" | tr / _)"
  done
  return 0
}

restore_preserved() {
  [ -n "$PRESERVE_TMP" ] || return 0
  for f in ${PRESERVE[@]+"${PRESERVE[@]}"}; do
    local src="$PRESERVE_TMP/$(echo "$f" | tr / _)"
    [ -e "$src" ] && cp -p "$src" "$f"
  done
  # Si se volvió a una versión del repo sin este script, no perderlo
  [ -e "$SELF" ] || cp -p "$PRESERVE_TMP/__self__" "$SELF"
  return 0
}

install_deps() {
  log "Instalando dependencias (npm ci)..."
  npm ci --omit=dev --no-audit --no-fund 2>/dev/null \
    || npm ci --production --no-audit --no-fund
}

deps_changed() { # $1 = commit anterior
  [ -z "$1" ] && return 0
  ! git diff --quiet "$1" HEAD -- package.json package-lock.json
}

healthy() {
  sleep 5
  local status
  status="$(pm2 jlist 2>/dev/null | node -e '
    let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
      const p=JSON.parse(d).find(x=>x.name===process.argv[1]);
      console.log(p?p.pm2_env.status:"missing")})' "$PM2_NAME")"
  if [ "$status" != "online" ]; then
    log "pm2 '$PM2_NAME' está en estado: $status"; return 1
  fi
  local code
  code="$(curl -sk -o /dev/null -m 10 -w '%{http_code}' "$HEALTH_URL" || true)"
  if [ "$code" = "000" ] || [ -z "$code" ]; then
    log "La API no responde en $HEALTH_URL"; return 1
  fi
  log "OK: pm2 online y $HEALTH_URL responde (HTTP $code)"
}

restart_app() {
  log "Reiniciando pm2 '$PM2_NAME'..."
  pm2 restart "$PM2_NAME" --update-env >/dev/null
}

# ------------------------------- init ---------------------------------------
if [ "$MODE" = "init" ]; then
  [ -d .git ] && fail "esta carpeta ya es un repo git; usá ./deploy.sh"
  pm2 describe "$PM2_NAME" >/dev/null 2>&1 || fail "no existe el proceso pm2 '$PM2_NAME'"
  backup
  # Si algo falla antes de confirmar, no dejar un .git a medio crear
  INIT_PENDING=1
  trap 'if [ "${INIT_PENDING:-0}" = 1 ]; then rm -rf "$APP_DIR/.git"; fi' EXIT
  git init -q
  git config core.fileMode false
  git remote add origin "$REPO_URL"
  log "Descargando $REPO_URL ($BRANCH)..."
  fetch_branch || fail "no se pudo descargar el repo (¿deploy key / acceso?)"
  git reset -q "origin/$BRANCH"          # solo índice: no toca archivos todavía
  echo
  echo "Diferencias entre los archivos del servidor y el repo ($BRANCH):"
  echo "  M = el repo lo va a reemplazar   D = el repo lo va a recrear"
  echo "  (los archivos que no están en el repo se conservan; no se listan)"
  git status --short --untracked-files=no | sed 's/^/    /'
  echo "  Se conservan siempre: ${PRESERVE[*]+${PRESERVE[*]}}"
  echo
  read -r -p "¿Aplicar la versión del repo? [s/N] " ok
  if [ "$ok" != "s" ] && [ "$ok" != "S" ]; then
    log "Cancelado, no se tocó nada."; exit 0
  fi
  INIT_PENDING=0
  save_preserved
  git reset -q --hard "origin/$BRANCH"
  restore_preserved
  install_deps
  restart_app
  if healthy; then
    pm2 save >/dev/null
    log "Init completo en $(git rev-parse --short HEAD). Próximas veces: ./deploy.sh"
  else
    log "Falló: restaurando los archivos originales desde $LAST_BACKUP"
    rm -rf .git
    tar xzf "$LAST_BACKUP" -C "$APP_DIR"
    install_deps; restart_app; healthy || true
    fail "init revertido"
  fi
  exit 0
fi

[ -d .git ] || fail "esta carpeta no es un repo git todavía: corré ./deploy.sh --init"

# ------------------------------ rollback ------------------------------------
if [ "$MODE" = "rollback" ]; then
  [ -s "$PREV_FILE" ] || fail "no hay versión previa registrada"
  TARGET="$(cat "$PREV_FILE")"
  CUR="$(git rev-parse HEAD)"
  log "Rollback $(git rev-parse --short "$CUR") -> $(git rev-parse --short "$TARGET")"
  backup; save_preserved
  git reset -q --hard "$TARGET"; restore_preserved
  deps_changed "$CUR" && install_deps
  restart_app
  healthy || fail "la versión anterior tampoco responde, revisar: pm2 logs $PM2_NAME"
  echo "$CUR" > "$PREV_FILE"
  pm2 save >/dev/null
  exit 0
fi

# ------------------------------ update/check --------------------------------
fetch_branch
CUR="$(git rev-parse HEAD)"
NEW="$(git rev-parse "origin/$BRANCH")"

if [ "$CUR" = "$NEW" ] && [ "$FORCE" -eq 0 ]; then
  log "Ya está actualizado ($(git rev-parse --short HEAD))."; exit 0
fi

echo "Commits a aplicar:"
git log --oneline "$CUR..$NEW" | sed 's/^/    /'
[ "$MODE" = "check" ] && exit 0

# Cambios hechos a mano en el servidor sobre archivos del repo
# (sin pathspec ":(exclude)", que git viejo no soporta)
LOCAL_CHANGES="$(git status --porcelain --untracked-files=no)"
for f in ${PRESERVE[@]+"${PRESERVE[@]}"}; do
  LOCAL_CHANGES="$(printf '%s\n' "$LOCAL_CHANGES" | grep -vxF " M $f" | grep -vxF "M  $f" | grep -vxF "MM $f" || true)"
done
LOCAL_CHANGES="$(printf '%s\n' "$LOCAL_CHANGES" | sed '/^$/d')"
if [ -n "$LOCAL_CHANGES" ] && [ "$FORCE" -eq 0 ]; then
  echo "$LOCAL_CHANGES" | sed 's/^/    /'
  fail "hay archivos modificados a mano en el servidor (quedan en el backup si usás --force)"
fi

backup
save_preserved
git reset -q --hard "$NEW"
restore_preserved
deps_changed "$CUR" && install_deps
restart_app

if healthy; then
  echo "$CUR" > "$PREV_FILE"
  pm2 save >/dev/null
  log "Deploy OK: $(git rev-parse --short "$CUR") -> $(git rev-parse --short HEAD)"
else
  log "Falló el deploy, volviendo a $(git rev-parse --short "$CUR")..."
  git reset -q --hard "$CUR"; restore_preserved
  deps_changed "$NEW" && install_deps
  restart_app
  healthy || log "ATENCIÓN: la versión anterior tampoco responde. Ver: pm2 logs $PM2_NAME"
  fail "deploy revertido"
fi

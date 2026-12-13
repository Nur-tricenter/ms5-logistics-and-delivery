#!/usr/bin/env bash
# Actualiza y relanza MS5 en la máquina de despliegue. Lo llama GitHub Actions por SSH:
#
#   printf '%s' "$TOKEN_DEL_REGISTRO" | ssh deploy@servidor "REGISTRY_USER=usuario /opt/ms5/deploy.sh sha-abc1234"
#
# 1. Si recibe un token por stdin, inicia sesión en GHCR.
# 2. Aplica las migraciones EF contra Neon con la imagen pedida.
# 3. Levanta la API y Dozzle, espera /health y, si falla, vuelve a la imagen anterior.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

TAG="${1:?Uso: deploy.sh <tag-de-la-imagen>}"
REGISTRY="${REGISTRY:-ghcr.io}"
HEALTH_URL="${HEALTH_URL:-http://localhost:8080/health}"
COMPOSE=(docker compose -f docker-compose.prod.yml)

log() { echo "[deploy $(date -u +%H:%M:%S)] $*"; }

if ! grep -q '^ConnectionStrings__DefaultConnection=.\+' app.env 2>/dev/null; then
  log "ERROR: falta ConnectionStrings__DefaultConnection en $SCRIPT_DIR/app.env"
  exit 1
fi

TOKEN=""
if [ ! -t 0 ]; then
  TOKEN="$(cat)"
fi
if [ -n "$TOKEN" ]; then
  log "Login en $REGISTRY"
  echo "$TOKEN" | docker login "$REGISTRY" -u "${REGISTRY_USER:-github-actions}" --password-stdin >/dev/null
  trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT
fi

PREVIOUS_TAG="$(cat .current-tag 2>/dev/null || true)"
log "Versión actual: ${PREVIOUS_TAG:-ninguna} -> nueva: $TAG"

export MS5_TAG="$TAG"
log "Descargando la imagen de la API"
"${COMPOSE[@]}" pull api

log "Aplicando migraciones EF con $TAG"
if ! "${COMPOSE[@]}" run --rm --no-deps migrate; then
  log "ERROR: las migraciones fallaron. La versión anterior sigue en ejecución."
  exit 1
fi

log "Levantando API y Dozzle"
"${COMPOSE[@]}" up -d --remove-orphans api dozzle

healthy() {
  for _ in $(seq 1 45); do
    if curl -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

if healthy; then
  printf '%s\n' "$TAG" > .current-tag.tmp
  mv .current-tag.tmp .current-tag
  log "MS5 $TAG responde en $HEALTH_URL"
  "${COMPOSE[@]}" ps
  docker image prune -f >/dev/null
  exit 0
fi

log "ERROR: MS5 $TAG no respondió a tiempo. Últimos logs de la API:"
"${COMPOSE[@]}" logs --tail 60 api || true

if [ -n "$PREVIOUS_TAG" ] && [ "$PREVIOUS_TAG" != "$TAG" ]; then
  log "Volviendo a la versión anterior $PREVIOUS_TAG"
  export MS5_TAG="$PREVIOUS_TAG"
  "${COMPOSE[@]}" pull api || true
  "${COMPOSE[@]}" up -d --remove-orphans api dozzle || true
  if healthy; then
    log "Rollback a $PREVIOUS_TAG listo"
  else
    log "El rollback tampoco responde"
  fi
fi
exit 1

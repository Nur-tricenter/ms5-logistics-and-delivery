#!/usr/bin/env bash
# Prepara una VM Ubuntu (22.04 o 24.04) para recibir los despliegues de MS5.
# Se corre una sola vez, como root:
#
#   sudo bash setup-server.sh "ssh-ed25519 AAAA... github-actions-ms5"
#
# Instala Docker Engine y el plugin de compose, crea el usuario deploy con la clave
# pública de GitHub Actions, prepara /opt/ms5 (con app.env para la conexión de Neon),
# configura la rotación de logs, crea el usuario admin de Dozzle y abre los puertos.
set -euo pipefail

PUBLIC_KEY="${1:?Uso: sudo bash setup-server.sh \"<clave pública SSH de GitHub Actions>\"}"
# Si la clave se copió desde Windows puede traer CRLF; sshd no la aceptaría.
PUBLIC_KEY="$(printf '%s' "$PUBLIC_KEY" | tr -d '\r')"
DEPLOY_USER="${DEPLOY_USER:-deploy}"
APP_DIR="${APP_DIR:-/opt/ms5}"

if [ "$(id -u)" -ne 0 ]; then
  echo "Correr como root (sudo)." >&2
  exit 1
fi

log() { echo "[setup] $*"; }

if ! command -v docker >/dev/null 2>&1; then
  log "Instalando Docker Engine desde el repositorio oficial de Docker"
  apt-get update -y
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
else
  log "Docker ya está instalado: $(docker --version)"
fi

# Rotación de logs: Dozzle lee los logs de Docker y no deben llenar el disco de 20 GB.
DAEMON_JSON=/etc/docker/daemon.json
if [ ! -f "$DAEMON_JSON" ] || ! grep -q '"max-size"' "$DAEMON_JSON"; then
  log "Configurando rotación de logs de Docker"
  cat > "$DAEMON_JSON" <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  systemctl restart docker
fi

if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  log "Creando el usuario $DEPLOY_USER"
  useradd --create-home --shell /bin/bash "$DEPLOY_USER"
fi
usermod -aG docker "$DEPLOY_USER"

log "Autorizando la clave de GitHub Actions para $DEPLOY_USER"
SSH_DIR="/home/$DEPLOY_USER/.ssh"
install -d -m 700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$SSH_DIR"
touch "$SSH_DIR/authorized_keys"
grep -qxF "$PUBLIC_KEY" "$SSH_DIR/authorized_keys" || echo "$PUBLIC_KEY" >> "$SSH_DIR/authorized_keys"
chmod 600 "$SSH_DIR/authorized_keys"
chown "$DEPLOY_USER:$DEPLOY_USER" "$SSH_DIR/authorized_keys"

log "Preparando $APP_DIR"
install -d -m 755 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$APP_DIR" "$APP_DIR/dozzle"

ENV_FILE="$APP_DIR/app.env"
if [ ! -f "$ENV_FILE" ]; then
  log "Creando $ENV_FILE (falta pegar la conexión de Neon)"
  cat > "$ENV_FILE" <<'EOF'
# Conexión de Neon (endpoint DIRECTO, sin -pooler). Formato Npgsql.
# Completar antes del primer release. No commitear este archivo.
ConnectionStrings__DefaultConnection=
EOF
  chown "$DEPLOY_USER:$DEPLOY_USER" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
fi

DOZZLE_PASSWORD_FILE="$APP_DIR/.dozzle-password"
if [ ! -f "$APP_DIR/dozzle/users.yml" ]; then
  log "Creando el usuario admin de Dozzle (monitoreo)"
  DOZZLE_PASSWORD="$(openssl rand -hex 8)"
  docker run --rm amir20/dozzle:v11 generate --password "$DOZZLE_PASSWORD" --name "Equipo MS5" admin \
    > "$APP_DIR/dozzle/users.yml"
  printf '%s\n' "$DOZZLE_PASSWORD" > "$DOZZLE_PASSWORD_FILE"
  chown "$DEPLOY_USER:$DEPLOY_USER" "$APP_DIR/dozzle/users.yml" "$DOZZLE_PASSWORD_FILE"
  chmod 600 "$DOZZLE_PASSWORD_FILE"
fi

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "Abriendo SSH, 8080 y 9999 en ufw"
  ufw allow OpenSSH
  ufw allow 8080/tcp
  ufw allow 9999/tcp
fi

log "Listo."
log "Completa $APP_DIR/app.env con ConnectionStrings__DefaultConnection=<Neon> y ejecuta: chmod 600 $APP_DIR/app.env"
log "Dozzle (http://<IP-PUBLICA>:9999): usuario admin, contraseña $(cat "$DOZZLE_PASSWORD_FILE" 2>/dev/null || echo '?') (guardada en $DOZZLE_PASSWORD_FILE)"
log "Huella del servidor para el secreto SSH_KNOWN_HOSTS:"
ssh-keyscan -t ed25519 localhost 2>/dev/null | sed "s/^localhost/<IP-PUBLICA>/" || true

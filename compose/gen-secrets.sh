#!/usr/bin/env sh
# Creates .env from env.example (if missing) and fills every empty or missing password with a random value.
set -eu
cd "$(dirname "$0")"
[ -f .env ] || cp env.example .env
for key in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET S3_SECRET_KEY SFU_CONTROL_TOKEN RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET; do
  grep -q "^${key}=" .env || echo "${key}=" >> .env   # keys added by a newer version of this template
  if grep -q "^${key}=$" .env; then
    value=$(openssl rand -hex 24)
    sed -i.bak "s|^${key}=$|${key}=${value}|" .env && rm -f .env.bak
    echo "generated ${key}"
  fi
done
chmod 600 .env
echo ".env ready. Keycloak admin: user 'admin', password = KEYCLOAK_ADMIN_PASSWORD in .env"

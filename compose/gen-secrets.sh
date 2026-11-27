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
# The images are built from OCHOCAST_SRC: it must be at the application commit this template is tested with.
app=$(sed -n 's/^appVersion: "\(.*\)"$/\1/p' ../charts/ochocast/Chart.yaml)
src=${OCHOCAST_SRC:-$(sed -n 's/^OCHOCAST_SRC=//p' .env | tail -1)}
case "$src" in /*) ;; *) src="$PWD/$src" ;; esac
if ! head=$(git -C "$src" rev-parse HEAD 2>/dev/null); then
  echo "WARNING: no application checkout at $src (OCHOCAST_SRC). Clone it, then:"
  echo "  git -C $src checkout $app"
elif [ "$head" != "$app" ]; then
  echo "WARNING: $src is at $(git -C "$src" rev-parse --short HEAD), not at the commit this template is tested with. Run:"
  echo "  git -C $src fetch origin && git -C $src checkout $app"
fi
echo ".env ready. Keycloak admin: user 'admin', password = KEYCLOAK_ADMIN_PASSWORD in .env"

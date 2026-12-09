#!/usr/bin/env sh
# Creates .env from env.example (if missing) and fills every empty or missing password with a random value.
set -eu
cd "$(dirname "$0")"
[ -f .env ] || cp env.example .env
for key in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET S3_SECRET_KEY SFU_CONTROL_TOKEN RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET \
  TRANSCODING_DISPATCH_SECRET TRANSCODING_CALLBACK_SECRET TRANSCODING_QUEUE_SECRET_KEY TRANSCRIPT_API_KEY WORKER_CONTROL_TOKEN; do
  grep -q "^${key}=" .env || echo "${key}=" >> .env   # keys added by a newer version of this template
  if grep -q "^${key}=$" .env; then
    value=$(openssl rand -hex 24)
    sed -i.bak "s|^${key}=$|${key}=${value}|" .env && rm -f .env.bak
    echo "generated ${key}"
  fi
done
chmod 600 .env
# The images are built from OCHOCAST_SRC: it must fit this template (contract/check.py, docs/versions.md).
src=${OCHOCAST_SRC:-$(sed -n 's/^OCHOCAST_SRC=//p' .env | tail -1)}
src=${src:-../../ochocast}
case "$src" in /*) ;; *) src="$PWD/$src" ;; esac
if [ ! -d "$src/backend" ]; then
  echo "WARNING: no application checkout at $src (OCHOCAST_SRC). Clone https://github.com/ochocast/ochocast there."
elif ! command -v python3 >/dev/null; then
  echo "WARNING: python3 not found: cannot check $src fits this template (contract/check.py)."
elif ! python3 ../contract/check.py "$src"; then
  echo "WARNING: $src needs something this template does not give yet (above). Use an older commit of it,"
  echo "  or a newer version of this template: docs/versions.md."
fi
echo ".env ready. Keycloak admin: user 'admin', password = KEYCLOAK_ADMIN_PASSWORD in .env"

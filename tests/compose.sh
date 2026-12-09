#!/usr/bin/env bash
# Compose end-to-end test: starts the whole platform from empty, registers a user through Keycloak
# (authorization code + PKCE, no browser), then calls the backend with the token.
# Usage: tests/compose.sh   (needs docker, curl, openssl; ports 80, 443 and 8081 free; ../../ochocast checked out,
#        or OCHOCAST_SRC=/path/to/ochocast tests/compose.sh; BACKEND_WAIT_TRIES=n x 5 s on slow hosts)
# Uses a throwaway project and volumes, removed on exit.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/../compose"

tmp=$(mktemp -d)
cp env.example "$tmp/env"
sed -i.bak "s|^OCHOCAST_SRC=.*|OCHOCAST_SRC=${OCHOCAST_SRC:-../../ochocast}|" "$tmp/env"
for k in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET S3_SECRET_KEY SFU_CONTROL_TOKEN RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET; do
  sed -i.bak "s|^$k=\$|$k=$(openssl rand -hex 24)|" "$tmp/env"
done
dc() { docker compose -p ochocast-test --env-file "$tmp/env" "$@"; }
trap 'dc down -v >/dev/null 2>&1; rm -rf "$tmp"' EXIT

host=ochocast.localhost base=http://$host

echo "[start]"
dc up -d --build >"$tmp/up.log" 2>&1 && ok "docker compose up --build" || { bad "compose up"; tail -15 "$tmp/up.log"; exit 1; }
for _ in $(seq "${BACKEND_WAIT_TRIES:-60}"); do dc logs backend 2>&1 | contains "successfully started" && break; sleep 5; done
dc logs backend 2>&1 | contains "successfully started" && ok "backend started" || { bad "backend never started"; dc logs --tail 30 backend; exit 1; }
[ "$(dc ps -a --status exited --format '{{.Service}}:{{.ExitCode}}' | grep -c ':[1-9]')" = 0 ] \
  && ok "init jobs (db-bootstrap, s3-init) exited 0" || bad "an init job failed"
dc logs db-bootstrap 2>&1 | contains "running the application's migrations" \
  && [ "$(dc exec -T postgres psql -U ochocast -d ochocast -Atc 'select worker_requested from transcription_runtime where id = 1' 2>&1)" = f ] \
  && ok "schema built by the application's migrations (transcription_runtime and its row)" || bad "database not built by the migrations"

echo "[public site]"
for _ in $(seq "${BACKEND_WAIT_TRIES:-60}"); do
  [ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/.well-known/openid-configuration)" = 200 ] && break; sleep 5
done
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && ok "frontend /" || bad "frontend /"
curl_ $base/auth/realms/ochocast/.well-known/openid-configuration | grep -q "\"issuer\":\"$base/auth/realms/ochocast\"" \
  && ok "keycloak issuer matches the public URL" || bad "keycloak issuer"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/master/protocol/openid-connect/token)" = 403 ] \
  && ok "keycloak master realm not public" || bad "keycloak master realm reachable from the public site"
admin=http://localhost:8081/auth
curl -s $admin/admin/master/console/ | grep -q 'localhost:8081/auth' \
  && ok "admin console on the local port logs in through the local port" || bad "admin console login points elsewhere"
[ "$(curl -s -o /dev/null -w '%{http_code}' $admin/realms/master/protocol/openid-connect/token -d grant_type=password \
  -d client_id=admin-cli -d username=admin --data-urlencode "password=$(sed -n 's/^KEYCLOAK_ADMIN_PASSWORD=//p' "$tmp/env")")" = 200 ] \
  && ok "admin login works on the local port" || bad "admin login refused on the local port"

echo "[register + token]"
register_token

echo "[backend]"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/api/users/login)" = 401 ] \
  && ok "API refuses anonymous calls" || bad "anonymous call not refused"
[ "$(curl_ -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" $base/api/users/login)" = 200 ] \
  && ok "API accepts the Keycloak token" || bad "token rejected by the backend"
# Nobody signs in with a password outside the login page: the recorder uses a shared secret now.
env_() { sed -n "s/^$1=//p" "$tmp/env"; }
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/protocol/openid-connect/token -d grant_type=password \
  -d client_id=nest-back -d client_secret=wrong -d username=admin -d password=wrong)" = 401 ] \
  && ok "password grant refused without the client secret" || bad "password grant open without the client secret"
[ "$(curl_ -o /dev/null -w '%{http_code}' $base/auth/realms/ochocast/protocol/openid-connect/token -d grant_type=password \
  -d client_id=nest-back --data-urlencode "client_secret=$(env_ KC_BACKEND_CLIENT_SECRET)" -d username=admin -d password=wrong)" = 400 ] \
  && ok "password grant off on the backend client" || bad "password grant open on the backend client"
n=$(dc exec -T postgres psql -U ochocast -d ochocast -Atc 'select count(*) from user_entity' 2>/dev/null | tr -d '[:space:]')
[ "$n" -ge 1 ] 2>/dev/null && ok "user row created in the app database" || bad "no user row ($n)"

echo "[video]"
make_test_video
upload_video "$tmp/t.mp4" smoke && ok "video uploaded in parts straight to S3" || bad "video upload failed"
[ "$(dc exec -T postgres psql -U ochocast -d ochocast -Atc "select transcoding_status from video_entity where id='$vid'" 2>/dev/null | tr -d '[:space:]')" = ready ] \
  && ok "video ready without transcoding" || bad "video not ready"
video_plays && ok "video plays from S3 as uploaded" || { bad "video download differs or fails"; dc logs --tail 15 backend 2>&1 | grep -iE 'error|exception' | tail -5; }
cors=$(curl_ -i -X OPTIONS "http://s3.$host/media/x" -H "Origin: $base" -H 'Access-Control-Request-Method: PUT' | tr -d '\r')
grep -qx "Access-Control-Allow-Origin: $base" <<<"$cors" && grep -qx 'Access-Control-Expose-Headers: ETag' <<<"$cors" \
  && ok "S3 lets the site's pages upload (CORS, ETag exposed)" || bad "S3 CORS missing for browser uploads"

echo
[ "$fails" -eq 0 ] && echo "all compose tests passed" || { echo "$fails compose test(s) failed"; exit 1; }

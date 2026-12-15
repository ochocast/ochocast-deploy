#!/usr/bin/env bash
# Times a whole-platform deploy with Compose, from empty volumes to "usable": the backend logged
# "successfully started", the site answers 200 and Keycloak serves the ochocast realm on the public URL
# (the readiness tests/compose.sh waits for). Prints one result line per run and a per-service
# timeline (seconds after the start of the run), then removes the project and its volumes.
#
# Usage: bench/deploy.sh <case> [runs]       (from the repository root; ports 80, 443, 8081 free)
#   cold   nothing cached: removes the images this deploy uses (built, pulled and the base images of
#          compose/*/Dockerfile) and empties the current builder's whole build cache, other projects'
#          included. Asks for COLD_OK=yes to say you accept that.
#   warm   build cache kept, images rebuilt by "up --build" (the README's command, second time)
#   images images already built or pulled: "up" only
# Env: OCHOCAST_SRC (default ../ochocast), FILES (extra -f files, e.g. "-f fast.yml"),
#      OUT (CSV to append to), POLL (seconds between readiness probes, default 0.1).
set -uo pipefail
case_=${1:?cold|warm|images} runs=${2:-1}
case $case_ in cold|warm|images) ;; *) echo "case: cold, warm or images" >&2; exit 2 ;; esac
if [ "$case_" = cold ] && [ "${COLD_OK:-}" != yes ]; then
  echo "cold removes this deploy's images and empties the whole build cache (docker builder prune -af)." >&2
  echo "Run again with COLD_OK=yes to accept." >&2
  exit 2
fi
cd "$(dirname "$0")/../compose"
src=${OCHOCAST_SRC:-../../ochocast} poll=${POLL:-0.1} out=${OUT:-/dev/null}
host=ochocast.localhost base=http://ochocast.localhost proj=ochocast-bench
now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
curl_() { curl -s --max-time 2 --resolve "$host:80:127.0.0.1" --resolve "s3.$host:80:127.0.0.1" "$@"; }

for run in $(seq "$runs"); do
  tmp=$(mktemp -d)
  cp env.example "$tmp/env"
  sed -i.bak "s|^OCHOCAST_SRC=.*|OCHOCAST_SRC=$src|" "$tmp/env"
  for k in POSTGRES_PASSWORD KEYCLOAK_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KC_BACKEND_CLIENT_SECRET S3_SECRET_KEY SFU_CONTROL_TOKEN RECORDING_SHARED_SECRET SFU_WEBHOOK_SECRET; do
    sed -i.bak "s|^$k=\$|$k=$(openssl rand -hex 24)|" "$tmp/env"
  done
  # shellcheck disable=SC2086
  dc() { docker compose -p $proj --env-file "$tmp/env" -f docker-compose.yml ${FILES:-} "$@"; }
  dc down -v >/dev/null 2>&1
  if [ "$case_" = cold ]; then
    # Only what this deploy uses: its built images, the images it pulls, and the build cache.
    imgs=$( { dc config --images; sed -n 's/^FROM \([^ ]*\).*/\1/p' ./*/Dockerfile; } 2>/dev/null | sort -u)
    # shellcheck disable=SC2086
    docker rmi -f $imgs >/dev/null 2>&1
    docker builder prune -af >/dev/null 2>&1
  fi
  up=(up -d); [ "$case_" = images ] || up+=(--build)

  docker events --since "$(date +%s)" --filter "label=com.docker.compose.project=$proj" --filter type=container \
    --format '{{.TimeNano}} {{index .Actor.Attributes "com.docker.compose.service"}} {{.Action}}' >"$tmp/events" &
  ev=$!
  t0=$(now)
  # Readiness is probed while "up" runs: "up -d" itself returns only once the backend's dependencies are done.
  ( dc "${up[@]}" >"$tmp/up.log" 2>&1; echo $? >"$tmp/up.rc"; now >"$tmp/up.t" ) &
  b= f= k=
  while :; do
    if [ -s "$tmp/up.t" ] && [ "$(cat "$tmp/up.rc")" != 0 ]; then
      echo "run $run: compose up failed"; tail -15 "$tmp/up.log"; kill $ev; dc down -v >/dev/null 2>&1; exit 1
    fi
    [ -n "$b" ] || { dc logs backend 2>&1 | grep -q "successfully started" && b=$(now); }
    [ -n "$f" ] || { [ "$(curl_ -o /dev/null -w '%{http_code}' $base/)" = 200 ] && f=$(now); }
    [ -n "$k" ] || { curl_ $base/auth/realms/ochocast/.well-known/openid-configuration | grep -q "\"issuer\":\"$base/auth/realms/ochocast\"" && k=$(now); }
    [ -n "$b" ] && [ -n "$f" ] && [ -n "$k" ] && break
    [ "$(python3 -c "print(int($(now) - $t0))")" -gt 900 ] && { echo "run $run: not ready after 15 min"; break; }
    sleep "$poll"
  done
  t_ready=$(now)
  while [ ! -s "$tmp/up.t" ]; do sleep 0.1; done
  t_up=$(cat "$tmp/up.t")
  failed=$(dc ps -a --status exited --format '{{.Service}}:{{.ExitCode}}' | grep -c ':[1-9]')
  sleep 1; kill $ev 2>/dev/null; wait $ev 2>/dev/null
  r() { python3 -c "print(f'{$1 - $t0:.1f}')"; }
  line="$case_,${FILES:-default},$run,$(r "$t_up"),$(r "$b"),$(r "$f"),$(r "$k"),$(r "$t_ready"),$failed"
  echo "$line" >>"$out"
  echo "run $run [$case_ ${FILES:-default}]  compose up returned $(r "$t_up") s | backend $(r "$b") s | site $(r "$f") s | keycloak $(r "$k") s | READY $(r "$t_ready") s | failed init jobs: $failed"
  # Timeline: first start, healthy and exit of each service, seconds after t0.
  awk -v t0="$t0" '{ t = $1 / 1e9 - t0; key = $2 " " $3; if (!(key in seen)) { seen[key] = 1; printf "    %6.1f  %-13s %s\n", t, $2, $3 } }' "$tmp/events" \
    | grep -E ' (start|health_status: healthy|die)$' | sort -n
  dc logs -t backend 2>/dev/null | grep -m1 "successfully started" | awk -v t0="$t0" '{ cmd = "python3 -c \"from datetime import datetime; print(datetime.fromisoformat(\x27" substr($3, 1, 26) "+00:00\x27).timestamp())\""; cmd | getline ts; printf "    %6.1f  backend       logged \"successfully started\"\n", ts - t0 }'
  dc logs -t keycloak 2>/dev/null | grep -m1 -oE "started in [0-9.]+s" | sed 's/^/    keycloak (own log): /'
  cp "$tmp/up.log" "${out%.csv}-$case_-$run-up.log" 2>/dev/null
  dc down -v >/dev/null 2>&1
  rm -rf "$tmp"
done

#!/usr/bin/env bash
# Exercise rendered backup commands in the pinned PostgreSQL image, without a database or network.
# Needs helm, docker (Compose), python3 (standard library only). No shared containers or volumes.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Containers run as the chart's two different UIDs; fixtures contain only synthetic SQL.
chmod 755 "$tmp"
helm template backup-test charts/ochocast -f charts/ochocast/examples/values-minimal.yaml \
  --show-only templates/postgresql.yaml > "$tmp/postgresql.yaml"
backup_group=$(awk '/^kind: CronJob$/ { cron=1 } cron && /fsGroup:/ { print $2; exit }' "$tmp/postgresql.yaml")
backup_group=${backup_group:-0}
for container in dump upload; do
  awk -v name="$container" '
    $0 ~ "^            - name: " name "$" { found=1 }
    found && /^                - \|$/ { script=1; next }
    script && /^                  / { sub(/^                  /, ""); print; next }
    script { exit }
  ' "$tmp/postgresql.yaml" > "$tmp/chart-$container.sh"
  test -s "$tmp/chart-$container.sh"
  sh -n "$tmp/chart-$container.sh"
done
# Use a synthetic env file, never the operator's .env or Compose project/resources.
docker compose --env-file compose/env.example -f compose/docker-compose.yml \
  config --format json > "$tmp/compose.json"
python3 - "$tmp" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
backup = json.loads((root / 'compose.json').read_text())['services']['backup']
assert backup['entrypoint'] == ['/bin/sh', '-c']
assert len(backup['command']) == 1
# `config` escapes dollars for Compose to consume again; the container receives one dollar.
(root / 'compose.sh').write_text(backup['command'][0].replace('$$', '$'))
(root / 'image').write_text(backup['image'])
PY
sh -n "$tmp/compose.sh"
image=$(cat "$tmp/image")
chart_image=$(awk '/^            - name: dump$/ { dump=1; next } dump && /image:/ { gsub(/"/, "", $2); print $2; exit }' "$tmp/postgresql.yaml")
test "$chart_image" = "$image"
# Local runs must use an existing image; CI explicitly pulls this same pinned image beforehand.
docker image inspect "$image" >/dev/null

mkdir "$tmp/bin"
cat > "$tmp/bin/pg_dumpall" <<'SH'
#!/bin/sh
MODE=$(cat /state/mode)
echo dump >> /state/events
case "$MODE" in
  dump-failure) printf '%s\n' '-- partial synthetic SQL'; exit 17 ;;
  empty) exit 0 ;;
esac
printf '%s\n' '-- complete synthetic SQL' 'SELECT 42;'
SH
cat > "$tmp/bin/gzip" <<'SH'
#!/bin/sh
MODE=$(cat /state/mode)
echo gzip >> /state/events
# Plaintext must already be private while compression reads it.
if [ "$#" -eq 2 ] && [ "$1" = -c ]; then
  [ "$(stat -c %a "$2")" = 600 ] || exit 91
  case "$(stat -c %a "$(dirname "$2")")" in 700|2700) ;; *) exit 92 ;; esac
fi
if [ "$MODE" = compression-failure ]; then
  echo injected-compression-failure >> /state/events
  printf '%s' 'partial compressed output'
  exit 23
fi
exec /bin/gzip "$@"
SH
cat > "$tmp/bin/mv" <<'SH'
#!/bin/sh
MODE=$(cat /state/mode)
if [ "$MODE" = publish-failure ]; then
  echo injected-publish-failure >> /state/events
  exit 29
fi
exec /bin/mv "$@"
SH
cat > "$tmp/bin/find" <<'SH'
#!/bin/sh
echo retention >> /state/events
if [ "$(/usr/bin/find "$1" -mindepth 1 ! -name 'ochocast-*.sql.gz' | wc -l)" -ne 0 ]; then
  echo retention-before-cleanup >> /state/events
fi
exec /usr/bin/find "$@"
SH
cat > "$tmp/bin/rclone" <<'SH'
#!/bin/sh
echo "upload-$1" >> /state/events
case "$1" in
  copy)
    # Read as the rendered upload UID; do not silently accept an unreadable archive.
    # Like rclone, walk the whole source: an unreadable folder fails the copy.
    files=$(/usr/bin/find /backup -type f) || exit 93
    for f in $files; do
      /bin/gzip -t "$f" || exit 93
    done ;;
esac
SH
cat > "$tmp/bin/sleep" <<'SH'
#!/bin/sh
[ "$1" = 86400 ] || exit 94
echo daily-sleep >> /state/events
if [ "$SCENARIO" = retry ] && [ ! -f /state/retried ]; then
  touch /state/retried
  # Only the synthetic first attempt fails; the next loop must succeed.
  printf '%s\n' success > /state/mode
  exit 0
fi
# Stop the real, deliberately infinite loop after observing its retry interval.
kill -TERM "$PPID"
exit 0
SH
chmod 755 "$tmp/bin/"*
cat > "$tmp/run.sh" <<'SH'
#!/bin/sh
set -u
target=$1 SCENARIO=$2
export SCENARIO
mode=$SCENARIO
[ "$mode" != retry ] || mode=dump-failure
printf '%s\n' "$mode" > /state/mode
chmod 755 /state
touch /state/events
chmod 666 /state/events
export PATH=/test/bin:$PATH RETENTION_DAYS=14
dir=/backup
[ "$target" != compose ] || dir=/backups
# Mimic emptyDir with fsGroup: new files inherit the backup volume's group.
chown "0:$BACKUP_GROUP" "$dir"
if [ "$BACKUP_GROUP" -eq 0 ]; then chmod 1777 "$dir"; else chmod 2777 "$dir"; fi
prior=$dir/ochocast-20000101T000000Z.sql.gz
printf '%s\n' '-- prior good backup' | /bin/gzip > "$prior"
touch -t 200001010000 "$prior"
chmod 644 "$prior"
if [ "$SCENARIO" = stale ]; then
  # What a dump killed by SIGKILL or the OOM killer leaves: its traps never ran.
  mkdir "$dir/.dump.killed"
  printf '%s\n' '-- abandoned synthetic SQL' > "$dir/.dump.killed/dump.sql"
  chmod 600 "$dir/.dump.killed/dump.sql"
  chmod 700 "$dir/.dump.killed"
  [ "$target" != chart ] || chown -R "70:$BACKUP_GROUP" "$dir/.dump.killed"
fi
if [ "$target" = chart ]; then
  if timeout 20 su-exec 70:70 sh /test/chart-dump.sh > /state/log 2>&1; then
    dump_status=0
    timeout 20 su-exec 65534:65534 sh /test/chart-upload.sh >> /state/log 2>&1
    status=$?
  else
    dump_status=$?
    status=$dump_status
  fi
else
  timeout 20 sh /test/compose.sh > /state/log 2>&1
  status=$?
fi
fails=0
check() {
  description=$1; shift
  if ! "$@"; then echo "FAIL $target/$SCENARIO: $description"; fails=$((fails + 1)); fi
}
new_count=$(/usr/bin/find "$dir" -type f -name 'ochocast-*.sql.gz' ! -name 'ochocast-20000101T000000Z.sql.gz' | wc -l)
scratch_count=$(/usr/bin/find "$dir" -mindepth 1 ! -name 'ochocast-*.sql.gz' | wc -l)
check 'no plaintext or partial files remain' test "$scratch_count" -eq 0
case "$SCENARIO" in
  success|retry|stale)
    check 'exactly one archive published' test "$new_count" -eq 1
    for f in "$dir"/ochocast-*.sql.gz; do
      [ "$f" = "$prior" ] && continue
      check 'complete synthetic dump round-trips' sh -c \
        '[ "$(/bin/gzip -dc "$1")" = "$(printf "%s\n" "-- complete synthetic SQL" "SELECT 42;")" ]' sh "$f"
    done
    if [ "$target" = chart ]; then
      check 'init and upload succeed with different UIDs' test "$status" -eq 0
      check 'upload and retention run on success' grep -q '^upload-delete$' /state/events
    else
      check 'retention runs once, after success' test "$(grep -c '^retention$' /state/events)" -eq 1
      check 'old backup expires only after success' test ! -e "$prior"
      check 'success is logged' grep -q '^backup: ' /state/log
    fi ;;
  *)
    check 'no failed archive published' test "$new_count" -eq 0
    if [ "$target" = chart ]; then
      check 'init fails' test "$dump_status" -ne 0
      case "$SCENARIO" in
        dump-failure) expected_status=17 ;;
        compression-failure) expected_status=23 ;;
        empty) expected_status=1 ;;
        publish-failure) expected_status=29 ;;
      esac
      check 'failure is from the intended stage' test "$dump_status" -eq "$expected_status"
      check 'no upload or remote retention starts' test "$(grep -c '^upload-' /state/events)" -eq 0
    else
      check 'failed attempt skips retention' test "$(grep -c '^retention$' /state/events)" -eq 0
      check 'failure is logged' grep -q 'backup FAILED' /state/log
    fi ;;
esac
case "$SCENARIO" in
  dump-failure)
    check 'compression never starts after dump failure' test "$(grep -c '^gzip$' /state/events)" -eq 0 ;;
  compression-failure|publish-failure)
    check 'intended failure was injected' grep -q "^injected-$SCENARIO$" /state/events ;;
esac
if [ "$target" = chart ] || { [ "$SCENARIO" != success ] && [ "$SCENARIO" != retry ] && [ "$SCENARIO" != stale ]; }; then
  check 'prior good backup survives unchanged' sh -c \
    '[ "$(/bin/gzip -dc "$1")" = "-- prior good backup" ]' sh "$prior"
fi
if [ "$target" = compose ]; then
  check 'loop stops only at the injected retry boundary' sh -c '[ "$1" -eq 1 ] || [ "$1" -eq 143 ]' sh "$status"
  expected=1
  [ "$SCENARIO" != retry ] || expected=2
  check 'daily retry behavior retained' test "$(grep -c '^daily-sleep$' /state/events)" -eq "$expected"
  check 'retention sees only completed archives' test "$(grep -c '^retention-before-cleanup$' /state/events)" -eq 0
  if [ "$SCENARIO" = retry ]; then
    check 'first failed attempt is logged' grep -q 'backup FAILED' /state/log
    check 'second attempt runs' test "$(grep -c '^dump$' /state/events)" -eq 2
  fi
fi
printf '%s/%s: status=%s new_archives=%s scratch=%s failures=%s\n' \
  "$target" "$SCENARIO" "$status" "$new_count" "$scratch_count" "$fails"
[ "$fails" -eq 0 ]
SH
fails=0
for target in chart compose; do
  for scenario in dump-failure compression-failure empty publish-failure success stale retry; do
    [ "$target/$scenario" != chart/retry ] || continue
    if ! docker run --rm --pull=never --network none --read-only \
      --tmpfs /backup --tmpfs /backups --tmpfs /state \
      -e "BACKUP_GROUP=$backup_group" \
      -v "$tmp:/test:ro" --entrypoint sh "$image" /test/run.sh "$target" "$scenario"; then
      fails=$((fails + 1))
    fi
  done
done
if [ "$fails" -ne 0 ]; then echo "$fails backup scenario(s) failed"; exit 1; fi
echo 'all backup failure-injection tests passed'

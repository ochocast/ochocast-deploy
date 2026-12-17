#!/usr/bin/env bash
# README "Order", step 8, as one command: seals every Secret of the given environments into
# gitops/environments/<env>/sealed/. A person runs it, not an AI agent (AGENTS.md, rule 4).
# The values go from the Terraform outputs (or openssl) through kubeseal without touching the disk and
# are never printed; only the encrypted files are written. The controller's public certificate is
# fetched once, so each Secret is sealed locally instead of with one call to the cluster each.
# The SMTP account for Keycloak's e-mails comes from SMTP_USER and SMTP_PASSWORD, or is asked for.
# sfu-controlplane is sealed only for an environment with an SFU support state (step 5).
# It asks the person to type the environments' names on the terminal itself (/dev/tty) before
# sealing. The agent guard does not know this script yet: a person should add it there.
# Usage: KUBECONFIG=... infra/scaleway/gitops/seal-secrets.sh staging [production]
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: seal-secrets.sh <env> [<env>...]"; exit 2; }
cd "$(dirname "$0")/.."
{ printf 'Seal new Secrets for: %s (they replace the files in sealed/). Type the same names: ' "$*" >/dev/tty \
    && read -r answer </dev/tty; } 2>/dev/null || { echo "a person runs this, at a terminal (no /dev/tty)"; exit 1; }
[ "$answer" = "$*" ] || { echo "nothing sealed"; exit 1; }
cert=$(mktemp); trap 'rm -f "$cert"' EXIT
# A value read inside an argument would not stop the script if it failed (set -e ignores it there),
# and the Secret would be sealed empty: a failed read stops everything instead.
trap 'echo "stopped: a Terraform output is missing (see above); nothing more was sealed" >&2; exit 1' USR1
die() { echo "$1" >&2; kill -USR1 $$; exit 1; }
kubeseal --fetch-cert >"$cert"
if [ -z "${SMTP_USER:-}" ]; then read -rp "SMTP user for Keycloak's e-mails: " SMTP_USER; fi
if [ -z "${SMTP_PASSWORD:-}" ]; then read -rsp "SMTP password: " SMTP_PASSWORD; echo; fi

for ENV in "$@"; do
  DIR=gitops/environments/$ENV/sealed
  [ -d "$DIR" ] || { echo "no $DIR: is $ENV an environment of gitops/?"; exit 1; }
  out()  { tofu -chdir="$1" output -json "$2" | jq -er ".$ENV${3:+.$3}" || die "missing: $1 output $2 for $ENV"; }
  sfu()  { TF_WORKSPACE=$ENV tofu -chdir=sfu-support output -raw "$1" || die "missing: sfu-support output $1 for $ENV"; }
  rand() { openssl rand -hex 32; }
  seal() { kubectl create secret generic "$1" -n "$ENV" "${@:2}" --dry-run=client -o yaml \
             | kubeseal --cert "$cert" --format yaml >"$DIR/$1.yaml"; echo "  $ENV/$1"; }
  echo "$ENV:"
  # From the Terraform outputs
  seal ochocast-db           --from-literal=password="$(out datastores db_passwords)"
  seal ochocast-keycloak-db  --from-literal=password="$(out datastores keycloak_db_passwords)"
  seal ochocast-s3           --from-literal=accessKey="$(out datastores storage_keys accessKey)" \
                             --from-literal=secretKey="$(out datastores storage_keys secretKey)"
  seal ochocast-queue        --from-literal=accessKey="$(out queues backend_keys accessKey)" \
                             --from-literal=secretKey="$(out queues backend_keys secretKey)"
  seal ochocast-queue-relay  --from-literal=accessKey="$(out queues relay_keys accessKey)" \
                             --from-literal=secretKey="$(out queues relay_keys secretKey)"
  if TF_WORKSPACE=$ENV tofu -chdir=sfu-support output -raw turn_server >/dev/null 2>&1; then
    seal sfu-controlplane    --from-literal=SCW_ACCESS_KEY="$(sfu scw_access_key)" \
                             --from-literal=SCW_SECRET_KEY="$(sfu scw_secret_key)" \
                             --from-literal=SCW_DEFAULT_PROJECT_ID="$(sfu scw_default_project_id)" \
                             --from-literal=TURN_SERVER="$(sfu turn_server)" \
                             --from-literal=TURN_USERNAME="$(sfu turn_username)" \
                             --from-literal=TURN_PASSWORD="$(sfu turn_password)"
  else
    echo "  $ENV/sfu-controlplane skipped: no SFU support state for $ENV (step 5)"
  fi
  # Random, shared by the components of one environment
  seal ochocast-oidc            --from-literal=clientSecret="$(rand)"
  seal ochocast-keycloak        --from-literal=adminPassword="$(rand)"
  seal sfu-control-token        --from-literal=token="$(rand)"
  seal sfu-webhook-secret       --from-literal=secret="$(rand)"
  seal recording-shared-secret  --from-literal=secret="$(rand)"
  seal ochocast-transcoding     --from-literal=dispatchSecret="$(rand)" --from-literal=callbackSecret="$(rand)"
  seal ochocast-transcription   --from-literal=apiKey="$(rand)" --from-literal=controlToken="$(rand)"
  seal ochocast-smtp            --from-literal=user="$SMTP_USER" --from-literal=password="$SMTP_PASSWORD"
done
echo "Sealed. Commit the files under gitops/environments/*/sealed/ (step 9)."

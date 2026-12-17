#!/usr/bin/env bash
# Applies cluster/, datastores/ and queues/ at the same time instead of one after the other (README,
# "Order", steps 2 to 4). Only datastores/ needs something from cluster/: its private network, which
# cluster/ creates in seconds before its servers. So the first deploy has two rounds:
#   1. `apply-parallel.sh plan` plans only that network (cluster/network.tfplan);
#      read it, then `apply-parallel.sh apply`.
#   2. `apply-parallel.sh plan` plans the three modules in parallel (<module>/parallel.tfplan),
#      datastores/ with the network's ID; read the three plans, then `apply-parallel.sh apply`.
# Later runs go straight to round 2. Nothing is applied that a person has not read: `plan` only
# writes plan files and shows them, `apply` applies exactly those files (AGENTS.md, rule 2).
# Each module must be initialised first (`tofu init -backend-config=...`, README "State") and have its
# terraform.tfvars filled; `private_network_id` in datastores/ is set by this script.
# `apply` asks for "yes" on the terminal itself (/dev/tty) once per plan, before anything starts: a
# person approves each environment change on its own (AGENTS.md, rule 1); then the approved plans are
# applied at the same time. A plan not approved is left in place, not applied.
# The agent guard does not know this script yet: a person should add `apply-parallel.sh apply` to it.
# Usage: infra/scaleway/apply-parallel.sh plan|apply
set -uo pipefail
cd "$(dirname "$0")" || exit 1
modules=(cluster datastores queues)
cmd=${1:?usage: apply-parallel.sh plan|apply}
logs=$(mktemp -d)

network_id() {
  tofu -chdir=cluster show -json 2>/dev/null | jq -r '.values.root_module.resources[]?
    | select(.address == "scaleway_vpc_private_network.main") | .values.id' 2>/dev/null
}
# Runs "$@" in each module given before "--", in parallel; prints each log after.
each() {
  local m pids=() mods=() failed=
  while [ "$1" != -- ]; do mods+=("$1"); shift; done; shift
  for m in "${mods[@]}"; do (cd "$m" && "$@" "$m") >"$logs/$m.log" 2>&1 & pids+=($!); done
  for i in "${!mods[@]}"; do
    if wait "${pids[$i]}"; then echo "== ${mods[$i]}: done"; else echo "== ${mods[$i]}: FAILED"; failed=1; fi
    cat "$logs/${mods[$i]}.log"
  done
  [ -z "$failed" ]
}

confirm() {
  local answer
  { printf '%s? Type yes: ' "$1" >/dev/tty && read -r answer </dev/tty; } 2>/dev/null \
    || { echo "apply needs a person at a terminal (no /dev/tty)"; exit 1; }
  [ "$answer" = yes ]
}

for m in "${modules[@]}"; do
  [ -d "$m/.terraform" ] || { echo "$m/ is not initialised: run tofu init there first (README, \"State\")"; exit 1; }
done

case $cmd in
plan)
  rm -f cluster/network.tfplan "${modules[@]/%//parallel.tfplan}"
  net=$(network_id)
  if [ -z "$net" ]; then
    tofu -chdir=cluster plan -input=false -target=scaleway_vpc_private_network.main -out=network.tfplan || exit 1
    echo; echo "Round 1: read the plan above, then: $0 apply"
    exit 0
  fi
  plan() {
    case $1 in
      datastores) tofu plan -input=false -var "private_network_id=$net" -out=parallel.tfplan ;;
      *) tofu plan -input=false -out=parallel.tfplan ;;
    esac
  }
  each "${modules[@]}" -- plan || exit 1
  echo; echo "Read the three plans above, then: $0 apply"
  ;;
apply)
  if [ -f cluster/network.tfplan ]; then
    confirm "apply cluster/network.tfplan (the private network)" || { echo "not applied"; exit 1; }
    tofu -chdir=cluster apply -input=false network.tfplan && rm -f cluster/network.tfplan || exit 1
    echo; echo "The network exists. Now: $0 plan"
    exit 0
  fi
  todo=() found=0
  for m in "${modules[@]}"; do
    [ -f "$m/parallel.tfplan" ] || continue
    found=1
    if confirm "apply $m/parallel.tfplan"; then todo+=("$m"); else echo "  $m: not applied, its plan kept"; fi
  done
  [ $found = 1 ] || { echo "no plan to apply: run $0 plan first"; exit 1; }
  [ ${#todo[@]} -gt 0 ] || { echo "nothing approved, nothing applied"; exit 1; }
  apply() { tofu apply -input=false parallel.tfplan && rm -f parallel.tfplan; }
  each "${todo[@]}" -- apply || exit 1
  echo; echo "Applied: ${todo[*]}. Next: SFU support (step 5) if you use it, then the platform (step 6)."
  ;;
*) echo "usage: apply-parallel.sh plan|apply"; exit 2 ;;
esac

# Settings shared by deploy.sh, smoke.sh and load.sh (sourced, from the repository root).
# Each one can be set in the environment; see deploy.sh for what they mean.
detect_ip() {
  local i
  for i in wt0 tailscale0; do
    ip -4 -o addr show "$i" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep . && return
  done
  ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'
}
# k3s's kubectl reads /etc/rancher/k3s/k3s.yaml (root only) unless KUBECONFIG is set; install-k3s.sh
# copies it to ~/.kube/config. ~/.local/bin: where helm often lands without root.
export KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}
export PATH=$HOME/.local/bin:$PATH
# The site's address (DNS name); the SFU workers offer every address of the node for media.
PUBLIC_IP=${PUBLIC_IP:-$(detect_ip)}
DOMAIN=${DOMAIN:-ochocast.$PUBLIC_IP.nip.io}
HTTPS_PORT=${HTTPS_PORT:-8443}
OCHOCAST_SRC=${OCHOCAST_SRC:-$PWD/../ochocast}
# The application version deploy.sh builds: a branch, tag or commit of OCHOCAST_SRC's origin.
OCHOCAST_REF=${OCHOCAST_REF:-main}
STATE_DIR=${STATE_DIR:-$HOME/.local/share/ochocast-onprem}
ns=ochocast rel=ochocast registry=localhost:5000/ochocast
# The application commit (12 characters) the last deploy.sh run built and installed.
app=$(cat "$STATE_DIR/app" 2>/dev/null || true)
base=https://$DOMAIN:$HTTPS_PORT
sfu_base=https://sfu.$DOMAIN:$HTTPS_PORT
k() { kubectl -n "$ns" "$@"; }

# Gives this run the docker group install-k3s.sh added (it applies to new logins only).
docker_or_sg() { # docker_or_sg "$0" "$@"
  docker info >/dev/null 2>&1 && return
  if id -nG | grep -qw docker || ! getent group docker | grep -qw "$(id -un)"; then
    echo "docker is not reachable: is it installed and running?" >&2; exit 1
  fi
  exec sg docker -c "$(printf '%q ' "$@")"
}

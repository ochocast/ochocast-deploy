#!/usr/bin/env bash
# Installs a single-node k3s for Ochocast on this machine. The only step that needs root; deploy.sh
# does the rest as your user.
#   sudo infra/onprem/install-k3s.sh
# What it sets up:
#   - k3s (Kubernetes, Traefik ingress on the host network, local-path storage, metrics-server),
#     with Traefik on ports 8443 (HTTPS) and 8088 (HTTP) instead of 443/80. Change HTTPS_PORT and
#     HTTP_PORT if those are taken too.
#   - containerd pulls localhost:5000/... from the local registry deploy.sh starts (plain HTTP, bound
#     to 127.0.0.1 only).
#   - kubectl access for the user who ran sudo (~/.kube/config), and that user in the docker group.
#   - If ufw is active: the site port and the SFU media ports open, the pods allowed to reach the node.
# Re-running it is safe: k3s is upgraded in place to K3S_VERSION, the files are rewritten.
set -euo pipefail

K3S_VERSION=${K3S_VERSION:-v1.33.4+k3s1}
HTTPS_PORT=${HTTPS_PORT:-8443}
HTTP_PORT=${HTTP_PORT:-8088}
# Media ports of the SFU workers: chart defaults iceUdpPortMin=50000, 4 workers x 50 ports.
SFU_UDP_RANGE=${SFU_UDP_RANGE:-50000:50199}
TARGET_USER=${TARGET_USER:-${SUDO_USER:-}}

[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0" >&2; exit 1; }
[ -n "$TARGET_USER" ] && id "$TARGET_USER" >/dev/null || { echo "set TARGET_USER to the user who will run deploy.sh" >&2; exit 1; }
for p in "$HTTPS_PORT" "$HTTP_PORT" 9080 6443; do
  if ss -ltnH "sport = :$p" | grep -q . && ! ss -ltnpH "sport = :$p" | grep -q 'k3s\|traefik\|svclb'; then
    echo "port $p is already used by another program: set HTTPS_PORT/HTTP_PORT, or stop it" >&2; exit 1
  fi
done

echo "[config]"
mkdir -p /etc/rancher/k3s /var/lib/rancher/k3s/server/manifests
cat >/etc/rancher/k3s/config.yaml <<EOF
# Written by ochocast-deploy infra/onprem/install-k3s.sh
write-kubeconfig-mode: "0600"
EOF
cat >/etc/rancher/k3s/registries.yaml <<'EOF'
# Written by ochocast-deploy infra/onprem/install-k3s.sh: images built by deploy.sh.
mirrors:
  "localhost:5000":
    endpoint: ["http://localhost:5000"]
EOF
# Applied by k3s to its bundled Traefik. Traefik listens on the node's network itself: traffic from a
# VPN interface (NetBird, Tailscale) reaches it directly, without being forwarded to a pod, which their
# firewalls drop. Its internal ports move off 8000/8080, often taken on a workstation.
cat >/var/lib/rancher/k3s/server/manifests/traefik-ochocast.yaml <<EOF
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    hostNetwork: true
    service:
      type: ClusterIP
    updateStrategy:
      type: RollingUpdate
      rollingUpdate: { maxUnavailable: 1, maxSurge: 0 }
    ports:
      traefik:
        port: 9080
      web:
        port: $HTTP_PORT
        exposedPort: $HTTP_PORT
      websecure:
        port: $HTTPS_PORT
        exposedPort: $HTTPS_PORT
EOF

echo "[k3s $K3S_VERSION]"
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL https://get.k3s.io -o "$installer"
INSTALL_K3S_VERSION=$K3S_VERSION sh "$installer"
for _ in $(seq 60); do k3s kubectl get node 2>/dev/null | grep -q ' Ready ' && break; sleep 5; done
k3s kubectl get node

echo "[access for $TARGET_USER]"
home=$(getent passwd "$TARGET_USER" | cut -d: -f6)
install -d -m 700 -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" "$home/.kube"
if [ -f "$home/.kube/config" ] && ! cmp -s /etc/rancher/k3s/k3s.yaml "$home/.kube/config"; then
  cp "$home/.kube/config" "$home/.kube/config.before-k3s.$(date +%Y%m%d%H%M%S)"
fi
install -m 600 -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" /etc/rancher/k3s/k3s.yaml "$home/.kube/config"
if getent group docker >/dev/null; then
  usermod -aG docker "$TARGET_USER"
  echo "$TARGET_USER is in the docker group (deploy.sh picks it up without logging out)"
fi

if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
  echo "[ufw]"
  ufw allow "$HTTPS_PORT/tcp" comment 'ochocast site'
  ufw allow "$SFU_UDP_RANGE/udp" comment 'ochocast SFU media'
  # The SFU control plane (a pod) calls the workers on the node's address.
  ufw allow from 10.42.0.0/16 comment 'k3s pods'
fi

echo
echo "k3s is ready. Next, as $TARGET_USER (not root): infra/onprem/deploy.sh"

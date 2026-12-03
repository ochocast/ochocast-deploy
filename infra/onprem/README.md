# On-premises: one Linux machine

The whole platform on a Linux machine you own, on Kubernetes (k3s), with live streaming whose SFU
workers scale on CPU, video uploads to an S3 storage in the cluster, transcoding, nightly subtitles
(Whisper `small` on CPU, about 2 GB of memory during the batch), and HTTPS from a private CA.
About 30 minutes, most of it building the images.

| Piece | Here | Reference (Scaleway) |
|---|---|---|
| Kubernetes | k3s, single node | Talos on Instances |
| Ingress, TLS | Traefik (bundled with k3s) on the host network, port 8443, cert-manager with a private CA | Traefik, Let's Encrypt |
| PostgreSQL, Keycloak | bundled by the chart | managed database, bundled Keycloak |
| S3 | SeaweedFS in the cluster | Object Storage |
| SFU | `sfu.mode=kubernetes`: control plane and workers in the cluster, HorizontalPodAutoscaler on CPU | `sfu.mode=scaleway`: worker VMs on demand |
| Images | built from the application into a local registry | `ghcr.io/ochocast/ochocast-deploy` |

## Before you start

- Linux with systemd (tested on Ubuntu 26.04), 4 cores and 8 GB of memory at least, 30 GB free.
- Python 3 (`deploy.sh` checks the application against `contract/ochocast.toml` before building), and
  outbound HTTPS to Hugging Face the first night (the Whisper model, kept on a volume).
- Docker Engine, git, curl, openssl, jq, and [helm](https://helm.sh/docs/intro/install/) 3.
- `sudo`, once, for k3s.
- Ports 8443, 8088 and 9080 (TCP) free on the machine. 80 and 443 can stay in use by something else.
- The application next to this repository: `git clone https://github.com/ochocast/ochocast` in
  the same folder as `ochocast-deploy`.
- An address the viewers' and streamers' computers reach: the machine's LAN address, or a VPN one
  (NetBird `wt0` and Tailscale are picked automatically). From those computers, TCP 8443 and
  UDP 50000-50199 must reach it (on a VPN, check its access policies).

## Steps

```bash
sudo infra/onprem/install-k3s.sh     # k3s, Traefik on 8443/8088 (host network), local registry mirror, kubectl for you
infra/onprem/deploy.sh               # as your user: images, CA, S3, chart
infra/onprem/smoke.sh                # end-to-end check through the public URLs
```

Self sign-up is off: create accounts in the Keycloak admin console (`helm status ochocast -n ochocast`
prints how to reach it), or run the first `deploy.sh` with `OCHOCAST_SIGNUP=true` to let people
register themselves. `smoke.sh` opens sign-up for its own test user and closes it again. An install
made with chart 0.2 keeps its database layout when `deploy.sh` upgrades it
([upgrading](../../docs/upgrading.md)).

`deploy.sh` prints the site URL, `https://ochocast.<ip>.nip.io:8443`. [nip.io](https://nip.io)
answers that name with `<ip>`; without Internet access, set `DOMAIN` and add the three names
(`<domain>`, `s3.<domain>`, `sfu.<domain>`) to the hosts file of each computer.

On each computer that opens the site, trust the CA once. The site needs HTTPS: the sign-in
(PKCE) and the camera only work in a secure context. On macOS:

```bash
scp you@<ip>:.local/share/ochocast-onprem/ca.crt ~/Downloads/ochocast-ca.crt
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ~/Downloads/ochocast-ca.crt
```

Restart the browser and OBS afterwards.

For `kubectl` in your own terminals, add `export KUBECONFIG=~/.kube/config` to `~/.bashrc`: k3s's
`kubectl` otherwise reads `/etc/rancher/k3s/k3s.yaml`, which only root can read. The scripts set it
themselves.

## Upload a video

The **Publish video** page (`https://<domain>:8443/video/video-settings`): a title, a video file (mp4, mov, m4v or webm), optionally a thumbnail, then
**Publish video**. The browser uploads the file in parts straight to `s3.<domain>:8443` with signed
URLs. Videos play as uploaded (no transcoding, see [known issues](../../docs/known-issues.md)).

## Stream from OBS

1. On the site: sign in, create an event, add a track, open the track's settings.
2. In OBS 30 or later: Settings > Stream > Service **WHIP**, Server: the WHIP URL from the track
   settings (`https://sfu.<domain>:8443/whip?room_id=...&key=...`), Bearer Token empty.
3. Settings > Output: x264 (or Apple VT H264), keyframe interval 1 s, profile baseline, no B-frames.
4. Start Streaming, then open the track's page in the browser.

## Autoscaling

`sfu.mode=kubernetes` runs the SFU workers as a StatefulSet on the node's network (WebRTC media
must reach them directly over UDP) with a HorizontalPodAutoscaler on their CPU. Each worker
registers with the control plane and reports its load every 5 seconds. The control plane gives each
new live to the least loaded worker and sends viewers to another worker when theirs is busy
(relay). Worker N listens on 8190+N and uses UDP ports 50000+50N to 50049+50N.

```bash
infra/onprem/load.sh 4 60 300        # 4 lives, 60 viewers each, 5 minutes
kubectl -n ochocast get hpa,pods -w
```

On one machine, more workers spread the load over more cores but add no hardware. Join more k3s
nodes (`curl -sfL https://get.k3s.io | K3S_URL=... K3S_TOKEN=... sh -`) and workers spread over
them. The frontend has an autoscaler too; the backend can run several replicas with
`redis.mode=bundled` ([production](../../docs/production.md)).

Limits:

- A worker being removed stops taking new lives and waits up to two hours for its current ones to
  end (`sfu.kubernetes.drainTimeoutSeconds`). The autoscaler waits 10 minutes below its target
  before removing one (`sfu.kubernetes.autoscaling.scaleDownStabilizationSeconds`).
- CPU is the only signal. Viewer and live counts are reported to the control plane but not
  exposed to Kubernetes.
- The workers' signalling ports (8190+N) answer on every interface of the node. Close them to
  other machines with a firewall if the node is reachable from untrusted networks.

## How it is wired, and why

- **Traefik on the host network.** VPN clients (NetBird, Tailscale) filter traffic the host forwards to
  pods: with k3s's default ServiceLB the site answered locally but not from another computer on the
  VPN. Traefik now listens on the node's port 8443 itself, like SSH on 22.
- **SFU workers on the host network**, each with its own signalling port and UDP range. They offer
  every address of the node as itself (LAN, VPN); `sfu.kubernetes.publicIP` is only for a node behind
  a 1:1 NAT with one interface. Setting it on a machine with several interfaces leaves media
  candidates nobody answers.
- **A Traefik middleware in front of SeaweedFS** (`s3-headers`, created by `deploy.sh`). It answers the
  browser's CORS preflight and exposes `ETag` (SeaweedFS sends no CORS headers, as with Caddy in
  `compose/`). It also drops `X-Forwarded-Port`: on a port other than 443, SeaweedFS otherwise counts the
  port twice and refuses every signed request (`SignatureDoesNotMatch`).
- **Pods reach the public names through Traefik** (a CoreDNS rewrite), so the backend signs S3 URLs and
  checks tokens with the same addresses browsers use, and trusts the private CA (chart `trustedCA`).

## What was tested

On 2026-10-19, against `ochocast/ochocast@88af2ed`, on Ubuntu 26.04 (8 cores, 14 GB), reached from a Mac
over NetBird:

| Check | Result |
|---|---|
| `smoke.sh` | 15/15: sign-up, API, S3 CORS, upload and playback, WHIP live, autoscalers |
| Upload in a real browser (headless Chromium, "Publish video" page) | Parts sent to S3 (200), video ready, file unchanged |
| OBS on the Mac, over NetBird | H264 + Opus received by a worker; a browser viewer joined the live |
| `load.sh 4 60 300` | 1 to 4 SFU workers in about 75 s, 240 viewers connected for 5 minutes |

## Troubleshooting

| What you see | Cause | What to do |
|---|---|---|
| The site loads on the machine but not from another computer | Traefik still behind k3s's ServiceLB (install from an older version), or a firewall | Re-run `sudo infra/onprem/install-k3s.sh`; `ss -ltn \| grep 8443` must show a listener. From the other computer: `nc -vz <ip> 8443`. On a VPN, check its access policy |
| It worked, then stopped after a reboot | k3s re-applied an older Traefik config from disk | Re-run `sudo infra/onprem/install-k3s.sh` |
| Certificate warning | The CA is not trusted on that computer | Trust `ca.crt` (Steps), restart the browser |
| The name does not resolve | No Internet DNS for nip.io | Set `DOMAIN`, add the three names to the hosts file |
| Upload stays at 0% or fails at once | S3 CORS refused | `infra/onprem/smoke.sh` names it; re-run `deploy.sh` (it restores the `s3-headers` middleware) |
| Upload fails with a server error, backend log says `SignatureDoesNotMatch` | `X-Forwarded-Port` reaches SeaweedFS | Same: re-run `deploy.sh` |
| OBS connects, then drops, or the live stays black | UDP 50000-50199 blocked between the computer and the machine | Open them in the firewall and the VPN policy; `kubectl -n ochocast logs ochocast-sfu-worker-0` shows `ICE connection state changed` |
| `kubectl`: permission denied on `/etc/rancher/k3s/k3s.yaml` | `KUBECONFIG` not set | `export KUBECONFIG=~/.kube/config` |
| `deploy.sh`: docker permission denied | The docker group applies to new logins | The script switches to it by itself (`sg docker`); else log out and in |
| An error `invalid input syntax for type uuid: "undefined"` after creating an event | App bug (the frontend asks for `/api/events/undefined`) | Harmless |

## Start over, remove

```bash
helm -n ochocast uninstall ochocast && kubectl delete namespace ochocast   # application and data
sudo /usr/local/bin/k3s-uninstall.sh                                       # the whole cluster
docker rm -f ochocast-registry && docker volume rm ochocast-registry       # built images
rm -rf ~/.local/share/ochocast-onprem                                      # CA and storage key
```

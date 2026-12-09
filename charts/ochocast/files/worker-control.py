"""Starts and stops the transcription worker for the backend.

The backend runs subtitles in nightly batches. In production it insists on an "on-demand worker":
before a batch it POSTs WORKER_START_URL, waits for the worker's /health, and POSTs WORKER_STOP_URL
after it, both with "Authorization: Bearer <WORKER_CONTROL_TOKEN>". On Scaleway these are two
serverless functions that power a VM on and off. Here they scale a StatefulSet of the release
between 0 and 1 pod through the Kubernetes API, so the worker uses no CPU or memory between batches.

Its ServiceAccount may only read and change the scale of that one StatefulSet. HTTPS with the
release's internal certificate (the backend refuses plain HTTP in production). Standard library only.
"""
import hmac
import json
import logging
import os
import ssl
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

logging.basicConfig(level=logging.INFO, format="%(asctime)s worker-control %(levelname)s %(message)s")
log = logging.getLogger()

TOKEN = os.environ.get("WORKER_CONTROL_TOKEN", "")
if len(TOKEN) < 32:
    sys.exit("worker-control: WORKER_CONTROL_TOKEN must have at least 32 characters")
NAMESPACE = os.environ["NAMESPACE"]
STATEFULSET = os.environ["STATEFULSET"]
# 1 keeps the worker always on: "stop" then leaves it running (transcription.worker.alwaysOn).
IDLE_REPLICAS = int(os.environ.get("IDLE_REPLICAS", "0"))
SA = os.environ.get("SERVICEACCOUNT_DIR", "/var/run/secrets/kubernetes.io/serviceaccount")
API = "https://{}:{}".format(os.environ["KUBERNETES_SERVICE_HOST"], os.environ["KUBERNETES_SERVICE_PORT"])
SCALE = f"{API}/apis/apps/v1/namespaces/{NAMESPACE}/statefulsets/{STATEFULSET}/scale"
api_tls = ssl.create_default_context(cafile=f"{SA}/ca.crt")


def scale(replicas):
    with open(f"{SA}/token") as f:
        token = f.read().strip()
    request = urllib.request.Request(
        SCALE, method="PATCH", data=json.dumps({"spec": {"replicas": replicas}}).encode(),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/merge-patch+json"})
    with urllib.request.urlopen(request, timeout=20, context=api_tls) as response:
        return json.load(response)["spec"].get("replicas", 0)


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/health":
            return self.answer(200, {"status": "ok"})
        self.answer(404, {"error": "not found"})

    def do_POST(self):
        if self.path not in ("/start", "/stop"):
            return self.answer(404, {"error": "not found"})
        given = self.headers.get("Authorization", "")
        if not hmac.compare_digest(given.encode(), f"Bearer {TOKEN}".encode()):
            return self.answer(401, {"error": "unauthorized"})
        wanted = 1 if self.path == "/start" else IDLE_REPLICAS
        try:
            replicas = scale(wanted)
        except urllib.error.HTTPError as error:
            log.error("scaling %s to %s refused: HTTP %s", STATEFULSET, wanted, error.code)
            return self.answer(502, {"error": f"Kubernetes API HTTP {error.code}"})
        except Exception as error:
            log.error("scaling %s to %s failed: %s", STATEFULSET, wanted, error)
            return self.answer(502, {"error": "Kubernetes API unreachable"})
        log.info("%s: %s scaled to %s", self.path[1:], STATEFULSET, replicas)
        self.answer(200, {"replicas": replicas})

    def log_message(self, *_):
        pass


def main():
    server = ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8443"))), Handler)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(os.environ["TLS_CERT"], os.environ["TLS_KEY"])
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    log.info("controlling %s/%s on port %s", NAMESPACE, STATEFULSET, server.server_address[1])
    server.serve_forever()


if __name__ == "__main__":
    main()

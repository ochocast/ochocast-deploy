"""Scales the FFmpeg workers between 0 and their replica count from the depth of their queues.

Each FFmpeg worker (transcode, merge, render) takes its jobs from its own SQS-compatible queue
(files/queue-relay.py). Every POLL_SECONDS this controller reads each queue's messages waiting
(ApproximateNumberOfMessages) and in flight (ApproximateNumberOfMessagesNotVisible) with
GetQueueAttributes, then sets the scale of the worker's Deployment through the Kubernetes API:

- a message waiting or in flight: the worker runs, with its replica count (WORKERS[].replicas);
- both counts at 0 for COOLDOWN_SECONDS in a row: the worker goes to 0. Any reading above 0 starts
  the cooldown again, so a job being encoded (in flight) always keeps its worker;
- a queue or the Kubernetes API that does not answer: nothing changes. A failed reading never
  scales a worker down.

The controller only patches when the scale must change; a restart begins with a full cooldown.
Its ServiceAccount may only read and change the scale of these Deployments.

With METRICS_PORT it serves /metrics in the relays' format (ochocast_queue_up,
ochocast_queue_messages, ochocast_queue_messages_in_flight), so the queue alerts keep working while
no relay runs, plus the replicas it set and its errors; /health answers 503 once its loop stalls.

Standard library only. Settings come from the environment (see the chart's ffmpeg-scaler.yaml).
"""
import datetime
import hashlib
import hmac
import json
import logging
import os
import signal
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

logging.basicConfig(level=logging.INFO, format="%(asctime)s ffmpeg-scaler %(levelname)s %(message)s")
log = logging.getLogger()


def setting(name, default=None):
    value = os.environ.get(name, default)
    if value in (None, ""):
        sys.exit(f"ffmpeg-scaler: missing {name}")
    return value


NAMESPACE = setting("NAMESPACE")
# [{"deployment": "<name>", "queue_url": "https://...", "dead_letter_url": "" or "https://...", "replicas": 1}]
WORKERS = json.loads(setting("WORKERS"))
REGION = setting("QUEUE_REGION")
ACCESS_KEY = setting("QUEUE_ACCESS_KEY")
SECRET_KEY = setting("QUEUE_SECRET_KEY")
POLL = float(setting("POLL_SECONDS", "15"))
COOLDOWN = float(setting("COOLDOWN_SECONDS", "600"))
METRICS_PORT = int(os.environ.get("METRICS_PORT") or 0)
SA = os.environ.get("SERVICEACCOUNT_DIR", "/var/run/secrets/kubernetes.io/serviceaccount")
API = "https://{}:{}".format(setting("KUBERNETES_SERVICE_HOST"), setting("KUBERNETES_SERVICE_PORT"))

if not WORKERS:
    sys.exit("ffmpeg-scaler: WORKERS lists no worker")
for w in WORKERS:
    if int(w.get("replicas", 0)) < 1:
        sys.exit(f"ffmpeg-scaler: {w['deployment']} needs replicas of 1 or more to scale up to")
    for url in filter(None, (w["queue_url"], w.get("dead_letter_url"))):
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "https" and parts.hostname not in ("localhost", "127.0.0.1"):
            sys.exit("ffmpeg-scaler: queue URLs must be https")

queue_tls = ssl.create_default_context()
# A private CA for the queue's certificate (the bundled queue's, or your own), on top of the public ones.
if os.environ.get("QUEUE_CA_FILE"):
    queue_tls.load_verify_locations(cafile=os.environ["QUEUE_CA_FILE"])
api_tls = ssl.create_default_context(cafile=f"{SA}/ca.crt")

stopping = threading.Event()


def stop(signum, _frame):
    log.info("signal %s: stopping", signum)
    stopping.set()


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def queue_name(url):
    """The metrics' "queue" label: the queue's name, last part of its URL (as the relays give it)."""
    return urllib.parse.urlsplit(url).path.rstrip("/").rsplit("/", 1)[-1]


# --- SQS: the same signed query API call as files/queue-relay.py ---------------------------------

def sign(key, message):
    return hmac.new(key, message.encode(), hashlib.sha256).digest()


def sqs(action, queue_url, timeout=10, **params):
    """One SQS query API call, signed with AWS Signature Version 4 (service "sqs")."""
    target = urllib.parse.urlsplit(queue_url)
    body = urllib.parse.urlencode({"Action": action, "QueueUrl": queue_url, **params, "Version": "2012-11-05"})
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body.encode()).hexdigest()
    headers = {
        "content-type": "application/x-www-form-urlencoded; charset=utf-8",
        "host": target.netloc,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
    }
    signed = ";".join(sorted(headers))
    canonical = "\n".join([
        "POST",
        urllib.parse.quote(target.path or "/", safe="/-_.~"),
        "",
        "".join(f"{k}:{headers[k].strip()}\n" for k in sorted(headers)),
        signed,
        payload_hash,
    ])
    scope = f"{day}/{REGION}/sqs/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    key = sign(sign(sign(sign(("AWS4" + SECRET_KEY).encode(), day), REGION), "sqs"), "aws4_request")
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={ACCESS_KEY}/{scope}, SignedHeaders={signed}, Signature={signature}"
    )
    request = urllib.request.Request(queue_url, data=body.encode(), headers=headers, method="POST")
    with urllib.request.urlopen(request, timeout=timeout, context=queue_tls) as response:
        return response.read()


def depth(queue_url):
    """(waiting, in flight) messages of a queue."""
    root = ET.fromstring(sqs("GetQueueAttributes", queue_url, **{
        "AttributeName.1": "ApproximateNumberOfMessages",
        "AttributeName.2": "ApproximateNumberOfMessagesNotVisible"}))
    values = {}
    for element in root.iter():
        if element.tag == "Attribute" or element.tag.endswith("}Attribute"):
            name = value = None
            for child in element:
                tag = child.tag.rsplit("}", 1)[-1]
                if tag == "Name":
                    name = child.text
                elif tag == "Value":
                    value = child.text
            values[name] = int(value)
    if "ApproximateNumberOfMessages" not in values:
        raise ValueError("GetQueueAttributes gave no ApproximateNumberOfMessages")
    return values["ApproximateNumberOfMessages"], values.get("ApproximateNumberOfMessagesNotVisible", 0)


# --- Kubernetes: the scale subresource of one Deployment -----------------------------------------

def kubernetes(method, deployment, body=None):
    with open(f"{SA}/token") as f:
        token = f.read().strip()
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/merge-patch+json"
    request = urllib.request.Request(
        f"{API}/apis/apps/v1/namespaces/{NAMESPACE}/deployments/{deployment}/scale",
        method=method, data=data, headers=headers)
    with urllib.request.urlopen(request, timeout=20, context=api_tls) as response:
        return int(json.load(response).get("spec", {}).get("replicas", 0) or 0)


# --- The loop -------------------------------------------------------------------------------------

class Worker:
    def __init__(self, spec, now):
        self.deployment = spec["deployment"]
        self.queue_url = spec["queue_url"]
        self.dead_letter_url = spec.get("dead_letter_url") or ""
        self.replicas = int(spec["replicas"])
        self.queue = queue_name(self.queue_url)
        # A restart begins with a full cooldown: a worker found running is not stopped at once.
        self.busy_at = now
        self.depths = {}        # kind -> (waiting, in flight)
        self.queue_up = 0
        self.scale = None       # replicas last read or set


class Metrics:
    def __init__(self):
        self.lock = threading.Lock()
        self.errors = {"queue": 0, "kubernetes": 0}
        self.scaled = {"up": 0, "down": 0}
        self.tick_at = time.monotonic()

    def count(self, table, key):
        with self.lock:
            getattr(self, table)[key] += 1


metrics = Metrics()


def tick(workers, now):
    for w in workers:
        depths, ok = {}, 1
        for kind, url in (("main", w.queue_url), ("dead_letter", w.dead_letter_url)):
            if not url:
                continue
            try:
                depths[kind] = depth(url)
            except Exception as error:
                ok = 0
                metrics.count("errors", "queue")
                log.warning("could not read the depth of %s: %s", url, error)
        with metrics.lock:
            w.depths, w.queue_up = depths, ok
        if "main" not in depths:
            continue  # no reading: hold, whatever the scale is
        waiting, in_flight = depths["main"]
        busy = waiting + in_flight > 0
        if busy:
            w.busy_at = now
        try:
            current = kubernetes("GET", w.deployment)
            w.scale = current
            if busy and current < w.replicas:
                wanted = w.replicas
            elif not busy and current > 0 and now - w.busy_at >= COOLDOWN:
                wanted = 0
            else:
                continue
            w.scale = kubernetes("PATCH", w.deployment, {"spec": {"replicas": wanted}})
            metrics.count("scaled", "up" if wanted > current else "down")
            log.info("%s scaled from %s to %s (%s waiting, %s in flight)", w.deployment, current, w.scale,
                     waiting, in_flight)
        except urllib.error.HTTPError as error:
            metrics.count("errors", "kubernetes")
            log.error("scaling %s refused: HTTP %s", w.deployment, error.code)
        except Exception as error:
            metrics.count("errors", "kubernetes")
            log.error("scaling %s failed: %s", w.deployment, error)


def text(workers):
    with metrics.lock:
        lines = [
            "# HELP ochocast_queue_up 1 when the last reading of the queue depths succeeded.",
            "# TYPE ochocast_queue_up gauge",
            *(f'ochocast_queue_up{{queue="{w.queue}"}} {w.queue_up}' for w in workers),
            "# HELP ochocast_queue_messages Messages waiting (ApproximateNumberOfMessages), in the queue or its dead-letter queue.",
            "# TYPE ochocast_queue_messages gauge",
            *(f'ochocast_queue_messages{{queue="{w.queue}",kind="{k}"}} {v[0]}' for w in workers for k, v in w.depths.items()),
            "# HELP ochocast_queue_messages_in_flight Messages given to a worker and not yet deleted (ApproximateNumberOfMessagesNotVisible).",
            "# TYPE ochocast_queue_messages_in_flight gauge",
            *(f'ochocast_queue_messages_in_flight{{queue="{w.queue}",kind="{k}"}} {v[1]}' for w in workers for k, v in w.depths.items()),
            "# HELP ochocast_scaler_replicas Replicas of the worker's Deployment, as last read or set by the scaler.",
            "# TYPE ochocast_scaler_replicas gauge",
            *(f'ochocast_scaler_replicas{{queue="{w.queue}",deployment="{w.deployment}"}} {w.scale}'
              for w in workers if w.scale is not None),
            "# HELP ochocast_scaler_scaled_total Times the scaler started (up) or stopped (down) a worker.",
            "# TYPE ochocast_scaler_scaled_total counter",
            *(f'ochocast_scaler_scaled_total{{direction="{k}"}} {v}' for k, v in metrics.scaled.items()),
            "# HELP ochocast_scaler_errors_total Failed calls of the scaler: queue (depths), kubernetes (scale).",
            "# TYPE ochocast_scaler_errors_total counter",
            *(f'ochocast_scaler_errors_total{{stage="{k}"}} {v}' for k, v in metrics.errors.items()),
        ]
    return "\n".join(lines) + "\n"


def serve(workers):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            path = self.path.split("?")[0]
            if path == "/metrics":
                status, data = 200, text(workers).encode()
            elif path == "/health":
                # Stalled: no loop finished for 3 polls plus the calls' timeouts.
                stalled = time.monotonic() - metrics.tick_at > 3 * POLL + 120
                status, data = (503, b"stalled\n") if stalled else (200, b"ok\n")
            else:
                status, data = 404, b""
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    server = ThreadingHTTPServer(("0.0.0.0", METRICS_PORT), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("metrics on :%s/metrics", METRICS_PORT)


def main():
    workers = [Worker(spec, time.monotonic()) for spec in WORKERS]
    log.info("scaling %s in %s: poll %ss, cooldown %ss", ", ".join(w.deployment for w in workers), NAMESPACE,
             POLL, COOLDOWN)
    if METRICS_PORT:
        serve(workers)
    while not stopping.is_set():
        tick(workers, time.monotonic())
        with metrics.lock:
            metrics.tick_at = time.monotonic()
        stopping.wait(POLL)
    log.info("stopped")


if __name__ == "__main__":
    main()

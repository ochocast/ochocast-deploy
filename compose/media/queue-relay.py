"""Feeds one FFmpeg worker from an SQS-compatible queue.

The application publishes transcoding and merge jobs to a queue that speaks the SQS query API
(Scaleway Queues, AWS SQS, or the chart's bundled ElasticMQ). On Scaleway a serverless trigger
posts each message to the worker; anywhere else nothing does. This relay runs next to the worker
in its pod, takes one message at a time and posts its raw body to the worker, the way the trigger
would:

- 200: the worker recorded the result (or the job is gone): the message is deleted.
- 4xx: the message can never succeed (bad signature, invalid job): it is deleted.
- anything else, or no answer: the message comes back after RETRY_DELAY_SECONDS, and the queue
  moves it to its dead-letter queue after its maximum receive count.

With METRICS_PORT, it serves Prometheus metrics on /metrics: what it did with each message, its
errors, and the depth of the queue and of its dead-letter queue (DEAD_LETTER_QUEUE_URL), read with
GetQueueAttributes at most every METRICS_REFRESH_SECONDS, only when scraped.

Standard library only. Settings come from the environment (see the chart's ffmpeg-workers.yaml).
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

logging.basicConfig(level=logging.INFO, format="%(asctime)s queue-relay %(levelname)s %(message)s")
log = logging.getLogger()


def setting(name, default=None):
    value = os.environ.get(name, default)
    if value in (None, ""):
        sys.exit(f"queue-relay: missing {name}")
    return value


QUEUE_URL = setting("QUEUE_URL")
REGION = setting("QUEUE_REGION")
ACCESS_KEY = setting("QUEUE_ACCESS_KEY")
SECRET_KEY = setting("QUEUE_SECRET_KEY")
WORKER_URL = setting("WORKER_URL", "http://127.0.0.1:8080/")
# Above the worker's job deadline (TRANSCODING_JOB_TIMEOUT_MS), so a message is never handed to a
# second worker while the first one still encodes it.
VISIBILITY_TIMEOUT = int(setting("VISIBILITY_TIMEOUT_SECONDS", "3900"))
RETRY_DELAY = int(setting("RETRY_DELAY_SECONDS", "60"))
WAIT = int(setting("RECEIVE_WAIT_SECONDS", "20"))
DEAD_LETTER_QUEUE_URL = os.environ.get("DEAD_LETTER_QUEUE_URL", "")
METRICS_PORT = int(os.environ.get("METRICS_PORT") or 0)
METRICS_REFRESH = int(setting("METRICS_REFRESH_SECONDS", "30"))

for url in filter(None, (QUEUE_URL, DEAD_LETTER_QUEUE_URL)):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" and parts.hostname not in ("localhost", "127.0.0.1"):
        sys.exit("queue-relay: QUEUE_URL and DEAD_LETTER_QUEUE_URL must be https")
# The metrics' "queue" label: the queue's name, last part of its URL.
QUEUE_NAME = urllib.parse.urlsplit(QUEUE_URL).path.rstrip("/").rsplit("/", 1)[-1]

tls = ssl.create_default_context()
# A private CA for the queue's certificate (the bundled queue's, or your own), on top of the public ones.
if os.environ.get("QUEUE_CA_FILE"):
    tls.load_verify_locations(cafile=os.environ["QUEUE_CA_FILE"])

stopping = False


def stop(signum, _frame):
    global stopping
    stopping = True
    log.info("signal %s: stopping after the current message", signum)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def sign(key, message):
    return hmac.new(key, message.encode(), hashlib.sha256).digest()


def sqs(action, timeout, queue_url=QUEUE_URL, **params):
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
    with urllib.request.urlopen(request, timeout=timeout, context=tls) as response:
        return response.read()


def field(element, name):
    """First descendant named `name`, whatever its XML namespace."""
    for child in element.iter():
        if child.tag == name or child.tag.endswith("}" + name):
            return child
    return None


def receive():
    root = ET.fromstring(sqs("ReceiveMessage", WAIT + 15, MaxNumberOfMessages="1",
                             WaitTimeSeconds=str(WAIT), VisibilityTimeout=str(VISIBILITY_TIMEOUT)))
    message = field(root, "Message")
    if message is None:
        return None
    return field(message, "ReceiptHandle").text, field(message, "MessageId").text, field(message, "Body").text


def deliver(body):
    """Posts the raw message to the worker; returns its HTTP status, or None when it did not answer."""
    request = urllib.request.Request(WORKER_URL, data=body.encode(), method="POST",
                                     headers={"content-type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=VISIBILITY_TIMEOUT - 60) as response:
            return response.status
    except urllib.error.HTTPError as error:
        return error.code
    except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
        log.warning("worker did not answer: %s", error)
        return None


def worker_ready():
    try:
        with urllib.request.urlopen(urllib.parse.urljoin(WORKER_URL, "/health"), timeout=5) as response:
            return response.status == 200
    except Exception:
        return False


class Metrics:
    """Counters of this relay, and the queue depths read on demand (Prometheus text format)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.messages = {"done": 0, "refused": 0, "retried": 0}
        self.errors = {"receive": 0, "acknowledge": 0, "attributes": 0}
        self.depths, self.read_at, self.queue_up = {}, 0.0, 0

    def count(self, table, key):
        with self.lock:
            getattr(self, table)[key] += 1

    def refresh(self):
        """Reads the depths of both queues when the last reading is older than METRICS_REFRESH."""
        with self.lock:
            if time.monotonic() - self.read_at < METRICS_REFRESH:
                return
            self.read_at = time.monotonic()
        depths, ok = {}, 1
        for kind, url in (("main", QUEUE_URL), ("dead_letter", DEAD_LETTER_QUEUE_URL)):
            if not url:
                continue
            try:
                root = ET.fromstring(sqs("GetQueueAttributes", 10, url, **{
                    "AttributeName.1": "ApproximateNumberOfMessages",
                    "AttributeName.2": "ApproximateNumberOfMessagesNotVisible"}))
                values = {}
                for attribute in root.iter():
                    if attribute.tag.endswith("Attribute"):
                        values[field(attribute, "Name").text] = int(field(attribute, "Value").text)
                depths[kind] = (values.get("ApproximateNumberOfMessages", 0),
                                values.get("ApproximateNumberOfMessagesNotVisible", 0))
            except Exception as error:
                ok = 0
                self.count("errors", "attributes")
                log.warning("could not read the depth of %s: %s", url, error)
        with self.lock:
            self.depths, self.queue_up = depths, ok

    def text(self):
        self.refresh()
        q = QUEUE_NAME
        with self.lock:
            lines = [
                "# HELP ochocast_relay_messages_total Messages handled by this relay, by outcome.",
                "# TYPE ochocast_relay_messages_total counter",
                *(f'ochocast_relay_messages_total{{queue="{q}",result="{k}"}} {v}' for k, v in self.messages.items()),
                "# HELP ochocast_relay_errors_total Failed queue calls: receive, acknowledge (delete or retry), attributes (depths).",
                "# TYPE ochocast_relay_errors_total counter",
                *(f'ochocast_relay_errors_total{{queue="{q}",stage="{k}"}} {v}' for k, v in self.errors.items()),
                "# HELP ochocast_queue_up 1 when the last reading of the queue depths succeeded.",
                "# TYPE ochocast_queue_up gauge",
                f'ochocast_queue_up{{queue="{q}"}} {self.queue_up}',
                "# HELP ochocast_queue_messages Messages waiting (ApproximateNumberOfMessages), in the queue or its dead-letter queue.",
                "# TYPE ochocast_queue_messages gauge",
                *(f'ochocast_queue_messages{{queue="{q}",kind="{k}"}} {v[0]}' for k, v in self.depths.items()),
                "# HELP ochocast_queue_messages_in_flight Messages given to a worker and not yet deleted (ApproximateNumberOfMessagesNotVisible).",
                "# TYPE ochocast_queue_messages_in_flight gauge",
                *(f'ochocast_queue_messages_in_flight{{queue="{q}",kind="{k}"}} {v[1]}' for k, v in self.depths.items()),
            ]
        return "\n".join(lines) + "\n"


metrics = Metrics()


class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?")[0] != "/metrics":
            self.send_response(404)
            self.end_headers()
            return
        data = metrics.text().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def serve_metrics():
    server = ThreadingHTTPServer(("0.0.0.0", METRICS_PORT), MetricsHandler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("metrics on :%s/metrics", METRICS_PORT)


def main():
    log.info("relaying %s to %s", QUEUE_URL, WORKER_URL)
    if METRICS_PORT:
        serve_metrics()
    while not stopping and not worker_ready():
        time.sleep(2)
    failures = 0
    while not stopping:
        try:
            message = receive()
            failures = 0
        except Exception as error:  # the queue is down or refuses us: back off, never crash-loop
            failures += 1
            metrics.count("errors", "receive")
            log.error("receive failed: %s", error)
            time.sleep(min(60, 2 ** failures))
            continue
        if message is None:
            continue
        handle, message_id, body = message
        status = deliver(body or "")
        try:
            if status is not None and 200 <= status < 300:
                sqs("DeleteMessage", 30, ReceiptHandle=handle)
                metrics.count("messages", "done")
                log.info("message %s done", message_id)
            elif status is not None and 400 <= status < 500:
                sqs("DeleteMessage", 30, ReceiptHandle=handle)
                metrics.count("messages", "refused")
                log.error("message %s refused by the worker (HTTP %s): deleted", message_id, status)
            else:
                sqs("ChangeMessageVisibility", 30, ReceiptHandle=handle, VisibilityTimeout=str(RETRY_DELAY))
                metrics.count("messages", "retried")
                log.warning("message %s failed (HTTP %s): retried in %ss", message_id, status, RETRY_DELAY)
        except Exception as error:
            metrics.count("errors", "acknowledge")
            log.error("could not acknowledge message %s: %s", message_id, error)
    log.info("stopped")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--check":
        print(json.dumps({"queue": QUEUE_URL, "worker": WORKER_URL}))
    else:
        main()

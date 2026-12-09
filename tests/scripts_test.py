"""Tests of the chart's own scripts, against fake services, with the chart's generated certificate.

- files/queue-relay.py: takes jobs from an SQS query API over HTTPS, posts them to a worker, then
  deletes the message (200, 4xx) or makes it visible again soon (5xx, no answer).
- files/worker-control.py: checks the token and scales a StatefulSet through the Kubernetes API.

usage: tests/scripts.sh (renders the chart for the certificate, then runs this file)
Needs Python 3.11+ only. TLS_DIR holds ca.crt, tls.crt and tls.key from the rendered chart.
"""
import json
import os
import socket
import ssl
import subprocess
import sys
import threading
import time
import unittest
import urllib.parse
import urllib.request
import xml.sax.saxutils
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
FILES = os.path.join(HERE, "..", "charts", "ochocast", "files")
TLS = os.environ["TLS_DIR"]
RELEASE = "t-ochocast"


def tls_server(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(f"{TLS}/tls.crt", f"{TLS}/tls.key")
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def plain_server(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


# The services' names resolve to this machine inside the scripts (they are the certificate's names).
SITECUSTOMIZE = '''
import socket
_real = socket.getaddrinfo
def _fake(host, *args, **kwargs):
    if isinstance(host, str) and host.startswith("t-ochocast-"):
        host = "127.0.0.1"
    return _real(host, *args, **kwargs)
socket.getaddrinfo = _fake
'''


class FakeQueue(BaseHTTPRequestHandler):
    """The SQS query API calls the relay makes, answered like ElasticMQ does."""
    messages = []      # [id, body, receives]
    deleted = []
    retried = []
    authorizations = []

    def do_POST(self):
        form = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        self.authorizations.append(self.headers.get("Authorization", ""))
        action = form["Action"][0]
        ns = 'xmlns="http://queue.amazonaws.com/doc/2012-11-05/"'
        if action == "ReceiveMessage":
            if FakeQueue.messages:
                mid, body, _ = FakeQueue.messages.pop(0)
                result = (f"<Message><MessageId>{mid}</MessageId><ReceiptHandle>rh-{mid}</ReceiptHandle>"
                          f"<MD5OfBody>x</MD5OfBody><Body>{xml.sax.saxutils.escape(body)}</Body></Message>")
            else:
                time.sleep(0.2)
                result = ""
            out = f"<ReceiveMessageResponse {ns}><ReceiveMessageResult>{result}</ReceiveMessageResult></ReceiveMessageResponse>"
        elif action == "DeleteMessage":
            FakeQueue.deleted.append(form["ReceiptHandle"][0])
            out = f"<DeleteMessageResponse {ns}><ResponseMetadata><RequestId>1</RequestId></ResponseMetadata></DeleteMessageResponse>"
        elif action == "ChangeMessageVisibility":
            FakeQueue.retried.append((form["ReceiptHandle"][0], form["VisibilityTimeout"][0]))
            out = f"<ChangeMessageVisibilityResponse {ns}/>"
        else:
            self.send_response(400)
            self.end_headers()
            return
        data = out.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/xml")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


class FakeWorker(BaseHTTPRequestHandler):
    """Answers with the status written in the job: {"status": 200}."""
    received = []

    def do_GET(self):
        self.send_response(200)
        self.end_headers()

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        FakeWorker.received.append(body)
        self.send_response(json.loads(body)["status"])
        self.end_headers()

    def log_message(self, *_):
        pass


class FakeKubernetes(BaseHTTPRequestHandler):
    patches = []

    def do_PATCH(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        FakeKubernetes.patches.append((self.path, self.headers["Authorization"], self.headers["Content-Type"], body))
        data = json.dumps({"kind": "Scale", "spec": body["spec"]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def script_env(tmp, **extra):
    with open(os.path.join(tmp, "sitecustomize.py"), "w") as f:
        f.write(SITECUSTOMIZE)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("QUEUE_", "WORKER_"))}
    env.update(PYTHONPATH=tmp, **extra)
    return env


class QueueRelay(unittest.TestCase):
    def test_relays_jobs_and_acknowledges_them(self):
        tmp = os.environ["TMP_DIR"]
        queue = tls_server(FakeQueue)
        worker = plain_server(FakeWorker)
        FakeQueue.messages[:] = [
            ["m1", json.dumps({"status": 200, "job": "<&>"}), 0],
            ["m2", json.dumps({"status": 401}), 0],
            ["m3", json.dumps({"status": 503}), 0],
        ]
        env = script_env(
            tmp,
            QUEUE_URL=f"https://{RELEASE}-queue:{queue.server_address[1]}/000000000000/transcode",
            QUEUE_REGION="elasticmq", QUEUE_ACCESS_KEY="AK", QUEUE_SECRET_KEY="SK",
            QUEUE_CA_FILE=f"{TLS}/ca.crt", WORKER_URL=f"http://127.0.0.1:{worker.server_address[1]}/",
            RECEIVE_WAIT_SECONDS="1", RETRY_DELAY_SECONDS="45")
        relay = subprocess.Popen([sys.executable, "-u", f"{FILES}/queue-relay.py"], env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            deadline = time.time() + 20
            while time.time() < deadline and len(FakeQueue.deleted) + len(FakeQueue.retried) < 3:
                time.sleep(0.2)
        finally:
            relay.terminate()
            out = relay.communicate(timeout=30)[0]
        self.assertEqual(relay.returncode, 0, out)
        self.assertEqual([json.loads(b)["status"] for b in FakeWorker.received], [200, 401, 503], out)
        self.assertEqual(json.loads(FakeWorker.received[0])["job"], "<&>", "the body reaches the worker unchanged")
        self.assertEqual(FakeQueue.deleted, ["rh-m1", "rh-m2"], out)
        self.assertEqual(FakeQueue.retried, [("rh-m3", "45")], out)
        self.assertTrue(all(a.startswith("AWS4-HMAC-SHA256 Credential=AK/") and "/elasticmq/sqs/aws4_request" in a
                            for a in FakeQueue.authorizations), FakeQueue.authorizations[:1])
        queue.shutdown()
        worker.shutdown()

    def test_refuses_plain_http(self):
        env = script_env(os.environ["TMP_DIR"], QUEUE_URL="http://example.org/1/q", QUEUE_REGION="r",
                         QUEUE_ACCESS_KEY="a", QUEUE_SECRET_KEY="s")
        run = subprocess.run([sys.executable, f"{FILES}/queue-relay.py"], env=env, capture_output=True, text=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("must be https", run.stderr)


class WorkerControl(unittest.TestCase):
    def test_scales_the_worker_with_a_valid_token_only(self):
        tmp = os.environ["TMP_DIR"]
        api = tls_server(FakeKubernetes)
        sa = os.path.join(tmp, "sa")
        os.makedirs(sa, exist_ok=True)
        with open(f"{sa}/token", "w") as f:
            f.write("sa-token\n")
        with open(f"{TLS}/ca.crt") as src, open(f"{sa}/ca.crt", "w") as dst:
            dst.write(src.read())
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        token = "t" * 40
        env = script_env(
            tmp, WORKER_CONTROL_TOKEN=token, NAMESPACE="ns", STATEFULSET=f"{RELEASE}-transcript",
            KUBERNETES_SERVICE_HOST=f"{RELEASE}-transcript-control", KUBERNETES_SERVICE_PORT=str(api.server_address[1]),
            SERVICEACCOUNT_DIR=sa, PORT=str(port), TLS_CERT=f"{TLS}/tls.crt", TLS_KEY=f"{TLS}/tls.key")
        control = subprocess.Popen([sys.executable, "-u", f"{FILES}/worker-control.py"], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        client = ssl.create_default_context(cafile=f"{TLS}/ca.crt")
        # Resolve the certificate's name to this machine for the client side too.
        exec(SITECUSTOMIZE, {})

        def call(path, bearer):
            request = urllib.request.Request(f"https://{RELEASE}-transcript-control:{port}{path}", method="POST",
                                             headers={"Authorization": f"Bearer {bearer}"})
            try:
                with urllib.request.urlopen(request, timeout=10, context=client) as response:
                    return response.status, json.load(response)
            except urllib.error.HTTPError as error:
                return error.code, None

        try:
            for _ in range(50):
                try:
                    call("/health", token)
                    break
                except Exception:
                    time.sleep(0.1)
            self.assertEqual(call("/start", "wrong" * 8)[0], 401)
            self.assertEqual(call("/start", token), (200, {"replicas": 1}))
            self.assertEqual(call("/stop", token), (200, {"replicas": 0}))
            self.assertEqual(call("/other", token)[0], 404)
        finally:
            control.terminate()
            control.communicate(timeout=10)
            api.shutdown()
        self.assertEqual(len(FakeKubernetes.patches), 2)
        path, auth, ctype, body = FakeKubernetes.patches[0]
        self.assertEqual(path, f"/apis/apps/v1/namespaces/ns/statefulsets/{RELEASE}-transcript/scale")
        self.assertEqual(auth, "Bearer sa-token")
        self.assertEqual(ctype, "application/merge-patch+json")
        self.assertEqual(body, {"spec": {"replicas": 1}})
        self.assertEqual(FakeKubernetes.patches[1][3], {"spec": {"replicas": 0}})


if __name__ == "__main__":
    unittest.main(verbosity=2)

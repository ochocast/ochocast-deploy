"""Tests of the chart's own scripts, against fake services, with the chart's generated certificate.

- files/queue-relay.py: takes jobs from an SQS query API over HTTPS, posts them to a worker, then
  deletes the message (200, 4xx) or makes it visible again soon (5xx, no answer).
- files/worker-control.py: checks the token and scales a StatefulSet through the Kubernetes API.
- files/ffmpeg-scaler.py: scales each FFmpeg worker between 0 and its replicas from its queue's depth.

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
    dead = 0           # messages in the dead-letter queue (<queue>-dead)
    deleted = []
    retried = []
    authorizations = []
    depths = {}        # queue name -> (waiting, in flight), or "error" (HTTP 500); overrides the above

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
        elif action == "GetQueueAttributes":
            asked = sorted(v[0] for k, v in form.items() if k.startswith("AttributeName."))
            assert asked == ["ApproximateNumberOfMessages", "ApproximateNumberOfMessagesNotVisible"], asked
            name = form["QueueUrl"][0].rsplit("/", 1)[-1]
            visible = FakeQueue.dead if name.endswith("-dead") else len(FakeQueue.messages)
            in_flight = 0
            if FakeQueue.depths.get(name) == "error":
                self.send_response(500)
                self.end_headers()
                return
            if name in FakeQueue.depths:
                visible, in_flight = FakeQueue.depths[name]
            attrs = "".join(f"<Attribute><Name>{n}</Name><Value>{v}</Value></Attribute>"
                            for n, v in (("ApproximateNumberOfMessages", visible), ("ApproximateNumberOfMessagesNotVisible", in_flight)))
            out = (f"<GetQueueAttributesResponse {ns}><GetQueueAttributesResult>{attrs}</GetQueueAttributesResult>"
                   "</GetQueueAttributesResponse>")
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
    """The scale subresource: GET gives the replicas stored for the path (0 by default), PATCH sets them."""
    patches = []       # (path, authorization, content type, body, time)
    gets = []          # (path, authorization)
    scales = {}        # path -> replicas

    def answer(self, replicas):
        data = json.dumps({"kind": "Scale", "spec": {"replicas": replicas}}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        FakeKubernetes.gets.append((self.path, self.headers["Authorization"]))
        self.answer(FakeKubernetes.scales.get(self.path, 0))

    def do_PATCH(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        FakeKubernetes.patches.append((self.path, self.headers["Authorization"], self.headers["Content-Type"], body,
                                       time.monotonic()))
        FakeKubernetes.scales[self.path] = body["spec"]["replicas"]
        self.answer(body["spec"]["replicas"])

    def log_message(self, *_):
        pass


def service_account(tmp):
    """A ServiceAccount directory: token "sa-token" and the CA of the fake Kubernetes API."""
    sa = os.path.join(tmp, "sa")
    os.makedirs(sa, exist_ok=True)
    with open(f"{sa}/token", "w") as f:
        f.write("sa-token\n")
    with open(f"{TLS}/ca.crt") as src, open(f"{sa}/ca.crt", "w") as dst:
        dst.write(src.read())
    return sa


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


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
        FakeQueue.dead = 2
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            metrics_port = s.getsockname()[1]
        FakeQueue.messages[:] = [
            ["m1", json.dumps({"status": 200, "job": "<&>"}), 0],
            ["m2", json.dumps({"status": 401}), 0],
            ["m3", json.dumps({"status": 503}), 0],
        ]
        env = script_env(
            tmp,
            QUEUE_URL=f"https://{RELEASE}-queue:{queue.server_address[1]}/000000000000/transcode",
            DEAD_LETTER_QUEUE_URL=f"https://{RELEASE}-queue:{queue.server_address[1]}/000000000000/transcode-dead",
            METRICS_PORT=str(metrics_port),
            QUEUE_REGION="elasticmq", QUEUE_ACCESS_KEY="AK", QUEUE_SECRET_KEY="SK",
            QUEUE_CA_FILE=f"{TLS}/ca.crt", WORKER_URL=f"http://127.0.0.1:{worker.server_address[1]}/",
            RECEIVE_WAIT_SECONDS="1", RETRY_DELAY_SECONDS="45")
        relay = subprocess.Popen([sys.executable, "-u", f"{FILES}/queue-relay.py"], env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            deadline = time.time() + 20
            while time.time() < deadline and len(FakeQueue.deleted) + len(FakeQueue.retried) < 3:
                time.sleep(0.2)
            time.sleep(0.3)
            with urllib.request.urlopen(f"http://127.0.0.1:{metrics_port}/metrics", timeout=10) as response:
                scraped = response.read().decode()
        finally:
            relay.terminate()
            out = relay.communicate(timeout=30)[0]
        self.assertEqual(relay.returncode, 0, out)
        self.assertEqual([json.loads(b)["status"] for b in FakeWorker.received], [200, 401, 503], out)
        self.assertEqual(json.loads(FakeWorker.received[0])["job"], "<&>", "the body reaches the worker unchanged")
        self.assertEqual(FakeQueue.deleted, ["rh-m1", "rh-m2"], out)
        self.assertEqual(FakeQueue.retried, [("rh-m3", "45")], out)
        for line in ('ochocast_relay_messages_total{queue="transcode",result="done"} 1',
                     'ochocast_relay_messages_total{queue="transcode",result="refused"} 1',
                     'ochocast_relay_messages_total{queue="transcode",result="retried"} 1',
                     'ochocast_relay_errors_total{queue="transcode",stage="receive"} 0',
                     'ochocast_queue_up{queue="transcode"} 1',
                     'ochocast_queue_messages{queue="transcode",kind="main"} 0',
                     'ochocast_queue_messages{queue="transcode",kind="dead_letter"} 2',
                     'ochocast_queue_messages_in_flight{queue="transcode",kind="dead_letter"} 0'):
            self.assertIn(line + "\n", scraped, scraped)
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
        FakeKubernetes.patches[:] = []
        api = tls_server(FakeKubernetes)
        sa = service_account(tmp)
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
        path, auth, ctype, body, _ = FakeKubernetes.patches[0]
        self.assertEqual(path, f"/apis/apps/v1/namespaces/ns/statefulsets/{RELEASE}-transcript/scale")
        self.assertEqual(auth, "Bearer sa-token")
        self.assertEqual(ctype, "application/merge-patch+json")
        self.assertEqual(body, {"spec": {"replicas": 1}})
        self.assertEqual(FakeKubernetes.patches[1][3], {"spec": {"replicas": 0}})


class FFmpegScaler(unittest.TestCase):
    POLL, COOLDOWN = 0.2, 1.5

    def path(self, mode):
        return f"/apis/apps/v1/namespaces/ns/deployments/{RELEASE}-ffmpeg-{mode}/scale"

    def patches(self, mode):
        return [(p[3]["spec"]["replicas"], p[4]) for p in FakeKubernetes.patches if p[0] == self.path(mode)]

    def wait(self, check, seconds=10):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if check():
                return True
            time.sleep(0.05)
        return False

    def env(self, queue_port, api_port, workers, **extra):
        return script_env(
            os.environ["TMP_DIR"], NAMESPACE="ns", WORKERS=json.dumps(workers),
            QUEUE_REGION="elasticmq", QUEUE_ACCESS_KEY="AK", QUEUE_SECRET_KEY="SK", QUEUE_CA_FILE=f"{TLS}/ca.crt",
            # A name of the chart's certificate, which the fake API serves.
            KUBERNETES_SERVICE_HOST=f"{RELEASE}-transcript-control", KUBERNETES_SERVICE_PORT=str(api_port),
            SERVICEACCOUNT_DIR=service_account(os.environ["TMP_DIR"]),
            POLL_SECONDS=str(self.POLL), COOLDOWN_SECONDS=str(self.COOLDOWN), **extra)

    def test_scales_each_worker_from_its_queue(self):
        queue, api = tls_server(FakeQueue), tls_server(FakeKubernetes)
        FakeKubernetes.patches[:], FakeKubernetes.gets[:] = [], []
        FakeQueue.dead = 3
        base = f"https://{RELEASE}-queue:{queue.server_address[1]}/000000000000"
        workers = [{"deployment": f"{RELEASE}-ffmpeg-{m}", "queue_url": f"{base}/{m}", "replicas": r,
                    "dead_letter_url": f"{base}/{m}-dead" if m == "transcode" else ""}
                   for m, r in (("transcode", 2), ("merge", 1), ("render", 1))]
        # transcode: idle at 0 with jobs waiting. merge: running a job (in flight). render: running, idle.
        FakeKubernetes.scales.update({self.path("transcode"): 0, self.path("merge"): 1, self.path("render"): 1})
        FakeQueue.depths.update({"transcode": (2, 0), "merge": (0, 1), "render": (0, 0)})
        metrics_port = free_port()
        scaler = subprocess.Popen([sys.executable, "-u", f"{FILES}/ffmpeg-scaler.py"],
                                  env=self.env(queue.server_address[1], api.server_address[1], workers,
                                               METRICS_PORT=str(metrics_port)),
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        started = time.monotonic()
        try:
            # Jobs waiting: up to the worker's replicas (2), not 1.
            self.assertTrue(self.wait(lambda: self.patches("transcode")), "transcode never scaled up")
            self.assertEqual(self.patches("transcode")[0][0], 2)
            # Idle render: stopped only after a full cooldown from the start (a restart never stops at once).
            self.assertTrue(self.wait(lambda: self.patches("render")), "render never scaled down")
            replicas, at = self.patches("render")[0]
            self.assertEqual(replicas, 0)
            self.assertGreaterEqual(at - started, self.COOLDOWN - self.POLL)

            # Transcode empties, then gets a job back before the cooldown ends: the cooldown starts again.
            FakeQueue.depths["transcode"] = (0, 0)
            t0 = time.monotonic()
            time.sleep(self.COOLDOWN * 0.6)
            FakeQueue.depths["transcode"] = (1, 0)
            time.sleep(self.POLL * 3)
            FakeQueue.depths["transcode"] = (0, 0)
            t1 = time.monotonic()
            self.assertTrue(self.wait(lambda: len(self.patches("transcode")) == 2), "transcode never scaled down")
            replicas, at = self.patches("transcode")[1]
            self.assertEqual(replicas, 0)
            self.assertGreater(at - t0, self.COOLDOWN + self.POLL, "a reading above 0 must restart the cooldown")
            self.assertGreaterEqual(at - t1, self.COOLDOWN - 2 * self.POLL)

            # Merge's queue stops answering: its worker is held, whatever the cooldown.
            FakeQueue.depths["merge"] = "error"
            time.sleep(self.COOLDOWN + 4 * self.POLL)
            with urllib.request.urlopen(f"http://127.0.0.1:{metrics_port}/metrics", timeout=10) as response:
                scraped = response.read().decode()
            with urllib.request.urlopen(f"http://127.0.0.1:{metrics_port}/health", timeout=10) as response:
                self.assertEqual(response.status, 200)
        finally:
            scaler.terminate()
            out = scaler.communicate(timeout=30)[0]
            queue.shutdown()
            api.shutdown()
            FakeQueue.depths.clear()
            FakeQueue.dead = 0
        self.assertEqual(scaler.returncode, 0, out)
        # Merge, busy then unreadable, was never touched; nothing patched without a change.
        self.assertEqual(self.patches("merge"), [], out)
        self.assertEqual([r for r, _ in self.patches("transcode")], [2, 0], out)
        self.assertEqual([r for r, _ in self.patches("render")], [0], out)
        self.assertTrue(all(p[1] == "Bearer sa-token" and p[2] == "application/merge-patch+json"
                            for p in FakeKubernetes.patches))
        self.assertTrue(all(g[0] in {self.path(m) for m in ("transcode", "merge", "render")} and g[1] == "Bearer sa-token"
                            for g in FakeKubernetes.gets))
        for line in ('ochocast_queue_up{queue="transcode"} 1',
                     'ochocast_queue_up{queue="merge"} 0',
                     'ochocast_queue_messages{queue="transcode",kind="main"} 0',
                     'ochocast_queue_messages{queue="transcode",kind="dead_letter"} 3',
                     'ochocast_queue_messages_in_flight{queue="render",kind="main"} 0',
                     f'ochocast_scaler_replicas{{queue="transcode",deployment="{RELEASE}-ffmpeg-transcode"}} 0',
                     f'ochocast_scaler_replicas{{queue="merge",deployment="{RELEASE}-ffmpeg-merge"}} 1',
                     'ochocast_scaler_scaled_total{direction="up"} 1',
                     'ochocast_scaler_scaled_total{direction="down"} 2',
                     'ochocast_scaler_errors_total{stage="kubernetes"} 0'):
            self.assertIn(line + "\n", scraped, scraped)
        self.assertNotIn('ochocast_queue_messages{queue="merge"', scraped, "an unread queue has no depth")

    def test_refuses_a_worker_it_could_not_start(self):
        base = "https://q.example.org/1"
        for workers, error in (
                ([{"deployment": "d", "queue_url": f"{base}/transcode", "replicas": 0}], "needs replicas of 1 or more"),
                ([{"deployment": "d", "queue_url": "http://q.example.org/1/t", "replicas": 1}], "must be https")):
            run = subprocess.run([sys.executable, f"{FILES}/ffmpeg-scaler.py"], env=self.env(1, 1, workers),
                                 capture_output=True, text=True, timeout=30)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(error, run.stderr)


def postgres_bin():
    """Directory of initdb, pg_ctl and psql: on PATH, or a Debian/Ubuntu cluster package (CI runners)."""
    import glob
    import shutil
    if shutil.which("initdb") and shutil.which("pg_ctl"):
        return os.path.dirname(shutil.which("initdb"))
    found = sorted(glob.glob("/usr/lib/postgresql/*/bin/initdb"))
    return os.path.dirname(found[-1]) if found else None


@unittest.skipUnless(postgres_bin(), "PostgreSQL server binaries not installed")
class Admins(unittest.TestCase):
    """files/admins.sql promotes the listed e-mails once their user row exists, and nothing else."""

    @classmethod
    def setUpClass(cls):
        import tempfile
        cls.bin = postgres_bin()
        cls.dir = tempfile.mkdtemp(prefix="pg", dir=os.environ["TMP_DIR"])
        env = dict(os.environ, LC_ALL="C", LANG="C")
        subprocess.run([f"{cls.bin}/initdb", "-D", f"{cls.dir}/data", "-U", "postgres", "-A", "trust", "--no-locale"],
                       check=True, capture_output=True, env=env)
        subprocess.run([f"{cls.bin}/pg_ctl", "-D", f"{cls.dir}/data", "-w", "-l", f"{cls.dir}/log", "-o",
                        f"-k {cls.dir} -c listen_addresses=''", "start"], check=True, capture_output=True, env=env)

    @classmethod
    def tearDownClass(cls):
        subprocess.run([f"{cls.bin}/pg_ctl", "-D", f"{cls.dir}/data", "-m", "immediate", "stop"], capture_output=True)

    def psql(self, *args):
        psql = f"{self.bin}/psql" if os.path.exists(f"{self.bin}/psql") else "psql"
        run = subprocess.run([psql, "-h", self.dir, "-U", "postgres", "-X", "-v", "ON_ERROR_STOP=1", *args],
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout

    def admins(self, emails):
        return self.psql("-v", f"emails={emails}", "-f", f"{FILES}/admins.sql")

    def test_promotes_listed_users_only_and_never_demotes(self):
        self.assertIn("no user table yet", self.admins("a@example.org"))
        self.psql("-c", "CREATE TABLE user_entity (id serial, email varchar UNIQUE NOT NULL, role varchar NOT NULL);"
                        "INSERT INTO user_entity (email, role) VALUES ('A@example.org', 'user'), ('b@example.org', 'user'),"
                        " ('c@example.org', 'admin'), ('d@example.org'' OR 1=1', 'user'), ('a@example.org.evil', 'user')")
        out = self.admins(" a@example.org , c@example.org,later@example.org,'); DROP TABLE user_entity; --")
        self.assertIn("A@example.org is now an administrator", out)
        self.assertNotIn("c@example.org is now", out, "an administrator already is one: no update")
        out = self.admins("a@example.org")
        self.assertNotIn("is now an administrator", out, "a second run changes nothing")
        self.assertEqual(self.psql("-tA", "-c", "SELECT email, role FROM user_entity ORDER BY id").split(), [
            "A@example.org|admin", "b@example.org|user", "c@example.org|admin", "d@example.org'", "OR",
            "1=1|user", "a@example.org.evil|user"])
        self.admins("")
        self.assertEqual(self.psql("-tA", "-c", "SELECT count(*) FROM user_entity WHERE role = 'admin'").strip(), "2",
                         "removing an address from the list demotes nobody")


class ContractCheck(unittest.TestCase):
    """contract/check.py finds the settings an application source reads, however it reads them."""

    @classmethod
    def setUpClass(cls):
        import importlib.util
        spec = importlib.util.spec_from_file_location("check", os.path.join(HERE, "..", "contract", "check.py"))
        cls.check = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.check)

    def names(self, text, ext=".ts"):
        return set(self.check.names_in(text, ext))

    def test_finds_settings_read_through_helpers(self):
        ts = """
            const a = process.env.DIRECT_READ;
            const b = process.env['BRACKET_READ'];
            const c = positiveInteger('TRANSCODING_REDISPATCH_AFTER_SECONDS', 7200) * 1000;
            const d = required("REQUIRED_ONE");
            const e = readEnv('READ_ENV');
            const f = envBool(`ENV_BOOL`);
            const g = optionalNumber('OPTIONAL_NUMBER', 3);
            const h = this.configService.get<number>('CONFIG_GET');
            const i = cfg.getOrThrow<string>('CONFIG_GET_OR_THROW');
            const j = this.settings.getOrThrow('ANY_GET_OR_THROW');
            const k = parse_int_setting('SNAKE_CASE_HELPER');
            const QUEUE_SETTINGS = ['LISTED_ONE', 'LISTED_TWO'];
        """
        self.assertEqual(self.names(ts), {
            "DIRECT_READ", "BRACKET_READ", "TRANSCODING_REDISPATCH_AFTER_SECONDS", "REQUIRED_ONE", "READ_ENV",
            "ENV_BOOL", "OPTIONAL_NUMBER", "CONFIG_GET", "CONFIG_GET_OR_THROW", "ANY_GET_OR_THROW",
            "SNAKE_CASE_HELPER", "LISTED_ONE", "LISTED_TWO"})
        go = 'port := os.Getenv("SERVER_PORT")\nmax := envInt("MAX_WORKERS", 4)\nid := mustGetenv("SFU_ID")'
        self.assertEqual(self.names(go, ".go"), {"SERVER_PORT", "MAX_WORKERS", "SFU_ID"})

    def test_finds_settings_read_through_helpers_defined_in_the_file(self):
        ts = """
            const seconds = (name: string, fallback: number) =>
              Number(process.env[name] || fallback);
            function flag(key: string) { return process.env[key] === 'true'; }
            const label = (text: string) => text.toUpperCase();
            const lease = seconds(
              'MULTI_LINE_SECONDS',
              3600,
            );
            const on = flag('LOCAL_FLAG');
            const l = label('NOT_A_SETTING');
        """
        self.assertEqual(self.names(ts), {"MULTI_LINE_SECONDS", "LOCAL_FLAG"})
        go = 'func durationEnv(name string, d time.Duration) time.Duration {\n v := os.Getenv(name)\n return d }\nt := durationEnv("GO_DURATION", time.Second)'
        self.assertEqual(self.names(go, ".go"), {"GO_DURATION"})

    def test_finds_frontend_settings_read_in_components(self):
        tsx = """
            const url = getEnv('REACT_APP_FROM_COMPONENT') || fallback;
            return <div title={getEnv("REACT_APP_IN_JSX")} />;
        """
        self.assertEqual(self.names(tsx, ".tsx"), {"REACT_APP_FROM_COMPONENT", "REACT_APP_IN_JSX"})

    def test_ignores_other_calls_with_upper_case_strings(self):
        ts = """
            this.logger.warn('UPLOAD_FAILED');
            throw new HttpException('NOT_FOUND', 404);
            headers.get('X_REQUEST_ID');
            const p = endpoint('API_ROOT');
            t('HELLO_WORLD');
            setInterval('TICK', 10);
            const role = requireRole('ADMIN');
        """
        self.assertEqual(self.names(ts), set())
        self.assertEqual(self.names('fmt.Println("DONE")\nlog.Printf("FAILED")', ".go"), set())


if __name__ == "__main__":
    unittest.main(verbosity=2)

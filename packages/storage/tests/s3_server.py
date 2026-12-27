"""S3 servers for tests: one in memory, and with SCALAKE_S3=minio a real one.

The one in memory knows only the requests that our client makes. It checks their
signatures with botocore and is strict about the rest. MinIO is built from
source: the project is archived and offers no downloads any more. The Go module
proxy still has the source, and Go checks it against the public checksum log.
Nothing of this ships."""

import fcntl
import hashlib
import html
import os
import re
import socket
import subprocess
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import uuid
from collections import Counter
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from xml.sax.saxutils import escape

import botocore.session
from botocore.auth import S3SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.config import Config
from botocore.credentials import Credentials

VERSION = "v0.0.0-20260212201848-7aac2a2c5b7c"
CACHE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "scalake" / f"minio-{VERSION}"


def build_minio():
    binary = CACHE / "minio"
    CACHE.mkdir(parents=True, exist_ok=True)
    # Several suites may want it at the same time
    with open(CACHE / "lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not binary.exists():
            print("building MinIO, once")
            environ = os.environ | {"GOBIN": str(CACHE), "GOFLAGS": "-trimpath"}
            subprocess.run(["go", "install", "-ldflags=-s -w", f"github.com/minio/minio@{VERSION}"], check=True, env=environ)
    return binary


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


KEYS = {"AWS_ACCESS_KEY_ID": "scalake-test", "AWS_SECRET_ACCESS_KEY": "scalake-test-secret"}


@contextmanager
def real():
    binary = build_minio()
    port = free_port()
    endpoint = f"http://127.0.0.1:{port}"
    with tempfile.TemporaryDirectory() as data, open(Path(data) / "log", "w") as log:
        server = subprocess.Popen(
            [binary, "server", "--address", f"127.0.0.1:{port}", "--console-address", f"127.0.0.1:{free_port()}", f"{data}/data"],
            env={
                "HOME": data, "PATH": os.environ["PATH"], "MINIO_UPDATE": "off",
                "MINIO_ROOT_USER": KEYS["AWS_ACCESS_KEY_ID"], "MINIO_ROOT_PASSWORD": KEYS["AWS_SECRET_ACCESS_KEY"],
            },
            stdout=log, stderr=subprocess.STDOUT,
        )
        try:
            for _ in range(150):
                assert server.poll() is None, (Path(data) / "log").read_text()
                try:
                    urllib.request.urlopen(f"{endpoint}/minio/health/ready", timeout=1)
                    break
                except OSError:
                    time.sleep(0.2)
            yield endpoint
        finally:
            server.terminate()
            server.wait()


class Refused(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # One bucket. Every object is (content, etag, metadata).
    lock, objects, uploads = threading.Lock(), {}, {}
    # Bytes of objects that were asked for, by key
    sent = Counter()

    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", headers={}):
        self.send_response(status)
        for name, value in {"Content-Length": len(body), **headers}.items():
            self.send_header(name, str(value))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def handle_request(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        try:
            self.check_signature(body)
            path, _, query = self.path.partition("?")
            query = dict(urllib.parse.parse_qsl(query, keep_blank_values=True))
            bucket, _, key = urllib.parse.unquote(path, errors="strict").removeprefix("/").partition("/")
            if bucket != "scalake":
                raise Refused(404, "NoSuchBucket")
            with self.lock:
                status, answer, headers = getattr(self, self.command.lower())(key, query, body)
            self.reply(status, answer, headers)
        except Refused as e:
            status, code = e.args
            self.reply(status, f"<Error><Code>{code}</Code></Error>".encode())

    do_GET = do_HEAD = do_PUT = do_POST = do_DELETE = handle_request

    def check_signature(self, body):
        found = re.fullmatch(r"AWS4-HMAC-SHA256 Credential=([^/]+)/[^,]+, ?SignedHeaders=([^,]+), ?Signature=(\w+)", self.headers.get("Authorization", ""))
        if not found or found[1] != KEYS["AWS_ACCESS_KEY_ID"]:
            raise Refused(403, "InvalidAccessKeyId")
        digest = self.headers["x-amz-content-sha256"]
        if digest != "UNSIGNED-PAYLOAD" and digest != hashlib.sha256(body).hexdigest():
            raise Refused(400, "XAmzContentSHA256Mismatch")
        signed = found[2].split(";")
        missing = [h for h in self.headers if h.lower().startswith("x-amz-") and h.lower() not in signed]
        request = AWSRequest(self.command, f"http://{self.headers['Host']}{self.path}", {h: self.headers[h] for h in signed})
        request.context["timestamp"] = self.headers["x-amz-date"]
        auth = S3SigV4Auth(Credentials(*KEYS.values()), "s3", "us-east-1")
        expected = auth.signature(auth.string_to_sign(request, auth.canonical_request(request)), request)
        if missing or "host" not in signed or expected != found[3]:
            raise Refused(403, "SignatureDoesNotMatch")

    def check_conditions(self, key):
        """Of a write"""
        current = self.objects.get(key)
        if self.headers.get("If-None-Match") == "*" and current:
            raise Refused(412, "PreconditionFailed")
        if etag := self.headers.get("If-Match"):
            if not current:
                raise Refused(404, "NoSuchKey")
            if current[1] != etag:
                raise Refused(412, "PreconditionFailed")

    def metadata(self):
        return {k: v for k, v in self.headers.items() if k.lower().startswith("x-amz-meta-")}

    def get(self, key, query, _):
        if not key:
            return self.list(query)
        if key not in self.objects:
            raise Refused(404, "NoSuchKey")
        content, etag, metadata = self.objects[key]
        if self.headers.get("If-Match", etag) != etag:
            raise Refused(412, "PreconditionFailed")
        headers = {"ETag": etag, **metadata}
        if not (range := self.headers.get("Range")):
            if self.command == "GET":
                self.sent[key] += len(content)
            return 200, content, headers
        first, last = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", range).groups())
        if first >= len(content) or last < first:
            raise Refused(416, "InvalidRange")
        last = min(last, len(content) - 1)
        if self.command == "GET":
            self.sent[key] += last + 1 - first
        return 206, memoryview(content)[first : last + 1], headers | {"Content-Range": f"bytes {first}-{last}/{len(content)}"}

    head = get

    def list(self, query):
        if "uploads" in query:
            uploads = "".join(f"<Upload><UploadId>{i}</UploadId></Upload>" for i in self.uploads)
            return 200, f"<ListMultipartUploadsResult>{uploads}</ListMultipartUploadsResult>".encode(), {}
        if query.get("list-type") != "2":
            raise Refused(400, "InvalidArgument")
        prefix, after = query.get("prefix", ""), query.get("start-after", "").encode()
        keys = sorted((k for k in self.objects if k.startswith(prefix) and k.encode() > after), key=str.encode)
        page = keys[: min(1000, int(query.get("max-keys", 1000)))]
        show = urllib.parse.quote if query.get("encoding-type") == "url" else escape
        contents = "".join(f"<Contents><Key>{show(k)}</Key><ETag>{escape(self.objects[k][1])}</ETag><Size>{len(self.objects[k][0])}</Size></Contents>" for k in page)
        more = str(len(page) < len(keys)).lower()
        return 200, f"<ListBucketResult><IsTruncated>{more}</IsTruncated>{contents}</ListBucketResult>".encode(), {}

    def put(self, key, query, body):
        if "uploadId" in query:
            if query["uploadId"] not in self.uploads:
                raise Refused(404, "NoSuchUpload")
            etag = f'"{hashlib.md5(body).hexdigest()}"'
            self.uploads[query["uploadId"]][2][int(query["partNumber"])] = (body, etag)
            return 200, b"", {"ETag": etag}
        self.check_conditions(key)
        etag = f'"{hashlib.md5(body).hexdigest()}"'
        self.objects[key] = (body, etag, self.metadata())
        return 200, b"", {"ETag": etag}

    def post(self, key, query, body):
        if "uploads" in query:
            name = uuid.uuid4().hex
            self.uploads[name] = (key, self.metadata(), {})
            return 200, f"<InitiateMultipartUploadResult><UploadId>{name}</UploadId></InitiateMultipartUploadResult>".encode(), {}
        if query["uploadId"] not in self.uploads:
            raise Refused(404, "NoSuchUpload")
        self.check_conditions(key)
        wanted, metadata, parts = self.uploads[query["uploadId"]]
        numbers = [int(n) for n in re.findall(r"<PartNumber>(\d+)</PartNumber>", body.decode())]
        etags = [html.unescape(e) for e in re.findall(r"<ETag>(.*?)</ETag>", body.decode())]
        if key != wanted or not numbers or numbers != sorted(set(numbers)):
            raise Refused(400, "InvalidPartOrder")
        if [parts.get(n, (0, 0))[1] for n in numbers] != etags:
            raise Refused(400, "InvalidPart")
        if any(len(parts[n][0]) < 5 << 20 for n in numbers[:-1]):
            raise Refused(400, "EntityTooSmall")
        content = b"".join(parts[n][0] for n in numbers)
        etag = f'"{hashlib.md5("".join(etags).encode()).hexdigest()}-{len(numbers)}"'
        self.objects[key] = (content, etag, metadata)
        del self.uploads[query["uploadId"]]
        return 200, f"<CompleteMultipartUploadResult><ETag>{escape(etag)}</ETag></CompleteMultipartUploadResult>".encode(), {}

    def delete(self, key, query, _):
        if "uploadId" in query:
            if not self.uploads.pop(query["uploadId"], None):
                raise Refused(404, "NoSuchUpload")
        else:
            self.objects.pop(key, None)
        return 204, b"", {}


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128


@contextmanager
def in_memory():
    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_port}"
    finally:
        server.shutdown()


NAME = "MinIO" if os.environ.get("SCALAKE_S3") == "minio" else "S3 in memory"


@contextmanager
def s3():
    """A client, and the environment that leads to the server. There is a bucket `scalake`."""
    with real() if NAME == "MinIO" else in_memory() as endpoint:
        client = botocore.session.get_session().create_client(
            "s3", region_name="us-east-1", endpoint_url=endpoint,
            aws_access_key_id=KEYS["AWS_ACCESS_KEY_ID"], aws_secret_access_key=KEYS["AWS_SECRET_ACCESS_KEY"],
            config=Config(request_checksum_calculation="when_required", s3={"addressing_style": "path"}),
        )
        if NAME == "MinIO":
            client.create_bucket(Bucket="scalake")
        environ = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")} | KEYS
        yield client, environ | {"AWS_ENDPOINT_URL": endpoint}

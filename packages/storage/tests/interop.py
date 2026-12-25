"""Checks the recorded signatures against botocore, then runs the conformance
suite against MinIO, which it builds once and starts on a free port.

The MinIO project is archived and offers no downloads any more. The Go module
proxy still has the source, and Go checks it against the public checksum log.
It is a test tool: nothing of it ships."""

import os
import socket
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

import botocore.session

import record_sigv4

VERSION = "v0.0.0-20260212201848-7aac2a2c5b7c"
HERE = Path(__file__).parent
CACHE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "scalake" / f"minio-{VERSION}"


def build_minio():
    binary = CACHE / "minio"
    if not binary.exists():
        print("building MinIO, once")
        environ = os.environ | {"GOBIN": str(CACHE), "GOFLAGS": "-trimpath"}
        subprocess.run(["go", "install", "-ldflags=-s -w", f"github.com/minio/minio@{VERSION}"], check=True, env=environ)
    return binary


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main():
    assert record_sigv4.TARGET.read_text() == record_sigv4.record(), "run tests/record_sigv4.py"
    print("signatures are what botocore makes")
    binary = build_minio()
    keys = {"AWS_ACCESS_KEY_ID": "scalake-test", "AWS_SECRET_ACCESS_KEY": "scalake-test-secret"}
    port = free_port()
    endpoint = f"http://127.0.0.1:{port}"
    with tempfile.TemporaryDirectory() as data, open(Path(data) / "log", "w") as log:
        server = subprocess.Popen(
            [binary, "server", "--address", f"127.0.0.1:{port}", "--console-address", f"127.0.0.1:{free_port()}", f"{data}/data"],
            env={
                "HOME": data, "PATH": os.environ["PATH"], "MINIO_UPDATE": "off",
                "MINIO_ROOT_USER": keys["AWS_ACCESS_KEY_ID"], "MINIO_ROOT_PASSWORD": keys["AWS_SECRET_ACCESS_KEY"],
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
            client = botocore.session.get_session().create_client(
                "s3", region_name="us-east-1", endpoint_url=endpoint,
                aws_access_key_id=keys["AWS_ACCESS_KEY_ID"], aws_secret_access_key=keys["AWS_SECRET_ACCESS_KEY"],
            )
            client.create_bucket(Bucket="scalake")
            environ = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")} | keys
            environ |= {"SCALAKE_TEST_ENDPOINT": endpoint, "SCALAKE_TEST_BUCKET": "scalake"}
            subprocess.run(["zig", "build", "test-s3", "--summary", "all"], check=True, env=environ, cwd=HERE.parent)
            assert "Uploads" not in client.list_multipart_uploads(Bucket="scalake"), "an upload was left behind"
            assert "Contents" not in client.list_objects_v2(Bucket="scalake"), "an object was left behind"
            print("the conformance suite passes on MinIO")
        finally:
            server.terminate()
            server.wait()


main()

"""Checks the recorded signatures against botocore, then runs the conformance
suite against an S3 server."""

import os
import subprocess
from pathlib import Path

import record_sigv4
from s3_server import NAME, s3


def main():
    assert record_sigv4.TARGET.read_text() == record_sigv4.record(), "run tests/record_sigv4.py"
    print("signatures are what botocore makes")
    with s3() as (client, environ):
        environ |= {"SCALAKE_TEST_ENDPOINT": environ.pop("AWS_ENDPOINT_URL"), "SCALAKE_TEST_BUCKET": "scalake"}
        subprocess.run(["zig", "build", "test-s3", "--summary", "all", f"-Dcpu={os.environ.get('ZIG_CPU', 'native')}"], check=True, env=environ, cwd=Path(__file__).parent.parent)
        assert "Uploads" not in client.list_multipart_uploads(Bucket="scalake"), "an upload was left behind"
        assert "Contents" not in client.list_objects_v2(Bucket="scalake"), "an object was left behind"
        print(f"the conformance suite passes on {NAME}")


main()

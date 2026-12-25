"""Records what botocore signs, in src/sigv4_cases.json."""

import calendar
import json
import random
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock
from urllib.parse import quote

import botocore.auth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials

TARGET = Path(__file__).parent.parent / "src/sigv4_cases.json"
CHARACTERS = "abcXYZ019-._~ +%?#&=:;,@!$'()*[]{}\"<>\\^`|é漢🎉"


def record():
    rng = random.Random(20261226)
    text = lambda n: "".join(rng.choice(CHARACTERS) for _ in range(rng.randint(1, n)))
    cases = []
    for i in range(120):
        method = rng.choice(["GET", "PUT", "POST", "HEAD", "DELETE"])
        path = "/" + "/".join(text(12) for _ in range(rng.randint(1, 4)))
        query = [{"name": text(5) + str(n), "value": rng.choice(["", text(9)])} for n in range(rng.randint(0, 4))]
        names = rng.sample(["range", "if-match", "if-none-match", "x-amz-meta-a"], rng.randint(0, 4))
        headers = [{"name": n, "value": f"v{rng.random()} {n}"} for n in names]
        body = text(40) if method in ("PUT", "POST") else ""
        host = rng.choice(["bucket.s3.eu-central-1.amazonaws.com", "localhost:9000"])
        region = rng.choice(["us-east-1", "eu-central-1"])
        time = rng.randrange(0, 4102444800)
        token = rng.choice([None, "FQoGZXIvYXdzE//token+=="])
        target = quote(path, safe="/-_.~")
        if query:
            pairs = sorted((quote(q["name"], safe="-_.~"), quote(q["value"], safe="-_.~")) for q in query)
            target += "?" + "&".join(f"{n}={v}" for n, v in pairs)

        request = AWSRequest(method, f"http://{host}{target}", {h["name"]: h["value"] for h in headers}, body.encode())
        moment = datetime.fromtimestamp(time, timezone.utc)
        signer = botocore.auth.S3SigV4Auth(Credentials("AKIDEXAMPLE", "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", token), "s3", region)
        request.context["client_config"] = None
        request.context["payload_signing_enabled"] = True
        with mock.patch.object(botocore.auth, "get_current_datetime", lambda remove_tzinfo=True: moment.replace(tzinfo=None)):
            signer.add_auth(request)
        assert request.headers["X-Amz-Date"] == moment.strftime("%Y%m%dT%H%M%SZ")
        cases.append({
            "method": method, "host": host, "path": path, "query": query, "headers": headers, "body": body,
            "region": region, "time": time, "access_key": "AKIDEXAMPLE",
            "secret_key": "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", "session_token": token,
            "target": target, "authorization": request.headers["Authorization"],
        })
    return "[\n" + ",\n".join(json.dumps(c, ensure_ascii=False) for c in cases) + "\n]\n"


if __name__ == "__main__":
    TARGET.write_text(record())

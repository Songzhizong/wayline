"""Create a staged, signed library inside the disposable local-runtime fixture."""
import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
from service_library import encode, publish

work, bundle = map(Path, sys.argv[1:])
with tempfile.TemporaryDirectory(dir=work) as tmp:
    folder = Path(tmp)
    key = folder / "key"
    subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", key], check=True)
    public = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"])
    (bundle / "Routing-Keys.txt").write_bytes(base64.b64encode(public[-32:]))
    data = json.loads((bundle / "services.json").read_bytes())
    data["entries"]["openai"] = [dict(type="domainSuffix", value="example.org")]
    data["published"] += 1
    data["revision"] = str(uuid.uuid4())
    body = encode(data)
    (folder / "services.json").write_bytes(body)
    publish(folder, key)
    envelope = (folder / "manifest.json").read_bytes()
    (work / "pending.json").write_bytes(encode(dict(
        envelope=base64.b64encode(envelope).decode(), body=base64.b64encode(body).decode())))

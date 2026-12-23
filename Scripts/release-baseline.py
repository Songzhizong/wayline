"""Download both DMGs from the same latest public Wayline release."""
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path


def curl(*args):
    return subprocess.check_output(["curl", "--proto", "=https", "--proto-redir", "=https",
                                    "--connect-timeout", "15", "--speed-limit", "1024", "--speed-time", "60",
                                    "--fail", "--silent", "--show-error", "--location", "--retry", "3", *args])


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return "sha256:" + digest.hexdigest()


def main(dest):
    release = json.loads(curl("https://api.github.com/repos/Songzhizong/wayline/releases/latest"))
    tag = release["tag_name"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag) or release["draft"] or release["prerelease"]:
        raise SystemExit("Expected a published stable Wayline release")
    for chip in ["Intel", "Apple-Silicon"]:
        pattern = rf"Wayline-{re.escape(tag[1:])}-[0-9]+-{chip}\.dmg"
        asset, = [a for a in release["assets"] if re.fullmatch(pattern, a["name"])]
        target = dest / asset["name"]
        cached = Path("dist") / asset["name"]
        expected = asset.get("digest")
        if cached.is_file() and expected and checksum(cached) == expected:
            shutil.copyfile(cached, target)
        else:
            curl("--output", str(target), asset["browser_download_url"])
        if expected and checksum(target) != expected:
            raise SystemExit(f"Release asset digest mismatch: {target.name}")


if __name__ == "__main__":
    main(Path(sys.argv[1]))

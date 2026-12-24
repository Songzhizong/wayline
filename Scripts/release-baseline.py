"""Download both DMGs from the same latest public Wayline release."""
import hashlib
import json
import plistlib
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


def check_upgrade(info, prior_version, prior_build):
    def version(value):
        return tuple(map(int, value.split(".")))

    if (version(info["CFBundleShortVersionString"]) <= version(prior_version)
            or int(info["CFBundleVersion"]) <= int(prior_build)):
        sys.exit("正式发布的版本号和构建号必须同时高于上一公开版本。")


def main(dest, check_version=False):
    release = json.loads(curl("https://api.github.com/repos/Songzhizong/wayline/releases/latest"))
    tag = release["tag_name"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag) or release["draft"] or release["prerelease"]:
        raise SystemExit("Expected a published stable Wayline release")
    if check_version:
        with Path("Configuration/CommandLineInfo.plist").open("rb") as stream:
            info = plistlib.load(stream)
    for chip in ["Intel", "Apple-Silicon"]:
        pattern = rf"Wayline-{re.escape(tag[1:])}-[0-9]+-{chip}\.dmg"
        asset, = [a for a in release["assets"] if re.fullmatch(pattern, a["name"])]
        if check_version:
            check_upgrade(info, tag[1:], asset["name"].split("-")[2])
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
    main(Path(sys.argv[1]), "--check-version" in sys.argv[2:])

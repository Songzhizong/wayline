"""Prepare a release or download both DMGs from the latest public stable release."""
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path


LATEST_RELEASE = "https://api.github.com/repos/Songzhizong/wayline/releases/latest"


def curl(*args):
    env = os.environ.copy()
    token = env.pop("GITHUB_TOKEN", None)
    # Keep credentials out of argv, tracebacks and asset downloads.
    header = None
    if token and args == (LATEST_RELEASE,):
        header = f"Authorization: Bearer {token}\n".encode()
        args = ("--header", "@-", *args)
    return subprocess.check_output(["curl", "--proto", "=https", "--proto-redir", "=https",
                                    "--connect-timeout", "15", "--speed-limit", "1024", "--speed-time", "60",
                                    "--fail", "--silent", "--show-error", "--location", "--retry", "3", *args],
                                   input=header, env=env)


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
            or int(info["CFBundleVersion"]) != int(prior_build) + 1):
        sys.exit("版本号须高于上一公开正式版，构建号须恰好加一。")


def latest_release():
    release = json.loads(curl(LATEST_RELEASE))
    tag = release["tag_name"]
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag) or release["draft"] or release["prerelease"]:
        raise SystemExit("Expected a published stable Wayline release")
    return release


def tagged_build(tag):
    url = f"https://raw.githubusercontent.com/Songzhizong/wayline/refs/tags/{tag}/Configuration/CommandLineInfo.plist"
    info = plistlib.loads(curl(url))
    build = info.get("CFBundleVersion")
    if info.get("CFBundleShortVersionString") != tag[1:] or not isinstance(build, str) or not re.fullmatch("[0-9]+", build):
        sys.exit(f"{tag} 的 CommandLineInfo.plist 版本不匹配或构建号无效。")
    return build


def baseline_images(release):
    tag = release["tag_name"]
    images = []
    for chip in ["Intel", "Apple-Silicon"]:
        pattern = rf"Wayline-{re.escape(tag[1:])}(?:-[0-9]+)?-{chip}\.dmg"
        matches = [a for a in release["assets"] if re.fullmatch(pattern, a["name"])]
        if len(matches) != 1:
            sys.exit(f"{tag} 未找到唯一的 {chip} 正式版镜像。")
        images.append(matches[0])
    return images


def prepare(version, prior_version, prior_build, directory=Path("Configuration")):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        sys.exit("请提供三段数字版本号。")
    build = str(int(prior_build) + 1)
    values = {"CFBundleShortVersionString": version, "CFBundleVersion": build}
    check_upgrade(values, prior_version, prior_build)
    plist = directory / "CommandLineInfo.plist"
    config = directory / "Base.xcconfig"
    xml, text = plist.read_text(), config.read_text()
    for key, setting in [("CFBundleShortVersionString", "MARKETING_VERSION"),
                         ("CFBundleVersion", "CURRENT_PROJECT_VERSION")]:
        xml, count = re.subn(rf"(<key>{key}</key>\s*<string>)[^<]*", rf"\g<1>{values[key]}", xml)
        text, lines = re.subn(rf"^{setting} = .+$", f"{setting} = {values[key]}", text, flags=re.M)
        if count != 1 or lines != 1:
            sys.exit(f"无法唯一定位版本配置 {key} / {setting}。")
    for path, updated in [(plist, xml), (config, text)]:
        if path.read_text() != updated:
            path.write_text(updated)
    print(f"Wayline {prior_version} ({prior_build}) → {version} ({build})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dest", type=Path, nargs="?")
    parser.add_argument("--prepare", metavar="VERSION")
    parser.add_argument("--check-version", action="store_true")
    args = parser.parse_args()
    if (args.dest is None) == (args.prepare is None) or (args.prepare is not None and args.check_version):
        parser.error("请选择 --prepare VERSION 或下载目录 [--check-version]。")
    release = latest_release()
    if args.prepare is not None or args.check_version:
        tag = release["tag_name"]
        prior_build = tagged_build(tag)
        if args.prepare is not None:
            return prepare(args.prepare, tag[1:], prior_build)
        with Path("Configuration/CommandLineInfo.plist").open("rb") as stream:
            check_upgrade(plistlib.load(stream), tag[1:], prior_build)
    for asset in baseline_images(release):
        target = args.dest / asset["name"]
        cached = Path("dist") / asset["name"]
        expected = asset.get("digest")
        if cached.is_file() and expected and checksum(cached) == expected:
            shutil.copyfile(cached, target)
        else:
            curl("--output", str(target), asset["browser_download_url"])
        if expected and checksum(target) != expected:
            raise SystemExit(f"Release asset digest mismatch: {target.name}")


if __name__ == "__main__":
    main()

"""Validate the checked-out release before requesting signing approval."""
import os
from pathlib import Path
import plistlib
import re
import subprocess


def plan(event, ref, default_branch, version, build, allow_helper):
    tag = f"v{version}"
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag) or not re.fullmatch("[0-9]+", build):
        raise SystemExit("无效的发布版本或构建号。")
    manual = event == "workflow_dispatch"
    if not (manual and ref == f"refs/heads/{default_branch}" or
            event in ("push", "workflow_dispatch") and ref == f"refs/tags/{tag}"):
        raise SystemExit("仅允许从默认分支手动运行或使用与版本一致的标签。")
    rotate = tag == "v0.1.6"
    return tag, rotate, rotate or (manual and allow_helper)


def main():
    env = os.environ
    branch = env["DEFAULT_BRANCH"]
    info = plistlib.loads(Path("Configuration/CommandLineInfo.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    tag, rotate, helper = plan(env["GITHUB_EVENT_NAME"], env["GITHUB_REF"], branch,
                               version, build, env.get("ALLOW_HELPER") == "true")
    config = Path("Configuration/Base.xcconfig").read_text().splitlines()
    if f"MARKETING_VERSION = {version}" not in config or f"CURRENT_PROJECT_VERSION = {build}" not in config:
        raise SystemExit("两份版本配置不一致。")
    sha = env["GITHUB_SHA"]
    for ref in ("HEAD", f"refs/tags/{tag}"):
        if subprocess.check_output(["git", "rev-parse", "--verify", ref + "^{commit}"], text=True).strip() != sha:
            raise SystemExit("标签、工作区与触发提交不一致。")
    if subprocess.run(["git", "merge-base", "--is-ancestor", sha, f"refs/remotes/origin/{branch}"]).returncode:
        raise SystemExit("发布提交必须已合入默认分支。")
    with open(env["GITHUB_OUTPUT"], "a") as output:
        print(f"tag={tag}\nrotate={str(rotate).lower()}\nhelper={str(helper).lower()}", file=output)
    with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### {tag} · Build {build} · `{sha}`", file=summary)
        if rotate:
            print("本次批准包括更换证书和服务重新授权。旧版用户需手动升级。", file=summary)
        elif helper:
            print("本次批准允许 Helper 变化及重新授权。", file=summary)


if __name__ == "__main__":
    main()

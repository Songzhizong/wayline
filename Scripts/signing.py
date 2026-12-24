"""Resolve the same local signing identity across builds and architectures."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import tempfile
import time

NAME = "Wayline Local Code Signing"
STATE = Path.home() / "Library/Application Support/WaylineBuild"
SECURITY = "/usr/bin/security"
OPENSSL = "/usr/bin/openssl"


def output(*args):
    return subprocess.check_output(args, text=True)


def inventory(name=NAME, keychains=()):
    identities = output(SECURITY, "find-identity", "-p", "codesigning", *keychains)
    matches = set(re.findall(r'\b([A-F0-9]{40}) "' + re.escape(name) + '"', identities))
    pem = output(SECURITY, "find-certificate", "-a", "-c", name, "-p", *keychains)
    certs = {}
    for block in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem, re.S):
        der = ssl.PEM_cert_to_DER_cert(block)
        fingerprint = hashlib.sha1(der).hexdigest().upper()
        dates = subprocess.check_output([OPENSSL, "x509", "-noout", "-dates"],
                                        input=block + "\n", text=True)
        start, end = [ssl.cert_time_to_seconds(line.split("=", 1)[1])
                      for line in dates.splitlines()]
        certs[fingerprint] = start <= time.time() < end
    return matches, certs


def create_identity():
    login = Path.home() / "Library/Keychains/login.keychain-db"
    if not login.is_file():
        raise SystemExit("未找到登录钥匙串，请先检查「钥匙串访问」。")
    print(f"首次构建，正在登录钥匙串中创建 {NAME}。", file=sys.stderr)
    with tempfile.TemporaryDirectory(prefix="wayline-sign-") as tmp:
        config = Path(tmp) / "openssl.cnf"
        config.write_text(f"""[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = {NAME}
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
""")
        subprocess.run([OPENSSL, "req", "-newkey", "rsa:3072", "-nodes", "-x509",
                        "-sha256", "-days", "3650", "-config", str(config),
                        "-keyout", "key", "-out", "cert"], cwd=tmp, check=True)
        # Private directory, no passphrase on the command line. Only codesign
        # receives access to the non-exportable key. No trust settings change.
        bundle = Path(tmp) / "identity.pem"
        bundle.write_bytes((Path(tmp) / "key").read_bytes() + (Path(tmp) / "cert").read_bytes())
        output(SECURITY, "import", str(bundle), "-k", str(login),
               "-f", "pemseq", "-x", "-T", "/usr/bin/codesign")
        der = ssl.PEM_cert_to_DER_cert((Path(tmp) / "cert").read_text())
        return hashlib.sha1(der).hexdigest().upper()


def resolve(pin, initialize):
    matches, certs = inventory()
    if pin is None and not matches and not certs and initialize:
        pin = create_identity()
        matches, certs = inventory()
    if pin is None and len(matches) == 1:
        pin = next(iter(matches))
    if pin not in matches:
        if pin is not None:
            reason = "指定的签名身份不可用，请解锁登录钥匙串并检查证书和配对私钥。"
        elif matches:
            reason = f"有多个 {NAME} 身份，请明确选择一个。"
        elif certs:
            reason = f"已找到相关证书，但没有可用的 {NAME} 身份，请检查证书用途及配对私钥。"
        else:
            reason = "缺少签名身份，请先运行 ./Scripts/build.sh。"
        if matches:
            reason += "\n运行 python3 -I Scripts/signing.py --select 指纹，可选指纹如下\n"
            reason += "\n".join(sorted(matches))
        raise SystemExit(reason + "\n修复步骤见 docs/development.md 的「本地代码签名」。")
    if not certs.get(pin):
        raise SystemExit("签名证书已过期、尚未生效或不可读。请检查系统时间，恢复有效身份或用 --select 选择新身份。")
    return pin


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--initialize", action="store_true")
    mode.add_argument("--select", type=str.upper)
    parser.add_argument("--release", action="store_true", help="pin the local DMG publisher")
    args = parser.parse_args()
    chain = os.environ.get("WAYLINE_RELEASE_KEYCHAIN")
    if chain is not None:
        expected = os.environ.get("WAYLINE_BUILD_IDENTITY", "")
        if args.select or not chain or not re.fullmatch("[A-F0-9]{40}", expected):
            sys.exit("缺少有效的云端发布身份。")
        matches, certs = inventory("Wayline Release Signing", (chain,))
        if matches != {expected} or not certs.get(expected):
            sys.exit("临时钥匙串中的发布身份无效或与指定指纹不符。")
        print(expected)
        return
    os.umask(0o077)
    STATE.mkdir(parents=True, exist_ok=True)
    record = STATE / "identity"
    with (STATE / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        saved = record.read_text().strip() if record.exists() else None
        pin = resolve(args.select if args.select is not None else saved, args.initialize)
        expected = os.environ.get("WAYLINE_BUILD_IDENTITY")
        if expected and expected != pin:
            sys.exit("构建期间签名身份发生变化，请重新构建。")
        if args.release:
            publisher = STATE / "release-identity"
            if publisher.exists() and publisher.read_text().strip() != pin:
                sys.exit("当前身份与本机上次发布身份不一致，已停止打包。请恢复原签名或参阅 docs/distribution.md。")
            if not publisher.exists():
                with publisher.open("x") as first:
                    first.write(pin + "\n")
        if pin != saved:
            temp = STATE / "identity.tmp"
            temp.write_text(pin + "\n")
            temp.replace(record)
        print(pin)


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError, ValueError) as error:
        sys.exit(f"签名初始化失败，请检查登录钥匙串是否已解锁及签名权限。{error}")

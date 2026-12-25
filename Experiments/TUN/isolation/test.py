"""No hypervisor calls or network changes. All guest device commands are simulated."""
import runpy
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent
host = runpy.run_path(str(ROOT / "host.py"))

# Inject shell functions only in the test copy. State is kept in the parent shell.
MOCK = r"""
sysctl() { if [ "$fault" = host ]; then echo 0; else echo 1; fi; }
sw_vers() { echo 15.7.7; }
id() { echo 0; }
netstat() {
    echo 'Internet:'
    echo '127.0.0.1 127.0.0.1 UH lo0'
    if [ "$fault" = default ]; then echo 'default gateway UG en0'; fi
    if [ "$fault" = split ]; then echo '0/1 gateway UG en0'; fi
    if [ "$configured" = yes ]; then echo '203.0.113 link UCS feth40'; fi
    echo 'Internet6:'
    echo '::1 ::1 UH lo0'
    if [ "$fault" = ipv6 ]; then echo 'default gateway UG en0'; fi
}
exists40=no
exists41=no
configured=no
ifconfig() {
    case "$1" in
        -l)
            echo lo0 gif0 stf0
            if [ "$fault" = nic ]; then echo en0; fi
            if [ "$exists40" = yes ]; then echo feth40; fi
            if [ "$exists41" = yes ]; then echo feth41; fi
            return 0 ;;
        -a)
            echo 'lo0: flags'
            echo '  inet 127.0.0.1 netmask 0xff000000'
            if [ "$fault" = address ]; then echo '  inet6 2001:db8::1'; fi
            if [ "$configured" = yes ]; then
                echo 'feth40: flags'
                echo '  inet 203.0.113.5 netmask 0xffffff00'
            fi
            return 0 ;;
        feth40) peer=feth41 ;;
        feth41) peer=feth40 ;;
        *) exit 90 ;;
    esac
    case "${2:-}" in
        create)
            echo "create $1"
            if [ "$1" = feth40 ]; then exists40=yes
            elif [ "$fault" = second ]; then return 1
            else exists41=yes; fi ;;
        destroy)
            echo "destroy $1"
            if [ "$1" = feth40 ]; then exists40=no; configured=no; else exists41=no; fi ;;
        peer) [ "$fault" != peer ] ;;
        up) : ;;
        inet) configured=yes ;;
        '')
            if [ "$configured" = yes ] && [ "$fault" = reused ] && [ "$1" = feth41 ]; then
                echo '  ether changed'
            else echo "  ether original$1"; fi
            echo "  peer: $peer"
            echo '  status: active' ;;
        *) exit 91 ;;
    esac
}
"""


class Isolation(unittest.TestCase):
    def test_parallels(self):
        inspect = host["inspect"]
        devices = dict(cpu={}, memory={}, video={})
        vm = dict(Name=host["NAME"], Template="no", State="stopped", OS="macosx", Hardware=devices)
        self.assertIsNone(inspect([vm]))
        for case in ([], [vm, vm], [dict(vm, Name="other")], [dict(vm, State="suspended")],
                     [dict(vm, OS="other")], [dict(vm, Hardware={})]):
            self.assertTrue(inspect(case))
        for extra in (dict(net0={"enabled": False}), dict(net1={"type": "shared"}),
                      dict(usb={"enabled": True}), dict(wifi={})):
            self.assertTrue(inspect([dict(vm, Hardware={**devices, **extra})]))

    def guest(self, fault, action="--smoke"):
        source = (ROOT / "guest.sh").read_text()
        self.assertNotIn("/sbin/ifconfig", source)
        return subprocess.run(["/bin/sh", "-s", "--", action], text=True,
                              input="fault=" + fault + "\n" + MOCK + source,
                              capture_output=True, timeout=5)

    def test_read_only(self):
        result = self.guest("none", "--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("create", result.stdout)

    def test_refusal_before_create(self):
        for fault in ("host", "nic", "default", "split", "ipv6", "address"):
            result = self.guest(fault)
            self.assertEqual(result.returncode, 1, fault)
            self.assertNotIn("create", result.stdout)

    def test_cleanup(self):
        for fault in ("none", "peer", "second", "reused"):
            result = self.guest(fault)
            self.assertEqual(result.returncode, int(fault != "none"), result.stderr)
            self.assertIn("destroy feth40", result.stdout)
            self.assertEqual("destroy feth41" in result.stdout, fault in ("none", "peer"))


if __name__ == "__main__":
    unittest.main()

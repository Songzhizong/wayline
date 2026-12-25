"""Read-only Parallels inventory. Never print VM identifiers or addresses."""
import json
import subprocess
import sys

NAME = "Wayline-TUN-Lab"


def inspect(vms):
    if not isinstance(vms, list) or not all(isinstance(vm, dict) and vm.get("Name") for vm in vms):
        raise ValueError()
    candidates = [vm for vm in vms if vm["Name"] == NAME]
    if len(candidates) != 1:
        return "missing or ambiguous dedicated VM"
    vm = candidates[0]
    if vm.get("Template") != "no" or vm.get("State") not in ("stopped", "running"):
        return "require a stopped or running VM, not a template or suspended image"
    os_name = vm.get("OS")
    if not isinstance(os_name, str) or not os_name.lower().startswith(("macos", "mac os", "osx")):
        return "macOS guest type not confirmed"
    devices = vm.get("Hardware")
    if not isinstance(devices, dict) or not all(k in devices for k in ("cpu", "memory", "video")):
        return "incomplete hardware inventory"
    if any(k.lower().startswith(("net", "wifi", "ethernet")) for k in devices):
        return "remove all virtual network adapters, including disabled ones"
    if "usb" in devices and devices["usb"] != {"enabled": False}:
        return "disable USB passthrough"
    return None


def main():
    try:
        data = subprocess.run(["/usr/local/bin/prlctl", "list", "-a", "-i", "-j"],
                              capture_output=True, check=True, timeout=15)
        issue = inspect(json.loads(data.stdout))
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        issue = "Parallels inventory unavailable"
    if issue:
        print("BLOCK:", issue)
        return 1
    print("PASS: no VM network adapter reported. Verify isolation in guest separately.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Patch gVisor's fdbased.IsSocketFD() for HarmonyOS.

HarmonyOS SELinux denies fstat() on the TUN fd injected by the VPN extension
(`unix.Fstat(31,...) failed: permission denied`), so gVisor cannot create the
fdbased endpoint and the tun stack never starts — the VPN connects and then
black-holes. The only thing the check decides is "AF_PACKET socket or plain
tun character device", so on EPERM/EACCES the safe answer is "not a socket",
which is exactly what the fd is.

Idempotent: re-running is a no-op. Usage:
    scripts/patch-gvisor-ohos-fstat.py /path/to/gvisor@vX.Y.Z
"""
import os
import re
import stat
import sys

REL = "pkg/tcpip/link/fdbased/endpoint.go"
ORIGINAL = """	if err := unix.Fstat(fd, &stat); err != nil {
		return false, fmt.Errorf("unix.Fstat(%v,...) failed: %v", fd, err)
	}
"""
PATCHED = """	if err := unix.Fstat(fd, &stat); err != nil {
		// OHOS: the VPN extension's tun fd cannot be fstat'ed (SELinux
		// EPERM/EACCES). Only "is it an AF_PACKET socket" depends on this, and
		// a tun fd never is, so treat the failure as "not a socket".
		if err == unix.EPERM || err == unix.EACCES {
			return false, nil
		}
		return false, fmt.Errorf("unix.Fstat(%v,...) failed: %v", fd, err)
	}
"""


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    path = os.path.join(sys.argv[1], REL)
    if not os.path.isfile(path):
        print(f"patch-gvisor: {path} not found", file=sys.stderr)
        return 1

    with open(path, "r", encoding="utf-8") as f:
        text = f.read()

    if PATCHED in text:
        print("patch-gvisor: already patched")
        return 0
    if ORIGINAL not in text:
        print("patch-gvisor: unexpected source shape, refusing to patch", file=sys.stderr)
        return 1

    mode = os.stat(path).st_mode
    os.chmod(path, mode | stat.S_IWUSR)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text.replace(ORIGINAL, PATCHED, 1))

    with open(path, "r", encoding="utf-8") as f:
        if PATCHED not in f.read():
            print("patch-gvisor: verification failed", file=sys.stderr)
            return 1
    print(f"patch-gvisor: patched {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

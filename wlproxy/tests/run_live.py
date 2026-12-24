#!/usr/bin/env python3
"""Run all independent live test scenarios in parallel."""

import os
import subprocess
import sys
import tempfile

from _harness import DEFAULT_PROXY

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
    proxy = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PROXY
    size = sys.argv[2] if len(sys.argv) > 2 else "360x260"
    jobs = [
        ("live", [sys.executable, os.path.join(HERE, "live.py"), proxy, "main", size]),
        ("fullscreen", [sys.executable, os.path.join(HERE, "live_fullscreen.py"), proxy, "fs", size]),
        ("popup-real", [sys.executable, os.path.join(HERE, "live_popup.py"), proxy, "popup", size, "real"]),
        ("popup-cdp", [sys.executable, os.path.join(HERE, "live_popup.py"), proxy, "popup", size, "cdp"]),
        ("focus-on-demand", [sys.executable, os.path.join(HERE, "live_focus.py"), proxy, "focus", size, "on-demand"]),
        ("focus-none", [sys.executable, os.path.join(HERE, "live_focus.py"), proxy, "focus", size, "none"]),
    ]

    procs = []
    for name, cmd in jobs:
        logf = tempfile.TemporaryFile(mode="w+")
        p = subprocess.Popen(cmd, stdout=logf, stderr=subprocess.STDOUT)
        procs.append((name, p, logf))

    failed = []
    for name, p, logf in procs:
        rc = p.wait(timeout=90)
        logf.seek(0)
        print(f"=== {name} (exit {rc}) ===")
        print(logf.read().rstrip())
        logf.close()
        if rc != 0:
            failed.append(name)

    if failed:
        print(f"FAILED scenarios: {', '.join(failed)}", file=sys.stderr)
        sys.exit(1)
    print("ALL LIVE SCENARIOS PASSED")


if __name__ == "__main__":
    main()

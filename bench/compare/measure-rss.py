#!/usr/bin/env python3
"""Run a benchmark binary unmodified and emit its child Peak RSS (KiB) to stderr.

Uses POSIX getrusage(RUSAGE_CHILDREN).ru_maxrss after child exit — zero
perturbation to the child's inner timed loop. Normalizes macOS bytes to KiB
and Linux KiB verbatim.
"""
import resource
import subprocess
import sys

if len(sys.argv) < 2:
    sys.stderr.write("usage: measure-rss.py <cmd> [args...]\n")
    sys.exit(2)

proc = subprocess.run(sys.argv[1:])
ru = resource.getrusage(resource.RUSAGE_CHILDREN)
rss_kb = ru.ru_maxrss // 1024 if sys.platform == "darwin" else ru.ru_maxrss
sys.stderr.write(f"__PEAK_RSS_KB__={rss_kb}\n")
sys.exit(proc.returncode)

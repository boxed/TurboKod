#!/usr/bin/env python3
"""Run one build command per Mojo entry point, in parallel under a memory budget.

``xargs -P N`` treats every build alike, but they aren't: a test suite whose
tests drive ``Desktop`` peaks at 4-7 GB in the compiler, one that doesn't at a
few hundred MB. Four heavy builds at once on a 24 GB machine swap: a full
rebuild of the suites swapped out 1.1 GB and took 647 s under ``xargs -P 4``,
against no swapping and 608 s scheduled this way.

So each build gets the peak memory it needed last time (``<log>.mb``, written by
``build_entry_logged`` in lib.sh) and its last wall time (``<log>.secs``). The
longest builds start first, and another starts only while the running builds'
peaks fit in the budget, so small suites fill in around the big ones. A build
with no record yet is guessed from whether it imports ``turbokod.desktop``.

Usage (entry points on stdin, one per line):
    schedule_builds.py LOGDIR SUFFIX JOBS BUDGET_MB -- CMD [ARGS...]
runs ``CMD ARGS... <entry>`` for each. ``BUDGET_MB`` 0 means 75% of RAM.
Exits 1 if any build failed; the others still run to completion.
"""
import os
import subprocess
import sys
import time

_GUESS_HEAVY_MB = 9000
_GUESS_LIGHT_MB = 1500


def _ram_mb():
    try:
        out = subprocess.run(
            ["sysctl", "-n", "hw.memsize"], capture_output=True, text=True,
        ).stdout.strip()
        if out:
            return int(out) // (1024 * 1024)
    except OSError:
        pass
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    return int(line.split()[1]) // 1024
    except OSError:
        pass
    return 16 * 1024


def _read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def _imports_desktop(entry):
    try:
        with open(entry) as f:
            return "turbokod.desktop" in f.read()
    except OSError:
        return False


def main():
    if "--" not in sys.argv:
        sys.exit(__doc__)
    sep = sys.argv.index("--")
    logdir, suffix, jobs, budget = sys.argv[1:sep]
    cmd = sys.argv[sep + 1:]
    jobs = max(1, int(jobs))
    budget = int(budget) or _ram_mb() * 3 // 4

    pending = []
    for entry in (line.strip() for line in sys.stdin):
        if not entry:
            continue
        name = os.path.splitext(os.path.basename(entry))[0]
        log = os.path.join(logdir, name + suffix)
        mb = _read_int(log + ".mb")
        if mb is None:
            mb = _GUESS_HEAVY_MB if _imports_desktop(entry) else _GUESS_LIGHT_MB
        secs = _read_int(log + ".secs")
        # Unknown wall time: assume it scales with memory, so heavy goes first.
        pending.append((secs if secs is not None else mb // 10, mb, entry))
    pending.sort(key=lambda p: (-p[0], -p[1]))

    running = {}  # Popen -> mb
    failed = False
    while pending or running:
        in_use = sum(running.values())
        started = True
        while started and len(running) < jobs:
            started = False
            for position, (_, mb, entry) in enumerate(pending):
                # Something always runs, so an entry over the whole budget
                # still builds, alone.
                if not running or in_use + mb <= budget:
                    running[subprocess.Popen(cmd + [entry])] = mb
                    in_use += mb
                    del pending[position]
                    started = True
                    break
        time.sleep(0.2)
        for proc in [p for p in running if p.poll() is not None]:
            if proc.returncode != 0:
                failed = True
            del running[proc]
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

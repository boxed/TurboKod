#!/usr/bin/env python3
"""Keep the pinned nightly Mojo current.

The project builds with a nightly Mojo, pinned exactly in ``pixi.toml``
(nightlies break source compatibility often enough that an upgrade must be
a commit of its own, with the port that goes with it).

    scripts/mojo_nightly.py check     # say whether a newer nightly exists
    scripts/mojo_nightly.py upgrade   # pin the newest one and install it

``check --hook`` is the Claude Code SessionStart hook: one line when a newer
nightly exists, silence when the pin is current or the channel can't be
reached, and never a failing exit, so an offline session starts normally.

After ``upgrade``: ``scripts/typecheck.sh`` lists what the new compiler
rejects in a minute or so (no codegen), then ``make check`` before
committing ``pixi.toml`` + ``pixi.lock`` with the port.
"""
import pathlib
import re
import subprocess
import sys

CHANNEL = "https://conda.modular.com/max-nightly"
ROOT = pathlib.Path(__file__).resolve().parent.parent
PIXI_TOML = ROOT / "pixi.toml"
PIN = re.compile(r'^mojo = "==([^"]+)"$', re.M)


def pinned():
    m = PIN.search(PIXI_TOML.read_text())
    if not m:
        raise SystemExit("pixi.toml has no exact `mojo = \"==...\"` pin")
    return m.group(1)


def latest():
    out = subprocess.run(
        ["pixi", "search", "-c", CHANNEL, "mojo"],
        capture_output=True, text=True, timeout=20,
    ).stdout
    m = re.search(r"^Version\s+(\S+)", out, re.M)
    if not m:
        raise RuntimeError("no version in `pixi search` output")
    return m.group(1)


def _key(version):
    # 1.3.0.dev2026120405 -> (1, 3, 0, 2026120405); a release (no .dev)
    # sorts after every dev build of the same version.
    base, _, dev = version.partition(".dev")
    return tuple(int(p) for p in base.split(".")) + (int(dev) if dev else float("inf"),)


def check(hook):
    try:
        cur, new = pinned(), latest()
    except Exception as e:  # offline, pixi missing, ...
        if hook:
            return 0
        print(f"could not check: {e}", file=sys.stderr)
        return 1
    if _key(new) > _key(cur):
        print(f"A newer nightly Mojo is available: {new} (pinned: {cur}). "
              "Upgrade with scripts/mojo_nightly.py upgrade, then "
              "scripts/typecheck.sh and make check.")
    elif not hook:
        print(f"Pinned nightly {cur} is the latest.")
    return 0


def upgrade():
    cur, new = pinned(), latest()
    if _key(new) <= _key(cur):
        print(f"Pinned nightly {cur} is the latest.")
        return 0
    PIXI_TOML.write_text(PIN.sub(f'mojo = "=={new}"', PIXI_TOML.read_text()))
    subprocess.run(["pixi", "install"], cwd=ROOT, check=True)
    print(f"Pinned {new} (was {cur}). Next: scripts/typecheck.sh, then make check.")
    return 0


def main():
    args = sys.argv[1:]
    if args[:1] == ["check"]:
        return check("--hook" in args)
    if args == ["upgrade"]:
        return upgrade()
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())

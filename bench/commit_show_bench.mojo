"""Timing harness for showing a repo's newest commit in the git view.

    ./run.sh bench/commit_show_bench.mojo <repo-root>
"""

from std.sys import argv

from turbokod.geometry import Rect
from turbokod.highlight import GrammarRegistry
from turbokod.local_changes import LocalChanges, _PANE_COMMITS, _PANE_RIGHT_INFO
from turbokod.posix import monotonic_ms


def main():
    var args = argv()
    var root = String(args[1]) if len(args) > 1 else String(".")
    var registry = GrammarRegistry()
    var bounds = Rect(0, 0, 200, 50)
    var local_changes = LocalChanges()
    local_changes.open(root)
    local_changes.native_select(_PANE_COMMITS, 0, bounds)
    var t0 = monotonic_ms()
    local_changes.native_panels(registry, bounds)
    var t1 = monotonic_ms()
    print("show commit:", t1 - t0, "ms,", len(local_changes.info.lines), "rows,",
          len(local_changes._collapsed_rows), "diffs left out")
    if len(local_changes._collapsed_rows) == 0:
        return
    var row = local_changes._collapsed_rows[0]
    local_changes.info.scroll = row - 5
    local_changes.info.cursor = row
    local_changes.native_open(_PANE_RIGHT_INFO, row)
    t0 = monotonic_ms()
    local_changes.native_panels(registry, bounds)
    t1 = monotonic_ms()
    print("expand", local_changes._expanded_paths[0], ":", t1 - t0, "ms,",
          len(local_changes.info.lines), "rows; scroll kept:", local_changes.info.scroll == row - 5)

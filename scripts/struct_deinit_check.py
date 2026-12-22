#!/usr/bin/env python3
"""Flag big structs whose destructor would be inlined.

Mojo turns an error into a return value, so every call that can raise gets
its own cleanup path, and each path destroys every live local. A struct
with no ``__deinit__`` of its own is destroyed by a generated destructor
that is expanded in place there, field by field, nested structs included;
a declared one is a call (``@no_inline`` keeps it one). For a ``Desktop``
(hundreds of fields) held across a test's asserts, that made single test
functions 200k LLVM instructions, and LLVM, working through them one
function at a time, was most of a suite's build:
``test_desktop`` took 188 s, and 42 s once ``Desktop`` and the other big
structs got an out-of-line destructor:

    @no_inline
    def __deinit__(deinit self):
        pass

This estimates what each struct's inline destructor would destroy: one per
field, plus, for a field of another struct here, that struct's own estimate,
unless it destroys out of line. Above ``LIMIT``, the struct needs the
out-of-line destructor.

    scripts/struct_deinit_check.py           # list offenders, exit 1 if any
    scripts/struct_deinit_check.py --rank    # every struct, heaviest first
"""
import pathlib
import re
import sys

LIMIT = 40
SRC = pathlib.Path(__file__).resolve().parent.parent / "src" / "turbokod"


def parse():
    """name -> (field types, has out-of-line __deinit__, file:line)."""
    structs = {}
    for p in sorted(SRC.glob("*.mojo")):
        lines = p.read_text().split("\n")
        row = 0
        while row < len(lines):
            m = re.match(r"struct (\w+)", lines[row])
            if not m:
                row += 1
                continue
            name, where, fields, out_of_line = m.group(1), f"{p.name}:{row + 1}", [], False
            row += 1
            while row < len(lines) and (lines[row].startswith(" ") or not lines[row].strip()):
                f = re.match(r"    var \w+: (\w+)", lines[row])
                if f:
                    fields.append(f.group(1))
                if lines[row].strip() == "@no_inline" and row + 1 < len(lines) \
                        and lines[row + 1].lstrip().startswith("def __deinit__"):
                    out_of_line = True
                row += 1
            structs[name] = (fields, out_of_line, where)
    return structs


def weights(structs):
    memo = {}

    def weight(name, stack=()):
        if name in memo:
            return memo[name]
        w = 0
        for t in structs[name][0]:
            w += 1
            if t in structs and t not in stack and t != name and not structs[t][1]:
                w += weight(t, stack + (name,))
        memo[name] = w
        return w

    return {n: weight(n) for n in structs}


def main():
    structs = parse()
    w = weights(structs)
    if "--rank" in sys.argv:
        for n in sorted(w, key=lambda n: -w[n]):
            print(f"{w[n]:5d}  {'out of line' if structs[n][1] else '           '}  {n:24s} {structs[n][2]}")
        return 0
    bad = sorted((n for n in structs if w[n] > LIMIT and not structs[n][1]), key=lambda n: -w[n])
    for n in bad:
        print(f"{structs[n][2]}: struct {n} would inline ~{w[n]} field destructions "
              f"(limit {LIMIT}); give it `@no_inline def __deinit__(deinit self): pass`")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

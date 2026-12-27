"""Micro-benchmark for ``json.mojo``'s parser and encoder.

The payload shapes are the ones the editor actually moves:

* **didOpen** — one long string (a 1 MB source file): an escape every
  line (``\\n``) and quotes inside, so the string scans dominate.
* **grammar** — a TextMate grammar (550 KB): many short keys and regex
  strings dense with backslashes, nested objects.
* **semantic tokens** — an LSP ``semanticTokens/full`` reply: one flat
  array of 200k small integers.

Run: ``./run.sh bench/json_bench.mojo`` (from the repo root).
"""

from std.collections.list import List

from turbokod.file_io import read_file
from turbokod.json import (
    JsonValue, encode_json, json_array, json_int, json_object, json_str,
    parse_json,
)
from turbokod.posix import monotonic_ms


def _report(name: String, bytes: Int, rounds: Int, elapsed_ms: Int):
    var ms = Float64(max(elapsed_ms, 1)) / Float64(rounds)
    var mib_s = Float64(bytes) / (1024.0 * 1024.0) / (ms / 1000.0)
    print(name, ":", ms, "ms /round,", Int(mib_s), "MiB/s")


def _bench_parse(name: String, text: String, rounds: Int) raises:
    var keep = 0
    var t0 = monotonic_ms()
    for _ in range(rounds):
        var value = parse_json(text)
        keep += Int(value.kind == value.kind)
    _report(String("parse  ") + name, len(text.as_bytes()), rounds, monotonic_ms() - t0)
    if keep != rounds:
        print("unreachable")


def _bench_encode(name: String, value: JsonValue, rounds: Int):
    var total = 0
    var t0 = monotonic_ms()
    for _ in range(rounds):
        total += len(encode_json(value).as_bytes())
    _report(String("encode ") + name, total // rounds, rounds, monotonic_ms() - t0)


def main() raises:
    var source = read_file(String("src/turbokod/desktop.mojo"))
    var did_open = json_object()
    did_open.put(String("uri"), json_str(String("file:///src/turbokod/desktop.mojo")))
    did_open.put(String("languageId"), json_str(String("mojo")))
    did_open.put(String("version"), json_int(1))
    did_open.put(String("text"), json_str(source))
    var did_open_text = encode_json(did_open)

    var grammar_text = read_file(String("src/turbokod/grammars/cpp.tmLanguage.json"))
    var grammar = parse_json(grammar_text)

    var data = json_array()
    for index in range(200_000):
        data.append(json_int((index * 7919) % 120))
    var tokens = json_object()
    tokens.put(String("resultId"), json_str(String("1")))
    tokens.put(String("data"), data)
    var tokens_text = encode_json(tokens)

    _bench_parse(String("didOpen        "), did_open_text, 100)
    _bench_parse(String("grammar        "), grammar_text, 100)
    _bench_parse(String("semantic tokens"), tokens_text, 100)
    _bench_encode(String("didOpen        "), did_open, 100)
    _bench_encode(String("grammar        "), grammar, 100)
    _bench_encode(String("semantic tokens"), tokens, 100)

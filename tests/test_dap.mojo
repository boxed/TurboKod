"""Debug adapter, run manager and the test runner.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.collections.optional import Optional
from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.catalog import catalog_by_language
from turbokod.action_editor import action_language_options
from turbokod.canvas import Canvas
from turbokod.colors import (
    Attr, BLACK, DARK_GRAY, LIGHT_BLUE, LIGHT_GRAY, STYLE_UNDERLINE, WHITE
)
from turbokod.editor import Editor
from turbokod.lsp import LspProcess
from turbokod.breakpoint_store import (
    StoredBreakpoint, _bp_path, load_breakpoints, save_breakpoints
)
from turbokod.desktop import Desktop
from turbokod.file_io import join_path, make_parent_dirs, stat_file, write_file
from turbokod.project_targets import (
    ProjectTargets, RunTarget, pytest_python_files
)
from turbokod.debug_pane import (
    DEBUG_PANE_CLOSE, DebugPane, PANE_MODE_DEBUG, PANE_MODE_RUN,
)
from turbokod.run_manager import RunSession, drain_run_output, poll_run_exit
from turbokod.project_settings import ProjectSettings
from turbokod.json import JsonValue, json_object, parse_json
from turbokod.dap import (
    DAP_EVENT, DAP_REQUEST, DAP_RESPONSE, DapClient, classify_dap_message,
    dap_initialize_arguments
)
from turbokod.dap_dispatch import (
    DapCompletion, DapManager, DapStackFrame, DapVariable, _STATE_FAILED,
    _STATE_INITIALIZING, _STATE_TERMINATED, _is_index_name, _is_key_name,
    _parse_completions,
    _parse_scopes,
    _parse_stack_trace, _parse_variables
)
from turbokod.debugger_config import (
    built_in_debuggers, launch_arguments_for,
)
from turbokod.posix import (
    append_string_bytes, close_fd, getenv_value, monotonic_ms, pipe_pair,
    setenv_value, sleep_ms, write_buffer,
)
from turbokod.project_grammars import GrammarOverride
from turbokod.config import OnSaveAction
from turbokod.settings import Settings
from turbokod.events import (
    Event, KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_TAB, KEY_UP, MOD_NONE,
    MOUSE_BUTTON_LEFT
)
from turbokod.geometry import Point, Rect
from turbokod import Vt
from turbokod.test_pane import TestPane

from support import _key, _temp_path, setup_test_env


def _find_glyph_x(canvas: Canvas, y: Int, glyph: String) -> Int:
    """Locate the first column at row ``y`` whose glyph matches
    ``glyph``. Returns -1 when not found."""
    for x in range(canvas.width):
        if canvas.get(x, y).glyph == glyph:
            return x
    return -1


def _ps_open_targets(var src: ProjectTargets) -> ProjectSettings:
    var ps = ProjectSettings()
    ps.open(
        _temp_path(String("_ps_unit")), src^, List[GrammarOverride](),
        List[OnSaveAction](), List[OnSaveAction](),
    )
    ps.section = 1  # Targets
    return ps^


def _completion(label: String, type_name: String) -> DapCompletion:
    return DapCompletion(label, label, type_name, 0, 0)


def test_debug_pane_console_completions() raises:
    """Typing in the console asks the host for completions; the popup lists
    the answer filtered by the word before the cursor, Up/Down pick, Tab
    accepts (replacing the word), Esc closes, and an answer for text the
    user has since changed is dropped."""
    var pane = DebugPane()
    pane.focused = True
    pane.repl_enabled = True
    pane.set_mode(PANE_MODE_DEBUG)
    _ = pane.handle_key(Event.key_event(UInt32(ord("o")), MOD_NONE))
    _ = pane.handle_key(Event.key_event(UInt32(ord("s")), MOD_NONE))
    _ = pane.handle_key(Event.key_event(UInt32(ord(".")), MOD_NONE))
    _ = pane.handle_key(Event.key_event(UInt32(ord("p")), MOD_NONE))
    var request = pane.consume_completion_request()
    assert_true(Bool(request))
    assert_equal(request.value()[0], String("os.p"))
    assert_equal(request.value()[1], 4)
    assert_false(Bool(pane.consume_completion_request()))   # drained
    var items = List[DapCompletion]()
    items.append(_completion(String("path"), String("module")))
    items.append(_completion(String("pardir"), String("field")))
    items.append(_completion(String("sep"), String("field")))
    pane.set_completions(String("os.p"), 4, items^)
    var labels = pane.completion_labels()
    assert_equal(len(labels), 2)              # "sep" doesn't match "p"
    assert_equal(labels[0], String("path"))
    # The popup paints above the console line.
    var canvas = Canvas(80, 20)
    pane.visible = True
    pane.paint(canvas, Rect(0, 0, 80, 20))
    assert_true(pane._completion_rect.height() == 2)
    assert_equal(pane._completion_rect.b.y, pane._last_repl_y)
    # Typing narrows the same answer; Down/Up walk it.
    _ = pane.handle_key(Event.key_event(UInt32(ord("a")), MOD_NONE))
    assert_equal(len(pane.completion_labels()), 2)
    _ = pane.handle_key(Event.key_event(KEY_DOWN, MOD_NONE))
    # Tab accepts the selection, replacing the word being typed.
    assert_true(pane.handle_key(Event.key_event(KEY_TAB, MOD_NONE)))
    assert_equal(pane.repl_input.text, String("os.pardir"))
    assert_equal(pane.repl_input.cursor, 9)
    assert_equal(len(pane.completion_labels()), 0)
    # Enter with the popup open accepts instead of submitting.
    pane.repl_input.clear()
    _ = pane.handle_key(Event.key_event(UInt32(ord("p")), MOD_NONE))
    var more = List[DapCompletion]()
    more.append(_completion(String("print"), String("function")))
    pane.set_completions(String("p"), 1, more^)
    assert_true(pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE)))
    assert_equal(pane.repl_input.text, String("print"))
    assert_equal(pane.consume_repl_submit(), String(""))
    # Esc closes the popup without touching the text (or the dock).
    var again = List[DapCompletion]()
    again.append(_completion(String("print"), String("function")))
    pane.set_completions(String("print"), 5, again^)
    assert_equal(len(pane.completion_labels()), 1)
    assert_true(pane.handle_key(Event.key_event(KEY_ESC, MOD_NONE)))
    assert_equal(len(pane.completion_labels()), 0)
    assert_equal(pane.repl_input.text, String("print"))
    # A stale answer — for text the user has since deleted — is dropped.
    var stale = List[DapCompletion]()
    stale.append(_completion(String("zzz"), String("")))
    pane.set_completions(String("zz"), 2, stale^)
    assert_equal(len(pane.completion_labels()), 0)
    # Tab with no popup asks for completions explicitly.
    assert_true(pane.handle_key(Event.key_event(KEY_TAB, MOD_NONE)))
    assert_true(Bool(pane.consume_completion_request()))


def test_debug_pane_console_key_completions() raises:
    """Inside ``expr[`` the console offers the container's keys: it asks
    the host for ``expr``'s keys once, filters them exactly as the key is
    typed, shows string keys in the quote the user typed, and inserts the
    key with the closing ``]``. ``expr[name`` stays name completion."""
    var pane = DebugPane()
    pane.focused = True
    pane.repl_enabled = True
    pane.set_mode(PANE_MODE_DEBUG)
    for cp in String("d['b']['").codepoints():
        _ = pane.handle_key(Event.key_event(UInt32(Int(cp)), MOD_NONE))
    assert_equal(pane.consume_keys_request(), String("d['b']"))
    assert_false(pane.consume_completion_request().__bool__())
    var keys = List[String]()
    keys.append(String("'alpha'"))
    keys.append(String("'beta'"))
    keys.append(String("7"))
    pane.set_container_keys(String("d['b']"), keys^)
    var labels = pane.completion_labels()
    assert_equal(len(labels), 2)                 # 7 isn't a quoted key
    assert_equal(labels[0], String("'alpha'"))
    # More of the key filters the cached answer — no new request.
    _ = pane.handle_key(Event.key_event(UInt32(ord("b")), MOD_NONE))
    assert_equal(pane.consume_keys_request(), String(""))
    assert_equal(len(pane.completion_labels()), 1)
    assert_true(pane.handle_key(Event.key_event(KEY_TAB, MOD_NONE)))
    assert_equal(pane.repl_input.text, String("d['b']['beta']"))
    # A double quote re-renders string keys in that quote.
    pane.repl_input.clear()
    for cp in String("d['b'][\"").codepoints():
        _ = pane.handle_key(Event.key_event(UInt32(Int(cp)), MOD_NONE))
    # Retyping passed through ``d[`` (another container), so ``d['b']``
    # is asked for afresh.
    assert_equal(pane.consume_keys_request(), String("d['b']"))
    var keys2 = List[String]()
    keys2.append(String("'alpha'"))
    pane.set_container_keys(String("d['b']"), keys2^)
    labels = pane.completion_labels()
    assert_equal(labels[0], String("\"alpha\""))
    assert_true(pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE)))
    assert_equal(pane.repl_input.text, String("d['b'][\"alpha\"]"))
    # No quote: every key, inserted as its repr.
    pane.repl_input.clear()
    for cp in String("xs[").codepoints():
        _ = pane.handle_key(Event.key_event(UInt32(Int(cp)), MOD_NONE))
    assert_equal(pane.consume_keys_request(), String("xs"))
    var index = List[String]()
    index.append(String("0"))
    index.append(String("1"))
    pane.set_container_keys(String("xs"), index^)
    assert_equal(len(pane.completion_labels()), 2)
    # An index by variable name, and a list literal, aren't key positions.
    pane.repl_input.clear()
    for cp in String("xs[i").codepoints():
        _ = pane.handle_key(Event.key_event(UInt32(Int(cp)), MOD_NONE))
    assert_equal(pane.consume_keys_request(), String(""))
    assert_true(pane.consume_completion_request().__bool__())
    pane.repl_input.clear()
    _ = pane.handle_key(Event.key_event(UInt32(ord("[")), MOD_NONE))
    assert_equal(pane.consume_keys_request(), String(""))
    # Keys for an expression the cursor has left are dropped.
    var late = List[String]()
    late.append(String("'z'"))
    pane.set_container_keys(String("xs"), late^)
    assert_equal(len(pane.completion_labels()), 0)


def test_is_key_name() raises:
    assert_true(_is_key_name(String("'a'")))
    assert_true(_is_key_name(String("\"a\"")))
    assert_true(_is_key_name(String("3")))
    assert_true(_is_key_name(String("-1")))
    assert_true(_is_key_name(String("(1, 2)")))
    assert_true(_is_key_name(String("None")))
    assert_false(_is_key_name(String("len()")))
    assert_false(_is_key_name(String("special variables")))
    assert_false(_is_key_name(String("")))
    # The dict-like fallback reads keys from a list's elements.
    assert_true(_is_index_name(String("0")))
    assert_true(_is_index_name(String("12")))
    assert_false(_is_index_name(String("len()")))
    assert_false(_is_index_name(String("")))


def test_parse_completions() raises:
    var body = parse_json(String(
        '{"targets": [{"label": "path", "type": "module", "start": 3,'
        ' "length": 2}, {"label": "x", "text": "x()"}, {"nolabel": 1}]}'
    ))
    var out = _parse_completions(Optional[JsonValue](body^))
    assert_equal(len(out), 2)
    assert_equal(out[0].label, String("path"))
    assert_equal(out[0].type_name, String("module"))
    assert_equal(out[0].start, 3)
    assert_equal(out[0].length, 2)
    assert_equal(out[1].text, String("x()"))
    assert_equal(out[1].start, -1)


def test_debug_pane_repl_console() raises:
    # The interactive console: when ``repl_enabled`` the bottom input
    # line owns the keyboard — typed keys edit it, Enter latches the
    # expression for the host + records history, Up/Down recall it.
    var pane = DebugPane()
    pane.focused = True
    pane.repl_enabled = True
    # Type "x+1" into the console line.
    _ = pane.handle_key(Event.key_event(UInt32(ord("x")), MOD_NONE))
    _ = pane.handle_key(Event.key_event(UInt32(ord("+")), MOD_NONE))
    _ = pane.handle_key(Event.key_event(UInt32(ord("1")), MOD_NONE))
    assert_equal(pane.repl_input.text, String("x+1"))
    # Enter latches the expression (drained by the host), clears the line.
    assert_true(pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE)))
    assert_equal(pane.repl_input.text, String(""))
    assert_equal(pane.consume_repl_submit(), String("x+1"))
    assert_equal(pane.consume_repl_submit(), String(""))  # drained
    # A second submit, then walk history backwards with Up.
    _ = pane.handle_key(Event.key_event(UInt32(ord("y")), MOD_NONE))
    assert_true(pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE)))
    _ = pane.consume_repl_submit()
    _ = pane.handle_key(Event.key_event(KEY_UP, MOD_NONE))
    assert_equal(pane.repl_input.text, String("y"))      # newest
    _ = pane.handle_key(Event.key_event(KEY_UP, MOD_NONE))
    assert_equal(pane.repl_input.text, String("x+1"))    # older
    # Down steps forward, then off the end onto an empty live line.
    _ = pane.handle_key(Event.key_event(KEY_DOWN, MOD_NONE))
    assert_equal(pane.repl_input.text, String("y"))
    _ = pane.handle_key(Event.key_event(KEY_DOWN, MOD_NONE))
    assert_equal(pane.repl_input.text, String(""))
    # An empty Enter queues nothing.
    assert_true(pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE)))
    assert_equal(pane.consume_repl_submit(), String(""))
    # With the console disabled, typed keys don't reach the field (they
    # fall through to the host's scroll / hotkey handling instead).
    pane.repl_enabled = False
    _ = pane.handle_key(Event.key_event(UInt32(ord("z")), MOD_NONE))
    assert_equal(pane.repl_input.text, String(""))


def test_pytest_link_opens_project_relative_file() raises:
    """A pytest-style ``<relpath>:<line>`` clicked in the test pane opens
    the file resolved against the PROJECT ROOT, not the process cwd, and
    the window survives the next paint. Regression: clicking opened a
    cwd-relative (usually nonexistent) path that then vanished."""
    var dir = _temp_path(String("_pytestlink"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var rel = String("foo__tests.py")
    var file_path = dir + String("/") + rel
    var content = String("L0")
    for number in range(1, 1400):
        content += "\n" + String("L") + String(number)
    assert_true(write_file(file_path, content))
    var desktop = Desktop()
    desktop._set_project(dir)
    var screen = Rect(0, 0, 120, 50)
    var canvas = Canvas(120, 50)
    desktop.paint(canvas, screen)        # consume the one-shot session restore
    # Simulate the link click the test pane would have latched.
    desktop.test_pane.link_click.path = rel
    desktop.test_pane.link_click.line = 1289
    desktop.dap_tick(screen)
    var index = desktop._find_window_for_path(file_path)
    assert_true(index >= 0)             # opened the real project file
    desktop.paint(canvas, screen)
    assert_true(desktop._find_window_for_path(file_path) >= 0)   # and it survived
    _ = external_call["unlink", Int32]((file_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_dap_classify_response() raises:
    var response = parse_json(String(
        "{\"seq\":3,\"type\":\"response\",\"request_seq\":1,"
        + "\"success\":true,\"command\":\"initialize\","
        + "\"body\":{\"supportsConfigurationDoneRequest\":true}}"
    ))
    var c = classify_dap_message(response^)
    assert_equal(c.kind, DAP_RESPONSE)
    assert_equal(c.seq, 3)
    assert_true(Bool(c.request_seq))
    assert_equal(c.request_seq.value(), 1)
    assert_true(Bool(c.success))
    assert_true(c.success.value())
    assert_equal(c.command.value(), String("initialize"))
    assert_true(Bool(c.body))


def test_dap_classify_event() raises:
    var event = parse_json(String(
        "{\"seq\":4,\"type\":\"event\",\"event\":\"stopped\","
        + "\"body\":{\"reason\":\"breakpoint\",\"threadId\":1,"
        + "\"allThreadsStopped\":true}}"
    ))
    var c = classify_dap_message(event^)
    assert_equal(c.kind, DAP_EVENT)
    assert_equal(c.seq, 4)
    assert_equal(c.event.value(), String("stopped"))
    assert_true(Bool(c.body))


def test_dap_classify_reverse_request() raises:
    var request = parse_json(String(
        "{\"seq\":5,\"type\":\"request\",\"command\":\"runInTerminal\","
        + "\"arguments\":{\"args\":[\"/usr/bin/echo\"]}}"
    ))
    var c = classify_dap_message(request^)
    assert_equal(c.kind, DAP_REQUEST)
    assert_equal(c.command.value(), String("runInTerminal"))
    assert_true(Bool(c.arguments))


def test_dap_classify_response_with_failure() raises:
    var response = parse_json(String(
        "{\"seq\":7,\"type\":\"response\",\"request_seq\":2,"
        + "\"success\":false,\"command\":\"launch\","
        + "\"message\":\"file not found\"}"
    ))
    var c = classify_dap_message(response^)
    assert_equal(c.kind, DAP_RESPONSE)
    assert_true(Bool(c.success))
    assert_false(c.success.value())
    assert_true(Bool(c.message))
    assert_equal(c.message.value(), String("file not found"))


def test_dap_initialize_arguments_shape() raises:
    var args = dap_initialize_arguments(
        String("turbokod"), String("debugpy"),
    )
    assert_true(args.is_object())
    assert_true(args.object_has(String("clientID")))
    assert_true(args.object_has(String("adapterID")))
    var aid = args.object_get(String("adapterID"))
    assert_equal(aid.value().as_str(), String("debugpy"))
    var lines_start = args.object_get(String("linesStartAt1"))
    assert_true(lines_start.value().is_bool())
    assert_false(lines_start.value().as_bool())


def test_dap_seq_autoincrement_via_cat() raises:
    """End-to-end: sequence numbers increment monotonically across
    requests. ``/bin/cat`` is the cheapest pipe-back fixture available."""
    var argv = List[String]()
    argv.append(String("/bin/cat"))
    var client = DapClient.spawn(argv)
    var seq1 = client.send_request(String("initialize"), json_object())
    var seq2 = client.send_request(String("threads"), json_object())
    assert_equal(seq1, 1)
    assert_equal(seq2, 2)
    client.terminate()


def test_dap_parse_stack_trace_zero_based() raises:
    """Adapters return 1-based lines (debugpy + delve always; lldb-dap
    honors our linesStartAt1=false flag). The parser normalizes to
    0-based to match Editor's row index."""
    var body = parse_json(String(
        "{\"stackFrames\":[{\"id\":42,\"name\":\"main\","
        + "\"line\":10,\"column\":1,"
        + "\"source\":{\"path\":\"/tmp/foo.py\"}}]}"
    ))
    var frames = _parse_stack_trace(Optional[JsonValue](body.copy()))
    assert_equal(len(frames), 1)
    assert_equal(frames[0].id, 42)
    assert_equal(frames[0].name, String("main"))
    assert_equal(frames[0].path, String("/tmp/foo.py"))
    assert_equal(frames[0].line, 9)
    assert_equal(frames[0].column, 0)


def test_dap_parse_scopes_and_variables() raises:
    var scopes_body = parse_json(String(
        "{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":7,"
        + "\"expensive\":false}]}"
    ))
    var scopes = _parse_scopes(Optional[JsonValue](scopes_body.copy()))
    assert_equal(len(scopes), 1)
    assert_equal(scopes[0].name, String("Locals"))
    assert_equal(scopes[0].variables_reference, 7)
    assert_false(scopes[0].expensive)
    var vars_body = parse_json(String(
        "{\"variables\":[{\"name\":\"x\",\"value\":\"42\","
        + "\"type\":\"int\",\"variablesReference\":0},"
        + "{\"name\":\"obj\",\"value\":\"<Foo>\",\"type\":\"Foo\","
        + "\"variablesReference\":11}]}"
    ))
    var variables = _parse_variables(Optional[JsonValue](vars_body.copy()))
    assert_equal(len(variables), 2)
    assert_equal(variables[0].name, String("x"))
    assert_equal(variables[0].value, String("42"))
    assert_equal(variables[0].type_name, String("int"))
    assert_equal(variables[0].variables_reference, 0)
    assert_equal(variables[1].variables_reference, 11)


def test_dap_registry_lookup() raises:
    var debs = built_in_debuggers()
    assert_true(len(debs) >= 3)
    var python_index = catalog_by_language(debs, String("python"))
    assert_true(python_index >= 0)
    assert_equal(debs[python_index].name, String("debugpy"))
    var unknown = catalog_by_language(debs, String("ada"))
    assert_equal(unknown, -1)


def test_dap_launch_arguments_for_debugpy() raises:
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("--verbose"))
    var body = launch_arguments_for(
        debs[index], String("/tmp/main.py"), String("/tmp"), args^, False,
    )
    assert_true(body.is_object())
    assert_equal(
        body.object_get(String("program")).value().as_str(),
        String("/tmp/main.py"),
    )
    assert_equal(
        body.object_get(String("console")).value().as_str(),
        String("internalConsole"),
    )
    var arr = body.object_get(String("args"))
    assert_true(arr.value().is_array())
    assert_equal(arr.value().array_len(), 1)
    assert_equal(arr.value().array_at(0).as_str(), String("--verbose"))


def test_dap_launch_arguments_for_debugpy_module_mode() raises:
    """``python -m pytest tests/x.py`` should be rewritten to debugpy's
    ``module`` field — debugpy can't ``runpy`` the python binary."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("-m"))
    args.append(String("pytest"))
    args.append(String("tests/x.py"))
    var body = launch_arguments_for(
        debs[index],
        String("/Users/me/p/venv/bin/python"),
        String("/Users/me/p"),
        args^,
        False,
    )
    assert_true(body.is_object())
    # Rewritten: ``module: pytest``, ``program`` absent, residual args
    # carry just the test path.
    assert_true(not body.object_get(String("program")))
    assert_equal(
        body.object_get(String("module")).value().as_str(),
        String("pytest"),
    )
    var arr = body.object_get(String("args"))
    assert_true(arr.value().is_array())
    assert_equal(arr.value().array_len(), 1)
    assert_equal(arr.value().array_at(0).as_str(), String("tests/x.py"))


def test_dap_launch_arguments_for_debugpy_versioned_python() raises:
    """``python3.11 -m unittest`` should also trigger module-mode
    rewriting — versioned interpreter basenames are still Python."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("-m"))
    args.append(String("unittest"))
    var body = launch_arguments_for(
        debs[index],
        String("/usr/local/bin/python3.11"),
        String("/tmp"),
        args^,
        False,
    )
    assert_equal(
        body.object_get(String("module")).value().as_str(),
        String("unittest"),
    )


def test_dap_launch_arguments_for_debugpy_non_python_program() raises:
    """A real script path (not the python binary) keeps ``program``
    mode even when ``-m`` happens to be in args, because that's a
    plain CLI flag at that point."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("-m"))
    args.append(String("foo"))
    var body = launch_arguments_for(
        debs[index], String("/tmp/main.py"), String("/tmp"), args^, False,
    )
    assert_equal(
        body.object_get(String("program")).value().as_str(),
        String("/tmp/main.py"),
    )
    assert_true(not body.object_get(String("module")))


def test_dap_launch_arguments_for_debugpy_script_mode() raises:
    """``python manage.py runserver`` should rewrite ``program`` to the
    script path (not the python binary) so debugpy actually runs the
    script. Without this, debugpy tries to ``runpy`` the python
    interpreter and stalls in ``_run_code``."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("manage.py"))
    args.append(String("runserver"))
    var body = launch_arguments_for(
        debs[index],
        String("/Users/me/p/.venv/bin/python"),
        String("/Users/me/p"),
        args^,
        False,
    )
    assert_true(body.is_object())
    assert_equal(
        body.object_get(String("program")).value().as_str(),
        String("manage.py"),
    )
    assert_true(not body.object_get(String("module")))
    var arr = body.object_get(String("args"))
    assert_true(arr.value().is_array())
    assert_equal(arr.value().array_len(), 1)
    assert_equal(arr.value().array_at(0).as_str(), String("runserver"))


def test_dap_launch_arguments_for_debugpy_skips_flag_args() raises:
    """When the first arg starts with a dash (e.g. ``-c``, ``-W``) we
    leave ``program`` alone — those flags need bespoke handling we
    don't do yet, so forwarding the unrewritten args lets debugpy
    error explicitly instead of silently dropping a flag."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("print('hi')"))
    var body = launch_arguments_for(
        debs[index],
        String("/usr/bin/python3"),
        String("/tmp"),
        args^,
        False,
    )
    assert_equal(
        body.object_get(String("program")).value().as_str(),
        String("/usr/bin/python3"),
    )
    assert_true(not body.object_get(String("module")))


def test_dap_launch_arguments_for_delve() raises:
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("go"))
    assert_true(index >= 0)
    var body = launch_arguments_for(
        debs[index], String("/tmp/cmd"), String("/tmp"), List[String](), False,
    )
    assert_equal(
        body.object_get(String("mode")).value().as_str(),
        String("debug"),
    )


def test_dap_manager_breakpoint_toggle() raises:
    """Local breakpoint state mutates correctly even with no adapter
    spawned. Toggle semantics: add → remove → add."""
    var manager = DapManager()
    assert_false(manager.has_breakpoint(String("/tmp/x.py"), 5))
    manager.toggle_breakpoint(String("/tmp/x.py"), 5)
    assert_true(manager.has_breakpoint(String("/tmp/x.py"), 5))
    manager.toggle_breakpoint(String("/tmp/x.py"), 12)
    assert_true(manager.has_breakpoint(String("/tmp/x.py"), 12))
    var lines = manager.breakpoints_for(String("/tmp/x.py"))
    assert_equal(len(lines), 2)
    manager.toggle_breakpoint(String("/tmp/x.py"), 5)
    assert_false(manager.has_breakpoint(String("/tmp/x.py"), 5))
    assert_true(manager.has_breakpoint(String("/tmp/x.py"), 12))


def test_dap_manager_breakpoint_enabled_default_and_toggle() raises:
    """New breakpoints default to enabled. ``set_breakpoint_enabled``
    flips the flag; the BP stays in the list (so the gutter still
    shows it) but is omitted from ``setBreakpoints`` payloads."""
    var manager = DapManager()
    manager.toggle_breakpoint(String("/tmp/x.py"), 7)
    assert_true(manager.breakpoint_enabled(String("/tmp/x.py"), 7))
    manager.set_breakpoint_enabled(String("/tmp/x.py"), 7, False)
    assert_false(manager.breakpoint_enabled(String("/tmp/x.py"), 7))
    # Disabled BP stays in the list — the gutter still draws it gray.
    assert_true(manager.has_breakpoint(String("/tmp/x.py"), 7))
    manager.set_breakpoint_enabled(String("/tmp/x.py"), 7, True)
    assert_true(manager.breakpoint_enabled(String("/tmp/x.py"), 7))


def test_dap_manager_fill_breakpoints_info() raises:
    """``fill_breakpoints_info`` returns parallel lines / enabled /
    conditional lists for one path. The editor uses these to color
    the gutter dot per-row."""
    var manager = DapManager()
    manager.toggle_breakpoint(String("/tmp/a.py"), 1)
    manager.toggle_breakpoint(String("/tmp/a.py"), 2)
    manager.set_breakpoint_condition(String("/tmp/a.py"), 2, String("i > 0"))
    manager.toggle_breakpoint(String("/tmp/a.py"), 3)
    manager.set_breakpoint_enabled(String("/tmp/a.py"), 3, False)
    var lines = List[Int]()
    var enabled = List[Bool]()
    var conditional = List[Bool]()
    manager.fill_breakpoints_info(String("/tmp/a.py"), lines, enabled, conditional)
    assert_equal(len(lines), 3)
    assert_equal(lines[0], 1)
    assert_true(enabled[0])
    assert_false(conditional[0])
    assert_equal(lines[1], 2)
    assert_true(enabled[1])
    assert_true(conditional[1])
    assert_equal(lines[2], 3)
    assert_false(enabled[2])   # disabled
    assert_false(conditional[2])


def test_dap_manager_breakpoint_wait_for_arms_on_trigger() raises:
    """A BP with a non-empty wait-for stays off the ``setBreakpoints``
    wire until ``arm_dependents`` is called for the matching
    ``"path:line"`` key; hitting an unrelated location doesn't arm it.
    Setting a new wait-for disarms it again, clearing it re-arms it.
    Default (``toggle_breakpoint`` without a wait-for) is empty + armed,
    matching pre-feature behavior. The parent session and a forked
    subprocess both send ``_set_breakpoints_args``, so a waiting BP
    held back here is held back in both (the subprocess used to get it
    live)."""
    var manager = DapManager()
    var path = String("/tmp/x.py")
    manager.toggle_breakpoint(path, 5)
    manager.toggle_breakpoint(path, 12)
    # Default: no dependency, both stored as empty, both on the wire.
    assert_equal(manager.breakpoint_wait_for(path, 5), String(""))
    assert_equal(manager.breakpoint_at(0).wait_for, String(""))
    var built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 2)
    # Make BP at line 12 wait for the BP at line 5 (1-based on the wire).
    manager.set_breakpoint_wait_for(path, 12, String("/tmp/x.py:6"))
    assert_equal(manager.breakpoint_wait_for(path, 12), String("/tmp/x.py:6"))
    built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 1)
    assert_equal(built[1][0], 5)
    # Hitting an unrelated location doesn't arm it.
    manager.arm_dependents(String("/tmp/y.py"), 5)
    built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 1)
    assert_equal(built[1][0], 5)
    # Hitting the matching location resolves the dependency.
    manager.arm_dependents(path, 5)
    built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 2)
    assert_equal(built[1][0], 5)
    assert_equal(built[1][1], 12)
    # A new wait-for disarms it again ...
    manager.set_breakpoint_wait_for(path, 12, String("/tmp/x.py:7"))
    built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 1)
    # ... and clearing it returns the BP to "always armed".
    manager.set_breakpoint_wait_for(path, 12, String(""))
    assert_equal(manager.breakpoint_wait_for(path, 12), String(""))
    built = manager._set_breakpoints_args(path)
    assert_equal(len(built[1]), 2)


def test_dap_manager_captures_condition_exception_from_output() raises:
    """A pydevd ``Error while evaluating expression in conditional
    breakpoint`` output event must be parsed into the condition + the
    short error summary (last non-empty traceback line). The full text
    is *not* swallowed — it still flows through ``take_outputs`` so
    the user sees the full traceback in the debug pane."""
    var manager = DapManager()
    var text = String(
        "pydevd: Error while evaluating expression in conditional"
        " breakpoint: x.attr\n"
        "Traceback (most recent call last):\n"
        '  File "<string>", line 1, in <module>\n'
        "NameError: name 'x' is not defined\n"
    )
    var matched = manager._maybe_capture_condition_exception(text)
    assert_true(matched)
    assert_true(manager.has_condition_exception())
    var ce = manager.take_condition_exception()
    assert_true(Bool(ce))
    assert_equal(ce.value().condition, String("x.attr"))
    assert_equal(
        ce.value().error,
        String("NameError: name 'x' is not defined"),
    )
    # Drained — second take returns nothing.
    assert_false(manager.has_condition_exception())
    assert_false(Bool(manager.take_condition_exception()))


def test_dap_subprocess_poll_failure_closes_its_socket() raises:
    """A failed poll on the subprocess socket hands the descriptor back.

    This was the one failure transition that latched ``_STATE_FAILED``
    without ``terminate``. FAILED is a *reusable* slot, so the next
    ``debugpyAttach`` overwrote ``client`` and the socket became
    unreachable — one leaked descriptor per malformed message followed by
    a re-attach.

    A pipe stands in for the TCP socket (``from_socket`` wraps any fd) and
    a well-framed message with a non-JSON body is what makes ``poll``
    raise — ``parse_json`` is strict.
    """
    var pipes = pipe_pair()
    var r = pipes[0]
    var w = pipes[1]
    var body = String("not json at all")
    var frame = String("Content-Length: ") + String(len(body.as_bytes())) \
        + String("\r\n\r\n") + body
    var buffer = List[UInt8]()
    append_string_bytes(buffer, frame)
    write_buffer(w, buffer)
    _ = close_fd(w)
    var manager = DapManager()
    manager._subprocess.client = DapClient(LspProcess.from_socket(r))
    manager._subprocess.state = _STATE_INITIALIZING
    manager._tick_subprocess()
    assert_equal(manager._subprocess.state, _STATE_FAILED)
    assert_equal(Int(manager._subprocess.client.process.stdout_fd), -1)
    # Closing an already-closed fd fails (EBADF) — direct proof the
    # descriptor went back to the kernel rather than just being forgotten.
    assert_true(Int(close_fd(r)) != 0)


def test_dap_manager_condition_exception_ignores_unrelated_output() raises:
    """Plain stdout / stderr lines must not trip the condition-exception
    parser; otherwise random app output containing the word ``error``
    would pop the dialog."""
    var manager = DapManager()
    assert_false(manager._maybe_capture_condition_exception(
        String("hello world\n"),
    ))
    assert_false(manager._maybe_capture_condition_exception(
        String("Error while evaluating something else\n"),
    ))
    # Note: prefix must be exact, including the leading "pydevd: ".
    assert_false(manager._maybe_capture_condition_exception(
        String(
            "Error while evaluating expression in conditional"
            " breakpoint: foo\n",
        ),
    ))
    assert_false(manager.has_condition_exception())


def test_pytest_python_files_multiline_toml_array() raises:
    """``python_files`` declared as a multi-line TOML array in
    ``pyproject.toml`` (iommi's shape) must parse every glob, not just
    the ones on the ``python_files =`` line. Regression: the parser used
    to read only that line, which on a multi-line array is just ``[`` —
    so iommi got empty globs, fell back to pytest defaults, and its
    ``*__tests.py`` files showed no gutter run-icons."""
    var root = _temp_path(String("_pyproject_ml"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var path = join_path(root, String("pyproject.toml"))
    var body = String(
        "[tool.pytest.ini_options]\n"
        + "DJANGO_SETTINGS_MODULE = \"tests.settings\"\n"
        + "python_files = [\n"
        + "    'test_*.py',\n"
        + "    'helpers.py',\n"
        + "    '*__tests.py',\n"
        + "]\n"
        + "markers = ['django']\n"
    )
    assert_true(write_file(path, body))
    var globs = pytest_python_files(root)
    assert_equal(len(globs), 3)
    assert_equal(globs[0], String("test_*.py"))
    assert_equal(globs[1], String("helpers.py"))
    assert_equal(globs[2], String("*__tests.py"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_pytest_python_files_singleline_toml_array() raises:
    """The single-line array form still parses — the multi-line fix must
    not regress ``python_files = ["test_*.py", "*__tests.py"]``."""
    var root = _temp_path(String("_pyproject_sl"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var path = join_path(root, String("pyproject.toml"))
    var body = String(
        "[tool.pytest.ini_options]\n"
        + "python_files = [\"test_*.py\", \"*__tests.py\"]\n"
    )
    assert_true(write_file(path, body))
    var globs = pytest_python_files(root)
    assert_equal(len(globs), 2)
    assert_equal(globs[0], String("test_*.py"))
    assert_equal(globs[1], String("*__tests.py"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_test_pane_runs_command_on_pty() raises:
    """End-to-end pty path: ``run`` spawns a child on a real pty,
    ``tick`` drains it into the emulator, and the child's exit code is
    harvested on EOF. Uses ``sh -c 'exit 7'`` so the code is
    unambiguous. TTY-free — the pty is its own pts pair, independent of
    the test harness's stdio (same idiom as the RunSession echo test)."""
    var pane = TestPane()
    pane.visible = True
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("printf hi; exit 7"))
    pane.run(String("sh"), args, String(""))
    assert_true(pane.running())
    # Pump the pty until the child exits. Bounded by a deadline so a
    # stuck child fails the test rather than hanging the suite.
    var deadline = monotonic_ms() + 10000
    while pane.running():
        if monotonic_ms() > deadline:
            raise Error("sh on the test pane's pty didn't exit within 10 s")
        pane.tick()
        sleep_ms(2)
    assert_false(pane.running())
    assert_true(pane.exited)
    assert_equal(pane.exit_code, 7)


def test_test_pane_resize_preserves_content() raises:
    """Shrinking the pane's width then growing it back must not lose
    content: the emulator reflows soft-wrapped lines on resize, so a
    narrow→wide round-trip reproduces exactly the grid a direct wide render
    produces — including after the child exited, when nothing repaints."""
    var line1 = String("alpha bravo charlie delta echo foxtrot golf\r\n")
    var line2 = String("second-line-marker-xyz\r\n")
    var pane = TestPane()
    pane.visible = True
    pane._emit(line1)
    pane._emit(line2)
    # Wide → narrow → wide. The narrow pass wraps the long line; the wide
    # pass must unwrap it again.
    var wide = Rect(Point(0, 0), Point(50, 10))
    var narrow = Rect(Point(0, 0), Point(20, 10))
    var code_canvas = Canvas(50, 10)
    pane.paint(code_canvas, wide)
    var narrow_canvas = Canvas(20, 10)
    pane.paint(narrow_canvas, narrow)
    var second_canvas = Canvas(50, 10)
    pane.paint(second_canvas, wide)
    # A pane rendered straight to the wide size is the reference.
    var direct = TestPane()
    direct.visible = True
    direct._emit(line1)
    direct._emit(line2)
    var cd = Canvas(50, 10)
    direct.paint(cd, wide)
    # Every grid row must match the reference — no lost content.
    assert_equal(pane.vt.rows(), direct.vt.rows())
    for row in range(pane.vt.rows()):
        assert_equal(pane.vt.row_text(row), direct.vt.row_text(row))


def test_test_pane_detects_traceback_link() raises:
    """The pty/Vt-backed test pane scans its grid for ``File "...",
    line N`` spans, underlines them, and a click on the span yields an
    open request with the parsed path + 1-based line — the terminal
    equivalent of the run/debug pane's traceback links."""
    var pane = TestPane()
    pane.visible = True
    # Canned pytest-style traceback line fed straight into the emulator
    # (no pty needed — link detection runs off the grid).
    pane._emit(
        String("E   File \"app/models.py\", line 7, in handler\r\n")
    )
    var canvas = Canvas(60, 8)
    var panel = Rect(Point(0, 0), Point(60, 8))
    pane.paint(canvas, panel)
    # The link was recorded during paint; it sits on the first body row
    # (one below the title row).
    assert_true(len(pane._last_links) >= 1)
    var link = pane._last_links[0]
    assert_equal(link.path, String("app/models.py"))
    assert_equal(link.line, 7)
    # Clicking inside the span produces an open request.
    var click_x = (link.x_start + link.x_end) // 2
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(click_x, link.y), MOUSE_BUTTON_LEFT, True, False,
        ),
        panel,
    )
    var request = pane.consume_open_request()
    assert_equal(request[0], String("app/models.py"))
    assert_equal(request[1], 7)
    # Drained — a second consume is empty.
    var req2 = pane.consume_open_request()
    assert_equal(req2[0], String(""))


def test_debug_pane_default_title_is_debug() raises:
    """``DebugPane`` defaults to DEBUG mode — the pane's top border
    paints ``Debug`` so existing callers see no behavioral change.

    The pane also paints a standard ``[■]`` close button at the
    top-LEFT (cells 1..3); the title's leading space therefore lands
    at col 5 and the first letter at col 6 in a panel rooted at x=0.
    """
    var pane = DebugPane()
    pane.visible = True
    var canvas = Canvas(40, 10)
    pane.paint(canvas, Rect(0, 0, 40, 10))
    assert_equal(canvas.get(1, 0).glyph, String("["))
    assert_equal(canvas.get(2, 0).glyph, String("■"))
    assert_equal(canvas.get(3, 0).glyph, String("]"))
    assert_equal(canvas.get(5, 0).glyph, String(" "))
    assert_equal(canvas.get(6, 0).glyph, String("D"))
    assert_equal(canvas.get(7, 0).glyph, String("e"))
    assert_equal(canvas.get(8, 0).glyph, String("b"))


def test_debug_pane_run_mode_swaps_title() raises:
    """RUN mode flips the title to ``Run`` — the pane's the same
    code path, just a different label. Title starts at col 6
    (after the ``[■]`` close button + leading space)."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, Rect(0, 0, 40, 10))
    assert_equal(canvas.get(6, 0).glyph, String("R"))
    assert_equal(canvas.get(7, 0).glyph, String("u"))
    assert_equal(canvas.get(8, 0).glyph, String("n"))


def test_debug_pane_run_mode_hides_output_divider() raises:
    """RUN mode collapses Stack/Locals (always empty there) so Output
    fills the pane. The ``─ Output ─`` divider row that DEBUG paints
    between the two sections must NOT be drawn — a row of ``─``
    glyphs in the inspect area would confirm the pre-fix behavior."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("hello"))
    var canvas = Canvas(40, 10)
    canvas.fill(Rect(0, 0, 40, 10), String("·"), Attr(BLACK, LIGHT_GRAY))
    pane.paint(canvas, Rect(0, 0, 40, 10))
    # Scan rows 1..9 (below the title row — no status text is set, so
    # the status row isn't reserved): no row should be a continuous
    # ``─`` strip carrying an ``Output`` label.
    for y in range(1, 10):
        if canvas.get(3, y).glyph == String("O") \
                and canvas.get(4, y).glyph == String("u") \
                and canvas.get(5, y).glyph == String("t"):
            assert_true(False)


def test_debug_pane_run_mode_uses_full_height_for_output() raises:
    """The most recent output line must reach the bottom row of the
    panel — RUN mode saves the divider row that DEBUG mode would have
    painted, and that row goes to Output instead."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    for number in range(20):
        pane.append_output(String("line ") + String(number) + String("\n"))
    var canvas = Canvas(40, 10)
    pane.paint(canvas, Rect(0, 0, 40, 10))
    # Bottom panel row is y=9. Autoscroll keeps the latest line
    # ("line 19") pinned there.
    assert_equal(canvas.get(2, 9).glyph, String("l"))
    assert_equal(canvas.get(3, 9).glyph, String("i"))
    assert_equal(canvas.get(4, 9).glyph, String("n"))


def test_debug_pane_debug_mode_keeps_output_divider() raises:
    """DEBUG mode with inspect content paints the ``─ Output ─`` divider
    so the Stack / Locals columns read as a separate section above the
    log."""
    var pane = DebugPane()
    pane.visible = True
    var frames = List[DapStackFrame]()
    frames.append(DapStackFrame(1, String("main"), String("/tmp/foo.py"), 41, 0, False))
    var locals = List[DapVariable]()
    pane.rebuild_inspect(
        frames^, String("Locals"), locals^,
        String("Watches"), List[String](), 0,
    )
    pane.append_output(String("debug output"))
    var canvas = Canvas(40, 12)
    pane.paint(canvas, Rect(0, 0, 40, 12))
    var found = False
    for y in range(1, 11):
        if canvas.get(3, y).glyph == String("O") \
                and canvas.get(4, y).glyph == String("u") \
                and canvas.get(5, y).glyph == String("t"):
            found = True
    assert_true(found)


def test_debug_pane_subtle_frame_paints_dim() raises:
    """A frame the adapter marked subtle (library / external code)
    paints in DARK_GRAY rather than WHITE so the user can still see
    the full call chain but visually distinguish their own code. The
    currently-inspected frame still gets the highlight regardless of
    the subtle hint."""
    var pane = DebugPane()
    pane.visible = True
    var frames = List[DapStackFrame]()
    # User frame at top — inspected by default.
    frames.append(DapStackFrame(
        1, String("my_func"), String("/proj/app.py"), 9, 0, False,
    ))
    # Library frame below it.
    frames.append(DapStackFrame(
        2, String("recv"), String("/lib/sock.py"), 41, 0, True,
    ))
    var locals = List[DapVariable]()
    pane.rebuild_inspect(
        frames^, String("Locals"), locals^,
        String("Watches"), List[String](), 0,
    )
    var canvas = Canvas(60, 16)
    pane.paint(canvas, Rect(0, 0, 60, 16))
    # Find the row containing ``recv`` — that's the subtle frame.
    var subtle_y = -1
    for y in range(1, 16):
        var x = _find_glyph_x(canvas, y, String("r"))
        if x >= 0 and canvas.get(x + 1, y).glyph == String("e") \
                and canvas.get(x + 2, y).glyph == String("c") \
                and canvas.get(x + 3, y).glyph == String("v"):
            subtle_y = y
            break
    assert_true(subtle_y >= 0)
    var subtle_x = _find_glyph_x(canvas, subtle_y, String("r"))
    assert_equal(canvas.get(subtle_x, subtle_y).attr.fg, DARK_GRAY)
    # And the inspected user frame stays in the highlight color, not dim.
    var user_y = -1
    for y in range(1, 16):
        var x = _find_glyph_x(canvas, y, String("m"))
        if x >= 0 and canvas.get(x + 1, y).glyph == String("y") \
                and canvas.get(x + 2, y).glyph == String("_"):
            user_y = y
            break
    assert_true(user_y >= 0)
    var user_x = _find_glyph_x(canvas, user_y, String("m"))
    # The current-frame highlight is BLACK on LIGHT_YELLOW — the key
    # invariant is that it's NOT painted dim.
    assert_true(canvas.get(user_x, user_y).attr.fg != DARK_GRAY)


def test_debug_pane_debug_mode_running_hides_inspect() raises:
    """DEBUG mode with no inspect rows (the program is running but not
    paused) drops the Stack / Locals columns and the ``─ Output ─``
    divider — same layout as RUN mode. Until a ``stopped`` event fires
    there's no frame data to show, so painting the section headers
    above empty columns just wastes screen space."""
    var pane = DebugPane()
    pane.visible = True
    pane.append_output(String("debug output"))
    var canvas = Canvas(40, 12)
    pane.paint(canvas, Rect(0, 0, 40, 12))
    for y in range(1, 12):
        if canvas.get(3, y).glyph == String("O") \
                and canvas.get(4, y).glyph == String("u") \
                and canvas.get(5, y).glyph == String("t"):
            assert_true(False)


def test_debug_pane_traceback_link_underlines_span() raises:
    """A Python-style ``File "<path>", line N`` entry in the output log
    must paint with an underline + LIGHT_BLUE foreground over the whole
    ``File "..." , line N`` span so users see it as a clickable link."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String('  File "/tmp/foo.py", line 42, in main'))
    var canvas = Canvas(60, 8)
    pane.paint(canvas, Rect(0, 0, 60, 8))
    # Find ``F`` of ``File`` on whichever row Output painted to.
    var link_y = -1
    var link_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("F"))
        if x >= 0 and canvas.get(x + 1, y).glyph == String("i"):
            link_y = y
            link_x = x
            break
    assert_true(link_y >= 0)
    # The first cell of ``File`` must carry the link styling.
    var head = canvas.get(link_x, link_y)
    assert_equal(head.attr.fg, LIGHT_BLUE)
    assert_true((head.attr.style & STYLE_UNDERLINE) != 0)
    # The closing digit ``2`` of ``42`` is the last cell of the span;
    # no need to recompute the offset, just walk forward until we find
    # ``2`` followed by ``,``.
    var two_x = -1
    for x in range(link_x, canvas.width - 1):
        if canvas.get(x, link_y).glyph == String("2") \
                and canvas.get(x + 1, link_y).glyph == String(","):
            two_x = x
            break
    assert_true(two_x >= 0)
    var tail = canvas.get(two_x, link_y)
    assert_equal(tail.attr.fg, LIGHT_BLUE)
    assert_true((tail.attr.style & STYLE_UNDERLINE) != 0)
    # The trailing comma after the digits is *not* part of the link.
    var after = canvas.get(two_x + 1, link_y)
    assert_equal(after.attr.fg, WHITE)
    assert_true((after.attr.style & STYLE_UNDERLINE) == 0)


def test_debug_pane_plain_output_has_no_link_styling() raises:
    """A line that doesn't match the traceback pattern is painted with
    the normal output attribute — no underline, default foreground."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("just some output"))
    var canvas = Canvas(40, 8)
    pane.paint(canvas, Rect(0, 0, 40, 8))
    # Find the row the line landed on (``j`` of ``just``) and verify
    # neither styling artifact is present on any of its cells.
    var found = 0
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("j"))
        if x < 0:
            continue
        found += 1
        for column in range(len(String("just some output").as_bytes())):
            var cell = canvas.get(x + column, y)
            assert_equal(cell.attr.fg, WHITE)
            assert_true((cell.attr.style & STYLE_UNDERLINE) == 0)
    assert_equal(found, 1)


def test_debug_pane_click_on_traceback_link_sets_pending_open() raises:
    """Clicking inside the link span stores ``(path, line)`` for the
    host to consume. A click outside the span (past the end of the line)
    falls through to the autoscroll-toggle path and leaves no pending
    request."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String('  File "/tmp/foo.py", line 42, in main'))
    var panel = Rect(0, 0, 60, 8)
    var canvas = Canvas(60, 8)
    pane.paint(canvas, panel)
    # Find ``F`` so we click on a known cell inside the link.
    var link_y = -1
    var link_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("F"))
        if x >= 0 and canvas.get(x + 1, y).glyph == String("i"):
            link_y = y
            link_x = x
            break
    assert_true(link_y >= 0)
    var hit = pane.handle_mouse(
        Event.mouse_event(
            Point(link_x + 2, link_y), MOUSE_BUTTON_LEFT, True, False,
        ),
        panel,
    )
    assert_true(hit)
    var request = pane.consume_open_request()
    assert_equal(request[0], String("/tmp/foo.py"))
    assert_equal(request[1], 42)
    # Second consume returns the cleared sentinel.
    var req2 = pane.consume_open_request()
    assert_equal(req2[0], String(""))
    assert_equal(req2[1], 0)
    # A click outside the link span (well past the digits) must NOT
    # set a pending open request — that path's reserved for the
    # autoscroll-toggle behavior.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(50, link_y), MOUSE_BUTTON_LEFT, True, False,
        ),
        panel,
    )
    var req3 = pane.consume_open_request()
    assert_equal(req3[0], String(""))


def test_debug_pane_run_log_paints_scrollbar_when_overflowing() raises:
    """When the run/debug output overflows the visible area, a vertical
    scrollbar must be painted in the right margin (column ``panel.b.x - 1``)
    with ▲ at the top and ▼ at the bottom of the output rect."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    for number in range(40):
        pane.append_output(String("line ") + String(number) + String("\n"))
    var panel = Rect(0, 0, 40, 10)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, panel)
    # Output rect spans rows [out_top, panel.b.y - 1] = [1, 9] — no
    # status text is set, so the status row isn't reserved.
    assert_equal(canvas.get(39, 1).glyph, String("▲"))
    assert_equal(canvas.get(39, 9).glyph, String("▼"))
    # At least one █ thumb glyph must exist somewhere on the rail.
    var thumb_seen = False
    for y in range(2, 9):
        if canvas.get(39, y).glyph == String("█"):
            thumb_seen = True
            break
    assert_true(thumb_seen)


def test_debug_pane_run_log_no_scrollbar_when_content_fits() raises:
    """A short log fits in the output area, so no scrollbar should
    be painted — the rightmost column stays as the panel background."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("just one line"))
    var panel = Rect(0, 0, 40, 10)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, panel)
    for y in range(1, 10):
        var glyph = canvas.get(39, y).glyph
        assert_true(
            glyph != String("▲") and glyph != String("▼")
            and glyph != String("█") and glyph != String("░"),
        )


def test_debug_pane_run_log_arrow_click_scrolls_output() raises:
    """A click on the ▲ arrow at the top of the scrollbar pulls the
    output up a row and disengages autoscroll; a click on the ▼ arrow
    nudges it back down, and reaching the bottom re-engages it."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    for number in range(40):
        pane.append_output(String("line ") + String(number) + String("\n"))
    var panel = Rect(0, 0, 40, 10)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, panel)
    # 40 rows in a 9-row output area (y=1..9 — no status text, so no
    # status row), autoscrolled: rows 31..39 show.
    assert_equal(len(pane.output.last_visual), 40)
    assert_equal(pane.output.last_first_visual, 31)
    assert_true(pane.output.autoscroll)
    # ▲ sits on the first output row: two clicks, two rows up.
    for want in [30, 29]:
        assert_true(pane.handle_mouse(
            Event.mouse_event(Point(39, 1), MOUSE_BUTTON_LEFT, True, False),
            panel,
        ))
        pane.paint(canvas, panel)
        assert_equal(pane.output.last_first_visual, want)
        assert_false(pane.output.autoscroll)
    # ▼ sits on the last output row: one row back down, still above the
    # bottom ...
    assert_true(pane.handle_mouse(
        Event.mouse_event(Point(39, 9), MOUSE_BUTTON_LEFT, True, False),
        panel,
    ))
    pane.paint(canvas, panel)
    assert_equal(pane.output.last_first_visual, 30)
    assert_false(pane.output.autoscroll)
    # ... and the next reaches it, so new output follows again.
    assert_true(pane.handle_mouse(
        Event.mouse_event(Point(39, 9), MOUSE_BUTTON_LEFT, True, False),
        panel,
    ))
    pane.paint(canvas, panel)
    assert_equal(pane.output.last_first_visual, 31)
    assert_true(pane.output.autoscroll)


def test_debug_pane_run_log_thumb_drag_scrolls_output() raises:
    """Pressing on the thumb starts a drag; mouse motion moves scroll;
    release ends the drag. Verifies the wiring end-to-end."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    for number in range(40):
        pane.append_output(String("line ") + String(number) + String("\n"))
    var panel = Rect(0, 0, 40, 10)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, panel)
    assert_equal(pane.output.last_first_visual, 31)
    # Find the thumb glyph y on the scrollbar column. Scrolled to the
    # bottom, the one-cell thumb sits on the last track row (y=8).
    var thumb_y = -1
    for y in range(2, 9):
        if canvas.get(39, y).glyph == String("█"):
            thumb_y = y
            break
    assert_equal(thumb_y, 8)
    # Press on the thumb.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(39, thumb_y), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    assert_true(pane._output_bar.dragging)
    # Drag to the top of the track (mouse_y = 2 — first track row).
    _ = pane.handle_mouse(
        Event.mouse_event(Point(39, 2), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    pane.paint(canvas, panel)
    assert_equal(pane.output.last_first_visual, 0)
    # Drag must have disengaged autoscroll.
    assert_false(pane.output.autoscroll)
    # Release ends the drag and leaves the scroll where it was.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(39, 2), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_false(pane._output_bar.dragging)
    # Motion after the release no longer drags the thumb.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(39, 8), MOUSE_BUTTON_LEFT, False, True),
        panel,
    )
    pane.paint(canvas, panel)
    assert_equal(pane.output.last_first_visual, 0)


def test_debug_pane_close_button_dispatches() raises:
    """Clicking the standard ``[■]`` close button on the run/debug pane
    latches ``DEBUG_PANE_CLOSE`` in the dock's pending-command slot, the
    same channel the title-strip buttons use. The host consumes that
    id and routes it through ``dispatch_action`` to terminate the
    session(s) and hide the pane."""
    var pane = DebugPane()
    pane.visible = True
    var panel = Rect(0, 0, 40, 10)
    var canvas = Canvas(40, 10)
    pane.paint(canvas, panel)
    # The close button paints at cells (1,0)..(3,0); a click anywhere
    # in that span should latch ``DEBUG_PANE_CLOSE``.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(2, 0), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    assert_equal(pane.consume_command_id(), DEBUG_PANE_CLOSE)


def test_debug_pane_clear_output_wipes_log() raises:
    """``clear_output`` empties the output backlog but leaves inspect
    state alone — the Clear button on the pane is meant to drop
    noisy backlog without disturbing a paused debugger's locals."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    for number in range(5):
        pane.append_output(String("noise ") + String(number) + String("\n"))
    assert_equal(len(pane.output.lines), 5)
    pane.clear_output()
    assert_equal(len(pane.output.lines), 0)
    # Autoscroll should be re-armed so the next batch of output pins
    # to the bottom from a clean slate.
    assert_true(pane.output.autoscroll)


def test_debug_pane_long_output_line_soft_wraps() raises:
    """A line longer than the panel content width paints across
    multiple visual rows. Verifies the line shows up on more than
    one row and that the second row continues with the next chars."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    # 60 chars, content width is panel.width - 3 = 17 chars.
    pane.append_output(String("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwx"))
    var panel = Rect(0, 0, 20, 8)
    var canvas = Canvas(20, 8)
    pane.paint(canvas, panel)
    # First wrapped segment should start at the panel left margin on
    # the first output row (y=1 — no status text, so no status row).
    var first_x = _find_glyph_x(canvas, 1, String("A"))
    assert_true(first_x >= 0)
    # Second segment continues on the next row, starting where the
    # first segment ran out — find a char that should land in the
    # second wrapped row to confirm the line actually wrapped.
    var second_x = _find_glyph_x(canvas, 2, String("R"))
    assert_true(second_x >= 0)


def test_debug_pane_drag_selects_output_text() raises:
    """Dragging across output text marks a selection — verified
    through ``selected_text``. A press without a drag has a test of
    its own, ``test_debug_pane_plain_click_selects_nothing``."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("hello world"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    # Find the row 'h' landed on.
    var hy = -1
    var hit_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("h"))
        if x >= 0:
            hy = y
            hit_x = x
            break
    assert_true(hy >= 0)
    # Press at 'h', drag to one cell past 'd' (cell 11 -> selecting
    # the whole line).
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x, hy), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 11, hy), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 11, hy), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_true(pane.has_selection())
    assert_equal(pane.selected_text(), String("hello world"))


def test_debug_pane_double_click_selects_word() raises:
    """Double-clicking a word in the run/debug output selects just that
    word — the editor's word-select gesture, now framework-wide."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("hello world foo bar"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    var hy = -1
    var hit_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("h"))
        if x >= 0:
            hy = y
            hit_x = x
            break
    assert_true(hy >= 0)
    # Double-click inside "world" (8 cells past line start).
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 8, hy), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 2), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 8, hy), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_true(pane.has_selection())
    assert_equal(pane.selected_text(), String("world"))


def test_debug_pane_double_click_drag_extends_by_word() raises:
    """Double-click + drag grows the selection whole words at a time."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("hello world foo bar"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    var hy = -1
    var hit_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("h"))
        if x >= 0:
            hy = y
            hit_x = x
            break
    assert_true(hy >= 0)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 8, hy), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 2), panel,
    )
    # Drag onto "bar" (col 17) — even a partial-word hover selects the
    # whole word.
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 17, hy), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 17, hy), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_equal(pane.selected_text(), String("world foo bar"))


def test_debug_pane_triple_click_drag_extends_by_line() raises:
    """Triple-click + drag selects whole logical lines."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("row zero\nrow one\nrow two"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    var y0 = -1
    var x0 = -1
    var y2 = -1
    for y in range(1, 8):
        if _find_glyph_x(canvas, y, String("z")) >= 0:   # "zero" — only row 0
            y0 = y
            x0 = _find_glyph_x(canvas, y, String("r"))
        if _find_glyph_x(canvas, y, String("t")) >= 0:   # "two" — only row 2
            y2 = y
    assert_true(y0 >= 0)
    assert_true(y2 >= 0)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(x0 + 2, y0), MOUSE_BUTTON_LEFT, True, False,
                          MOD_NONE, 3), panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(x0 + 2, y2), MOUSE_BUTTON_LEFT, True, True),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(x0 + 2, y2), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_equal(
        pane.selected_text(), String("row zero\nrow one\nrow two"),
    )


def test_debug_pane_selection_spans_multiple_lines() raises:
    """A selection that starts on one logical line and ends on
    another joins the two slices with a newline."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("first line\nsecond line"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    # Find both lines on the canvas.
    var first_y = -1
    var second_y = -1
    var first_x = -1
    var second_x = -1
    for y in range(1, 8):
        var found_first_x = _find_glyph_x(canvas, y, String("f"))
        if found_first_x >= 0 and canvas.get(found_first_x + 1, y).glyph == String("i"):
            first_y = y
            first_x = found_first_x
        var found_second_x = _find_glyph_x(canvas, y, String("s"))
        if found_second_x >= 0 and canvas.get(found_second_x + 1, y).glyph == String("e"):
            second_y = y
            second_x = found_second_x
    assert_true(first_y >= 0)
    assert_true(second_y >= 0)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(first_x, first_y), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(second_x + 11, second_y), MOUSE_BUTTON_LEFT, True, True,
        ),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(second_x + 11, second_y), MOUSE_BUTTON_LEFT, False, False,
        ),
        panel,
    )
    assert_equal(
        pane.selected_text(),
        String("first line\nsecond line"),
    )


def test_debug_pane_plain_click_selects_nothing() raises:
    """A press without any drag motion produces no selection — the
    user just landed on a row, didn't ask to copy anything."""
    var pane = DebugPane()
    pane.visible = True
    pane.set_mode(PANE_MODE_RUN)
    pane.append_output(String("hello world"))
    var panel = Rect(0, 0, 40, 8)
    var canvas = Canvas(40, 8)
    pane.paint(canvas, panel)
    var hy = -1
    var hit_x = -1
    for y in range(1, 8):
        var x = _find_glyph_x(canvas, y, String("h"))
        if x >= 0:
            hy = y
            hit_x = x
            break
    assert_true(hy >= 0)
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 2, hy), MOUSE_BUTTON_LEFT, True, False),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(Point(hit_x + 2, hy), MOUSE_BUTTON_LEFT, False, False),
        panel,
    )
    assert_true(not pane.has_selection())
    assert_equal(pane.selected_text(), String(""))


def test_project_settings_targets_name_field() raises:
    """Project Settings Targets section: open with two targets, type into
    the Name field — ``targets_value`` reflects the edit, raises
    ``targets_dirty``, and keeps the active marker on the original row."""
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("alpha")
    t1.program = String("echo")
    t1.args.append(String("a"))
    src.targets.append(t1^)
    var t2 = RunTarget()
    t2.name = String("beta")
    t2.program = String("echo")
    t2.args.append(String("b"))
    src.targets.append(t2^)
    src.active = 1
    var ps = _ps_open_targets(src^)
    assert_true(ps.active)
    assert_equal(len(ps.targets.targets), 2)
    # ``selected_target`` honors ``active`` — index 1 (beta).
    assert_equal(ps.selected_target, 1)
    ps.ui_set(String("target_name"), String("betaX"))
    var rebuilt = ps.targets_value()
    assert_equal(rebuilt.targets[1].name, String("betaX"))
    assert_equal(rebuilt.targets[rebuilt.active].name, String("betaX"))
    assert_true(ps.targets_dirty)


def test_project_settings_targets_env_field() raises:
    """The Environment field loads the target's ``env`` as a semicolon
    line, and editing it commits back as a split list."""
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("srv")
    t1.program = String("python")
    t1.env.append(String("DEBUG=1"))
    src.targets.append(t1^)
    src.active = 0
    var ps = _ps_open_targets(src^)
    assert_equal(ps.target_env, String("DEBUG=1"))
    ps.ui_set(String("target_env"), String("DEBUG=1;X=2"))
    var rebuilt = ps.targets_value()
    assert_equal(len(rebuilt.targets[0].env), 2)
    assert_equal(rebuilt.targets[0].env[0], String("DEBUG=1"))
    assert_equal(rebuilt.targets[0].env[1], String("X=2"))
    assert_true(ps.targets_dirty)


def test_project_settings_targets_add_and_remove() raises:
    """Add then remove a target in the Targets section returns to the
    original list. Persist-on-change: the add raises ``targets_dirty``
    (the host writes targets.json on the next paint — there's no Save
    button), and opening alone doesn't."""
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("only")
    t1.program = String("echo")
    src.targets.append(t1^)
    src.active = 0
    var ps = _ps_open_targets(src^)
    assert_false(ps.targets_dirty)
    ps.ui_act(String("target_add"))
    assert_true(ps.targets_dirty)
    assert_equal(len(ps.targets.targets), 2)
    assert_equal(ps.selected_target, 1)
    assert_equal(ps.target_name, String("new"))
    ps.ui_act(String("target_remove"))
    assert_equal(len(ps.targets.targets), 1)
    assert_equal(ps.targets.targets[0].name, String("only"))


def test_project_settings_targets_debug_language_choice() raises:
    """The Debug language choice lists ``(none)`` first and stores the
    picked language id (``""`` for none) on the selected target."""
    var src = ProjectTargets()
    var t1 = RunTarget()
    t1.name = String("a")
    src.targets.append(t1^)
    src.active = 0
    var ps = _ps_open_targets(src^)
    var options = action_language_options()
    assert_equal(options[0], String(""))
    var python = -1
    for option_index in range(len(options)):
        if options[option_index] == String("python"):
            python = option_index
    assert_true(python > 0)
    ps.ui_set(String("target_language"), String(python))
    assert_equal(ps.targets.targets[0].debug_language, String("python"))
    ps.ui_set(String("target_language"), String("0"))
    assert_equal(ps.targets.targets[0].debug_language, String(""))


def test_dap_launch_arguments_env_object() raises:
    """A target's ``env`` list rides on the launch body as an object;
    an empty list adds no ``env`` key at all."""
    var debs = built_in_debuggers()
    var index = catalog_by_language(debs, String("python"))
    assert_true(index >= 0)
    var env = List[String]()
    env.append(String("DEBUG=1"))
    env.append(String("MSG=a=b"))
    var body = launch_arguments_for(
        debs[index], String("/tmp/main.py"), String("/tmp"), List[String](),
        False, env,
    )
    var env_v = body.object_get(String("env"))
    assert_true(env_v.value().is_object())
    assert_equal(
        env_v.value().object_get(String("DEBUG")).value().as_str(), String("1"),
    )
    assert_equal(
        env_v.value().object_get(String("MSG")).value().as_str(), String("a=b"),
    )
    var bare = launch_arguments_for(
        debs[index], String("/tmp/main.py"), String("/tmp"), List[String](),
    )
    assert_false(bare.object_has(String("env")))


def test_run_session_forwards_env() raises:
    """``RunSession.start`` exports the target's ``env`` entries before
    exec, so the child sees them — including a value with a space."""
    var s = RunSession()
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("printf '%s|%s' \"$TK_ENV_A\" \"$TK_ENV_B\""))
    var env = List[String]()
    env.append(String("TK_ENV_A=one"))
    env.append(String("TK_ENV_B=two words"))
    s.start(String("env-test"), String("sh"), args, String(""), 0, 0, env)
    var captured = String("")
    var deadline = monotonic_ms() + 10000
    while True:
        var out = drain_run_output(s)
        captured = captured + out.stdout
        if poll_run_exit(s):
            break
        if monotonic_ms() > deadline:
            raise Error("the run session's sh didn't exit within 10 s")
        sleep_ms(2)
    var tail = drain_run_output(s)
    captured = captured + tail.stdout
    assert_true(s.exited)
    s.terminate()
    assert_equal(captured, String("one|two words"))


def test_run_session_lifecycle() raises:
    """``RunSession.start`` spawns ``program`` + ``args``;
    ``poll_run_exit`` reaps the child and exposes its exit code."""
    var s = RunSession()
    var args = List[String]()
    args.append(String("-c"))
    args.append(String("printf 'hi\\n'; exit 7"))
    s.start(
        String("echo-test"), String("sh"), args, String(""),
    )
    assert_true(s.is_running())
    assert_true(s.matches(String("echo-test")))
    # Drain output until the child exits. Each pass polls stdout
    # (non-blocking) and waitpid_nohang; a deadline bounds the loop so
    # a stuck child fails the test rather than hangs the whole suite.
    var captured = String("")
    var deadline = monotonic_ms() + 10000
    while True:
        var out = drain_run_output(s)
        captured = captured + out.stdout
        if poll_run_exit(s):
            break
        if monotonic_ms() > deadline:
            raise Error("the run session's sh didn't exit within 10 s")
        sleep_ms(2)
    # Final drain after the child exited: the kernel can hold the
    # ``printf`` payload in the pipe buffer past the exit that
    # ``poll_run_exit`` observed, so the in-loop drain may have broken
    # out before the bytes were readable. The fd stays open until
    # ``terminate`` below, so one more non-blocking read collects them.
    var tail_out = drain_run_output(s)
    captured = captured + tail_out.stdout
    assert_true(s.exited)
    assert_equal(s.exit_code, 7)
    s.terminate()
    assert_false(s.is_running())
    # Captured output had the printf payload — covers the drain path
    # at least once (the kernel may deliver before or after exit).
    var bytes = captured.as_bytes()
    var has_hi = False
    for offset in range(len(bytes)):
        if offset + 1 < len(bytes) and bytes[offset] == 0x68 and bytes[offset + 1] == 0x69:
            has_hi = True
            break
    assert_true(has_hi)


def test_breakpoint_store_round_trip() raises:
    """Persisted breakpoints decode to the same fields they were
    encoded from. Inside-project paths are stored project-relative so
    the file survives moving the project directory; absolute paths
    pass through. ``load_breakpoints`` re-anchors relatives onto the
    current root."""
    var root = _temp_path(String("_bp_test_round_trip"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var bps = List[StoredBreakpoint]()
    bps.append(StoredBreakpoint(
        root + String("/src/foo.mojo"), 41, String(""), True,
        String(""),
    ))
    bps.append(StoredBreakpoint(
        root + String("/src/foo.mojo"), 87, String("i > 10"), True,
        String(""),
    ))
    bps.append(StoredBreakpoint(
        String("/etc/hosts"), 0, String(""), False,
        # Wait-for trigger that should round-trip verbatim — the
        # store doesn't validate keys, it just stashes the string.
        String("/etc/hosts:1"),
    ))
    assert_true(save_breakpoints(root, bps))
    var loaded = load_breakpoints(root)
    assert_equal(len(loaded), 3)
    # First two are inside the project — they round-trip absolute via
    # the project-relative encoding.
    assert_equal(loaded[0].path, root + String("/src/foo.mojo"))
    assert_equal(loaded[0].line, 41)
    assert_equal(loaded[0].condition, String(""))
    assert_true(loaded[0].enabled)
    assert_equal(loaded[0].wait_for, String(""))
    assert_equal(loaded[1].path, root + String("/src/foo.mojo"))
    assert_equal(loaded[1].line, 87)
    assert_equal(loaded[1].condition, String("i > 10"))
    assert_true(loaded[1].enabled)
    assert_equal(loaded[1].wait_for, String(""))
    # Outside the project — kept absolute on disk, loaded verbatim.
    # The disabled flag round-trips so a parked BP stays parked.
    assert_equal(loaded[2].path, String("/etc/hosts"))
    assert_equal(loaded[2].line, 0)
    assert_false(loaded[2].enabled)
    assert_equal(loaded[2].wait_for, String("/etc/hosts:1"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_a_bad_breakpoint_entry_is_skipped_not_the_rest() raises:
    var root = _temp_path(String("_bp_bad_entry"))
    var path = _bp_path(root)
    make_parent_dirs(path)
    assert_true(write_file(path, String(
        '{"breakpoints": [3, {"path": ""}, {"path": "a.py"}, '
        + '{"path": "a.py", "line": -1}, {"path": "b.py", "line": 4}]}'
    )))
    var loaded = load_breakpoints(root)
    assert_equal(len(loaded), 1)
    assert_equal(loaded[0].path, root + String("/b.py"))
    assert_equal(loaded[0].line, 4)
    # written before ``enabled`` existed: on
    assert_true(loaded[0].enabled)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )


def test_breakpoint_store_load_missing_returns_empty() raises:
    """No file → empty list. Mirrors the session-store contract."""
    var bps = load_breakpoints(_temp_path(String("_bp_does_not_exist")))
    assert_equal(len(bps), 0)


def test_breakpoint_store_per_user_path() raises:
    """The on-disk file lives under ``per_user/<USER>/``. Verify by
    overriding ``$USER`` for the test and checking the file appears at
    the expected sub-path. Without this isolation an accidental
    ``git add .turbokod`` on a checkout would replace a teammate's
    breakpoint set with the committer's."""
    var root = _temp_path(String("_bp_per_user_test"))
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    # A predictable directory name; ``setenv`` copies, unlike ``putenv``.
    var old_user = getenv_value(String("USER"))
    _ = setenv_value(String("USER"), String("alice_test"))
    var bps = List[StoredBreakpoint]()
    bps.append(StoredBreakpoint(
        root + String("/main.py"), 7, String(""), True, String(""),
    ))
    assert_true(save_breakpoints(root, bps))
    var expected = root + String("/.turbokod/per_user/alice_test/breakpoints.json")
    assert_true(stat_file(expected).ok)
    _ = external_call["system", Int32](
        (String("rm -rf '") + root + String("'\0")).unsafe_ptr(),
    )
    _ = setenv_value(String("USER"), old_user)


def test_dap_reset_for_restart_keeps_the_breakpoints() raises:
    """A restart drops the session, not what the user set up: the
    breakpoints (and their gutter state) are still there for the next
    run, while the manager is otherwise back to not started."""
    var manager = DapManager()
    manager.toggle_breakpoint(String("/tmp/a.py"), 3)
    manager.toggle_breakpoint(String("/tmp/b.py"), 7)
    manager.failure_reason = String("stale")
    manager.reset_for_restart()
    assert_equal(manager.breakpoint_count(), 2)
    assert_equal(manager.breakpoint_at(0).path, String("/tmp/a.py"))
    assert_equal(manager.breakpoint_at(1).line, 7)
    assert_true(manager.breakpoint_at(0).enabled)
    var lines = List[Int]()
    var enabled = List[Bool]()
    var conditional = List[Bool]()
    manager.fill_breakpoints_info(String("/tmp/b.py"), lines, enabled, conditional)
    assert_equal(len(lines), 1)
    assert_equal(manager.failure_reason, String(""))
    assert_false(manager.is_active())
    # A second reset is as good as the first.
    manager.reset_for_restart()
    assert_equal(manager.breakpoint_count(), 2)


def test_dap_reset_for_restart_closes_the_previous_sessions_fds() raises:
    """Restarting after a FAILED / TERMINATED session hands the old
    adapter's descriptors back.

    ``reset_for_restart`` replaces ``client`` wholesale, so whatever the
    old one held is unreachable the moment it returns. Its one caller,
    ``Desktop._reset_debug_slot``, gates on
    ``is_failed() or is_terminated()`` — precisely the
    states where the preceding ``if is_active(): shutdown()`` doesn't
    fire — and the child is still up in those states (watchdog trip,
    rejected ``initialize``, or the ``terminated`` event that ends every
    normal session). So each restart used to strand a pid, three pipes
    and the trace fd.

    Asserted on the descriptor rather than on RSS: a second ``close``
    of a live fd returns 0, of a closed one -1 (EBADF). ``from_socket``
    stands in for a real adapter — same ``LspProcess`` teardown path,
    no adapter binary needed on the test machine.
    """
    var pair = pipe_pair()
    var read_fd = pair[0]
    var write_fd = pair[1]
    var manager = DapManager()
    manager.client = DapClient(LspProcess.from_socket(read_fd))
    manager.state = _STATE_FAILED
    manager.reset_for_restart()
    assert_equal(Int(close_fd(read_fd)), -1)

    # The subprocess-attach socket is the second half: ``pid == -1``
    # means nothing but ``terminate`` ever closes it, and
    # ``reset_for_restart`` drops that value too.
    var sub_pair = pipe_pair()
    var sub_read = sub_pair[0]
    var sub_write = sub_pair[1]
    var second_manager = DapManager()
    second_manager._subprocess.client = DapClient(LspProcess.from_socket(sub_read))
    second_manager._subprocess.state = _STATE_TERMINATED
    second_manager.state = _STATE_TERMINATED
    second_manager.reset_for_restart()
    assert_equal(Int(close_fd(sub_read)), -1)

    _ = close_fd(write_fd)
    _ = close_fd(sub_write)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

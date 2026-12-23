"""Odds and ends that do not fit another suite.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas, utf8_byte_cell_map
from turbokod.colors import Attr, BLACK, WHITE, default_attr
from turbokod.editor import Editor, TextBuffer
from turbokod.session_store import Session, SessionWindow, save_session
from turbokod.desktop import (
    Desktop, EDITOR_CUT, EDITOR_FIND, EDITOR_PASTE, HELP_HOTKEYS,
    PROJECT_CLOSE_ACTION, PROJECT_OPEN_RECENT_PREFIX, _expand_save_placeholders, _pyenv_pins_satisfied,
    ctrl_key, format_hotkey
)
from turbokod.file_io import (
    basename, delete_path, delete_tree, join_path, read_file, stat_file,
    write_file
)
from turbokod.git_changes import parse_unified_diff_files
from turbokod.tab_bar import TAB_BAR_CONSUMED, TabBar, TabBarItem
from turbokod.local_changes import build_minimal_patch
from turbokod.menu import Menu, MenuBar, MenuItem
from turbokod.text_select import PaneTextSelect
from turbokod.project_targets import resolve_python_interpreter
from turbokod.string_utils import (
    TAB_WIDTH, byte_slice, cells_between, char_width, codepoint_at,
    display_columns, escape_drop_paths, previous_codepoint_start, shell_fetch,
    shell_move_into_place, split_whitespace, string_list, tail_to_columns,
    text_cells,
)
from turbokod.lsp import capture_command
from turbokod.posix import debug_log_path, getenv_value
from turbokod.type_ahead import is_printable_ascii, is_type_ahead_key
from turbokod.lsp_dispatch import CompletionItem, TextEditEntry
from turbokod.git_changes import (
    apply_patch_to_worktree, compute_unstaged_diff, fetch_git_status
)
from turbokod.highlight import GrammarRegistry, extension_of
from turbokod.posix import which
from turbokod.spell import Speller
from turbokod.config import (
    TurbokodConfig, _config_from_json, _config_to_json, load_config,
    merge_config, save_config
)
from turbokod.json import (
    JsonValue, encode_json, json_bool, json_int, json_object, json_str
)
from turbokod.settings import Settings
from turbokod.window import (
    TitleCommand, _fit_title_path, hit_title_command, paint_title_commands
)
from turbokod.events import (
    Event, EVENT_FOCUS_OUT, EVENT_KEY, EVENT_NONE, EVENT_QUIT, EVENT_RESIZE,
    KEY_END, KEY_ENTER, KEY_ESC, KEY_F5, KEY_UP, MOD_ALT, MOD_CTRL, MOD_META,
    MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN
)
from turbokod.geometry import Point, Rect
from turbokod.terminal import parse_input
from turbokod.terminal_pane import TerminalPane
from turbokod.view import centered
from turbokod.window import Window

from support import (
    _document_names, _docs_contains, _ensure_dir, _key, _rm_rf, _run_git, _SCREEN,
    _temp_path, _test_home, setup_test_env,
)


def test_help_hotkeys_opens_readonly_reference() raises:
    """Help ▸ Keyboard Shortcuts opens a single read-only window whose
    body documents the editor-level chords that have no menu item.
    Dispatching again refocuses rather than stacking duplicates."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 120, 40)
    var before = len(desktop.windows.windows)
    _ = desktop.dispatch_action(HELP_HOTKEYS, screen)
    assert_equal(len(desktop.windows.windows), before + 1)
    var index = len(desktop.windows.windows) - 1
    assert_equal(desktop.windows.windows[index].title, String("Keyboard Shortcuts"))
    assert_true(desktop.windows.windows[index].editor.read_only)
    assert_true(not desktop.windows.windows[index].editor.line_numbers)
    # Body joins to one string; check both a registry-backed binding and
    # an editor-only chord that no menu surfaces.
    var body = String("")
    for row in range(desktop.windows.windows[index].editor.buffer.line_count()):
        body = body + desktop.windows.windows[index].editor.buffer.line(row) + String("\n")
    assert_true(String("Grow selection") in body)
    assert_true(String("Cmd+Up") in body)
    assert_true(String("Save") in body)
    # Aliases sharing one help string merge into a single row.
    assert_true(String("Ctrl+Space / Ctrl+J") in body)
    # F2 / Shift+F6 are aliases for LSP rename — also one merged row.
    assert_true(String("F2 / Shift+F6") in body)
    assert_true(String("Rename symbol") in body)
    # Second dispatch must not open a duplicate.
    _ = desktop.dispatch_action(HELP_HOTKEYS, screen)
    assert_equal(len(desktop.windows.windows), before + 1)


def test_previous_codepoint_start_tolerates_past_eol_columns() raises:
    """A byte column past the end of the string degrades to "start of the
    last codepoint" instead of indexing out of bounds. ``codepoint_at``
    already tolerates past-EOL and ``utf8_step_forward`` clamps the
    forward step; this is the backward mirror. A caret column left over
    from a longer version of the line reaching here used to abort the
    process, taking the whole app down."""
    var ascii = String("hello")
    assert_equal(previous_codepoint_start(ascii, 5), 4)
    assert_equal(previous_codepoint_start(ascii, 99), 4)
    assert_equal(previous_codepoint_start(String(""), 7), 0)
    # "a\u00e4" is 3 bytes: the clamp must land on the lead byte of the
    # final codepoint, never inside its continuation byte.
    var multi = String("a\u00e4")
    assert_equal(len(multi.as_bytes()), 3)
    assert_equal(previous_codepoint_start(multi, 3), 1)
    assert_equal(previous_codepoint_start(multi, 42), 1)
    assert_equal(previous_codepoint_start(multi, 0), 0)


def _cells_one_at_a_time(line: String, lo: Int, hi: Int) -> Int:
    """``cells_between`` as it was before it skipped runs of ASCII: every
    codepoint decoded, a tab to the next stop."""
    var bytes = line.as_bytes()
    var offset = max(lo, 0)
    var cells = 0
    while offset < hi and offset < len(bytes):
        if bytes[offset] == 0x09:
            cells += TAB_WIDTH - (cells % TAB_WIDTH)
            offset += 1
            continue
        var info = codepoint_at(line, offset)
        cells += char_width(info[0])
        offset += info[1]
    return cells


def test_width_of_long_lines_matches_a_codepoint_walk() raises:
    # Runs of ASCII are measured 32 bytes at a time, so what has to hold
    # is at the seams: a tab, an em dash or an emoji at every offset
    # around a 32-byte step, in lines of every length around one.
    var odd = [String("\t"), String("—"), String("🚀"), String("ä")]
    for length in range(0, 100):
        var plain = String("")
        for letter in range(length):
            plain += String(chr(0x61 + letter % 26))
        assert_equal(text_cells(plain), length)
        assert_equal(display_columns(plain), length)
        for at in range(0, length + 1, 3):
            for o in range(len(odd)):
                var line = String(byte_slice(plain, 0, at)) + odd[o] \
                    + String(byte_slice(plain, at, length)) + odd[(o + 1) % 4]
                var line_length = len(line.as_bytes())
                assert_equal(text_cells(line), _cells_one_at_a_time(line, 0, line_length))
                # A window of it, as a wrapped row or a scrolled one asks.
                assert_equal(
                    cells_between(line, at // 2, line_length - 1),
                    _cells_one_at_a_time(line, at // 2, line_length - 1),
                )
                var cols = 0
                var offset = 0
                while offset < line_length:
                    var info = codepoint_at(line, offset)
                    cols += char_width(info[0])
                    offset += info[1]
                assert_equal(display_columns(line), cols)


def test_emoji_double_width() raises:
    """Wide glyphs (emoji, CJK) occupy two cells end-to-end: ``char_width`` reports 2,
    ``display_columns`` / ``utf8_byte_cell_map`` / ``text_cells``
    all count two, and ``put_text`` paints the glyph plus an empty
    width-0 continuation cell so following text stays aligned."""
    assert_equal(char_width(0x1F680), 2)  # 🚀
    assert_equal(char_width(0x2B50), 2)   # ⭐
    assert_equal(char_width(ord("A")), 1)
    # East-Asian wide text is two cells too (Ghostty's table).
    assert_equal(char_width(0x65E5), 2)   # 日
    assert_equal(display_columns(String("日本")), 4)
    # Deliberate departures from Ghostty: every codepoint keeps a cell, so a
    # combining mark is 1, not 0; a regional indicator stays 1 so a flag is
    # two cells, not four.
    assert_equal(char_width(0x0301), 1)
    assert_equal(char_width(0x1F1F8), 1)

    assert_equal(display_columns(String("a🚀b")), 4)

    # put_text: 'a' at 0, emoji (width 2) at 1, continuation (width 0,
    # empty glyph) at 2, 'b' at 3 — advances by 4.
    var canvas = Canvas(20, 1)
    var n = canvas.put_text(Point(0, 0), String("a🚀b"), default_attr())
    assert_equal(n, 4)
    assert_equal(canvas.get(0, 0).glyph, String("a"))
    assert_equal(canvas.get(1, 0).width, 2)
    assert_equal(canvas.get(2, 0).width, 0)
    assert_equal(canvas.get(2, 0).glyph, String(""))
    assert_equal(canvas.get(3, 0).glyph, String("b"))

    # The byte→cell map and cell count agree with put_text: bytes are
    # a(1) + emoji(4) + b(1); 'b' lands at cell 3.
    var s = String("a🚀b")
    var cell_map = utf8_byte_cell_map(s)
    assert_equal(len(cell_map), 6)
    assert_equal(cell_map[0], 0)
    assert_equal(cell_map[1], 1)
    assert_equal(cell_map[5], 3)
    assert_equal(text_cells(s), 4)

    # A wide glyph that can't fit before ``max_x`` is dropped rather than
    # painting a half glyph past the limit.
    var c2 = Canvas(20, 1)
    var n2 = c2.put_text(Point(0, 0), String("🚀"), default_attr(), 1)
    assert_equal(n2, 0)
    assert_equal(c2.get(0, 0).glyph, String(" "))


def test_escape_drop_paths_joins_and_trails() raises:
    """``escape_drop_paths`` splits a newline-separated drop list, escapes each
    path, space-joins them, and appends a trailing space (terminal-emulator
    drop convention). Blank entries are skipped; all-blank yields empty."""
    assert_equal(escape_drop_paths(String("/a/b.txt")),
                 String("/a/b.txt "))
    assert_equal(escape_drop_paths(String("/a b.txt\n/c d.txt")),
                 String("/a\\ b.txt /c\\ d.txt "))
    # Empty / whitespace-only input contributes no token and no trailing space.
    assert_equal(escape_drop_paths(String("")), String(""))
    assert_equal(escape_drop_paths(String("\n")), String(""))


def test_pane_text_select_drag() raises:
    # PaneTextSelect drives the mouse-drag text selection shared by the
    # Find-in-Project context panel and the docked Find Results pane. Two
    # rows are stamped (byte==cell: byte b lands at text_x + (b - byte_start)).
    var selection = PaneTextSelect()
    selection.begin_frame()
    selection.add_row(0, String("hello world"), 5, 2, 0, 11, 40)
    selection.add_row(1, String("second line"), 6, 2, 0, 11, 40)

    # A bare press (no motion yet) is not a selection — the caller still
    # treats it as a click. Press at byte 0 of row 0 (x == text_x == 2).
    assert_true(
        not selection.handle_mouse(Event.mouse_event(
            Point(2, 5), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 1,
        ))
    )
    assert_true(not selection.has_selection())

    # Drag to byte 5 of the same row (x == 2 + 5). Motion returns True so the
    # caller suppresses its own click handling; the span is "hello".
    _ = selection.handle_mouse(Event.mouse_event(
        Point(7, 5), MOUSE_BUTTON_LEFT, True, True, MOD_NONE, 1,
    ))
    assert_true(selection.has_selection())
    assert_equal(selection.text(), String("hello"))

    # Extend across into row 1 byte 6 (x == 2 + 6) — multi-row spans join
    # rows with a newline and include the rest of the first line.
    _ = selection.handle_mouse(Event.mouse_event(
        Point(8, 6), MOUSE_BUTTON_LEFT, True, True, MOD_NONE, 1,
    ))
    assert_equal(selection.text(), String("hello world\nsecond"))

    # Release commits — the selection persists for a subsequent Cmd+C.
    _ = selection.handle_mouse(Event.mouse_event(
        Point(8, 6), MOUSE_BUTTON_LEFT, False, False, MOD_NONE, 1,
    ))
    assert_true(selection.has_selection())
    assert_equal(selection.text(), String("hello world\nsecond"))

    # A dragged-backwards selection normalizes to document order.
    selection.begin_frame()
    selection.add_row(0, String("alpha"), 5, 2, 0, 5, 40)
    _ = selection.handle_mouse(Event.mouse_event(
        Point(5, 5), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 1,   # byte 3
    ))
    _ = selection.handle_mouse(Event.mouse_event(
        Point(2, 5), MOUSE_BUTTON_LEFT, True, True, MOD_NONE, 1,    # byte 0
    ))
    assert_equal(selection.text(), String("alp"))

    # A fresh press clears the prior selection (until it moves again).
    _ = selection.handle_mouse(Event.mouse_event(
        Point(4, 5), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 1,
    ))
    assert_true(not selection.has_selection())


def test_hit_title_command_returns_id_under_cursor() raises:
    var canvas = Canvas(40, 1)
    var commands = List[TitleCommand]()
    commands.append(TitleCommand(String("[X]"), String("first")))
    commands.append(TitleCommand(String("[Y]"), String("second")))
    var attr = Attr(WHITE, BLACK)
    var hits = paint_title_commands(
        canvas, Point(0, 0), commands, attr, attr, attr, 40,
    )
    # Inside the first command's rect.
    assert_equal(hit_title_command(hits, Point(3, 0)), String("first"))
    # On the gap between commands — no hit.
    assert_equal(hit_title_command(hits, Point(5, 0)), String(""))
    # Inside the second command's rect.
    assert_equal(hit_title_command(hits, Point(7, 0)), String("second"))
    # Different row — no hit.
    assert_equal(hit_title_command(hits, Point(3, 1)), String(""))


def test_event_factories() raises:
    var k = Event.key_event(KEY_ENTER)
    assert_true(k.kind == EVENT_KEY)
    assert_true(k.is_key(KEY_ENTER))

    var q = Event.quit_event()
    assert_true(q.kind == EVENT_QUIT)

    var r = Event.resize_event(80, 24)
    assert_true(r.kind == EVENT_RESIZE)
    assert_true(r.pos == Point(80, 24))


def test_centered() raises:
    var outer = Rect(0, 0, 80, 24)
    var inner = centered(outer, 20, 6)
    assert_true(inner == Rect(30, 9, 50, 15))


def test_text_buffer_split_and_join() raises:
    var buffer = TextBuffer(String("ab\ncd"))
    assert_equal(buffer.line_count(), 2)
    assert_equal(buffer.line(0), String("ab"))
    assert_equal(buffer.line(1), String("cd"))
    var p = buffer.split(0, 1)                 # "ab" → "a" / "b"
    assert_equal(p[0], 1); assert_equal(p[1], 0)
    assert_equal(buffer.line_count(), 3)
    assert_equal(buffer.line(0), String("a"))
    assert_equal(buffer.line(1), String("b"))
    assert_equal(buffer.line(2), String("cd"))
    # Backspace at start of line 1 joins it onto line 0.
    var q = buffer.delete_before(1, 0)
    assert_equal(q[0], 0); assert_equal(q[1], 1)
    assert_equal(buffer.line_count(), 2)
    assert_equal(buffer.line(0), String("ab"))


def test_basename() raises:
    assert_equal(basename(String("/foo/bar")), String("bar"))
    assert_equal(basename(String("/foo/bar/")), String("bar"))
    assert_equal(basename(String("foo")), String("foo"))
    assert_equal(basename(String("/")), String("/"))


def test_right_aligned_menu_layout() raises:
    """A right-aligned menu sits flush with the screen's right edge, with
    its hit-test rect ending at exactly screen_width."""
    var bar = MenuBar()
    var left_items = List[MenuItem]()
    left_items.append(MenuItem(String("New"), String("noop")))
    bar.add(Menu(String("File"), left_items^))
    var right_items = List[MenuItem]()
    right_items.append(MenuItem(String("Close project"), PROJECT_CLOSE_ACTION))
    bar.add(Menu(String("turbokod"), right_items^, right_aligned=True))
    var rects = bar._layout(80)
    # Left menu starts at x=3 and gets " File "  (label + 2 padding).
    assert_equal(rects[0].a.x, 3)
    assert_equal(rects[0].b.x, 3 + len(String("File").as_bytes()) + 2)
    # Right-aligned menu's right edge is the screen width; width = label+2.
    assert_equal(rects[1].b.x, 80)
    var right_w = len(String("turbokod").as_bytes()) + 2
    assert_equal(rects[1].a.x, 80 - right_w)


def test_delete_tree_file_and_recursive_dir() raises:
    # Plain file: delete_tree with is_dir=False unlinks it.
    var f = _temp_path(String("_del_file.txt"))
    assert_true(write_file(f, String("x")))
    assert_true(stat_file(f).ok)
    assert_true(delete_tree(f, False))
    assert_false(stat_file(f).ok)
    # Directory with nested contents: recursive delete removes everything.
    var root = _temp_path(String("_del_dir"))
    # Best-effort clean of a stale tree from a prior run.
    _ = delete_tree(root, True)
    assert_equal(
        external_call["mkdir", Int32](
            (root + String("\0")).unsafe_ptr(), Int32(0o755),
        ),
        Int32(0),
    )
    var sub = join_path(root, String("sub"))
    assert_equal(
        external_call["mkdir", Int32](
            (sub + String("\0")).unsafe_ptr(), Int32(0o755),
        ),
        Int32(0),
    )
    assert_true(write_file(join_path(root, String("a.txt")), String("a")))
    assert_true(write_file(join_path(sub, String("b.txt")), String("b")))
    assert_true(delete_tree(root, True))
    assert_false(stat_file(root).ok)


def test_text_buffer_strips_crlf_on_split() raises:
    """A CRLF-encoded payload must split into clean lines — leaving the
    ``\\r`` byte attached to each line would later corrupt the terminal
    paint (stray ``\\r`` resets the cursor to column 0 mid-row) and
    confuse cursor / selection math.
    """
    var buffer = TextBuffer(String("ab\r\ncd\r\n"))
    assert_equal(buffer.line_count(), 3)
    assert_equal(buffer.line(0), String("ab"))
    assert_equal(buffer.line(1), String("cd"))
    assert_equal(buffer.line(2), String(""))
    # A trailing CR with no following LF also gets stripped.
    var b2 = TextBuffer(String("only\r"))
    assert_equal(b2.line_count(), 1)
    assert_equal(b2.line(0), String("only"))


def test_dispatch_paste_targets_focused_terminal_pane() raises:
    """⌘V on the native frontend arrives as ``dispatch_action(
    EDITOR_PASTE)`` via the Edit menu's key-equivalent. When a terminal
    pane owns keyboard focus the paste belongs to the pane — exactly
    like typing — and must not fall through to the editor window
    behind it. Regression: the old path called the focused editor's
    ``paste_from_clipboard`` unconditionally, which clobbered the
    editor's selection (with the test-suite fake clipboard the paste
    text is empty, so the selection is simply deleted)."""
    var path = _temp_path(String("_dpaste.txt"))
    assert_true(write_file(path, String("hello\n")))
    var desktop = Desktop()
    desktop.windows.add(Window.from_file(String("dpaste.txt"), Rect(0, 1, 40, 12), path))
    # Select "hello" so a stray editor paste would visibly mutate the buffer.
    desktop.windows.windows[0].editor.move_to(0, 0, False)
    desktop.windows.windows[0].editor.move_to(0, 5, True)
    assert_true(desktop.windows.windows[0].editor.has_selection())
    # A focused terminal pane (no pty child needed — routing is what's
    # under test; the pty write is a no-op when the child isn't alive).
    var pane = TerminalPane()
    pane.visible = True
    pane.focused = True
    desktop.terminal_panes.append(pane^)
    var maybe = desktop.dispatch_action(EDITOR_PASTE, _SCREEN)
    assert_false(Bool(maybe))
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("hello"))
    assert_true(desktop.windows.windows[0].editor.has_selection())
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_app_focus_out_saves_all_dirty_windows_by_default() raises:
    """``EVENT_FOCUS_OUT`` from the host terminal flushes every dirty
    editor when ``config.auto_save`` is on — and that's the default,
    so a fresh ``Desktop()`` saves on wrapper-window focus loss
    without the user opting in."""
    var path_a = _temp_path(String("_app_fo_a.txt"))
    var path_b = _temp_path(String("_app_fo_b.txt"))
    assert_true(write_file(path_a, String("aaa\n")))
    assert_true(write_file(path_b, String("bbb\n")))
    var desktop = Desktop()
    # Sanity-check the default is on.
    assert_true(desktop.config.auto_save)
    desktop.windows.add(Window.from_file(String("a"), Rect(0, 1, 40, 12), path_a))
    desktop.windows.add(Window.from_file(String("b"), Rect(40, 1, 80, 12), path_b))
    # Make both dirty.
    for window_index in range(2):
        _ = desktop.windows.windows[window_index].editor.handle_key(
            Event.key_event(KEY_END), Rect(0, 1, 40, 12),
        )
        _ = desktop.windows.windows[window_index].editor.handle_key(
            Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
        )
        assert_true(desktop.windows.windows[window_index].editor.dirty)
    _ = desktop.handle_event(Event.focus_event(False), _SCREEN)
    assert_false(desktop.windows.windows[0].editor.dirty)
    assert_false(desktop.windows.windows[1].editor.dirty)
    assert_equal(read_file(path_a), String("aaa!\n"))
    assert_equal(read_file(path_b), String("bbb!\n"))
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_normalize_ctrl_letter_preserves_cmd_bracket() raises:
    """Sanity-check: the terminal parser must NOT collapse Cmd+[
    down to ESC, AND must keep Cmd+ distinct from Ctrl+ on non-letter
    keys — otherwise we couldn't bind Cmd+2 (step over) separately
    from Ctrl+2 (focus window 2)."""
    # CSI 27 ; 9 ; 91 ~  — modifyOtherKeys=2 form for Cmd+[. Lands
    # as (0x5B, MOD_META): Cmd preserved, and not collapsed to ESC.
    var seq = String("\x1b[27;9;91~")
    var consumed_event = parse_input(seq)
    assert_equal(consumed_event[0].kind, EVENT_KEY)
    assert_equal(consumed_event[0].key, UInt32(ord("[")))
    assert_equal(consumed_event[0].mods, MOD_META)
    # Cmd+2 stays MOD_META.
    var seq_two = String("\x1b[27;9;50~")
    var two_event = parse_input(seq_two)
    assert_equal(two_event[0].key, UInt32(ord("2")))
    assert_equal(two_event[0].mods, MOD_META)
    # Ctrl+2 (mod = 1 + 4 = 5) lands separately as MOD_CTRL.
    var seq_ctrl_two = String("\x1b[27;5;50~")
    var ctrl_two_event = parse_input(seq_ctrl_two)
    assert_equal(ctrl_two_event[0].key, UInt32(ord("2")))
    assert_equal(ctrl_two_event[0].mods, MOD_CTRL)
    # Ctrl+S delivered as the modifyOtherKeys form lands canonical:
    # (ord('s'), MOD_CTRL) — Cmd+S's shape (test_core) but with CTRL
    # instead of META so the two are addressable separately.
    var seq_ctrl_s = String("\x1b[27;5;115~")
    var ctrl_s_event = parse_input(seq_ctrl_s)
    assert_equal(ctrl_s_event[0].key, UInt32(ord("s")))
    assert_equal(ctrl_s_event[0].mods, MOD_CTRL)


def test_format_hotkey_renders_combinations() raises:
    # Plain Ctrl+letter — canonical form is (lowercase letter, MOD_CTRL).
    assert_equal(format_hotkey(ctrl_key(String("q")), MOD_CTRL), String("Ctrl+Q"))
    assert_equal(format_hotkey(ctrl_key(String("s")), MOD_CTRL), String("Ctrl+S"))
    # Ctrl+Shift combos — same shape, with SHIFT in the mod set.
    assert_equal(
        format_hotkey(UInt32(ord("f")), MOD_CTRL | MOD_SHIFT),
        String("Ctrl+Shift+F"),
    )
    # Special keys.
    assert_equal(format_hotkey(KEY_F5, MOD_NONE), String("F5"))
    assert_equal(format_hotkey(KEY_UP, MOD_SHIFT), String("Shift+Up"))


def test_alt_letter_opens_menu_by_mnemonic() raises:
    """Alt+<letter> opens the first visible menu whose label starts with
    that letter (case-insensitive). The leading letter is what the menu
    bar paints in red as the mnemonic hint."""
    var desktop = Desktop()
    var file_items = List[MenuItem]()
    file_items.append(MenuItem(String("New"), String("noop")))
    desktop.menu_bar.add(Menu(String("File"), file_items^))
    var edit_items = List[MenuItem]()
    edit_items.append(MenuItem(String("Find..."), EDITOR_FIND))
    desktop.menu_bar.add(Menu(String("Edit"), edit_items^))
    # Alt+F opens File.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("f")), MOD_ALT), _SCREEN)
    var file_index = -1
    var edit_index = -1
    for menu_index in range(len(desktop.menu_bar.menus)):
        if desktop.menu_bar.menus[menu_index].label == String("File"):
            file_index = menu_index
        elif desktop.menu_bar.menus[menu_index].label == String("Edit"):
            edit_index = menu_index
    assert_equal(desktop.menu_bar.open_index, file_index)
    # Alt+E switches to Edit.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("e")), MOD_ALT), _SCREEN)
    assert_equal(desktop.menu_bar.open_index, edit_index)
    # Uppercase works too.
    desktop.menu_bar.close()
    _ = desktop.handle_event(Event.key_event(UInt32(ord("F")), MOD_ALT), _SCREEN)
    assert_equal(desktop.menu_bar.open_index, file_index)
    # No matching letter → no-op (menu stays closed).
    desktop.menu_bar.close()
    _ = desktop.handle_event(Event.key_event(UInt32(ord("z")), MOD_ALT), _SCREEN)
    assert_false(desktop.menu_bar.is_open())


def test_detached_settings_clipboard_chord_does_not_recurse() raises:
    """Regression: a clipboard menu chord (⌘V / ⌘X / …) fired while the
    *detached* native Settings window is open must not recurse forever.

    On macOS the Edit menu's ⌘-key-equivalents land in
    ``dispatch_action`` directly. ``_modal_owns_input`` is true (Settings
    is open), so the action re-injects the chord — but the detached
    Settings block in ``handle_event`` is gated ``not settings_detached``
    and skips it, so the re-injected chord used to fall through to the
    hotkey table, re-match ⌘V → EDITOR_PASTE → ``dispatch_action`` again,
    and recurse until the stack overflowed (the app vanished with no
    crash report). The chord must instead reach the Settings surface — so
    a ⌘X with the language editor's id field selected cuts it. (The
    suite's clipboard is a sink, so what was cut isn't checked, and ⌘V
    pastes nothing; it must still be taken as a paste, not typed as "v".)
    """
    var desktop = Desktop()
    desktop.set_settings_detached(True)
    desktop.settings.open(TurbokodConfig())
    assert_true(desktop.settings.active)
    desktop.settings.language_editor.open(
        String("lang"), List[String](), List[String](), False,
    )
    var canvas = Canvas(_SCREEN.b.x, _SCREEN.b.y)
    # Laying the dialog out focuses its first field, the language id,
    # with all of its text selected.
    desktop.paint_settings(canvas, _SCREEN)
    assert_equal(desktop.settings.language_editor.language_id, String("lang"))
    # Pre-fix this recursed to a stack overflow; post-fix it returns, the
    # chord going to the Settings window's top dialog.
    var maybe = desktop.dispatch_action(EDITOR_CUT, _SCREEN)
    assert_false(Bool(maybe))
    assert_true(desktop.settings.language_editor.active)
    assert_equal(desktop.settings.language_editor.language_id, String(""))
    var maybe2 = desktop.dispatch_action(EDITOR_PASTE, _SCREEN)
    assert_false(Bool(maybe2))
    assert_equal(desktop.settings.language_editor.language_id, String(""))


def test_is_printable_ascii_gates_search_keys() raises:
    """The framework predicate that decides "is this a search
    keystroke or a control key" — must include letters / digits /
    punctuation and exclude DEL, NUL, arrow-key codes, etc."""
    assert_true(is_printable_ascii(UInt32(ord("a"))))
    assert_true(is_printable_ascii(UInt32(ord("Z"))))
    assert_true(is_printable_ascii(UInt32(ord("0"))))
    assert_true(is_printable_ascii(UInt32(0x20)))   # space
    assert_false(is_printable_ascii(UInt32(0x1F)))  # below printable
    assert_false(is_printable_ascii(UInt32(0x7F)))  # DEL


def test_is_type_ahead_key_rejects_command_chords() raises:
    """The gate every type-to-jump site uses. A ⌘ / Ctrl / Alt chord is a
    command, not typing: gating on the bare key code let ⌘A (and every
    other ⌘-letter) snap a focused list's highlight to an unrelated row as
    a side effect of the shortcut."""
    assert_true(is_type_ahead_key(_key(UInt32(ord("a")))))
    assert_false(is_type_ahead_key(_key(UInt32(ord("a")), MOD_META)))
    assert_false(is_type_ahead_key(_key(UInt32(ord("a")), MOD_CTRL)))
    assert_false(is_type_ahead_key(_key(UInt32(ord("a")), MOD_ALT)))
    assert_false(is_type_ahead_key(_key(UInt32(ord("s")), MOD_META)))
    # Non-printables are still out regardless of modifiers.
    assert_false(is_type_ahead_key(_key(KEY_UP)))
    assert_false(is_type_ahead_key(_key(UInt32(0x7F))))


def test_is_type_ahead_key_accepts_shifted_typing() raises:
    """Shift is *not* a command modifier: the native host delivers capital
    letters and shifted symbols as ``(printable, MOD_SHIFT)``, so excluding
    it would make an uppercase search prefix a dead key — which is exactly
    what the menu's old ``mods == 0`` gate did."""
    assert_true(is_type_ahead_key(_key(UInt32(ord("Z")), MOD_SHIFT)))
    assert_true(is_type_ahead_key(_key(UInt32(ord("_")), MOD_SHIFT)))


def test_expand_save_placeholders_substitutes_filepath() raises:
    """``$FilePath$`` in an arg is replaced by the saved file path at
    spawn time. This is the only placeholder we recognize today."""
    var got = _expand_save_placeholders(
        String("$FilePath$"), String("/work/main.py"),
    )
    assert_equal(got, String("/work/main.py"))
    var inline = _expand_save_placeholders(
        String("--target=$FilePath$"), String("/work/main.py"),
    )
    assert_equal(inline, String("--target=/work/main.py"))
    var multi = _expand_save_placeholders(
        String("$FilePath$:$FilePath$"), String("/x"),
    )
    assert_equal(multi, String("/x:/x"))
    # No placeholder = pass-through.
    var passthrough = _expand_save_placeholders(
        String("--quiet"), String("/work/main.py"),
    )
    assert_equal(passthrough, String("--quiet"))
    # The token is case-sensitive — ``$filepath$`` is left alone so a
    # user who genuinely wants that literal string can have it.
    var case_sensitive = _expand_save_placeholders(
        String("$filepath$"), String("/work/main.py"),
    )
    assert_equal(case_sensitive, String("$filepath$"))


def test_pyenv_pin_satisfaction() raises:
    """The broken-pyenv-shim detector: a ``.python-version`` pin only
    counts as satisfied when it names ``system`` or an exactly-matching
    installed version directory. The uv-managed case — pin ``3.14``,
    pyenv has only ``3.12.6`` — must read as broken even though uv
    itself would resolve it fine."""
    var installed = List[String]()
    installed.append(String("3.12.6"))
    # uv-style pin that pyenv can't satisfy.
    var uv_pin = split_whitespace(String("3.14\n"))
    assert_equal(len(uv_pin), 1)
    assert_equal(uv_pin[0], String("3.14"))
    assert_false(_pyenv_pins_satisfied(uv_pin, installed))
    # Exact match works; no prefix resolution in either direction.
    assert_true(_pyenv_pins_satisfied(
        split_whitespace(String("3.12.6")), installed,
    ))
    assert_false(_pyenv_pins_satisfied(
        split_whitespace(String("3.12")), installed,
    ))
    # ``system`` is always available.
    assert_true(_pyenv_pins_satisfied(
        split_whitespace(String("system")), installed,
    ))
    # Multi-version file: every line must be installed.
    assert_false(_pyenv_pins_satisfied(
        split_whitespace(String("3.12.6\n3.14\n")), installed,
    ))
    # CRLF + surrounding whitespace are stripped by the splitter.
    var crlf = split_whitespace(String("  3.12.6\r\n"))
    assert_equal(len(crlf), 1)
    assert_equal(crlf[0], String("3.12.6"))
    # Empty file → no pins → caller treats as "global applies".
    assert_equal(len(split_whitespace(String("\n"))), 0)


def test_extension_of_helper() raises:
    assert_equal(extension_of(String("foo.mojo")), String("mojo"))
    assert_equal(extension_of(String("a/b/foo.MOJO")), String("mojo"))
    assert_equal(extension_of(String("Makefile")), String(""))
    assert_equal(extension_of(String("a.b/c")), String(""))   # dot before /
    assert_equal(extension_of(String("")), String(""))
    # Non-ASCII extensions come back byte-identical (only A-Z is folded).
    assert_equal(extension_of(String("hello.🔥")), String("🔥"))
    assert_equal(extension_of(String("x.ÄB")), String("Äb"))


def test_document_link_over_template_tag_is_dropped() raises:
    """An HTML language server that doesn't parse Django emits a naive
    documentLink over the whole ``href="{% static '…' %}"`` value — which
    underlines the entire tag and hijacks Cmd+click away from the
    project-aware template resolution. ``set_document_links`` must drop any
    link whose span covers a ``{% %}`` / ``{{ }}`` tag, while keeping real
    links untouched."""
    var line = String(
        '<link href="{% static ' + "'offer_extra.css'"
        + ' %}" rel="stylesheet">'
    )
    var editor = Editor(line)
    var links = List[TextEditEntry]()
    # href value spans bytes 12..42 (covers the template tag) → dropped.
    links.append(TextEditEntry(0, 12, 0, 42, String("file:///bogus")))
    # A plain link with no template tag → kept.
    links.append(TextEditEntry(0, 0, 0, 5, String("https://example.com")))
    editor.set_document_links(links^)
    assert_equal(len(editor.document_links), 1)
    assert_equal(editor.document_link_at(0, 27), String(""))          # tag: gone
    assert_equal(editor.document_link_at(0, 2), String("https://example.com"))


def test_big_buffer_disables_wrap_and_highlight() raises:
    """Wrap reflows and syntax tokenizing both scan every line, so a huge
    buffer must bail out of both. A single very long line (minified JS/CSS)
    trips ``_big_buffer``; ordinary content does not. When set,
    ``flush_highlights`` must produce no highlights (skip the slow
    TextMate/onig pass) instead of hanging."""
    var long_line = String("")
    for _ in range(6000):                       # > _BIG_BUFFER_LINE_BYTES
        long_line += "x"
    var big = Editor(long_line + String(".js"))
    big.file_path = String("min.js")
    assert_true(big._big_buffer)
    var registry = GrammarRegistry()
    var speller = Speller()
    big.flush_highlights(registry, speller)     # must be instant, not ~28 s
    assert_equal(len(big.highlights), 0)
    var small = Editor(String("def f():\n    return 1\n"))
    assert_true(not small._big_buffer)
    # Many short lines, well under the total cap → still wrappable.
    var many = String("")
    for _ in range(500):
        many += "a short line of code\n"
    var med = Editor(many^)
    assert_true(not med._big_buffer)


def test_fit_title_path_keeps_tail_with_ellipsis() raises:
    """``_fit_title_path`` returns the whole path when it fits and a
    leading-ellipsis tail (filename end preserved) when it doesn't."""
    var p = String("/tmp/proj/hello.mojo")  # 20 columns
    # Fits exactly.
    assert_equal(_fit_title_path(p, 20), p)
    assert_equal(_fit_title_path(p, 99), p)
    # Too narrow: leading "…" + tail, total within max_cols, tail kept.
    var t = _fit_title_path(p, 10)
    assert_equal(display_columns(t), 10)
    assert_equal(t, String("…") + tail_to_columns(p, 9))
    assert_true(String(".mojo") in t)  # filename tail kept
    # Degenerate width.
    assert_equal(_fit_title_path(p, 0), String("…"))


def test_partial_sgr_mouse_does_not_emit_esc() raises:
    """A scroll-wheel event split across two reads must NOT emit KEY_ESC —
    that would make every quit-on-Esc app exit at random when scrolling.

    Partial sequences return ``(EVENT_NONE, 0)`` so Terminal.poll_event saves
    the tail as pending bytes and prepends them to the next read.
    """
    var partial = parse_input(String("\x1b[<64;15;5"))   # missing terminator
    assert_true(partial[0].kind == EVENT_NONE)
    assert_equal(partial[1], 0)

    # Partial CSI prefix — same convention.
    var just_csi = parse_input(String("\x1b["))
    assert_true(just_csi[0].kind == EVENT_NONE)
    assert_equal(just_csi[1], 0)

    # Partial SS3 prefix (some terminals emit ESC O <P|Q|R|S> for F1..F4).
    var just_ss3 = parse_input(String("\x1bO"))
    assert_true(just_ss3[0].kind == EVENT_NONE)
    assert_equal(just_ss3[1], 0)

    # Partial CSI mid digit-run (ESC[5 with no terminator yet).
    var partial_tilde = parse_input(String("\x1b[5"))
    assert_true(partial_tilde[0].kind == EVENT_NONE)
    assert_equal(partial_tilde[1], 0)

    # Partial CSI mid modified-key sequence.
    var partial_mod = parse_input(String("\x1b[1;5"))
    assert_true(partial_mod[0].kind == EVENT_NONE)
    assert_equal(partial_mod[1], 0)


def test_accept_completion_multibyte_prefix_deletes_codepoints() raises:
    """The replace span arrives as byte offsets but is deleted one
    *codepoint* at a time; iterating a byte count over-deletes a
    multibyte prefix and eats preceding characters. Replacing the
    2-byte ``ä`` in ``xyzä`` must leave ``xyz`` intact (not chew into
    ``z``)."""
    var editor = Editor(String("xyzä"))
    editor.move_to(0, 5, False)   # cursor at end (byte 5, past the 2-byte ä)
    var items = List[CompletionItem]()
    items.append(CompletionItem(
        String("Ä"), String("Ä"), 1, String(""), String("Ä"),
        True, 0, 3, 0, 5,        # has_range: replace bytes [3,5) == "ä"
        List[TextEditEntry](),
    ))
    editor.set_completions(items^, 0, 3)
    assert_true(editor.accept_completion())
    assert_equal(editor.buffer.line(0), String("xyzÄ"))


def test_resolve_python_interpreter() raises:
    """Bare ``python`` swaps to ``<project>/.venv/bin/python`` when one
    exists; otherwise it's returned unchanged for ``$PATH`` lookup.
    Anything that isn't ``python`` / ``python3`` is also pass-through
    so non-Python targets aren't accidentally rewritten."""
    var root = _temp_path(String("_pyresolve"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    # No venv yet — bare ``python`` falls through. (We can't assert
    # equality with literal "python" because an ambient ``VIRTUAL_ENV``
    # in the test runner's env would make ``resolve_python_interpreter``
    # pick that instead; just check it doesn't bogusly point into the
    # bare project root.)
    var no_venv = resolve_python_interpreter(root, String("python"))
    assert_true(no_venv != join_path(root, String(".venv/bin/python")))
    assert_true(no_venv != join_path(root, String("venv/bin/python")))
    # Non-Python program is always pass-through, regardless of env.
    assert_equal(
        resolve_python_interpreter(root, String("ruby")),
        String("ruby"),
    )
    assert_equal(
        resolve_python_interpreter(root, String("/usr/bin/python")),
        String("/usr/bin/python"),
    )
    # Drop a ``.venv/bin/python`` shim and confirm the lookup finds it.
    # ``.venv`` lives next to the source root so we exercise the
    # project-local detection branch (not the env-var fallback).
    var venv_dir = join_path(root, String(".venv"))
    _ = external_call["mkdir", Int32](
        (venv_dir + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var venv_bin = join_path(venv_dir, String("bin"))
    _ = external_call["mkdir", Int32](
        (venv_bin + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var venv_python = join_path(venv_bin, String("python"))
    assert_true(write_file(venv_python, String("#!/bin/sh\nexec /usr/bin/false\n")))
    assert_equal(
        resolve_python_interpreter(root, String("python")),
        venv_python,
    )
    assert_equal(
        resolve_python_interpreter(root, String("python3")),
        venv_python,
    )
    # Cleanup. Tear down deepest-first; ``.venv/bin/python`` is the
    # only file we created.
    _ = external_call["unlink", Int32]((venv_python + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((venv_bin + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((venv_dir + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_restore_caps_to_most_recently_focused() raises:
    """Session restore honors ``max_open_windows``: it reopens only the
    most-recently-focused ``cap`` documents (always including the
    focused one), so a launch with a huge saved session doesn't pay to
    reconstruct every window on the first frame."""
    var root = _temp_path(String("_restore_cap_test"))
    var cleanup = String("rm -rf '") + root + String("'\0")
    _ = external_call["system", Int32](cleanup.unsafe_ptr())
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(root + String("/a.txt"), String("a\n")))
    assert_true(write_file(root + String("/b.txt"), String("b\n")))
    assert_true(write_file(root + String("/c.txt"), String("c\n")))
    # Hand-author a session with three windows of distinct recency.
    # ``a`` is the focused (least-recent) one — it must survive the cap;
    # ``b`` is most-recent; ``c`` is in between and gets dropped at cap=2.
    var session = Session()
    var wa = SessionWindow()
    wa.path = String("a.txt")
    wa.window.rect = Rect(2, 1, 30, 12)
    wa.window.restore_rect = Rect(2, 1, 30, 12)
    wa.window.last_focus_ms = 100
    session.windows.append(wa^)
    var second_window = SessionWindow()
    second_window.path = String("b.txt")
    second_window.window.rect = Rect(32, 1, 60, 12)
    second_window.window.restore_rect = Rect(32, 1, 60, 12)
    second_window.window.last_focus_ms = 300
    session.windows.append(second_window^)
    var third_window = SessionWindow()
    third_window.path = String("c.txt")
    third_window.window.rect = Rect(2, 14, 30, 25)
    third_window.window.restore_rect = Rect(2, 14, 30, 25)
    third_window.window.last_focus_ms = 200
    session.windows.append(third_window^)
    session.z_order.append(0); session.z_order.append(2); session.z_order.append(1)
    session.focused = 0
    assert_true(save_session(root, session))

    var screen = Rect(0, 0, 80, 30)
    var canvas = Canvas(80, 30)
    var desktop = Desktop()
    desktop.open_project(root)
    desktop.config.max_open_windows = 2
    assert_true(desktop._pending_restore)
    desktop.paint(canvas, screen)
    # Only two documents reopened: focused ``a`` (always kept) and the
    # most-recently-focused ``b``; ``c`` is dropped.
    assert_equal(len(_document_names(desktop)), 2)
    assert_true(_docs_contains(desktop, String("a.txt")))
    assert_true(_docs_contains(desktop, String("b.txt")))
    assert_false(_docs_contains(desktop, String("c.txt")))
    _ = external_call["system", Int32](cleanup.unsafe_ptr())


def test_discard_line_round_trip_against_real_git() raises:
    """End-to-end for line-level discard (the ``d`` key in the Unstaged
    panel): spin up a throwaway repo, add two new lines to a committed
    file, then reverse-apply the minimal patch for ONE of them to the
    working tree. The targeted line must vanish from the file while the
    other added line stays — the discard is surgical, not whole-file."""
    var dir = _temp_path(String("_discard_int"))
    _rm_rf(dir)
    _ensure_dir(dir)
    var init_args = string_list(
        String("init"), String("-q"), String("-b"), String("main"),
    )
    assert_equal(_run_git(dir, init_args^), 0)
    var email_args = string_list(
        String("config"), String("user.email"), String("test@example.com"),
    )
    _ = _run_git(dir, email_args^)
    var name_args = string_list(String("config"), String("user.name"), String("Test"))
    _ = _run_git(dir, name_args^)
    var f = join_path(dir, String("a.txt"))
    assert_true(write_file(f, String("alpha\nbeta\ngamma\n")))
    var add_initial = string_list(String("add"), String("a.txt"))
    _ = _run_git(dir, add_initial^)
    var commit_args = string_list(
        String("commit"), String("-q"), String("-m"), String("init"),
    )
    _ = _run_git(dir, commit_args^)
    # Two independent additions: NEW1 after beta, NEW2 after gamma.
    assert_true(write_file(f, String("alpha\nbeta\nNEW1\ngamma\nNEW2\n")))
    var unstaged = compute_unstaged_diff(dir)
    assert_true(len(unstaged.as_bytes()) > 0)
    var per_file = parse_unified_diff_files(unstaged)
    assert_equal(len(per_file), 1)
    # Find the ``+NEW2`` line index in the per-file diff.
    var lines = List[String]()
    var bytes = per_file[0].diff.as_bytes()
    var s = 0
    for offset in range(len(bytes)):
        if bytes[offset] == 0x0A:
            lines.append(String(StringSpan(unsafe_from_utf8=bytes[s:offset])))
            s = offset + 1
    if s < len(bytes):
        lines.append(String(StringSpan(unsafe_from_utf8=bytes[s:len(bytes)])))
    var target_index = -1
    for line_index in range(len(lines)):
        if lines[line_index] == String("+NEW2"):
            target_index = line_index
            break
    assert_true(target_index > 0)
    # reverse=True builds a patch whose post-image matches the worktree
    # (other ``+`` demoted to context); reverse-applying it to the
    # working tree drops only ``NEW2``.
    var patch = build_minimal_patch(per_file[0].diff, target_index, True)
    assert_true(len(patch.as_bytes()) > 0)
    assert_true(String("+NEW2") in patch)
    assert_true(apply_patch_to_worktree(dir, patch, True))
    # NEW2 gone, NEW1 kept, original content intact.
    assert_equal(read_file(f), String("alpha\nbeta\nNEW1\ngamma\n"))
    # The index was untouched (we patched the worktree, not --cached), so
    # the file is still tracked-modified, not staged.
    var statuses = fetch_git_status(dir)
    assert_equal(len(statuses), 1)
    assert_equal(Int(statuses[0].staged), 0x20)
    assert_equal(Int(statuses[0].worktree), 0x4D)    # 'M'
    _rm_rf(dir)


def test_corrupt_config_is_not_clobbered_with_defaults() raises:
    """A config file that exists but won't parse must NOT be silently
    replaced by defaults that then get saved back — that's how a transient
    read glitch turns into permanent total settings loss. The loader moves
    the unreadable file aside (preserving it) and reports persistability so
    the caller knows the defaults are safe to write only because the
    original is out of the way.
    """
    var home = _test_home()
    var dir = home + String("/.config/turbokod")
    var path = dir + String("/config.json")
    var corrupt_path = path + String(".corrupt")

    # Clean any leftovers from a prior run so the aside-move lands on the
    # canonical ``.corrupt`` name (not ``.corrupt.1``).
    _ = delete_path(path)
    _ = delete_path(corrupt_path)

    # 1. A clean save round-trips and is persistable.
    var config = TurbokodConfig()
    config.theme = String("MyCustomTheme")
    config.font_size = 19
    assert_true(save_config(config))
    var loaded = load_config()
    assert_true(loaded.persistable)
    assert_equal(loaded.config.theme, String("MyCustomTheme"))
    assert_equal(loaded.config.font_size, 19)

    # 2. Corrupt the file in place (simulating a torn/garbage config).
    assert_true(write_file(path, String("{ this is not valid json ]}")))

    # 3. Load now returns defaults — but the original was moved aside, not
    #    destroyed, and the result is persistable (safe to overwrite the
    #    now-absent canonical path).
    var recovered = load_config()
    assert_equal(recovered.config.theme, String("Turbo C++ 3.0"))
    assert_true(recovered.persistable)
    # The unreadable bytes are preserved under ``.corrupt`` for recovery...
    var aside = stat_file(corrupt_path)
    assert_true(aside.ok)
    assert_equal(
        read_file(corrupt_path), String("{ this is not valid json ]}"),
    )
    # ...and the canonical path no longer holds the garbage.
    assert_false(stat_file(path).ok)

    _ = delete_path(corrupt_path)


def test_an_unreadable_config_stays_put_and_is_not_saved_over() raises:
    """A config that exists but can't be read isn't known to be corrupt:
    it isn't moved aside, and the defaults loaded in its place must not
    be written over it."""
    var home = _test_home()
    var path = home + String("/.config/turbokod/config.json")
    _ = delete_path(path)
    _ = delete_path(path + String(".corrupt"))
    var config = TurbokodConfig()
    config.theme = String("MyCustomTheme")
    assert_true(save_config(config))
    _ = capture_command([String("chmod"), String("000"), path])
    var loaded = load_config()
    _ = capture_command([String("chmod"), String("600"), path])
    assert_false(loaded.persistable)
    assert_equal(loaded.config.theme, String("Turbo C++ 3.0"))
    assert_false(stat_file(path + String(".corrupt")).ok)
    assert_equal(load_config().config.theme, String("MyCustomTheme"))
    _ = delete_path(path)


def test_a_download_is_in_place_only_once_it_is_whole() raises:
    # ``curl -o`` writes as the bytes arrive: cut off, the grammar,
    # wordlist or docset was left behind truncated, and counted installed
    var dir = _temp_path(String("_fetch"))
    _ = capture_command([String("rm"), String("-rf"), dir])
    _ = capture_command([String("mkdir"), String("-p"), dir])
    var src = dir + String("/src.txt")
    assert_true(write_file(src, String("words\n")))
    var dest = dir + String("/it's.txt")
    var bad = capture_command([String("sh"), String("-c"),
        String("set -e; ") + shell_fetch(dest, String("file://") + dir + String("/missing"))
        + String("; ") + shell_move_into_place(dest)])
    assert_true(Int(bad.status) != 0)
    assert_false(stat_file(dest).ok)
    var good = capture_command([String("sh"), String("-c"),
        String("set -e; ") + shell_fetch(dest, String("file://") + src)
        + String("; ") + shell_move_into_place(dest)])
    assert_equal(Int(good.status), 0)
    assert_equal(read_file(dest), String("words\n"))
    assert_false(stat_file(dest + String(".part")).ok)
    _ = capture_command([String("rm"), String("-rf"), dir])


def test_debug_logs_go_to_the_users_own_temp_folder() raises:
    # A fixed name in the shared /tmp: another user's link there made the
    # trace write over a file of ours
    var path = debug_log_path(String("turbokod-dap.log"))
    var temporary_dir = getenv_value(String("TMPDIR"))
    if temporary_dir.byte_length() > 0:
        assert_true(path.startswith(temporary_dir.rstrip("/") + "/"))
        assert_false("//" in path)
    assert_true(path.endswith(String("/turbokod-dap.log")))


def test_merge_config_keeps_every_writers_change() raises:
    """The three-way merge: a field we changed wins, a field we didn't takes
    the on-disk value. That's what makes two writers editing two different
    settings non-destructive."""
    var base = TurbokodConfig()
    base.theme = String("Turbo C++ 3.0")

    # What we hold: the baseline with one field changed.
    var mine = base.copy()
    mine.line_numbers = not base.line_numbers

    # What the file holds: the baseline with a *different* field changed,
    # written by somebody else after we loaded.
    var disk = base.copy()
    disk.theme = String("Dracula")
    disk.font_size = 21

    var merged = merge_config(disk, mine, base)
    assert_equal(merged.line_numbers, mine.line_numbers)   # ours survived
    assert_equal(merged.theme, String("Dracula"))          # theirs survived
    assert_equal(merged.font_size, 21)

    # Recents merge rather than replace: ours keeps its order (our promotion
    # is the newest event we know of) and their entry is appended, not lost.
    var mine2 = base.copy()
    mine2.recent_files.append(String("/tmp/ours.txt"))
    var disk2 = base.copy()
    disk2.recent_files.append(String("/tmp/theirs.txt"))
    var merged2 = merge_config(disk2, mine2, base)
    assert_equal(len(merged2.recent_files), 2)
    assert_equal(merged2.recent_files[0], String("/tmp/ours.txt"))
    assert_equal(merged2.recent_files[1], String("/tmp/theirs.txt"))
    # A path both lists hold appears once, and the list keeps its cap
    var mine3 = base.copy()
    var disk3 = base.copy()
    for number in range(30):
        mine3.recent_projects.append(String("/p/ours") + String(number))
    disk3.recent_projects.append(String("/p/ours0"))
    disk3.recent_projects.append(String("/p/theirs"))
    var merged3 = merge_config(disk3, mine3, base)
    assert_equal(len(merged3.recent_projects), 20)
    assert_equal(merged3.recent_projects[0], String("/p/ours0"))
    assert_equal(merged3.recent_projects[19], String("/p/ours19"))
    var mine4 = base.copy()
    mine4.recent_projects.append(String("/p/a"))
    var disk4 = base.copy()
    disk4.recent_projects.append(String("/p/b"))
    disk4.recent_projects.append(String("/p/a"))
    disk4.recent_projects.append(String("/p/c"))
    var merged4 = merge_config(disk4, mine4, base)
    assert_equal(merged4.recent_projects, ["/p/a", "/p/b", "/p/c"])
    # A path we dropped (it's in the baseline, gone from ours) stays
    # dropped, though the file still has it.
    var base5 = base.copy()
    base5.recent_projects = ["/p/a", "/p/gone"]
    var mine5 = base5.copy()
    mine5.recent_projects = ["/p/a"]
    var disk5 = base5.copy()
    disk5.recent_projects = ["/p/new", "/p/a", "/p/gone"]
    var merged5 = merge_config(disk5, mine5, base5)
    assert_equal(merged5.recent_projects, ["/p/a", "/p/new"])


def test_picking_a_deleted_project_drops_it_from_the_recents() raises:
    """A recent project deleted since the Project menu was built isn't
    opened when picked: it leaves the recents (so the menu), and the
    status bar says why."""
    var desktop = Desktop()
    desktop.host_owns_menu = True
    var gone = _temp_path(String("gone-project"))
    var kept = _temp_path(String("kept-project"))
    desktop.config.recent_projects = [gone, kept]
    var r = desktop.dispatch_action(PROJECT_OPEN_RECENT_PREFIX + gone, _SCREEN)
    assert_false(Bool(r))
    assert_equal(desktop.config.recent_projects, [kept])
    assert_equal(desktop.status_bar.message, gone + String(" no longer exists"))
    desktop.shutdown()


def _flip_json(value: JsonValue) -> JsonValue:
    """Return a value that differs from ``value``, whatever its type. Arrays get
    both a string and an object appended so the same flip works for the
    lists of paths and the lists of records."""
    if value.is_bool():
        return json_bool(not value.as_bool())
    if value.is_int():
        return json_int(value.as_int() + 1)
    if value.is_string():
        return json_str(value.as_str() + String("x"))
    if value.is_array():
        var out = value.copy()
        out.append(json_str(String("/tmp/zz")))
        var item = json_object()
        item.put(String("language_id"), json_str(String("zz")))
        item.put(String("program"), json_str(String("/bin/true")))
        out.append(item)
        return out^
    return value.copy()


def test_merge_covers_every_persisted_field() raises:
    """Every field that persists must also merge.

    The merge is driven off the serialized keys precisely so it can't fall
    behind ``TurbokodConfig``: a field a hand-written merge forgot would
    read as "unchanged" on every save, so the setting would be reverted the
    moment it was written. This walks the actual serialization and asserts a
    change to *each* key survives a merge — so a rewrite back to a
    field-by-field merge fails here instead of in someone's settings.
    """
    var base = TurbokodConfig()
    var base_json = _config_to_json(base)
    assert_true(base_json.object_len() > 20)    # sanity: we really walked it
    var checked = 0
    for member_index in range(base_json.object_len()):
        var key = base_json.object_key_at(member_index)
        var mutated_json = base_json.copy()
        mutated_json.put(key, _flip_json(base_json.object_value_at(member_index)))
        # Round-trip so clamping / validation applies to the mutation the
        # same way it would to a real edit.
        var mine = _config_from_json(mutated_json)
        var expect = _config_to_json(mine)
        var want = encode_json(expect.object_get(key).value())
        if want == encode_json(base_json.object_value_at(member_index)):
            # The flip didn't survive parsing (e.g. an entry of the wrong
            # shape for that list) — nothing to assert for this key.
            continue
        checked += 1
        # Nobody else touched the file: our change must land.
        var merged = merge_config(base, mine, base)
        assert_equal(
            encode_json(_config_to_json(merged).object_get(key).value()), want,
        )
    assert_true(checked > 20)


def test_second_window_does_not_revert_first_windows_setting() raises:
    """Two Desktops (two windows, or two turbokod processes) each hold their
    own config loaded when they were created, and each writes the whole
    file. Before the merge, the *second* one to save reverted everything the
    first had changed — and since switching files persists the recents list,
    that happened constantly in normal use.
    """
    var home = _test_home()
    var path = home + String("/.config/turbokod/config.json")
    _ = delete_path(path)

    var seed = TurbokodConfig()
    seed.theme = String("Turbo C++ 3.0")
    seed.line_numbers = False
    assert_true(save_config(seed))

    # Both windows open, both read the same starting state.
    var a = Desktop()
    a.load_config_from_disk()
    var b = Desktop()
    b.load_config_from_disk()
    assert_equal(b.config.theme, String("Turbo C++ 3.0"))

    # Window A changes the theme and persists it.
    a.set_theme(String("Dracula"))
    a._persist_config()

    # Window B now persists a change of its own to an unrelated setting (in
    # real use, merely clicking another file persists the recents list).
    b.config.line_numbers = True
    b._persist_config()

    # Both changes are on disk. (Previously B's stale snapshot won and the
    # theme was back to the seeded one.)
    var final = load_config()
    assert_equal(final.config.theme, String("Dracula"))
    assert_true(final.config.line_numbers)
    # ...and B adopted A's change as part of merging, so the two windows
    # agree rather than drifting until the next restart.
    assert_equal(b.config.theme, String("Dracula"))

    a.shutdown()
    b.shutdown()
    _ = delete_path(path)


def test_config_change_by_another_process_reaches_an_open_window() raises:
    """Settings are global to the app, so a change made elsewhere — another
    window, or a ``tk-tui`` session sharing the same config file — has to
    reach an already-open Desktop without a restart."""
    var home = _test_home()
    var path = home + String("/.config/turbokod/config.json")
    _ = delete_path(path)

    var seed = TurbokodConfig()
    seed.theme = String("Turbo C++ 3.0")
    seed.minimap = True
    assert_true(save_config(seed))

    var window = Desktop()
    window.load_config_from_disk()
    var version_before = window.theme_version

    # Somebody else writes the file (different length, so the stat-based
    # change check sees it even within the same wall-clock second).
    var other = seed.copy()
    other.theme = String("Dracula")
    other.minimap = False
    assert_true(save_config(other))

    window._poll_config_file()

    assert_equal(window.config.theme, String("Dracula"))
    assert_false(window.config.minimap)
    # The palette was actually rebuilt, so the frontends refetch it.
    assert_true(window.theme_version > version_before)

    window.shutdown()
    _ = delete_path(path)


def test_config_rewrite_in_the_same_second_at_the_same_size_is_noticed() raises:
    """The watcher compares the config file's stamp to the nanosecond: a
    second write in the same wall-clock second that leaves the size
    unchanged (two booleans swapped) must still reach an open window."""
    var home = _test_home()
    var path = home + String("/.config/turbokod/config.json")
    _ = delete_path(path)
    var seed = TurbokodConfig()
    seed.minimap = True
    seed.sticky_scroll = False
    assert_true(save_config(seed))
    var window = Desktop()
    window.load_config_from_disk()
    var before = stat_file(path)
    var other = seed.copy()
    other.minimap = False
    other.sticky_scroll = True
    assert_true(save_config(other))
    var after = stat_file(path)
    assert_equal(after.size, before.size)
    window._poll_config_file()
    assert_false(window.config.minimap)
    assert_true(window.config.sticky_scroll)
    window.shutdown()
    _ = delete_path(path)


def _tab_items(n: Int) -> List[TabBarItem]:
    var items = List[TabBarItem]()
    for number in range(n):
        items.append(TabBarItem(String("tab") + String(number), number, False))
    return items^


def _tab_hit(bar: TabBar, rect: Rect, index: Int) -> Bool:
    """Whether some cell of the strip hits window ``index``."""
    for x in range(rect.a.x, rect.b.x):
        if bar.hit_test(Point(x, rect.a.y), rect) == index:
            return True
    return False


def _tab_cells(bar: TabBar, rect: Rect, index: Int) -> Int:
    var n = 0
    for x in range(rect.a.x, rect.b.x):
        if bar.hit_test(Point(x, rect.a.y), rect) == index:
            n += 1
    return n


def test_tab_bar_scrolls_to_the_focused_tab() raises:
    # Ten " tabN " tabs (6 cells + a gap each) on a 30-cell bar: four fit.
    var canvas = Canvas(30, 1)
    var rect = Rect(0, 0, 30, 1)
    var bar = TabBar()
    var items = _tab_items(10)
    bar.paint(canvas, rect, items, 0)
    assert_equal(bar.scroll, 0)
    assert_equal(canvas.get(0, 0).glyph, String(" "))     # nothing to the left
    assert_equal(canvas.get(29, 0).glyph, String("►"))    # more to the right
    # Focusing the last tab scrolls it wholly into view.
    bar.paint(canvas, rect, items, 9)
    assert_true(bar.scroll > 0)
    assert_equal(canvas.get(0, 0).glyph, String("◄"))
    assert_equal(canvas.get(29, 0).glyph, String(" "))
    assert_true(_tab_hit(bar, rect, 9))
    assert_false(_tab_hit(bar, rect, 0))
    var h = -1
    for x in range(1, 29):
        if bar.hit_test(Point(x, 0), rect) == 9:
            h = x
    assert_equal(h, 28)                               # its last cell, at the edge


def test_tab_bar_wheel_and_arrows_scroll_until_focus_moves() raises:
    var canvas = Canvas(30, 1)
    var rect = Rect(0, 0, 30, 1)
    var bar = TabBar()
    var items = _tab_items(10)
    bar.paint(canvas, rect, items, 0)
    var tab_cells = _tab_cells(bar, rect, 0)          # a wholly shown tab
    # A wheel turn over the bar scrolls it (and is the bar's own event).
    var down = Event.mouse_event(Point(10, 0), MOUSE_WHEEL_DOWN, True, False)
    assert_equal(bar.handle_mouse(down, rect), TAB_BAR_CONSUMED)
    assert_equal(bar.scroll, 3)
    # A repaint with the same focus keeps the user's scroll.
    bar.paint(canvas, rect, items, 0)
    assert_equal(bar.scroll, 3)
    # The right arrow brings the next cut-off tab wholly into view.
    var right = Event.mouse_event(Point(29, 0), MOUSE_BUTTON_LEFT, True, False)
    assert_equal(bar.handle_mouse(right, rect), TAB_BAR_CONSUMED)
    bar.paint(canvas, rect, items, 0)
    assert_equal(_tab_cells(bar, rect, 4), tab_cells)
    # Off the bar, the wheel isn't the bar's.
    var elsewhere = Event.mouse_event(Point(10, 3), MOUSE_WHEEL_DOWN, True, False)
    assert_equal(bar.handle_mouse(elsewhere, rect), -1)
    # Moving focus to a tab scrolled away brings it back.
    # Focusing a tab already in view doesn't scroll; one scrolled away
    # is brought back.
    var s = bar.scroll
    bar.paint(canvas, rect, items, 2)
    assert_equal(bar.scroll, s)
    bar.paint(canvas, rect, items, 0)
    assert_equal(bar.scroll, 0)
    assert_true(_tab_hit(bar, rect, 0))
    # Nothing scrolls when everything fits.
    var wide = Canvas(200, 1)
    var wide_rect = Rect(0, 0, 200, 1)
    var wide_bar = TabBar()
    wide_bar.paint(wide, wide_rect, items, 9)
    assert_equal(wide_bar.scroll, 0)
    assert_false(wide_bar.scroll_by(5))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

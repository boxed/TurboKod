"""Chrome: menus, status bar, docked and floating panels, painting.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas, utf8_byte_cell_map
from turbokod.painter import Painter
from turbokod.cell import Cell
from turbokod.colors import (
    Attr, BLACK, BLUE, GREEN, LIGHT_GRAY, WHITE, PANE_BG, PANE_FG,
    default_attr
)
from turbokod.editor import Editor
from turbokod.file_dialog import FileDialog
from turbokod.desktop import (
    DEBUG_CLEAR_OUTPUT, DEBUG_START_OR_CONTINUE, EDITOR_TOGGLE_LINE_NUMBERS,
    APP_QUIT_ACTION, Desktop, EDITOR_FIND, EDITOR_OPEN, EDITOR_QUICK_OPEN,
    EDITOR_FIND_SYMBOL, GIT_REVIEW, TARGET_TEST,
    EDITOR_SAVE, VIEW_CLASSIC_UI, VIEW_NATIVE_UI, VIEW_PLATINUM_UI, VIEW_PROJECT_TABS,
    WINDOW_CLOSE, ctrl_key,
    VIEW_DOCK_FLOAT, VIEW_DOCK_LEFT,
)
from turbokod.file_io import read_file, write_file
from turbokod.file_tree import FILE_TREE_WIDTH
from turbokod.app_menus import (
    NEW_WINDOW, build_menus, refresh_menu_visibility,
)
from turbokod.menu import Menu, MenuBar, MenuItem
from turbokod.buttons import (
    ShadowButton, paint_shadow_button, shadow_button_hit
)
from turbokod.status import StatusBar, StatusTab
from turbokod.string_utils import (
    text_cells, utf8_cell_of_byte, utf8_byte_of_cell,
)
from turbokod.posix import monotonic_ms, which
from turbokod.settings import Settings
from turbokod.canvas import paint_drop_shadow
from turbokod.terminal_pane import TerminalPane
from turbokod.window import (
    DOCK_MIN_HEIGHT, DockedPanelStack, PANEL_STATE_MAXIMIZED, PANEL_STATE_MINIMIZED,
    PANEL_STATE_NORMAL, TitleCommand, WindowManager, paint_title_commands
)
from turbokod.debug_pane import PANE_MODE_DEBUG
from turbokod.events import (
    Event, EVENT_KEY, KEY_BACKSPACE, KEY_DOWN, KEY_END, KEY_ENTER, KEY_ESC,
    KEY_F5, KEY_LEFT, KEY_RIGHT, KEY_UP, MOD_ALT, MOD_CTRL, MOD_META,
    MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_NONE
)
from turbokod.geometry import Point, Rect
from turbokod.prompt import Prompt
from turbokod.project_targets import RunTarget
from turbokod.terminal import parse_input
from turbokod.window import Window

from support import _empty_menu, _key, _SCREEN, _temp_path, setup_test_env


def _has_spell_mark(editor: Editor) -> Bool:
    for ref spell_line in editor.spell_lines:
        if spell_line:
            return True
    return False


def test_hotkeys_page_is_generated_from_registry() raises:
    """The page is built by looping the global hotkey registry, so every
    binding that carries a group + help is guaranteed to appear — this is
    the property that keeps the docs from drifting. Assert it directly:
    each documented hotkey's help string is present in the rendered text,
    and the registry carries ``doc_only`` rows (editor-handled chords the
    hotkey table must not dispatch), Cmd+Up among them."""
    var desktop = Desktop()
    var text = desktop._hotkeys_help_text()
    var documented = 0
    var doc_only_seen = 0
    for ref hotkey in desktop._hotkeys:
        if hotkey.doc_only:
            doc_only_seen += 1
        if len(hotkey.help.as_bytes()) == 0:
            continue
        documented += 1
        assert_true(hotkey.help in text)
    # Sanity: the registry actually carries documented + doc_only entries
    # (guards against the loop silently doing nothing).
    assert_true(documented > 20)
    assert_true(doc_only_seen > 0)
    # A doc_only chord (Cmd+Up smart-select) must NOT be dispatched by the
    # desktop hotkey table — the editor owns it. dispatch_action is only
    # reached on a registry match, so a Cmd+Up key event must fall through
    # the hotkey loop (returns the unhandled forwarding path, not a
    # smart-select). We assert the table contains it as doc_only.
    var found_cmd_up_doc_only = False
    for ref hotkey in desktop._hotkeys:
        if hotkey.key == KEY_UP \
                and hotkey.mods == MOD_META \
                and hotkey.doc_only:
            found_cmd_up_doc_only = True
    assert_true(found_cmd_up_doc_only)


def test_hotkey_gate_registers_editor_chords() raises:
    """The global hotkey gate (``_handle_key``) only lets a modified chord
    reach the editor if it's registered in ``_hotkeys``. Assert the predicate
    classifies chords correctly and that every chord the editor acts on —
    including the formerly-undocumented Ctrl+Shift+Up/Down git navigation — is
    registered, while ordinary typing is never gated."""
    var desktop = Desktop()
    # Gated: Ctrl/Alt/Cmd chords, navigation+Shift, and function keys.
    assert_true(
        Desktop._is_gated_combo(Event.key_event(KEY_UP, MOD_CTRL | MOD_SHIFT))
    )
    assert_true(Desktop._is_gated_combo(Event.key_event(KEY_LEFT, MOD_SHIFT)))
    assert_true(
        Desktop._is_gated_combo(Event.key_event(UInt32(ord("b")), MOD_META))
    )
    assert_true(Desktop._is_gated_combo(Event.key_event(KEY_F5, MOD_NONE)))
    # NOT gated: a capital letter arrives as (printable, MOD_SHIFT) from the
    # native host — gating it would swallow ordinary typing.
    assert_true(
        not Desktop._is_gated_combo(Event.key_event(UInt32(ord("A")), MOD_SHIFT))
    )
    assert_true(
        not Desktop._is_gated_combo(Event.key_event(UInt32(ord("a")), MOD_NONE))
    )
    # NOT gated: editing keys stay editing keys even with a modifier (Cmd+Enter
    # still splits a line; Ctrl+Backspace still deletes a word).
    assert_true(
        not Desktop._is_gated_combo(Event.key_event(KEY_ENTER, MOD_META))
    )
    assert_true(
        not Desktop._is_gated_combo(Event.key_event(KEY_BACKSPACE, MOD_CTRL))
    )
    # Every editor chord the gate must pass is registered — including the
    # git-change navigation that had no registry row before.
    assert_true(desktop._combo_registered(KEY_UP, MOD_CTRL | MOD_SHIFT))
    assert_true(desktop._combo_registered(KEY_DOWN, MOD_CTRL | MOD_SHIFT))
    assert_true(desktop._combo_registered(KEY_UP, MOD_META))
    assert_true(desktop._combo_registered(KEY_LEFT, MOD_SHIFT))
    assert_true(desktop._combo_registered(KEY_LEFT, MOD_ALT))
    assert_true(desktop._combo_registered(UInt32(ord("z")), MOD_META | MOD_ALT))
    # An arbitrary chord nobody bound is NOT registered — the gate swallows it.
    assert_true(not desktop._combo_registered(UInt32(ord("b")), MOD_META))
    # The git-change navigation now appears on the Keyboard Shortcuts page.
    assert_true(String("Previous change") in desktop._hotkeys_help_text())


def test_tab_cell_byte_converters_match_put_text() raises:
    """Tabs expand to the next TAB_WIDTH (4) boundary, and the scalar
    byte↔cell converters used for cursor positioning agree with what
    ``put_text`` / ``utf8_byte_cell_map`` actually paint. Regression for
    the makefile case where the caret drifted off the glyph because the
    cursor's column was computed treating ``\\t`` as one cell."""
    # Leading tab (makefile recipe line): '\t' then "gcc".
    var line = String("\tgcc")
    # byte 0 is the tab; byte 1 ('g') sits at the cell-4 tab stop.
    assert_equal(utf8_cell_of_byte(line, 0), 0)
    assert_equal(utf8_cell_of_byte(line, 1), 4)
    assert_equal(utf8_cell_of_byte(line, 2), 5)
    # Inverse: cell 4 maps back to the 'g' byte; columns inside the tab's
    # expansion (1..3) snap to the tab's own start byte.
    assert_equal(utf8_byte_of_cell(line, 0), 0)
    assert_equal(utf8_byte_of_cell(line, 1), 0)
    assert_equal(utf8_byte_of_cell(line, 3), 0)
    assert_equal(utf8_byte_of_cell(line, 4), 1)

    # Agreement with the painter's own byte→cell map and with put_text.
    var cell_map = utf8_byte_cell_map(line)
    assert_equal(cell_map[0], 0)
    assert_equal(cell_map[1], 4)
    assert_equal(text_cells(line), 7)  # 4-cell tab + "gcc"
    var canvas = Canvas(20, 1)
    _ = canvas.put_text(Point(0, 0), line, default_attr())
    assert_equal(canvas.get(0, 0).glyph, String(" "))  # tab → spaces
    assert_equal(canvas.get(4, 0).glyph, String("g"))  # 'g' lands at cell 4

    # A tab partway through a line aligns to the *next* stop, not +4.
    var mid = String("ab\tc")  # a,b at 0,1; tab 2→4; c at 4
    assert_equal(utf8_cell_of_byte(mid, 2), 2)
    assert_equal(utf8_cell_of_byte(mid, 3), 4)
    assert_equal(utf8_byte_of_cell(mid, 4), 3)

    # Gutter offset: editor content starts right of the line-number gutter,
    # so a leading tab must expand to a FULL tab width measured from where
    # the text starts (``tab_base``), not from physical screen column 0.
    # Painting at column 6 (6 % 4 == 2) without a tab_base would collapse
    # the tab to 2 cells — the bug behind the makefile caret drift.
    var gut = Canvas(20, 1)
    _ = gut.put_text(Point(6, 0), line, default_attr(), -1, 6)  # tab_base=6
    assert_equal(gut.get(6, 0).glyph, String(" "))   # tab fills cells 6..9
    assert_equal(gut.get(10, 0).glyph, String("g"))  # 'g' a full 4 past 6
    # Painter passes its paint origin as tab_base automatically, so editor
    # content tabs align to the text's own left edge regardless of gutter.
    var panel_canvas = Canvas(20, 1)
    var painter = Painter(Rect(6, 0, 20, 1))
    _ = painter.put_text(panel_canvas, Point(6, 0), line, default_attr())
    assert_equal(panel_canvas.get(10, 0).glyph, String("g"))


def test_paint_title_commands_renders_separator_and_labels() raises:
    """``paint_title_commands`` paints ``- <cmd1> <cmd2>`` after the
    given start point, returning one hit rect per fully-painted
    label (with x_end exclusive). The body-bg rule from
    ``paint_window_title`` applies here too — we don't assert
    colors but the basic glyph layout is enough to catch
    regressions."""
    var canvas = Canvas(40, 1)
    var commands = List[TitleCommand]()
    commands.append(TitleCommand(String("[A]"), String("a:1")))
    commands.append(TitleCommand(String("[BB]"), String("b:2")))
    var attr = Attr(WHITE, BLACK)
    var hits = paint_title_commands(
        canvas, Point(2, 0), commands, attr, attr, attr, 40,
    )
    # Layout: "- [A] [BB]" starting at x=2.
    assert_equal(canvas.get(2, 0).glyph, String("-"))
    assert_equal(canvas.get(3, 0).glyph, String(" "))
    assert_equal(canvas.get(4, 0).glyph, String("["))
    assert_equal(canvas.get(5, 0).glyph, String("A"))
    assert_equal(canvas.get(6, 0).glyph, String("]"))
    assert_equal(canvas.get(7, 0).glyph, String(" "))   # gap between commands
    assert_equal(canvas.get(8, 0).glyph, String("["))
    assert_equal(canvas.get(9, 0).glyph, String("B"))
    assert_equal(canvas.get(11, 0).glyph, String("]"))
    assert_equal(len(hits), 2)
    assert_equal(hits[0].id, String("a:1"))
    assert_equal(hits[0].x_start, 4)
    assert_equal(hits[0].x_end, 7)        # exclusive — past the ``]``
    assert_equal(hits[1].id, String("b:2"))
    assert_equal(hits[1].x_start, 8)
    assert_equal(hits[1].x_end, 12)


def test_paint_title_commands_drops_clipped_label() raises:
    """A label whose right edge would land past ``max_x`` must be
    skipped — we'd rather drop it than register a hit on a
    half-painted button."""
    var canvas = Canvas(20, 1)
    var commands = List[TitleCommand]()
    commands.append(TitleCommand(String("[A]"), String("a")))
    commands.append(TitleCommand(String("[verylong]"), String("b")))
    var attr = Attr(WHITE, BLACK)
    var hits = paint_title_commands(
        canvas, Point(0, 0), commands, attr, attr, attr, 8,
    )
    # Available range [0, 8): "- " (2) + "[A]" (3) = 5 cells used,
    # next gap + "[verylong]" wouldn't fit before x=8.
    assert_equal(len(hits), 1)
    assert_equal(hits[0].id, String("a"))


def test_menu_layout_pins_file_edit_window_help() raises:
    """Display order must always be File, Edit, [middle], Window, Help —
    regardless of insertion order. ``self.menus`` retains insertion order
    (so cached indices stay valid); only the layout rects reorder."""
    var bar = MenuBar()
    # Insert in deliberately scrambled order.
    bar.add(_empty_menu(String("Help")))
    bar.add(_empty_menu(String("Window")))
    bar.add(_empty_menu(String("Tools")))
    bar.add(_empty_menu(String("File")))
    bar.add(_empty_menu(String("Build")))
    bar.add(_empty_menu(String("Edit")))
    var rects = bar._layout(80)
    # Walk rects by display x; collect labels in order.
    var length = len(bar.menus)
    var sorted_labels = List[String]()
    var used = List[Bool]()
    for _ in range(length):
        used.append(False)
    for _ in range(length):
        var best = -1
        var best_x = 1_000_000
        for used_item_index in range(length):
            if used[used_item_index]: continue
            if rects[used_item_index].a.x < best_x and rects[used_item_index].b.x > rects[used_item_index].a.x:
                best_x = rects[used_item_index].a.x
                best = used_item_index
        if best < 0: break
        used[best] = True
        sorted_labels.append(bar.menus[best].label)
    assert_equal(len(sorted_labels), 6)
    assert_equal(sorted_labels[0], String("File"))
    assert_equal(sorted_labels[1], String("Edit"))
    # Middle two are Tools and Build in insertion order.
    assert_equal(sorted_labels[2], String("Tools"))
    assert_equal(sorted_labels[3], String("Build"))
    assert_equal(sorted_labels[4], String("Window"))
    assert_equal(sorted_labels[5], String("Help"))
    # The menus list itself must NOT be reordered (cached indices rely on it).
    assert_equal(bar.menus[0].label, String("Help"))
    assert_equal(bar.menus[5].label, String("Edit"))


def test_panel_rects_give_way_to_file_tree() raises:
    """Bottom-docked panes must not paint over the file tree: their
    rects stop at the tree's column on whichever side it's docked."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 30)
    desktop.detect_project_from(String("examples/hello.mojo"))
    desktop.debug_pane.visible = True
    desktop.test_pane.visible = True
    # No tree: full width.
    assert_equal(desktop.debug_pane_rect(screen).a.x, 0)
    assert_equal(desktop.debug_pane_rect(screen).b.x, 100)
    desktop._cycle_file_tree()    # tree on, docked right
    assert_equal(desktop.debug_pane_rect(screen).a.x, 0)
    assert_equal(desktop.debug_pane_rect(screen).b.x, 100 - FILE_TREE_WIDTH)
    assert_equal(desktop.test_pane_rect(screen).b.x, 100 - FILE_TREE_WIDTH)
    desktop._cycle_file_tree()    # docked left
    assert_equal(desktop.debug_pane_rect(screen).a.x, FILE_TREE_WIDTH)
    assert_equal(desktop.debug_pane_rect(screen).b.x, 100)
    assert_equal(desktop.test_pane_rect(screen).a.x, FILE_TREE_WIDTH)


def test_focus_loss_save_opt_out_when_auto_save_off() raises:
    """Setting ``config.auto_save = False`` (the Manual choice in
    Settings ▸ Editor ▸ Save behavior) suppresses both the
    window-to-window and the app-wide focus-loss saves — Ctrl+S
    becomes the only write path."""
    var path_a = _temp_path(String("_optout_a.txt"))
    var path_b = _temp_path(String("_optout_b.txt"))
    assert_true(write_file(path_a, String("aaa\n")))
    assert_true(write_file(path_b, String("bbb\n")))
    var desktop = Desktop()
    desktop.config.auto_save = False
    var canvas = Canvas(_SCREEN.width(), _SCREEN.height())
    desktop.windows.add(Window.from_file(String("a"), Rect(0, 1, 40, 12), path_a))
    desktop.windows.add(Window.from_file(String("b"), Rect(40, 1, 80, 12), path_b))
    desktop.paint(canvas, _SCREEN)
    # Dirty A.
    desktop.windows.focus_by_index(0)
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    desktop.paint(canvas, _SCREEN)
    # Window-to-window focus switch — Manual: must NOT save.
    desktop.windows.focus_by_index(1)
    desktop.paint(canvas, _SCREEN)
    assert_true(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path_a), String("aaa\n"))
    # App-level focus-out — Manual: must NOT save either.
    _ = desktop.handle_event(Event.focus_event(False), _SCREEN)
    assert_true(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path_a), String("aaa\n"))
    _ = external_call["unlink", Int32]((path_a + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((path_b + String("\0")).unsafe_ptr())


def test_ctrl_n_focuses_window_by_number() raises:
    """Ctrl+1..Ctrl+8 focus the corresponding window (Ctrl+9 is bound
    after them to the debug pane, and the newest binding wins). The event has to
    arrive in the modifyOtherKeys form (mods=MOD_CTRL on a digit) since
    bare Ctrl+digit isn't representable as a control byte — but the
    parser already produces this form, and the hotkey table maps it to
    ``window:focus:N``. Crucially, ``windows`` itself stays in insertion
    order across focus changes so the bindings remain stable.

    The digits 0/2/4/5/6 ALSO have Cmd+ (MOD_META) bindings on the debug
    actions; those stay distinct from Ctrl+ since MOD_META and MOD_CTRL
    are separate modifier bits."""
    var desktop = Desktop()
    desktop.windows.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    desktop.windows.add(Window(String("c"), Rect(0, 1, 20, 5), List[String]()))
    assert_equal(desktop.windows.windows[desktop.windows.focused].title, String("c"))
    _ = desktop.handle_event(Event.key_event(UInt32(ord("1")), MOD_CTRL), _SCREEN)
    assert_equal(desktop.windows.focused, 0)
    assert_equal(desktop.windows.windows[0].title, String("a"))
    # The list order MUST NOT change just because focus changed.
    assert_equal(desktop.windows.windows[1].title, String("b"))
    assert_equal(desktop.windows.windows[2].title, String("c"))
    # Ctrl+2 focuses index 1 (still "b" thanks to stable list order).
    _ = desktop.handle_event(Event.key_event(UInt32(ord("2")), MOD_CTRL), _SCREEN)
    assert_equal(desktop.windows.focused, 1)
    assert_equal(desktop.windows.windows[desktop.windows.focused].title, String("b"))


def test_focus_changes_keep_window_list_order_stable() raises:
    """Repeated focus changes must not reshuffle ``windows``; only ``z_order``
    moves. This is what keeps Ctrl+N bindings (and the Window menu items)
    pointing at the same windows across rapid focus changes."""
    var manager = WindowManager()
    manager.add(Window(String("a"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("b"), Rect(0, 1, 20, 5), List[String]()))
    manager.add(Window(String("c"), Rect(0, 1, 20, 5), List[String]()))
    manager.focus_by_index(0)
    manager.focus_by_index(2)
    manager.focus_by_index(1)
    manager.focus_by_index(0)
    assert_equal(manager.windows[0].title, String("a"))
    assert_equal(manager.windows[1].title, String("b"))
    assert_equal(manager.windows[2].title, String("c"))
    # z-order tail is the most recently focused window.
    assert_equal(manager.z_order[len(manager.z_order) - 1], 0)


def test_cmd_w_closes_focused_window() raises:
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("first"), Rect(0, 1, 40, 12), String("hello\n"),
    ))
    desktop.windows.add(Window.editor_window(
        String("second"), Rect(0, 1, 40, 12), String("world\n"),
    ))
    assert_equal(len(desktop.windows.windows), 2)
    var event = Event.key_event(UInt32(ord("w")), MOD_META)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_false(Bool(maybe))
    assert_equal(len(desktop.windows.windows), 1)
    assert_equal(desktop.windows.windows[0].title, String("first"))


def test_menu_items_get_shortcut_text_after_refresh() raises:
    """Once Desktop's _refresh_shortcuts runs, every menu item that maps to
    a registered hotkey has the matching shortcut string stamped onto it."""
    var desktop = Desktop()
    var items = List[MenuItem]()
    items.append(MenuItem(String("Save"),  EDITOR_SAVE))
    items.append(MenuItem(String("Quit"),  APP_QUIT_ACTION))
    items.append(MenuItem(String("Close"), WINDOW_CLOSE))
    items.append(MenuItem(String("New"),   String("noop")))
    desktop.menu_bar.add(Menu(String("File"), items^))
    desktop._refresh_shortcuts()
    var file_index = -1
    for menu_index in range(len(desktop.menu_bar.menus)):
        if desktop.menu_bar.menus[menu_index].label == String("File"):
            file_index = menu_index
            break
    assert_true(file_index >= 0)
    var file_menu = desktop.menu_bar.menus[file_index].copy()
    assert_equal(file_menu.items[0].shortcut, String("Cmd+S"))
    assert_equal(file_menu.items[1].shortcut, String("Cmd+Q"))
    assert_equal(file_menu.items[2].shortcut, String("Cmd+W"))
    # Item with no registered hotkey: empty.
    assert_equal(file_menu.items[3].shortcut, String(""))


def test_cmd_s_via_modify_other_keys_triggers_save_hotkey() raises:
    """End-to-end: a Cmd+S event delivered as ``CSI 27;9;115~`` parses as
    ``(ord('s'), MOD_META)`` and triggers ``EDITOR_SAVE`` via the Cmd+S
    binding. Ctrl+S is intentionally *not* bound — Ctrl is reserved for
    window/panel focus."""
    var path = _temp_path(String("_cmd_s_mok.txt"))
    assert_true(write_file(path, String("hello\n")))
    var desktop = Desktop()
    desktop.windows.add(Window.from_file(String("cmd_s.txt"), Rect(0, 1, 40, 12), path))
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(KEY_END), Rect(0, 1, 40, 12),
    )
    _ = desktop.windows.windows[0].editor.handle_key(
        Event.key_event(UInt32(ord("!"))), Rect(0, 1, 40, 12),
    )
    assert_true(desktop.windows.windows[0].editor.dirty)
    var parsed = parse_input(String("\x1b[27;9;115~"))
    assert_true(parsed[0].kind == EVENT_KEY)
    assert_equal(Int(parsed[0].key), Int(ord("s")))
    assert_equal(Int(parsed[0].mods), Int(MOD_META))
    var maybe = desktop.handle_event(parsed[0], _SCREEN)
    assert_false(Bool(maybe))
    # The chord saved the focused editor (an unbound one is swallowed too,
    # so only the file shows the binding fired).
    assert_false(desktop.windows.windows[0].editor.dirty)
    assert_equal(read_file(path), String("hello!\n"))


def test_cmd_q_via_modify_other_keys_triggers_quit_action() raises:
    """End-to-end: a Cmd+Q event delivered as the modifyOtherKeys form
    parses to ``(ord('q'), MOD_META)`` and matches the default Cmd+Q
    hotkey. The Desktop returns APP_QUIT_ACTION; nothing is inserted
    into the focused editor."""
    var desktop = Desktop()
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String("hello\n"),
    ))
    # ESC[27;9;113~ — modifyOtherKeys=2 form for Cmd+Q (mod = 1 + 8).
    var parsed = parse_input(String("\x1b[27;9;113~"))
    assert_true(parsed[0].kind == EVENT_KEY)
    var maybe = desktop.handle_event(parsed[0], _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), APP_QUIT_ACTION)
    # And the buffer is untouched — none of the trailing bytes leaked.
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("hello"))


def test_ctrl_key_helper() raises:
    """``ctrl_key`` returns the canonical key codepoint for a
    ``Ctrl+letter`` hotkey: the lowercase letter codepoint (paired
    with ``MOD_CTRL`` at registration)."""
    assert_equal(Int(ctrl_key(String("q"))), Int(ord("q")))
    assert_equal(Int(ctrl_key(String("Q"))), Int(ord("q")))  # case-folded
    assert_equal(Int(ctrl_key(String("a"))), Int(ord("a")))
    assert_equal(Int(ctrl_key(String("z"))), Int(ord("z")))
    assert_equal(Int(ctrl_key(String("f"))), Int(ord("f")))


def test_menu_keyboard_nav_arrows_and_enter() raises:
    """Up/Down step the dropdown selection (skipping separators), Left/Right
    rotate to the next visible menu, Enter triggers the selected item's
    action."""
    var desktop = Desktop()
    var file_items = List[MenuItem]()
    file_items.append(MenuItem(String("New"),  String("noop")))
    file_items.append(MenuItem.separator())
    file_items.append(MenuItem(String("Quit"), APP_QUIT_ACTION))
    desktop.menu_bar.add(Menu(String("File"), file_items^))
    var edit_items = List[MenuItem]()
    edit_items.append(MenuItem(String("Find..."), EDITOR_FIND))
    desktop.menu_bar.add(Menu(String("Edit"), edit_items^))
    # Open File via mnemonic; selection lands on the first non-separator.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("f")), MOD_ALT), _SCREEN)
    var file_index = -1
    var edit_index = -1
    for menu_index in range(len(desktop.menu_bar.menus)):
        if desktop.menu_bar.menus[menu_index].label == String("File"):
            file_index = menu_index
        elif desktop.menu_bar.menus[menu_index].label == String("Edit"):
            edit_index = menu_index
    assert_equal(desktop.menu_bar.open_index, file_index)
    assert_equal(desktop.menu_bar.selected_item, 0)   # New
    # Down skips the separator at index 1 → lands on Quit (index 2).
    _ = desktop.handle_event(Event.key_event(KEY_DOWN), _SCREEN)
    assert_equal(desktop.menu_bar.selected_item, 2)
    # Down wraps back to New (skipping the separator the long way).
    _ = desktop.handle_event(Event.key_event(KEY_DOWN), _SCREEN)
    assert_equal(desktop.menu_bar.selected_item, 0)
    # Right rotates to the Edit menu; selection resets.
    _ = desktop.handle_event(Event.key_event(KEY_RIGHT), _SCREEN)
    assert_equal(desktop.menu_bar.open_index, edit_index)
    assert_equal(desktop.menu_bar.selected_item, 0)
    # Left rotates back.
    _ = desktop.handle_event(Event.key_event(KEY_LEFT), _SCREEN)
    assert_equal(desktop.menu_bar.open_index, file_index)
    # Down to Quit, then Enter — the framework dispatches APP_QUIT_ACTION
    # back to the caller.
    _ = desktop.handle_event(Event.key_event(KEY_DOWN), _SCREEN)
    var maybe = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), APP_QUIT_ACTION)
    # Activating an item closes the menu.
    assert_false(desktop.menu_bar.is_open())


def test_esc_prefix_opens_menu_by_mnemonic() raises:
    """Classic TV / DOS-style two-key sequence: ESC, then a letter, opens
    the matching menu. Lets users on macOS terminals (where Option+F is
    intercepted by the OS) still reach the mnemonic without reconfiguring
    their terminal."""
    var desktop = Desktop()
    var file_items = List[MenuItem]()
    file_items.append(MenuItem(String("New"), String("noop")))
    desktop.menu_bar.add(Menu(String("File"), file_items^))
    # First press: ESC alone. No menu opens; no action bubbles up.
    var maybe1 = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)
    assert_false(Bool(maybe1))
    assert_false(desktop.menu_bar.is_open())
    # Second press: F. The framework picks it up as a mnemonic.
    var maybe2 = desktop.handle_event(
        Event.key_event(UInt32(ord("f"))), _SCREEN,
    )
    assert_false(Bool(maybe2))
    assert_true(desktop.menu_bar.is_open())
    var file_index = -1
    for menu_index in range(len(desktop.menu_bar.menus)):
        if desktop.menu_bar.menus[menu_index].label == String("File"):
            file_index = menu_index
    assert_equal(desktop.menu_bar.open_index, file_index)


def test_esc_prefix_disarms_after_one_keystroke() raises:
    """A non-letter (or unmatched letter) following ESC must disarm the
    prefix; the third keystroke is plain again."""
    var desktop = Desktop()
    var file_items = List[MenuItem]()
    file_items.append(MenuItem(String("New"), String("noop")))
    desktop.menu_bar.add(Menu(String("File"), file_items^))
    desktop.windows.add(Window.editor_window(
        String("buf"), Rect(0, 1, 40, 12), String(""),
    ))
    _ = desktop.handle_event(Event.key_event(KEY_ESC), _SCREEN)
    # No menu starts with 'z' — the keystroke disarms but doesn't open.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("z"))), _SCREEN)
    assert_false(desktop.menu_bar.is_open())
    # Now type 'f' — it should reach the editor as plain typing, not the
    # mnemonic, because the previous keystroke disarmed the prefix.
    _ = desktop.handle_event(Event.key_event(UInt32(ord("f"))), _SCREEN)
    assert_false(desktop.menu_bar.is_open())
    assert_equal(desktop.windows.windows[0].editor.buffer.line(0), String("zf"))


def test_hotkey_overrides_default_when_registered_later() raises:
    """Registrations are scanned newest-first, so a later-registered binding
    for the same key/mods pair wins."""
    var desktop = Desktop()
    # Bind Cmd+Q to a custom app action; the default (APP_QUIT_ACTION)
    # should no longer fire.
    desktop.register_hotkey(UInt32(ord("q")), MOD_META, String("custom:thing"))
    var event = Event.key_event(UInt32(ord("q")), MOD_META)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), String("custom:thing"))


def test_hotkey_does_not_fire_while_prompt_active() raises:
    """Prompt modal keys must reach the prompt, not the hotkey table."""
    var desktop = Desktop()
    desktop.prompt.open(String("Find: "))
    # Without the modal-prompt guard, Cmd+Q here would return APP_QUIT.
    var event = Event.key_event(UInt32(ord("q")), MOD_META)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_false(Bool(maybe))
    assert_true(desktop.prompt.active)


def test_menu_open_dropdown_type_to_jump() raises:
    """An open menu dropdown jumps to the first item whose label
    starts with the typed letter. Mnemonics use Alt+letter and run
    at the Desktop layer, so plain letters are free for in-dropdown
    search."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    items.append(MenuItem(String("New"),    String("file.new")))
    items.append(MenuItem(String("Open"),   String("file.open")))
    items.append(MenuItem(String("Save"),   String("file.save")))
    items.append(MenuItem(String("Save as"), String("file.saveas")))
    bar.add(Menu(String("File"), items^))
    bar.open_menu(0)
    assert_equal(bar.selected_item, 0)  # New
    var result = bar.handle_key(_key(UInt32(ord("s"))))
    assert_true(result.consumed)
    assert_equal(bar.selected_item, 2)  # Save


def test_cmd_o_bubbles_file_open() raises:
    """Cmd+O always bubbles ``EDITOR_OPEN`` up to the host so the
    framework's ``FileDialog`` can be used; the project-aware Quick
    Open picker is on Cmd+Shift+O."""
    var desktop = Desktop()
    desktop.detect_project_from(String("examples/hello.mojo"))
    var event = Event.key_event(UInt32(ord("o")), MOD_META)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), EDITOR_OPEN)
    assert_false(desktop.quick_open.active)


def test_cmd_shift_o_opens_quick_open_when_project_active() raises:
    var desktop = Desktop()
    desktop.detect_project_from(String("examples/hello.mojo"))
    var event = Event.key_event(UInt32(ord("o")), MOD_META | MOD_SHIFT)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_false(Bool(maybe))
    assert_true(desktop.quick_open.active)


def test_cmd_shift_o_bubbles_when_no_project() raises:
    var desktop = Desktop()
    var event = Event.key_event(UInt32(ord("o")), MOD_META | MOD_SHIFT)
    var maybe = desktop.handle_event(event, _SCREEN)
    assert_true(Bool(maybe))
    assert_equal(maybe.value(), EDITOR_QUICK_OPEN)
    assert_false(desktop.quick_open.active)


def test_painter_clips_text_at_right_edge() raises:
    """Long text passed to ``Painter.put_text`` must not bleed past the
    clip's right edge — every cell beyond ``clip.b.x`` stays untouched."""
    var canvas = Canvas(20, 3)
    canvas.fill(Rect(0, 0, 20, 3), String("·"), Attr(BLACK, BLUE))
    var painter = Painter(Rect(2, 1, 8, 2))   # 6-cell wide clip
    _ = painter.put_text(
        canvas, Point(2, 1),
        String("ABCDEFGHIJKLMNOP"), Attr(BLACK, BLUE),
    )
    # Cells inside the clip get the letters; cells just outside on the
    # right keep their sentinel.
    assert_equal(canvas.get(2, 1).glyph, String("A"))
    assert_equal(canvas.get(7, 1).glyph, String("F"))
    assert_equal(canvas.get(8, 1).glyph, String("·"))   # right neighbor intact
    assert_equal(canvas.get(1, 1).glyph, String("·"))   # left neighbor intact
    # Drawing on a row outside the clip is a no-op.
    _ = painter.put_text(
        canvas, Point(2, 0),
        String("OUTSIDE"), Attr(BLACK, BLUE),
    )
    assert_equal(canvas.get(2, 0).glyph, String("·"))


def test_painter_skips_codepoints_left_of_clip() raises:
    """When the start point is left of the clip, leading codepoints
    must be skipped one cell at a time (codepoint-aware) so the
    remaining glyphs land at the right visual columns. ``café WORLD``
    occupies cells 0..9; with the clip starting at cell 5, only
    ``WORLD`` should appear, at its expected columns."""
    var canvas = Canvas(20, 1)
    canvas.fill(Rect(0, 0, 20, 1), String("·"), Attr(BLACK, BLUE))
    var painter = Painter(Rect(5, 0, 15, 1))
    _ = painter.put_text(
        canvas, Point(0, 0),
        String("café WORLD"),
        Attr(BLACK, BLUE),
    )
    # Cells 0..4 left of clip stay sentinel.
    for x in range(5):
        assert_equal(canvas.get(x, 0).glyph, String("·"))
    # ``W``..``D`` land at cells 5..9 — same columns they would in an
    # unclipped paint, which is the whole point of codepoint-aware
    # skipping (a byte-stride skip would drop one extra cell from the
    # 2-byte ``é`` and shift everything left).
    assert_equal(canvas.get(5, 0).glyph, String("W"))
    assert_equal(canvas.get(6, 0).glyph, String("O"))
    assert_equal(canvas.get(9, 0).glyph, String("D"))
    # Cells 10..14 (still inside the clip) and 15+ (right of clip)
    # never got a glyph.
    assert_equal(canvas.get(10, 0).glyph, String("·"))
    assert_equal(canvas.get(15, 0).glyph, String("·"))


def test_painter_fill_intersects_with_clip() raises:
    var canvas = Canvas(10, 5)
    canvas.fill(Rect(0, 0, 10, 5), String("·"), Attr(BLACK, BLUE))
    var painter = Painter(Rect(2, 1, 7, 4))
    # Caller-rect overhangs the clip; the fill is automatically trimmed.
    painter.fill(canvas, Rect(0, 0, 100, 100), String("#"), Attr(BLACK, BLUE))
    assert_equal(canvas.get(0, 0).glyph, String("·"))
    assert_equal(canvas.get(2, 1).glyph, String("#"))
    assert_equal(canvas.get(6, 3).glyph, String("#"))
    assert_equal(canvas.get(7, 3).glyph, String("·"))   # one past clip
    assert_equal(canvas.get(2, 4).glyph, String("·"))   # one below clip


def test_menu_hover_switches_open_menu() raises:
    """While a menu is open, hovering (button=NONE, motion=True) over a
    different menu in the bar switches the open menu to it. This is the
    macOS-style sticky behavior the user gets after a click-then-move."""
    var bar = MenuBar()
    var file_items = List[MenuItem]()
    file_items.append(MenuItem(String("Save"), EDITOR_SAVE))
    bar.add(Menu(String("File"), file_items^))
    var edit_items = List[MenuItem]()
    edit_items.append(MenuItem(String("Find"), EDITOR_FIND))
    bar.add(Menu(String("Edit"), edit_items^))
    bar.open_menu(0)
    var rects = bar._layout(80)
    var edit_x = (rects[1].a.x + rects[1].b.x) // 2
    var hover = Event.mouse_event(
        Point(edit_x, 0), MOUSE_BUTTON_NONE, True, True,
    )
    var r = bar.handle_mouse(hover, 80)
    assert_true(r.consumed)
    assert_equal(bar.open_index, 1)


def test_menu_drag_release_on_item_triggers() raises:
    """Click-and-hold on File, drag down into the dropdown, release on the
    Save row → the release fires EDITOR_SAVE without an extra click."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    items.append(MenuItem(String("Save"), EDITOR_SAVE))
    items.append(MenuItem(String("Quit"), APP_QUIT_ACTION))
    bar.add(Menu(String("File"), items^))
    var rects = bar._layout(80)
    var file_x = (rects[0].a.x + rects[0].b.x) // 2
    # Press on File — opens the menu, starts tracking.
    var press = Event.mouse_event(Point(file_x, 0), MOUSE_BUTTON_LEFT, True, False)
    _ = bar.handle_mouse(press, 80)
    assert_equal(bar.open_index, 0)
    assert_true(bar.tracking)
    # Drag onto the second item in the dropdown.
    var dropdown = bar._dropdown_rect(80)
    var item_y = dropdown.a.y + 1 + 1   # row 1 inside the dropdown = "Quit"
    var drag = Event.mouse_event(
        Point(dropdown.a.x + 2, item_y), MOUSE_BUTTON_LEFT, True, True,
    )
    _ = bar.handle_mouse(drag, 80)
    assert_equal(bar.selected_item, 1)
    # Release on the dragged-onto item triggers it.
    var release = Event.mouse_event(
        Point(dropdown.a.x + 2, item_y), MOUSE_BUTTON_LEFT, False, False,
    )
    var r = bar.handle_mouse(release, 80)
    assert_true(r.action)
    assert_equal(r.action.value(), APP_QUIT_ACTION)
    assert_false(bar.is_open())
    assert_false(bar.tracking)


def test_menu_drag_release_outside_closes() raises:
    """Click-and-hold on File, drag off the bar and dropdown, release in
    empty space → the menu closes (drag-select cancellation)."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    items.append(MenuItem(String("Save"), EDITOR_SAVE))
    bar.add(Menu(String("File"), items^))
    var rects = bar._layout(80)
    var file_x = (rects[0].a.x + rects[0].b.x) // 2
    _ = bar.handle_mouse(
        Event.mouse_event(Point(file_x, 0), MOUSE_BUTTON_LEFT, True, False), 80,
    )
    assert_true(bar.is_open())
    assert_true(bar.tracking)
    # Drag well below the dropdown, then release there.
    var dropdown = bar._dropdown_rect(80)
    var off = Point(dropdown.b.x + 5, dropdown.b.y + 5)
    _ = bar.handle_mouse(
        Event.mouse_event(off, MOUSE_BUTTON_LEFT, True, True), 80,
    )
    var r = bar.handle_mouse(
        Event.mouse_event(off, MOUSE_BUTTON_LEFT, False, False), 80,
    )
    assert_false(r.action)
    assert_false(bar.is_open())
    assert_false(bar.tracking)


def test_menu_click_then_click_flow() raises:
    """Sticky/Mac-style flow: a click that lands on File and releases there
    leaves the menu open in non-tracking mode; a separate later press +
    release on a dropdown item then triggers it (release fires, like a
    button)."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    items.append(MenuItem(String("Save"), EDITOR_SAVE))
    bar.add(Menu(String("File"), items^))
    var rects = bar._layout(80)
    var file_x = (rects[0].a.x + rects[0].b.x) // 2
    # First click: press + release on File. Menu opens, tracking clears on
    # release.
    _ = bar.handle_mouse(
        Event.mouse_event(Point(file_x, 0), MOUSE_BUTTON_LEFT, True, False), 80,
    )
    assert_true(bar.tracking)
    _ = bar.handle_mouse(
        Event.mouse_event(Point(file_x, 0), MOUSE_BUTTON_LEFT, False, False), 80,
    )
    assert_equal(bar.open_index, 0)
    assert_false(bar.tracking)
    # Second click: press on the dropdown item highlights + re-arms tracking
    # but does NOT fire; the release is what runs the action.
    var dropdown = bar._dropdown_rect(80)
    var item_y = dropdown.a.y + 1
    var press = bar.handle_mouse(
        Event.mouse_event(Point(dropdown.a.x + 2, item_y), MOUSE_BUTTON_LEFT, True, False),
        80,
    )
    assert_false(press.action)
    assert_true(bar.tracking)
    assert_true(bar.is_open())
    var r = bar.handle_mouse(
        Event.mouse_event(Point(dropdown.a.x + 2, item_y), MOUSE_BUTTON_LEFT, False, False),
        80,
    )
    assert_true(r.action)
    assert_equal(r.action.value(), EDITOR_SAVE)
    assert_false(bar.is_open())


def test_paint_editor_region_does_not_mutate_minimap_spell_state() raises:
    """Regression: the smooth-scroll body composite (``paint_editor_region``)
    must NOT advance the shared spell/minimap state.

    The native host clips the right-edge minimap gutter out of that composite
    and keeps the prior main frame's gutter, repainting only the scrolling
    body. So if a body-only render cleared ``spell_lines`` as a side effect
    (it used to, via an inner ``flush_highlights``), the minimap mark would
    linger after the inline squiggle cleared — exactly what happens right
    after adding a word to the dictionary while the editor is mid-scroll. Only
    the main ``paint`` — which also repaints the gutter — may flush, so body
    and gutter clear on the same frame.
    """
    var path = _temp_path(String("_minimap_spell.py"))
    var content = String("# this flarbnik here\n")
    for number in range(1, 80):
        content += "x = " + String(number) + "\n"
    assert_true(write_file(path, content))
    var desktop = Desktop()
    var screen = Rect(0, 0, 120, 40)
    var canvas = Canvas(120, 40)
    desktop.open_file_at(path, 0, 0, screen)
    # Deterministic dictionary (don't depend on /usr/share/dict): "flarbnik"
    # is absent so it's flagged; "this"/"here" are present so they aren't.
    var dictionary = List[String]()
    dictionary.append(String("this"))
    dictionary.append(String("here"))
    desktop.speller.load_words(dictionary)
    desktop.paint(canvas, screen)
    desktop.paint(canvas, screen)
    var window = -1
    for window_index in range(len(desktop.windows.windows)):
        if desktop.windows.windows[window_index].is_editor:
            window = window_index
    assert_true(window >= 0)
    assert_true(_has_spell_mark(desktop.windows.windows[window].editor))  # mark present

    # Simulate "Add to dictionary": the word becomes known + spell invalidated.
    dictionary.append(String("flarbnik"))
    desktop.speller.load_words(dictionary)
    desktop.windows.windows[window].editor.invalidate_spell()
    # Still marked until a main paint re-derives it — the gutter on screen
    # still shows the mark at this point, which is fine.
    assert_true(_has_spell_mark(desktop.windows.windows[window].editor))

    # The body-only composite render must leave ``spell_lines`` untouched, or
    # the gutter (kept from the prior main frame) and the freshly-composited
    # body would disagree.
    var body = Canvas(120, 50)
    desktop.paint_editor_region(window, body, 120, 50, True)
    assert_true(_has_spell_mark(desktop.windows.windows[window].editor))

    # The next main paint (which repaints the gutter) clears it — both clear
    # on the same frame.
    desktop.paint(canvas, screen)
    assert_false(_has_spell_mark(desktop.windows.windows[window].editor))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_status_bar_tab_hit_test() raises:
    """Painting the bar captures per-tab rects; ``hit_test_tab`` then
    routes a click on each tab to its index, and a click outside
    the strip to -1."""
    var status_bar = StatusBar()
    var tabs = List[StatusTab]()
    tabs.append(StatusTab(String("tests"), False, False))
    tabs.append(StatusTab(String("main"), False, False))
    status_bar.set_tabs(tabs^, 0)
    var canvas = Canvas(80, 10)
    status_bar.paint(canvas, Rect(0, 0, 80, 10))
    var y = 9   # screen.b.y - 1
    var b = Rect(0, 0, 80, 10)
    # " tests " covers columns 2..8 (1 padding + 1 separator before it),
    # then a one-column gap, then " main " covers 10..15.
    assert_equal(status_bar.hit_test_tab(Point(1, y), b), -1)
    assert_equal(status_bar.hit_test_tab(Point(2, y), b), 0)
    assert_equal(status_bar.hit_test_tab(Point(8, y), b), 0)
    assert_equal(status_bar.hit_test_tab(Point(9, y), b), -1)
    assert_equal(status_bar.hit_test_tab(Point(10, y), b), 1)
    assert_equal(status_bar.hit_test_tab(Point(15, y), b), 1)
    assert_equal(status_bar.hit_test_tab(Point(16, y), b), -1)
    # Clicks on a different row never hit a tab.
    assert_equal(status_bar.hit_test_tab(Point(2, 0), Rect(0, 0, 80, 10)), -1)


def test_status_bar_paints_branch_left_of_git_indicators() raises:
    """The git cluster reads left-to-right as branch, then the dirty
    dot, then the unpushed count — and a click anywhere across it
    (branch name included) opens the git view."""
    var status_bar = StatusBar()
    status_bar.git_branch = String("main")
    status_bar.git_dirty = True
    status_bar.git_unpushed = 2
    var canvas = Canvas(80, 10)
    var screen = Rect(0, 0, 80, 10)
    status_bar.paint(canvas, screen)
    var y = 9   # screen.b.y - 1
    # No F-key items on this bar, so the cluster starts at column 1.
    assert_equal(canvas.get(1, y).glyph, String("m"))
    assert_equal(canvas.get(4, y).glyph, String("n"))
    assert_equal(canvas.get(1, y).attr.fg, BLUE)
    # Then the dirty dot, after a two-column gap.
    assert_equal(canvas.get(7, y).glyph, String("●"))
    # A click on the branch name is a click on the cluster.
    assert_true(status_bar.hit_test_git(Point(1, y), screen))
    # A bar with no repo behind it paints nothing and takes no clicks.
    var clean = StatusBar()
    var canvas2 = Canvas(80, 10)
    clean.paint(canvas2, screen)
    assert_false(clean.hit_test_git(Point(1, y), screen))


def test_shadow_button_paints_face_and_shadow() raises:
    """The shared button widget must paint the label on a green
    face and drop a half-block shadow on the right column + the
    row below — same idiom the dir_browser jump strip uses."""
    var canvas = Canvas(20, 4)
    canvas.fill(Rect(0, 0, 20, 4), String(" "), Attr(BLACK, LIGHT_GRAY))
    var button = ShadowButton(String(" OK "), 2, 1)
    paint_shadow_button(canvas, button, Attr(BLACK, GREEN), LIGHT_GRAY)
    # Face row carries the label on green.
    assert_equal(canvas.get(2, 1).glyph, String(" "))
    assert_equal(canvas.get(3, 1).glyph, String("O"))
    assert_equal(canvas.get(4, 1).glyph, String("K"))
    assert_equal(canvas.get(3, 1).attr.bg, GREEN)
    # Right-edge shadow column at face_width + x.
    assert_equal(canvas.get(2 + 4, 1).glyph, String("▄"))
    assert_equal(canvas.get(2 + 4, 1).attr.bg, LIGHT_GRAY)
    # Bottom shadow row, shifted right by 1.
    assert_equal(canvas.get(3, 2).glyph, String("▀"))
    assert_equal(canvas.get(2 + 4, 2).glyph, String("▀"))
    # Cell to the left of the button stays untouched.
    assert_equal(canvas.get(1, 1).glyph, String(" "))
    assert_equal(canvas.get(1, 1).attr.bg, LIGHT_GRAY)


def test_shadow_button_hit_includes_shadow_rows() raises:
    """A click on the bottom-shadow row should still register —
    users miss-click downward routinely. Clicks outside the hit
    rect (or on motion / non-press events) must be rejected."""
    var button = ShadowButton(String(" OK "), 2, 1)
    # Press inside the face.
    var press_face = Event.mouse_event(Point(3, 1), MOUSE_BUTTON_LEFT)
    assert_true(shadow_button_hit(button, press_face))
    # Press on the right-shadow column.
    var press_shadow_r = Event.mouse_event(Point(6, 1), MOUSE_BUTTON_LEFT)
    assert_true(shadow_button_hit(button, press_shadow_r))
    # Press on the bottom-shadow row.
    var press_shadow_b = Event.mouse_event(Point(4, 2), MOUSE_BUTTON_LEFT)
    assert_true(shadow_button_hit(button, press_shadow_b))
    # Press just below the shadow row — outside.
    var miss = Event.mouse_event(Point(4, 3), MOUSE_BUTTON_LEFT)
    assert_false(shadow_button_hit(button, miss))
    # Release events don't activate.
    var release = Event.mouse_event(
        Point(3, 1), MOUSE_BUTTON_LEFT, pressed=False,
    )
    assert_false(shadow_button_hit(button, release))


def test_paint_drop_shadow_targets_right_and_bottom() raises:
    """``paint_drop_shadow`` darkens the 2-cell right strip (offset
    one row down from the top edge) and the 1-row bottom strip
    (offset 2 cells right of the left edge), matching the diagonal
    "lifted" effect of the per-button shadows."""
    var canvas = Canvas(20, 8)
    # Background that the shadow needs to dim.
    canvas.fill(Rect(0, 0, 20, 8), String("·"), Attr(WHITE, BLUE))
    var dialog = Rect(3, 2, 13, 6)   # 10×4 dialog
    paint_drop_shadow(canvas, dialog)
    # Right strip: x in {13, 14}, y in [3, 6).
    assert_equal(canvas.get(13, 3).attr.bg, PANE_BG)
    assert_equal(canvas.get(14, 3).attr.bg, PANE_BG)
    assert_equal(canvas.get(13, 5).attr.bg, PANE_BG)
    assert_equal(canvas.get(14, 5).attr.bg, PANE_BG)
    # Glyph underneath the shadow survives.
    assert_equal(canvas.get(13, 3).glyph, String("·"))
    # Top-right corner of the dialog is *not* shadowed (shadow starts
    # one row down so the top edge looks "lit").
    assert_equal(canvas.get(13, 2).attr.bg, BLUE)
    # Bottom strip: x in [5, 15), y == 6.
    assert_equal(canvas.get(5, 6).attr.bg, PANE_BG)
    assert_equal(canvas.get(14, 6).attr.bg, PANE_BG)
    # The two cells immediately under the dialog's left edge are
    # *not* shadowed (offset 2) — keeps the bottom-left corner lit.
    assert_equal(canvas.get(3, 6).attr.bg, BLUE)
    assert_equal(canvas.get(4, 6).attr.bg, BLUE)
    # Cells inside the dialog rect are untouched by the shadow.
    assert_equal(canvas.get(5, 3).attr.bg, BLUE)


def test_docked_panel_stack_layout_normal_split() raises:
    """All sections NORMAL → equal share of available content rows."""
    var dock = DockedPanelStack()
    _ = dock.add(String("A"))
    _ = dock.add(String("B"))
    _ = dock.add(String("C"))
    # 23 rows total. 2 splitter rows between 3 sections → 21 content rows.
    # Equal share: 7 each.
    var lay = dock.layout(0, 23)
    assert_equal(len(lay), 6)
    assert_equal(lay[0], 0)   # section 0 top
    assert_equal(lay[1], 7)   # section 0 height
    assert_equal(lay[2], 8)   # section 1 top (0 + 7 + 1 splitter)
    assert_equal(lay[3], 7)
    assert_equal(lay[4], 16)
    assert_equal(lay[5], 7)


def test_terminal_selection_drag_leaves_the_pane_and_scrolls() raises:
    """A selection drag that started in a terminal stays that terminal's
    once the pointer is over the editor above it: the pane scrolls back a
    step a tick and the selection grows past what the view held."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 40)
    desktop.terminal_panes.append(TerminalPane())
    # Shown, with no shell behind it: the test feeds the emulator.
    desktop.terminal_panes[0].visible = True
    var canvas = Canvas(100, 40)
    desktop.paint(canvas, screen)
    var text = String("")
    for number in range(100):
        text += String("line ") + String(number) + String("\r\n")
    desktop.terminal_panes[0].vt.feed_string(text)
    desktop.paint(canvas, screen)
    var rect = desktop.terminal_pane_rect(screen, 0)
    var rows = desktop.terminal_panes[0].vt.rows()
    assert_true(rect.a.y > 6)
    _ = desktop.handle_event(
        Event.mouse_event(Point(0, rect.b.y - 2), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_true(desktop.terminal_panes[0].selection.selection_dragging)
    # Up into the editor area, four rows above the pane's first text row.
    _ = desktop.handle_event(
        Event.mouse_event(Point(0, rect.a.y - 3), MOUSE_BUTTON_LEFT, True, True),
        screen,
    )
    for _ in range(3):
        desktop.terminal_panes[0].selection._edge_ms = 0
        desktop.terminal_tick()
    assert_equal(desktop.terminal_panes[0].vt.view_offset(), 12)
    _ = desktop.handle_event(
        Event.mouse_event(Point(0, rect.a.y - 3), MOUSE_BUTTON_LEFT, False, False),
        screen,
    )
    assert_false(desktop.terminal_panes[0].selection.selection_dragging)
    assert_true(desktop.terminal_panes[0].has_selection())
    var bytes = desktop.terminal_panes[0].selected_text().as_bytes()
    var lines = 0
    for ref byte in bytes:
        if byte == 0x0A:
            lines += 1
    assert_true(lines > rows)


def test_maximized_bottom_pane_keeps_the_others_as_headers() raises:
    """Three terminal panes, the middle one maximized: the other two
    minimize in place — still on screen, above and below it — and come
    back at their own state once it's restored. A pane restored while
    another is maximized ends the maximize."""
    var desktop = Desktop()
    var screen = Rect(0, 0, 100, 40)
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes.append(TerminalPane())
    desktop.terminal_panes[2].dock.set_state(PANEL_STATE_MINIMIZED)
    desktop.terminal_panes[1].dock.set_state(PANEL_STATE_MAXIMIZED)
    var canvas = Canvas(100, 40)
    desktop.paint(canvas, screen)
    assert_equal(Int(desktop.terminal_panes[0].dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(Int(desktop.terminal_panes[2].dock.state), Int(PANEL_STATE_MINIMIZED))
    var top = desktop.terminal_pane_rect(screen, 0)
    var mid = desktop.terminal_pane_rect(screen, 1)
    var bot = desktop.terminal_pane_rect(screen, 2)
    assert_equal(top.height(), 1)
    assert_equal(bot.height(), 1)
    assert_equal(top.a.y, 1)
    assert_equal(mid.a.y, top.b.y)
    assert_equal(bot.a.y, mid.b.y)
    assert_true(mid.height() > 20)
    # Restore the maximized one: pane 0 was normal, pane 2 minimized.
    desktop.terminal_panes[1].dock.set_state(PANEL_STATE_NORMAL)
    desktop.paint(canvas, screen)
    assert_equal(Int(desktop.terminal_panes[0].dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(desktop.terminal_panes[2].dock.state), Int(PANEL_STATE_MINIMIZED))
    # Maximize again, then restore pane 0 instead: the maximize ends.
    desktop.terminal_panes[1].dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop.paint(canvas, screen)
    desktop.terminal_panes[0].dock.set_state(PANEL_STATE_NORMAL)
    desktop.paint(canvas, screen)
    assert_equal(Int(desktop.terminal_panes[0].dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(desktop.terminal_panes[1].dock.state), Int(PANEL_STATE_NORMAL))
    # Maximizing a second pane while one is maximized hands it over.
    desktop.terminal_panes[1].dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop.paint(canvas, screen)
    desktop.terminal_panes[0].dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop.paint(canvas, screen)
    assert_equal(Int(desktop.terminal_panes[0].dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.terminal_panes[1].dock.state), Int(PANEL_STATE_MINIMIZED))
    desktop.terminal_panes[0].dock.set_state(PANEL_STATE_NORMAL)
    desktop.paint(canvas, screen)
    assert_equal(Int(desktop.terminal_panes[1].dock.state), Int(PANEL_STATE_NORMAL))
    desktop.shutdown()


def test_docked_panel_stack_max_collapses_others() raises:
    """Maximizing one section should give it nearly all the content
    while the other two collapse to header-only (height 1)."""
    var dock = DockedPanelStack()
    _ = dock.add(String("A"))
    _ = dock.add(String("B"))
    _ = dock.add(String("C"))
    dock.toggle_max(1)  # Maximize section B
    assert_equal(Int(dock.state(0)), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(dock.state(1)), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(dock.state(2)), Int(PANEL_STATE_NORMAL))
    var lay = dock.layout(0, 23)
    # 21 content rows, A and C take 1 each → B gets 19.
    assert_equal(lay[1], 1)
    assert_equal(lay[3], 19)
    assert_equal(lay[5], 1)
    # Title rows still positioned correctly (so the user sees them).
    assert_equal(lay[0], 0)
    assert_equal(lay[2], 2)   # 0 + 1 + 1 splitter
    assert_equal(lay[4], 22)  # 2 + 19 + 1 splitter


def test_docked_panel_stack_max_then_restore_resets_all() raises:
    """Toggling max twice on the same section restores everyone to
    NORMAL (and clears the other sections' visually-min'd state too)."""
    var dock = DockedPanelStack()
    _ = dock.add(String("A"))
    _ = dock.add(String("B"))
    dock.toggle_max(0)
    assert_equal(Int(dock.state(0)), Int(PANEL_STATE_MAXIMIZED))
    dock.toggle_max(0)
    assert_equal(Int(dock.state(0)), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(dock.state(1)), Int(PANEL_STATE_NORMAL))
    assert_true(dock.all_normal())


def test_docked_panel_stack_min_collapses_one() raises:
    """A single minimized section stays at height 1; the rest split
    the leftover."""
    var dock = DockedPanelStack()
    _ = dock.add(String("A"))
    _ = dock.add(String("B"))
    _ = dock.add(String("C"))
    dock.toggle_min(0)
    var lay = dock.layout(0, 23)
    assert_equal(lay[1], 1)
    # 21 - 1 = 20 across two NORMALs → 10 each.
    assert_equal(lay[3], 10)
    assert_equal(lay[5], 10)


def test_docked_panel_stack_min_on_max_sibling_clears_max() raises:
    """If section A is MAXIMIZED (so B is visually min'd), clicking
    B's min/restore button must clear A's max and restore B to NORMAL —
    the ``effective`` state on B was MINIMIZED (because of A), so the
    click is treated as a restore."""
    var dock = DockedPanelStack()
    _ = dock.add(String("A"))
    _ = dock.add(String("B"))
    _ = dock.add(String("C"))
    dock.toggle_max(0)
    assert_equal(Int(dock.state(0)), Int(PANEL_STATE_MAXIMIZED))
    # Click min/restore on B — the visually-min'd sibling.
    dock.toggle_min(1)
    assert_equal(Int(dock.state(0)), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(dock.state(1)), Int(PANEL_STATE_NORMAL))
    assert_true(dock.all_normal())


def test_floating_panel_splitter_drag_resizes_upper_pane() raises:
    """Floating panel window: dragging the splitter between two stacked
    panels resizes the panel *above* it (top-anchored), not the lower
    one. The lower panel absorbs the remainder, so the docked path's
    bottom-anchored `height = bottom - cursor` math would leave the
    upper pane untouched — this is the regression that bug fixed."""
    var desktop = Desktop()
    # Two non-terminal panels (no pty needed): debug on top, test below.
    desktop.debug_pane.visible = True
    desktop.test_pane.visible = True
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    # Default preferred_height is 14, so the debug slot is rows [0,14)
    # and the test slot (last) absorbs [14,40). The splitter is row 14.
    assert_equal(desktop.debug_pane.dock.preferred_height, 14)
    assert_equal(desktop.test_pane.dock.preferred_height, 14)
    # The splitter row shows the vertical-resize cursor.
    assert_equal(
        desktop.pointer_shape_panels(Point(5, 14), screen), String("ns-resize"),
    )
    # Press on the splitter (x=5 avoids the right-edge chrome buttons),
    # drag down to row 22, release.
    _ = desktop.handle_panels_event(
        Event.mouse_event(Point(5, 14), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    _ = desktop.handle_panels_event(
        Event.mouse_event(Point(5, 22), MOUSE_BUTTON_LEFT, True, True),
        screen,
    )
    _ = desktop.handle_panels_event(
        Event.mouse_event(Point(5, 22), MOUSE_BUTTON_LEFT, False, False),
        screen,
    )
    # Upper (debug) pane grew to the cursor row; lower (test) pane,
    # which only absorbs the remainder, kept its preferred height.
    assert_equal(desktop.debug_pane.dock.preferred_height, 22)
    assert_equal(desktop.test_pane.dock.preferred_height, 14)
    assert_false(desktop.debug_pane.dock.is_resizing())


def _double_click_panels(mut desktop: Desktop, point: Point, screen: Rect) raises:
    for n in range(1, 3):
        _ = desktop.handle_panels_event(
            Event.mouse_event(
                point, MOUSE_BUTTON_LEFT, True, False, click_count=UInt8(n),
            ),
            screen,
        )
        _ = desktop.handle_panels_event(
            Event.mouse_event(point, MOUSE_BUTTON_LEFT, False, False), screen,
        )


def test_double_click_on_a_panel_header_toggles_minimized() raises:
    """A double click on a pane's header rolls it up to the header and
    back — in the floating window too, where that row is also the
    splitter with the pane above, which must not resize."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True
    desktop.test_pane.visible = True
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    _double_click_panels(desktop, Point(60, 14), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, 14)
    assert_false(desktop.debug_pane.dock.is_resizing())
    # Minimized, its header is the window's last row.
    _double_click_panels(desktop, Point(60, 39), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    # The top pane's header has no splitter.
    _double_click_panels(desktop, Point(60, 0), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))


def test_floating_panel_top_border_does_not_self_resize() raises:
    """A press on the *first* panel's top border (the window's top row,
    no splitter above it) must not start a resize — only focus. The
    docked path would have started a bottom-anchored drag here."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True
    desktop.test_pane.visible = True
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    _ = desktop.handle_panels_event(
        Event.mouse_event(Point(5, 0), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_false(desktop.debug_pane.dock.is_resizing())
    # A subsequent drag therefore changes nothing.
    _ = desktop.handle_panels_event(
        Event.mouse_event(Point(5, 8), MOUSE_BUTTON_LEFT, True, True),
        screen,
    )
    assert_equal(desktop.debug_pane.dock.preferred_height, 14)


def test_floating_panel_title_command_click_beats_splitter() raises:
    """Clicking a title-strip command button (Stop / Restart / Clear) on
    a panel that sits *below* another panel in the floating window must
    fire the command — not start a splitter drag for the panel above.
    The splitter check excludes the min/max chrome and must exclude the
    command strip the same way. This was a real regression: the run
    pane's Stop/Restart/Clear were dead whenever another panel sat
    above it in the floating stack."""
    var desktop = Desktop()
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    # Post-run hold on both panes keeps them visible through dap_tick
    # and builds their command strips (Restart/Re-run + Clear).
    desktop._run_output_held = True
    desktop._test_output_held = True
    desktop.dap_tick(screen)
    # Paint the floating stack so the title rows latch their hit rects.
    var canvas = Canvas(80, 40)
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, screen)
    # The test pane is the lower panel; its title row is the splitter
    # row for the debug pane above.
    assert_true(len(desktop.test_pane.dock.last_cmd_hits) > 0)
    var hit = desktop.test_pane.dock.last_cmd_hits[0].copy()
    var pos = Point((hit.x_start + hit.x_end) // 2, hit.y)
    _ = desktop.handle_panels_event(
        Event.mouse_event(pos, MOUSE_BUTTON_LEFT, True, False), screen,
    )
    # The button latched its command; no splitter drag started.
    assert_false(desktop.debug_pane.dock.is_resizing())
    assert_equal(desktop.test_pane.dock.pending_command_id, hit.id)
    _ = desktop.handle_panels_event(
        Event.mouse_event(pos, MOUSE_BUTTON_LEFT, False, False), screen,
    )
    # A press on the same row but *off* the buttons still starts the
    # splitter drag for the pane above.
    var last = desktop.test_pane.dock.last_cmd_hits[
        len(desktop.test_pane.dock.last_cmd_hits) - 1
    ].copy()
    _ = desktop.handle_panels_event(
        Event.mouse_event(
            Point(last.x_end + 2, last.y), MOUSE_BUTTON_LEFT, True, False,
        ),
        screen,
    )
    assert_true(desktop.debug_pane.dock.is_resizing())


def test_floating_debug_console_takes_focus_and_typing() raises:
    """Floating panels: a click on the paused debug pane's ``>>>`` line
    focuses the pane, and keys sent to the panel window type into the
    console field."""
    var desktop = Desktop()
    desktop.float_all_panels(True)
    desktop.debug_pane.visible = True
    desktop.debug_pane.set_mode(PANE_MODE_DEBUG)
    desktop.debug_pane.repl_enabled = True
    var screen = Rect(0, 0, 80, 30)
    var canvas = Canvas(80, 30)
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, screen)
    assert_true(desktop.debug_pane._last_repl_y >= 0)
    var point = Point(desktop.debug_pane._last_repl_x0 + 1, desktop.debug_pane._last_repl_y)
    _ = desktop.handle_panels_event(
        Event.mouse_event(point, MOUSE_BUTTON_LEFT, True, False), screen,
    )
    _ = desktop.handle_panels_event(
        Event.mouse_event(point, MOUSE_BUTTON_LEFT, False, False), screen,
    )
    assert_true(desktop.debug_pane.focused)
    _ = desktop.handle_panels_event(Event.key_event(UInt32(ord("x"))), screen)
    assert_equal(desktop.debug_pane.repl_input.text, String("x"))


def test_floating_panel_minimize_bottom_keeps_one_row() raises:
    """Minimizing the *bottom* panel in the floating window must collapse
    it to its single header row — the upper panel becomes the absorber and
    takes the freed rows. Regression: the old layout let the last panel
    absorb the remainder unconditionally, so minimizing it did nothing."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.test_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    var slots = desktop._panel_window_slots(screen)
    assert_equal(len(slots), 2)
    # Bottom (test) pane collapses to one row; top (debug) absorbs the rest.
    assert_equal(slots[1].rect.a.y, 39)
    assert_equal(slots[1].rect.b.y, 40)
    assert_equal(slots[0].rect.a.y, 0)
    assert_equal(slots[0].rect.b.y, 39)


def test_floating_panel_minimize_top_keeps_one_row() raises:
    """Minimizing the *top* panel collapses it to one row and the bottom
    panel (the absorber) takes the rest — the symmetric case."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    var slots = desktop._panel_window_slots(screen)
    assert_equal(len(slots), 2)
    assert_equal(slots[0].rect.a.y, 0)
    assert_equal(slots[0].rect.b.y, 1)
    assert_equal(slots[1].rect.a.y, 1)
    assert_equal(slots[1].rect.b.y, 40)


def _press(point: Point) -> Event:
    return Event.mouse_event(point, MOUSE_BUTTON_LEFT, True, False)


def _drag_to(point: Point) -> Event:
    return Event.mouse_event(point, MOUSE_BUTTON_LEFT, True, True)


def _release(point: Point) -> Event:
    return Event.mouse_event(point, MOUSE_BUTTON_LEFT, False, False)


def test_docked_panel_header_drag_opens_and_rolls_up() raises:
    """Docked: a rolled-up pane's header is a resize handle too — dragging
    it up opens the pane at that height — and a pane dragged down past
    its minimum rolls up again, in the same drag or a later one, keeping
    the height it had for the restore."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True
    var screen = Rect(0, 0, 80, 40)
    var bottom = desktop.debug_pane_rect(screen).b.y
    desktop.debug_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    assert_equal(desktop.debug_pane_rect(screen).a.y, bottom - 1)
    assert_equal(
        desktop.pointer_shape_at(Point(5, bottom - 1), screen), String("ns-resize"),
    )
    # A plain click leaves it rolled up.
    _ = desktop.handle_event(_press(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 1)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_false(desktop.debug_pane.dock.is_resizing())
    # Drag the header up: the pane opens under the pointer.
    _ = desktop.handle_event(_press(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 10)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, 10)
    assert_equal(desktop.debug_pane_rect(screen).a.y, bottom - 10)
    # Back down, still holding: nearer the header than the minimum, it
    # rolls up; nearer the minimum, it is the minimum.
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 2)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(desktop.debug_pane.dock.preferred_height, 14)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 3)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, DOCK_MIN_HEIGHT)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 8)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 8)), screen)
    assert_false(desktop.debug_pane.dock.is_resizing())
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, 8)
    # A new drag down to the bottom rolls it up; restoring it brings
    # back the 8 rows, not the minimum the drag passed through.
    _ = desktop.handle_event(_press(Point(5, bottom - 8)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 4)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 1)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(desktop.debug_pane_rect(screen).a.y, bottom - 1)
    assert_equal(desktop.debug_pane.dock.preferred_height, 8)


def test_docked_maximized_panel_drags_smaller() raises:
    """Docked: a maximized pane's header drags it down to a height of
    its own. A press that doesn't move leaves it maximized."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True
    var screen = Rect(0, 0, 80, 40)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    var top = desktop.debug_pane_rect(screen).a.y
    var bottom = desktop.debug_pane_rect(screen).b.y
    assert_equal(
        desktop.pointer_shape_at(Point(5, top), screen), String("ns-resize"),
    )
    _ = desktop.handle_event(_press(Point(5, top)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, top)), screen)
    _ = desktop.handle_event(_release(Point(5, top)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    _ = desktop.handle_event(_press(Point(5, top)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, top + 10)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, bottom - top - 10)
    assert_equal(desktop.debug_pane_rect(screen).a.y, top + 10)
    assert_equal(desktop.debug_pane_rect(screen).b.y, bottom)
    _ = desktop.handle_event(_release(Point(5, top + 10)), screen)
    assert_false(desktop.debug_pane.dock.is_resizing())


def test_dragging_a_maximized_panel_smaller_leaves_the_others_rolled_up() raises:
    """The panes that yielded to a maximized one come back when it is
    restored, but not when it is dragged smaller: a pane reopening below
    it would move the edge out from under the pointer."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # above
    desktop.test_pane.visible = True    # below
    var screen = Rect(0, 0, 80, 40)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    var top = desktop.debug_pane_rect(screen).a.y
    var bottom = desktop.debug_pane_rect(screen).b.y
    _ = desktop.handle_event(_press(Point(5, top)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, top + 8)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(desktop.debug_pane_rect(screen).a.y, top + 8)
    assert_equal(desktop.debug_pane_rect(screen).b.y, bottom)
    _ = desktop.handle_event(_release(Point(5, top + 8)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    # The button still brings them back.
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop.test_pane.dock.set_state(PANEL_STATE_NORMAL)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    desktop.debug_pane.dock.set_state(PANEL_STATE_NORMAL)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))


def test_dragging_a_panel_open_beside_a_maximized_one_keeps_the_maximize() raises:
    """Docked: the pane rolled up under a maximized one drags open to see
    more of it, and that is all that changes — the maximized pane stays
    maximized and fills what is left, rather than restoring."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # above, maximized
    desktop.test_pane.visible = True    # below, yielding
    var screen = Rect(0, 0, 80, 40)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop._coalesce_dock_states()
    var top = desktop.debug_pane_rect(screen).a.y
    var bottom = desktop.test_pane_rect(screen).b.y
    assert_equal(desktop.test_pane_rect(screen).a.y, bottom - 1)
    # The whole drag inside one frame: nothing may depend on a frame
    # seeing it in flight.
    _ = desktop.handle_event(_press(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 10)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 10)), screen)
    desktop._coalesce_dock_states()
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.test_pane.dock.preferred_height, 10)
    assert_equal(desktop.test_pane_rect(screen).a.y, bottom - 10)
    assert_equal(desktop.debug_pane_rect(screen).a.y, top)
    assert_equal(desktop.debug_pane_rect(screen).b.y, bottom - 10)
    # Resized again beside it, still maximized.
    _ = desktop.handle_event(_press(Point(5, bottom - 10)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 16)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 16)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(desktop.test_pane.dock.preferred_height, 16)
    # Restoring the maximized pane leaves the other at its height, and
    # maximizing again rolls it up as before.
    desktop.debug_pane.dock.set_state(PANEL_STATE_NORMAL)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.test_pane.dock.preferred_height, 16)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    # Opened and rolled up again in one drag, it is yielding as it was:
    # restoring the maximized pane brings it back.
    _ = desktop.handle_event(_press(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 9)), screen)
    desktop._coalesce_dock_states()
    _ = desktop.handle_event(_drag_to(Point(5, bottom - 1)), screen)
    _ = desktop.handle_event(_release(Point(5, bottom - 1)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    desktop.debug_pane.dock.set_state(PANEL_STATE_NORMAL)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.test_pane.dock.preferred_height, 16)


def test_floating_panel_drags_open_under_a_maximized_one() raises:
    """Floating window: the splitter under a maximized panel sizes the
    panel below it. The maximized one stays maximized and fills the
    rest; a press that doesn't move changes nothing."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.debug_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop._coalesce_dock_states()
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[1].rect.a.y, 39)
    assert_equal(
        desktop.pointer_shape_panels(Point(5, 39), screen), String("ns-resize"),
    )
    _ = desktop.handle_panels_event(_press(Point(5, 39)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 39)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    _ = desktop.handle_panels_event(_drag_to(Point(5, 25)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 25)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.test_pane.dock.preferred_height, 15)
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.a.y, 0)
    assert_equal(slots[0].rect.b.y, 25)
    assert_equal(slots[1].rect.a.y, 25)
    assert_equal(slots[1].rect.b.y, 40)
    # And back down to rolled up.
    _ = desktop.handle_panels_event(_press(Point(5, 25)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 39)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 39)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 39)


def test_floating_panel_above_a_maximized_one_drags_open() raises:
    """Floating window: a rolled-up panel above the maximized one opens
    by its bottom edge, and the maximized panel fills what is left."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom, maximized
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.test_pane.dock.set_state(PANEL_STATE_MAXIMIZED)
    desktop._coalesce_dock_states()
    _ = desktop.handle_panels_event(_press(Point(5, 1)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 12)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 12)), screen)
    desktop._coalesce_dock_states()
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MAXIMIZED))
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 12)
    assert_equal(slots[1].rect.a.y, 12)
    assert_equal(slots[1].rect.b.y, 40)


def test_floating_rolled_up_bottom_panel_drags_open() raises:
    """Floating window: the rolled-up panel at the bottom opens when its
    header is dragged up — it takes the rows under the pointer, the panel
    above the rest — and rolls up again when dragged back down."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.test_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    assert_equal(
        desktop.pointer_shape_panels(Point(5, 39), screen), String("ns-resize"),
    )
    _ = desktop.handle_panels_event(_press(Point(5, 39)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 39)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    _ = desktop.handle_panels_event(_drag_to(Point(5, 20)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 20)
    assert_equal(slots[1].rect.a.y, 20)
    assert_equal(slots[1].rect.b.y, 40)
    # Too little room left for it: rolled up, the upper panel fills.
    _ = desktop.handle_panels_event(_drag_to(Point(5, 38)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 39)
    # Room for the minimum is the minimum.
    _ = desktop.handle_panels_event(_drag_to(Point(5, 37)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[1].rect.a.y, 40 - DOCK_MIN_HEIGHT)
    _ = desktop.handle_panels_event(_release(Point(5, 37)), screen)
    assert_false(desktop.debug_pane.dock.is_resizing())


def test_floating_splitter_rolls_the_upper_panel_up_and_opens_it() raises:
    """Floating window: dragging a splitter up to the upper panel's
    header rolls that panel up, and dragging the bottom edge of a
    rolled-up panel down opens it."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    _ = desktop.handle_panels_event(_press(Point(5, 14)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 1)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    assert_equal(desktop.debug_pane.dock.preferred_height, 14)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[1].rect.a.y, 1)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 6)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, 6)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 0)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 0)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    # A new drag, from the rolled-up panel's bottom edge.
    assert_equal(
        desktop.pointer_shape_panels(Point(5, 1), screen), String("ns-resize"),
    )
    _ = desktop.handle_panels_event(_press(Point(5, 1)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 10)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 10)), screen)
    assert_equal(Int(desktop.debug_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(desktop.debug_pane.dock.preferred_height, 10)


def test_floating_splitter_drag_passes_through_rolled_up_panels() raises:
    """Floating window, three panels with the lower two rolled up:
    dragging the bottom one's header up opens it, the rolled-up panel
    above it rides along, and the open panel at the top gives up the
    rows — the splitter stays under the pointer."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True          # top
    desktop.find_results_pane.visible = True   # middle
    desktop.test_pane.visible = True           # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    desktop.find_results_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    desktop.test_pane.dock.set_state(PANEL_STATE_MINIMIZED)
    _ = desktop.handle_panels_event(_press(Point(5, 39)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 30)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 30)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_NORMAL))
    assert_equal(
        Int(desktop.find_results_pane.dock.state), Int(PANEL_STATE_MINIMIZED),
    )
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 29)
    assert_equal(slots[1].rect.a.y, 29)
    assert_equal(slots[2].rect.a.y, 30)
    assert_equal(slots[2].rect.b.y, 40)


def _row_text(canvas: Canvas, y: Int, cols: Int) -> String:
    var out = String("")
    for x in range(cols):
        out += canvas.get(x, y).glyph
    return out^


def test_floating_panels_window_has_a_turbo_vision_frame() raises:
    """The Turbo Vision look in the native app: the floating panels'
    window has no macOS title bar, so the core paints a frame around the
    panel stack — close box, title and zoom box on its top row — and
    lays the stack out inside it. The terminal frontends and the other
    looks get the whole window."""
    var desktop = Desktop()
    desktop.debug_pane.visible = True   # top
    desktop.test_pane.visible = True    # bottom
    desktop.float_all_panels(True)
    var screen = Rect(0, 0, 80, 40)
    assert_false(desktop.panels_framed(screen))
    var slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.a.x, 0)
    assert_equal(slots[1].rect.b.y, 40)
    desktop.host_owns_menu = True
    assert_true(desktop.tv_frame())
    assert_true(desktop.panels_framed(screen))
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.a.x, 1)
    assert_equal(slots[0].rect.b.x, 79)
    assert_equal(slots[0].rect.a.y, 1)
    assert_equal(slots[0].rect.b.y, 15)
    assert_equal(slots[1].rect.a.y, 15)
    assert_equal(slots[1].rect.b.y, 39)
    var canvas = Canvas(80, 40)
    canvas.clear(default_attr())
    desktop.paint_panels(canvas, screen)
    assert_equal(canvas.get(0, 0).glyph, String("┌"))
    assert_equal(canvas.get(79, 0).glyph, String("┐"))
    assert_equal(canvas.get(0, 39).glyph, String("└"))
    assert_equal(canvas.get(79, 39).glyph, String("┘"))
    assert_equal(canvas.get(0, 20).glyph, String("│"))
    assert_equal(canvas.get(2, 0).glyph, String("■"))
    assert_equal(canvas.get(77, 0).glyph, String("▲"))
    assert_true(String(" TurboKod — Panels ") in _row_text(canvas, 0, 80))
    # In the panes' colors, which it surrounds, not the editor's.
    assert_equal(Int(canvas.get(0, 0).attr.bg), Int(PANE_BG))
    assert_equal(Int(canvas.get(0, 0).attr.fg), Int(PANE_FG))
    assert_equal(Int(canvas.get(40, 39).attr.bg), Int(PANE_BG))
    assert_equal(Int(canvas.get(2, 0).attr.bg), Int(PANE_BG))
    # Double lines while the window is key.
    desktop.panels_host_focused = True
    desktop.paint_panels(canvas, screen)
    assert_equal(canvas.get(0, 0).glyph, String("╔"))
    assert_equal(canvas.get(79, 20).glyph, String("║"))
    # The sides resize the window; the splitter inside still drags, in
    # the stack's own rows.
    assert_equal(
        desktop.pointer_shape_panels(Point(0, 20), screen), String("ew-resize"),
    )
    assert_equal(
        desktop.pointer_shape_panels(Point(79, 20), screen), String("ew-resize"),
    )
    assert_equal(
        desktop.pointer_shape_panels(Point(5, 15), screen), String("ns-resize"),
    )
    _ = desktop.handle_panels_event(_press(Point(5, 15)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 21)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 21)), screen)
    assert_equal(desktop.debug_pane.dock.preferred_height, 20)
    # The bottom panel rolls up onto the row above the frame's border.
    _ = desktop.handle_panels_event(_press(Point(5, 21)), screen)
    _ = desktop.handle_panels_event(_drag_to(Point(5, 38)), screen)
    _ = desktop.handle_panels_event(_release(Point(5, 38)), screen)
    assert_equal(Int(desktop.test_pane.dock.state), Int(PANEL_STATE_MINIMIZED))
    slots = desktop._panel_window_slots(screen)
    assert_equal(slots[0].rect.b.y, 38)
    assert_equal(slots[1].rect.a.y, 38)
    assert_equal(slots[1].rect.b.y, 39)
    # A window too small for a frame gets none.
    assert_false(desktop.panels_framed(Rect(0, 0, 10, 4)))


def _menu_actions(desktop: Desktop) -> List[String]:
    var out = List[String]()
    for ref menu in desktop.menu_bar.menus:
        for ref item in menu.items:
            out.append(item.action)
    return out^


def _menu_labels(desktop: Desktop) -> List[String]:
    var out = List[String]()
    for ref menu in desktop.menu_bar.menus:
        out.append(menu.label)
    return out^


def _menu_visible(desktop: Desktop, label: String) -> Bool:
    for ref menu in desktop.menu_bar.menus:
        if menu.label == label:
            return menu.visible
    return False


def test_edit_menu_shows_for_a_focused_terminal_with_no_editor() raises:
    """With no file open, Edit is hidden — unless a terminal pane has the
    keyboard: the native host mirrors only visible menus, so without Edit
    Cmd+V in the terminal typed a "v" instead of pasting."""
    var desktop = Desktop()
    build_menus(desktop, native=True)
    refresh_menu_visibility(desktop)
    assert_false(_menu_visible(desktop, String("Edit")))
    var pane = TerminalPane()
    pane.visible = True
    desktop.terminal_panes.append(pane^)
    desktop.terminal_panes[0].focused = True
    refresh_menu_visibility(desktop)
    assert_true(_menu_visible(desktop, String("Edit")))
    desktop.shutdown()


def _item_checked(desktop: Desktop, action: String) -> Bool:
    for m in range(len(desktop.menu_bar.menus)):
        for it in range(len(desktop.menu_bar.menus[m].items)):
            if desktop.menu_bar.menus[m].items[it].action == action:
                return desktop.menu_bar.menus[m].items[it].checked
    return False


def test_view_menu_checkmarks_follow_the_config_across_frames() raises:
    """The View menu's checkmarks are written only when what they show
    changes — but they still have to land on menus built after the first
    frame, and follow every later toggle."""
    var desktop = Desktop()
    var canvas = Canvas(100, 30)
    desktop.config.line_numbers = True
    desktop.paint(canvas, _SCREEN)
    build_menus(desktop, native=False)
    desktop.paint(canvas, _SCREEN)
    assert_true(_item_checked(desktop, EDITOR_TOGGLE_LINE_NUMBERS))
    desktop.config.line_numbers = False
    desktop.paint(canvas, _SCREEN)
    assert_false(_item_checked(desktop, EDITOR_TOGGLE_LINE_NUMBERS))
    desktop.config.line_numbers = True
    desktop.paint(canvas, _SCREEN)
    assert_true(_item_checked(desktop, EDITOR_TOGGLE_LINE_NUMBERS))


def test_status_bar_target_tabs_follow_the_targets() raises:
    var desktop = Desktop()
    var canvas = Canvas(100, 30)
    var target = RunTarget()
    target.name = String("app")
    desktop.targets.targets.append(target^)
    desktop.targets.active = 0
    desktop.paint(canvas, _SCREEN)
    assert_equal(len(desktop.status_bar.tabs), 1)
    assert_equal(desktop.status_bar.tabs[0].label, String("app"))
    assert_equal(desktop.status_bar.active_tab, 0)
    desktop.targets.targets[0].name = String("server")
    var t2 = RunTarget()
    t2.name = String("tests")
    desktop.targets.targets.append(t2^)
    desktop.targets.active = 1
    desktop.paint(canvas, _SCREEN)
    assert_equal(len(desktop.status_bar.tabs), 2)
    assert_equal(desktop.status_bar.tabs[0].label, String("server"))
    assert_equal(desktop.status_bar.tabs[1].label, String("tests"))
    assert_equal(desktop.status_bar.active_tab, 1)


def test_close_all_editor_windows_keeps_the_others_in_order() raises:
    var desktop = Desktop()
    desktop.windows.add(Window(String("one"), Rect(0, 1, 20, 8), List[String]()))
    desktop.windows.add(Window.editor_window(
        String("ed"), Rect(5, 2, 30, 10), String("text"),
    ))
    desktop.windows.add(Window(String("two"), Rect(10, 3, 40, 12), List[String]()))
    desktop.windows.add(Window.editor_window(
        String("ed2"), Rect(5, 2, 30, 10), String("more"),
    ))
    desktop._close_all_editor_windows()
    assert_equal(len(desktop.windows.windows), 2)
    assert_equal(desktop.windows.windows[0].title, String("one"))
    assert_equal(desktop.windows.windows[1].title, String("two"))
    assert_equal(len(desktop.windows.z_order), 2)
    assert_equal(desktop.windows.z_order[0], 0)
    assert_equal(desktop.windows.z_order[1], 1)
    # The topmost survivor, "two", has the focus.
    assert_equal(desktop.windows.focused, 1)


def test_caret_blinks_only_where_no_modal_takes_the_keys() raises:
    """``_editor_keyboard_live`` and ``_modal_owns_input`` share
    ``_input_modal_active``, each with extras of its own: an open popup
    stops both, and so does an in-grid Find dialog (one in a window of
    its own, typed beside, stops only the caret, which this doesn't
    cover)."""
    var desktop = Desktop()
    desktop.host_focused = True
    assert_true(desktop._editor_keyboard_live())
    assert_false(desktop._modal_owns_input())
    desktop.blame_popup.active = True
    assert_false(desktop._editor_keyboard_live())
    assert_true(desktop._modal_owns_input())
    desktop.blame_popup.active = False
    desktop.find_dialog.active = True
    assert_false(desktop._editor_keyboard_live())
    assert_true(desktop._modal_owns_input())
    desktop.find_dialog.active = False
    assert_true(desktop._editor_keyboard_live())


def test_debug_pane_commands_follow_the_session_state() raises:
    """The debug pane's command strip is rebuilt on a state change, not
    every tick: idle it's just Clear; a held run output adds Restart."""
    var desktop = Desktop()
    desktop.dap_tick(_SCREEN)
    assert_equal(len(desktop.debug_pane.dock.commands), 1)
    assert_equal(desktop.debug_pane.dock.commands[0].id, DEBUG_CLEAR_OUTPUT)
    desktop._run_output_held = True
    desktop.dap_tick(_SCREEN)
    assert_equal(len(desktop.debug_pane.dock.commands), 2)
    assert_equal(desktop.debug_pane.dock.commands[0].id, DEBUG_START_OR_CONTINUE)
    desktop._run_output_held = False
    desktop.dap_tick(_SCREEN)
    assert_equal(len(desktop.debug_pane.dock.commands), 1)


def test_both_frontends_share_one_menu_definition() raises:
    """The terminal and native frontends build the same menus; only the
    host-only items (New window, Float Panel, Floating git window, the
    three looks — Turbo Vision-style, macOS-style and Mac OS 9-style UI —
    and Projects as Tabs) differ. The terminal
    demo used to carry its own copy, which had silently lost the whole
    Navigation menu, Debug ▸ Test and Git ▸ Review."""
    var tui = Desktop()
    build_menus(tui, native=False)
    var native = Desktop()
    build_menus(native, native=True)
    assert_true(String("Navigation") in _menu_labels(tui))
    var tui_actions = _menu_actions(tui)
    var native_actions = _menu_actions(native)
    assert_true(TARGET_TEST in tui_actions)
    assert_true(GIT_REVIEW in tui_actions)
    assert_false(NEW_WINDOW in tui_actions)
    assert_false(VIEW_DOCK_FLOAT in tui_actions)
    assert_true(VIEW_DOCK_LEFT in tui_actions)
    assert_true(NEW_WINDOW in native_actions)
    assert_true(VIEW_DOCK_FLOAT in native_actions)
    assert_false(VIEW_NATIVE_UI in tui_actions)
    assert_true(VIEW_NATIVE_UI in native_actions)
    assert_false(VIEW_PLATINUM_UI in tui_actions)
    assert_true(VIEW_PLATINUM_UI in native_actions)
    assert_false(VIEW_CLASSIC_UI in tui_actions)
    assert_true(VIEW_CLASSIC_UI in native_actions)
    assert_false(VIEW_PROJECT_TABS in tui_actions)
    assert_true(VIEW_PROJECT_TABS in native_actions)
    # New window, Float Panel, the floating git window and its separator,
    # the three looks with theirs, and Projects as Tabs with its.
    assert_equal(len(native_actions), len(tui_actions) + 10)


def test_opening_a_picker_over_another_hands_it_the_keyboard() raises:
    """Quick Open, then Find Symbol from the native menu (AppKit sends the
    key-equivalent straight to ``dispatch_action``, skipping the modal
    routing that would otherwise swallow it). ``handle_event`` routes
    input to the first active picker, so Quick Open used to stay open
    underneath and eat every keystroke meant for Find Symbol."""
    var desktop = Desktop()
    desktop.detect_project_from(String("examples/hello.mojo"))
    _ = desktop.handle_event(Event.key_event(UInt32(ord("o")), MOD_META | MOD_SHIFT), _SCREEN)
    assert_true(desktop.quick_open.active)
    _ = desktop.dispatch_action(EDITOR_FIND_SYMBOL, _SCREEN)
    assert_false(desktop.quick_open.active)
    assert_true(desktop.find_symbol.active)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("x"))), _SCREEN)
    assert_equal(desktop.find_symbol.query.text, String("x"))


def test_a_one_off_status_message_holds_the_slot_for_a_while() raises:
    # The LSP and DAP indicators rewrite the slot every frame; they wait
    # while this says so, or an on-save result is gone before it's seen.
    var status_bar = StatusBar()
    var now = monotonic_ms()
    assert_false(status_bar.holds_message(now))
    status_bar.set_message(String("on-save: ruff exit 2"), Attr(BLACK, LIGHT_GRAY))
    assert_true(status_bar.holds_message(now))
    assert_false(status_bar.holds_message(now + 60_000))
    # An indicator's own message never holds off the next refresh.
    status_bar.set_message(
        String("LSP[python]: ready"), Attr(BLACK, LIGHT_GRAY),
        owner=String("lsp"),
    )
    assert_false(status_bar.holds_message(now))


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

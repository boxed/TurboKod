"""Dialogs, pickers and input widgets.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.canvas import Canvas, wrap_to_width
from turbokod.blame_popup import BlamePopup
from turbokod.dir_browser import DirBrowser
from turbokod.git_blame import BlameLine
from turbokod.painter import Painter
from turbokod.cell import Cell
from turbokod.colors import (
    Attr, BLACK, BLUE, CYAN, EDITOR_BG, LIGHT_GRAY, RED, STYLE_UNDERLINE, WHITE,
    YELLOW,
    default_attr
)
from turbokod.theme import Theme
from turbokod.editor import Editor
from turbokod.file_dialog import FileDialog
from turbokod.find_symbol import (
    container_matches_qualifier, enclosing_container, sanitize_symbol_query,
    _query_member, _query_qualifier, _rg_argv,
)
from turbokod.color_convert import (
    srgb_to_rgb255, rgb255_to_srgb, srgb_to_oklab, oklab_to_srgb, srgb_to_hsl,
    hsl_to_srgb, format_rgb, format_hsl, format_hex, fmt_fixed, parse_float
)
from turbokod.color_picker import (
    ColorPickerDialog, MODE_OKLAB, MODE_RGB, MODE_HSL
)
from turbokod.desktop import (
    Desktop, EDITOR_SAVE, PROJECT_FIND, _find_doc_entry_for_word
)
from turbokod.file_io import find_git_project, join_path, read_file, stat_file, write_file
from turbokod.menu import Menu, MenuBar, MenuItem
from turbokod.project import ProjectMatch, find_in_project, walk_project_files
from turbokod.find_results_pane import FindResultsPane, PANE_UI_FIND_RESULTS
from turbokod.canvas import HOST_UI
from turbokod.highlight import GrammarRegistry, Highlight
from turbokod.rg import parse_rg_row
from turbokod.project_find import _parse_rg_line, _project_find_argv, find_hit, paint_match_row
from turbokod.text_select import PaneTextSelect
from turbokod.search_options import SearchOptions
from turbokod.text_area import TextArea
from turbokod.text_field import TextField
from turbokod.quick_open import QuickOpen, quick_open_match
from turbokod.doc_store import DocEntry
from turbokod.doc_pick import DocPick
from turbokod.language_config import built_in_servers
from turbokod.list_box import ListBox
from turbokod.lsp import capture_command
from turbokod.posix import monotonic_ms
from turbokod.spell import find_misspelled_runs
from turbokod.action_editor import ActionEditor
from turbokod.project_settings import ProjectSettings
from turbokod.project_grammars import GrammarOverride
from turbokod.project_targets import ProjectTargets, RunTarget
from turbokod.string_utils import join_args, split_args
from turbokod.ui_grid import GridForm
from turbokod.config import (
    LanguageServerOverride, MIN_FONT_SIZE, OnSaveAction, TurbokodConfig
)
from turbokod.dropdown import Dropdown
from turbokod.settings import SECTION_LANGUAGES, Settings
from turbokod.json import encode_json
from turbokod.ui_tree import UINode, ui_to_json
from turbokod.events import (
    Event, KEY_BACKSPACE, KEY_DELETE, KEY_DOWN, KEY_ENTER, KEY_ESC, KEY_HOME, KEY_LEFT,
    KEY_RIGHT, KEY_TAB,
    KEY_UP, MOD_ALT, MOD_CTRL, MOD_META, MOD_NONE, MOD_SHIFT,
    MENU_HIT_OUTSIDE, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN,
    MOUSE_WHEEL_UP
)
from turbokod.geometry import Point, Rect
from turbokod.confirm_dialog import CONFIRM_DISMISSED, ConfirmDialog
from turbokod.prompt import Prompt
from turbokod.view import centered

from turbokod.buttons import (
    BUTTON_CANCELED, BUTTON_CAPTURED, BUTTON_FIRED, BUTTON_NONE, ShadowButton,
    paint_shadow_button,
)
from turbokod.dir_browser import jump_shortcuts
from turbokod.colors import GREEN

from support import (
    _canvas_row, _key, _ps_open, _spell_with_dict, _temp_path, setup_test_env,
)


def _blame_of(
    sha: String, author: String, mail: String, when: Int, timezone: String,
    summary: String,
) -> BlameLine:
    var blame = BlameLine()
    blame.sha = sha
    blame.short_sha = sha
    blame.author = author
    blame.author_mail = mail
    blame.author_time = when
    blame.author_tz = timezone
    blame.summary = summary
    return blame^


def test_blame_popup_shows_sha_author_time_and_message() raises:
    """The blame-gutter popup lays out sha, author + mail, authored time,
    then the commit message body — wrapped, blank-separated from the
    header rows, and painted inside its own box."""
    var p = BlamePopup()
    var blame = _blame_of(
        String("abcdef01"), String("Alice"), String("<alice@example.com>"),
        1700000000, String("+0000"), String("subject only"),
    )
    p.open(
        blame, String("Fix the thing\n\nBecause it was broken."),
        1700086400, Point(30, 5),
    )
    assert_true(p.active)
    var screen = Rect(0, 0, 100, 40)
    var canvas = Canvas(100, 40)
    canvas.clear(default_attr())
    p.paint(canvas, screen)
    var rect = p._rect(screen)
    # Opens below the click, snapped inside the screen.
    assert_equal(rect.a.y, 6)
    assert_true(rect.b.x <= 100)
    var head0 = _canvas_row(canvas, rect.a.y + 1, rect.a.x + 2, rect.b.x)
    assert_true(head0.startswith(String("abcdef01")))
    var head1 = _canvas_row(canvas, rect.a.y + 2, rect.a.x + 2, rect.b.x)
    assert_true(head1.startswith(String("Alice <alice@example.com>")))
    var head2 = _canvas_row(canvas, rect.a.y + 3, rect.a.x + 2, rect.b.x)
    # Author's zone, plus the relative age (1 day after the commit).
    assert_true(head2.startswith(String("2023-11-14 22:13 +0000 (1d ago)")))
    # Blank spacer, then the message body — the *full* body, not just the
    # porcelain summary.
    var body0 = _canvas_row(canvas, rect.a.y + 5, rect.a.x + 2, rect.b.x)
    assert_true(body0.startswith(String("Fix the thing")))
    var body2 = _canvas_row(canvas, rect.a.y + 7, rect.a.x + 2, rect.b.x)
    assert_true(body2.startswith(String("Because it was broken.")))
    # Any key dismisses — there's nothing to navigate.
    _ = p.handle_key(_key(KEY_DOWN))
    assert_false(p.active)


def test_blame_popup_falls_back_to_summary_and_flags_uncommitted() raises:
    """No message body (git unavailable, or the fetch failed) shows the
    porcelain subject line instead. An uncommitted line has no commit to
    describe, so the popup is the placeholder alone."""
    var p = BlamePopup()
    var blame = _blame_of(
        String("abcdef01"), String("Alice"), String(""),
        1700000000, String("+0000"), String("subject only"),
    )
    p.open(blame, String(""), 0, Point(0, 0))
    assert_equal(len(p.body_rows), 1)
    assert_equal(p.body_rows[0], String("subject only"))
    # No ``now`` reference ⇒ no relative-age suffix.
    assert_equal(p.head_rows[2], String("2023-11-14 22:13 +0000"))

    var fresh = BlameLine()
    fresh.sha = String("0000000000000000000000000000000000000000")
    fresh.short_sha = String("00000000")
    fresh.author = String("Not Committed Yet")
    p.open(fresh, String(""), 1700086400, Point(0, 0))
    assert_equal(len(p.head_rows), 1)
    assert_equal(p.head_rows[0], String("Not committed yet"))
    assert_equal(len(p.body_rows), 0)
    # A press anywhere dismisses; outside the box the host is told so.
    var screen = Rect(0, 0, 100, 40)
    assert_equal(
        p.handle_mouse(
            Event.mouse_event(Point(99, 39), MOUSE_BUTTON_LEFT, True, False),
            screen,
        ),
        MENU_HIT_OUTSIDE,
    )
    assert_false(p.active)


def test_blame_popup_caps_a_long_message() raises:
    """A long-form commit message must not grow the popup past the window —
    ``anchored_menu_rect`` can only slide a box, not shrink it. The body is
    capped and the cut is marked, and the box still fits a 24-row screen."""
    var p = BlamePopup()
    var blame = _blame_of(
        String("abcdef01"), String("Alice"), String(""),
        1700000000, String("+0000"), String("subject"),
    )
    var long_message = String("")
    for number in range(40):
        long_message += String("paragraph ") + String(number) + String("\n")
    p.open(blame, long_message, 0, Point(0, 0))
    assert_equal(len(p.body_rows), 13)
    assert_equal(p.body_rows[12], String("…"))
    var rect = p._rect(Rect(0, 0, 80, 24))
    assert_true(rect.a.y >= 0)
    assert_true(rect.height() <= 24)


def test_match_row_paints_non_ascii_as_one_cell_each() raises:
    """A result row shows ``ö`` as ``ö``, not ``??``.

    Both the Find in Project list and the docked Find Results pane paint
    through ``paint_match_row``, which laid rows down one cell per
    *byte* with everything >= 0x80 replaced by ``?``. A two-byte glyph
    therefore rendered as two question marks and shoved the rest of the
    line a column to the right — including the match highlight, which
    then landed on the wrong characters."""
    var canvas = Canvas(60, 4)
    canvas.clear(default_attr())
    var panel = Rect(0, 0, 60, 4)
    var painter = Painter(panel)
    var m = ProjectMatch(
        String("/proj/a.txt"), String("a.txt"), 3,
        String("var Rörm = 1"),
    )
    var registry = GrammarRegistry()
    var cache = List[List[Highlight]]()
    var cached = List[Bool]()
    var attr = Attr(YELLOW, EDITOR_BG)
    var hit_attr = Attr(WHITE, RED)
    var geom = paint_match_row(
        canvas, panel, painter, 1, m, False, String("Rörm"),
        attr, attr, hit_attr, hit_attr, attr, attr,
        registry, -1, 0, cache, cached, String(""), True,
    )
    # One cell per codepoint, ö included.
    var x = geom.text_x
    assert_equal(canvas.get(x + 0, 1).glyph, String("v"))
    assert_equal(canvas.get(x + 4, 1).glyph, String("R"))
    assert_equal(canvas.get(x + 5, 1).glyph, String("ö"))
    assert_equal(canvas.get(x + 6, 1).glyph, String("r"))
    assert_equal(canvas.get(x + 7, 1).glyph, String("m"))
    assert_equal(canvas.get(x + 9, 1).glyph, String("="))
    # The hit highlight covers exactly the four cells of "Rörm" — byte
    # arithmetic would have run one cell past, onto the space.
    for c in range(4, 8):
        assert_equal(Int(canvas.get(x + c, 1).attr.bg), Int(hit_attr.bg))
    assert_equal(Int(canvas.get(x + 8, 1).attr.bg), Int(attr.bg))
    # The geometry handed to the drag-selection model still speaks bytes
    # (that's what Cmd+C copies), so "Rörm" is 5 of them.
    assert_equal(geom.byte_start, 0)
    assert_equal(geom.byte_end, len(m.line_text.as_bytes()))
    registry.release()


def test_pane_selection_maps_columns_across_multibyte_glyphs() raises:
    """A drag over a row with non-ASCII selects what the pointer is on.

    ``SelectableRow`` mapped byte to column as ``text_x + (b - byte_start)``,
    so every multi-byte glyph to the left of the pointer skewed the
    result by a column and a click could land mid-sequence."""
    var selection = PaneTextSelect()
    selection.begin_frame()
    # "aöbö" — bytes 0,1..2,3,4..5 ; columns 0,1,2,3.
    selection.add_row(0, String("aöbö"), 5, 10, 0, 6, 40)
    # Column 12 is the 'b' (third glyph), which starts at byte 3.
    var p = selection.position_at(Point(12, 5))
    assert_equal(p[0], 0)
    assert_equal(p[1], 3)
    # The right half of a multi-byte glyph resolves to its start, never
    # into the middle of the sequence.
    assert_equal(selection.position_at(Point(11, 5))[1], 1)
    # Drag from the 'b' to the end selects "bö", not a byte-skewed span.
    _ = selection.handle_mouse(
        Event.mouse_event(Point(12, 5), MOUSE_BUTTON_LEFT, True, False),
    )
    _ = selection.handle_mouse(
        Event.mouse_event(Point(14, 5), MOUSE_BUTTON_LEFT, True, True),
    )
    assert_true(selection.has_selection())
    assert_equal(selection.text(), String("bö"))


def test_match_row_slides_a_long_line_to_show_the_hit() raises:
    """A hit far along a line slides into view, and the slide is
    measured in columns even when the text before it is multi-byte.

    The slide walks backwards from the hit so its cost is the pane width
    rather than the line length — these rows can be minified JS."""
    var canvas = Canvas(60, 4)
    canvas.clear(default_attr())
    var panel = Rect(0, 0, 60, 4)
    var painter = Painter(panel)
    # 100 ö (200 bytes, 100 columns) then the needle, well past the pane.
    var line = String("")
    for _ in range(100):
        line += String("ö")
    line += String("Rörm tail")
    var m = ProjectMatch(
        String("/proj/a.txt"), String("a.txt"), 1, line,
    )
    var registry = GrammarRegistry()
    var cache = List[List[Highlight]]()
    var cached = List[Bool]()
    var attr = Attr(YELLOW, EDITOR_BG)
    var hit_attr = Attr(WHITE, RED)
    var geom = paint_match_row(
        canvas, panel, painter, 1, m, False, String("Rörm"),
        attr, attr, hit_attr, hit_attr, attr, attr,
        registry, -1, 0, cache, cached, String(""), True,
    )
    # Slid: the run no longer starts at byte 0, and it starts on a
    # codepoint boundary (an even byte, since every glyph before the
    # needle is two bytes).
    assert_true(geom.byte_start > 0)
    assert_equal(geom.byte_start % 2, 0)
    # The needle is inside the painted window, and highlighted somewhere
    # on the row rather than clipped away.
    assert_true(geom.byte_start <= 200)
    assert_true(geom.byte_end >= 205)
    var found = False
    for x in range(geom.text_x, geom.clip_x):
        if canvas.get(x, 1).glyph == String("R") \
                and Int(canvas.get(x, 1).attr.bg) == Int(hit_attr.bg):
            found = True
    assert_true(found)
    registry.release()


def test_find_results_pane_multiselect() raises:
    # Build a pane with 5 results and stamp the painted geometry so
    # ``handle_mouse`` can map a click's y back to a row index (row r is
    # at y == _list_top + r when scroll is 0).
    var matches = List[ProjectMatch]()
    for number in range(5):
        matches.append(ProjectMatch(
            String("/proj/file") + String(number) + String(".txt"),
            String("file") + String(number) + String(".txt"),
            number + 1, String("hit ") + String(number),
        ))
    var pane = FindResultsPane()
    pane.load(matches^, String("hit"), String("/proj"))
    pane.focused = True
    pane._list_top = 1
    pane._list_height = 5
    var panel = Rect(0, 0, 40, 8)

    # Plain click selects exactly one row; nothing is marked yet.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 1), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 1,
        ),
        panel,
    )
    assert_equal(pane.selected, 1)
    assert_equal(pane._marked_count(), 0)

    # Cmd-click toggles individual rows into the multi-select set.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 1), MOUSE_BUTTON_LEFT, True, False, MOD_META, 1,
        ),
        panel,
    )
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 3), MOUSE_BUTTON_LEFT, True, False, MOD_META, 1,
        ),
        panel,
    )
    assert_true(pane.marked[1])
    assert_true(pane.marked[3])
    assert_equal(pane._marked_count(), 2)

    # Enter opens every marked hit (preserving order), then the queue drains.
    _ = pane.handle_key(Event.key_event(KEY_ENTER, MOD_NONE))
    var opened = pane.take_pending_opens()
    assert_equal(len(opened), 2)
    assert_equal(opened[0].line_no, 2)   # row 1 -> 1-based line 2
    assert_equal(opened[1].line_no, 4)   # row 3 -> 1-based line 4
    assert_equal(len(pane.take_pending_opens()), 0)

    # Shift-click selects a contiguous range from the anchor (row 3, set by
    # the last Cmd-click) to the clicked row 0 -> rows 0..3 marked.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 0), MOUSE_BUTTON_LEFT, True, False, MOD_SHIFT, 1,
        ),
        panel,
    )
    assert_equal(pane._marked_count(), 4)
    assert_true(pane.marked[0])
    assert_true(pane.marked[3])
    assert_false(pane.marked[4])

    # A plain click clears the multi-select set.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 2), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 1,
        ),
        panel,
    )
    assert_equal(pane._marked_count(), 0)
    assert_equal(pane.selected, 2)

    # Double-click opens just the clicked row when nothing is marked.
    _ = pane.handle_mouse(
        Event.mouse_event(
            Point(5, 1 + 2), MOUSE_BUTTON_LEFT, True, False, MOD_NONE, 2,
        ),
        panel,
    )
    var double_click = pane.take_pending_opens()
    assert_equal(len(double_click), 1)
    assert_equal(double_click[0].line_no, 3)


def test_find_results_pane_native_list() raises:
    """In the native looks the body is a ``HOST_UI`` item, described as a
    multi-select list (the line, its hit marked, ``path:line``), and the
    list's selection maps onto the pane's cursor and marks."""
    var matches = List[ProjectMatch]()
    for number in range(4):
        matches.append(ProjectMatch(
            String("/proj/f") + String(number) + String(".txt"),
            String("f") + String(number) + String(".txt"),
            number + 1, String("\t  a hit ") + String(number),
        ))
    var pane = FindResultsPane()
    pane.load(matches^, String("hit"), String("/proj"))
    var canvas = Canvas(40, 8)
    canvas.host_draws_chrome = True
    var registry = GrammarRegistry()
    pane.paint(canvas, Rect(0, 0, 40, 8), registry)
    assert_equal(len(canvas.host_items), 1)
    assert_equal(canvas.host_items[0].kind, HOST_UI)
    assert_equal(canvas.host_items[0].tag, PANE_UI_FIND_RESULTS)
    var tree = pane.ui()
    ref list_node = tree.children[0]
    assert_equal(list_node.count, 4)
    assert_equal(list_node.rows[2][0], String("a hit 2"))
    assert_equal(list_node.rows[2][1], String("f2.txt:3"))
    assert_equal(list_node.spans[2].start, 2)
    # A range from the native list marks the rows; Return opens them.
    pane.ui_set(String("results"), String("1:3"))
    assert_equal(pane.selected, 3)
    assert_equal(pane._marked_count(), 3)
    assert_equal(pane.ui().children[0].text, String("1:3"))
    pane.ui_act(String("open"))
    assert_equal(len(pane.take_pending_opens()), 3)
    # One row again: no marks, the cursor row opens.
    pane.ui_set(String("results"), String("0"))
    assert_equal(pane._marked_count(), 0)
    pane.ui_act(String("open"))
    var opened = pane.take_pending_opens()
    assert_equal(len(opened), 1)
    assert_equal(opened[0].line_no, 1)
    registry.release()

def test_find_git_project() raises:
    """Tests run from the repo root, which has a .git folder, so opening
    a file inside the repo should locate the project root."""
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    # The project root contains examples/, src/, and .git.
    var info = stat_file(join_path(root.value(), String(".git")))
    assert_true(info.ok)
    var examples = stat_file(join_path(root.value(), String("examples")))
    assert_true(examples.ok)


def test_walk_project_files_finds_known_files() raises:
    """The repo root has examples/, src/, tests/ — all should be reachable.

    ``.gitignore`` itself must be reachable (quick open lists it), but
    nothing under ``.git`` or gitignored trees like ``.pixi`` may leak."""
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    var paths = walk_project_files(root.value())
    assert_true(len(paths) > 5)
    var saw_hello = False
    var saw_test = False
    var saw_excluded_directory = False
    var saw_gitignore = False
    for ref path in paths:
        if path.endswith(String("examples/hello.mojo")):
            saw_hello = True
        if path.endswith(String("tests/support.mojo")):
            saw_test = True
        if path.endswith(String("/.gitignore")):
            saw_gitignore = True
        if String("/.git/") in path \
                or String("/.pixi/") in path:
            saw_excluded_directory = True
    assert_true(saw_hello)
    assert_true(saw_test)
    assert_true(saw_gitignore)
    assert_false(saw_excluded_directory)


def _match_keys(matches: List[ProjectMatch]) -> List[String]:
    var out = List[String]()
    for ref found in matches:
        out.append(
            found.rel + String(":") + String(found.line_no)
            + String(":") + found.line_text
        )
    return out^


def _has_key(keys: List[String], key: String) -> Bool:
    for ref current_key in keys:
        if current_key == key:
            return True
    return False


def test_find_in_project_locates_string() raises:
    """Project search returns exactly the lines that contain the needle,
    with their relative path and 1-based line number, and the Cc option
    decides whether a differently-cased line counts."""
    var root = _temp_path(String("_find_in_project"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var sub = join_path(root, String("sub"))
    _ = external_call["mkdir", Int32](
        (sub + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(
        join_path(root, String("a.txt")),
        String("alpha\nNeedle here\nneedle lower\n"),
    ))
    assert_true(write_file(
        join_path(sub, String("b.txt")), String("no match\nsay Needle\n"),
    ))
    assert_true(write_file(
        join_path(root, String("c.txt")), String("nothing\n"),
    ))

    # Default options are case-insensitive: all three spellings match.
    var loose = _match_keys(find_in_project(root, String("Needle")))
    assert_equal(len(loose), 3)
    assert_true(_has_key(loose, String("a.txt:2:Needle here")))
    assert_true(_has_key(loose, String("a.txt:3:needle lower")))
    assert_true(_has_key(loose, String("sub/b.txt:2:say Needle")))

    # Case-sensitive drops the lowercase line.
    var cs = SearchOptions(True, False, False)
    var strict = _match_keys(find_in_project(root, String("Needle"), cs))
    assert_equal(len(strict), 2)
    assert_true(_has_key(strict, String("a.txt:2:Needle here")))
    assert_true(_has_key(strict, String("sub/b.txt:2:say Needle")))

    # ... and finds nothing for a casing no line has.
    assert_equal(len(find_in_project(root, String("NEEDLE"), cs)), 0)
    assert_equal(len(find_in_project(root, String("NEEDLE"))), 3)


def test_dropdown_reserves_indent_for_checkable_items() raises:
    """A dropdown that contains any checkable item must reserve a 2-cell
    label-indent so the ``✓`` glyph slot is consistent across rows.
    ``set_item_checked`` flips state by action without disturbing the
    rest of the menu."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    items.append(MenuItem(
        String("Line Numbers"), String("view:ln"), checkable=True,
    ))
    items.append(MenuItem(
        String("Soft Wrap"), String("view:sw"), checkable=True,
    ))
    bar.add(Menu(String("View"), items^))
    bar.open_index = 0
    assert_true(bar._menu_has_marks(0))
    var dropdown = bar._dropdown_rect(80)
    var widest_label = len(String("Line Numbers").as_bytes())
    # 2 (left pad) + 2 (checkbox slot) + label + 2 (right pad)
    var expected_min_w = widest_label + 6
    assert_true(dropdown.b.x - dropdown.a.x >= expected_min_w)
    bar.set_item_checked(String("view:ln"), True)
    assert_true(bar.menus[0].items[0].checked)
    assert_false(bar.menus[0].items[1].checked)
    bar.set_item_checked(String("view:ln"), False)
    assert_false(bar.menus[0].items[0].checked)


def test_dropdown_widens_to_fit_shortcut() raises:
    """The dropdown rect must accommodate label + gap + shortcut; without
    the widening, ``Cmd+Shift+F`` would overlap the menu item label."""
    var bar = MenuBar()
    var items = List[MenuItem]()
    var save = MenuItem(String("Save"), EDITOR_SAVE)
    save.shortcut = String("Cmd+S")
    items.append(save)
    var find_item = MenuItem(String("Find in project..."), PROJECT_FIND)
    find_item.shortcut = String("Cmd+Shift+F")
    items.append(find_item)
    bar.add(Menu(String("Edit"), items^))
    bar.open_index = 0
    var dropdown = bar._dropdown_rect(80)
    var widest_label = len(String("Find in project...").as_bytes())
    var widest_shortcut = len(String("Cmd+Shift+F").as_bytes())
    # 2 (left pad) + label + 2 (gap) + shortcut + 2 (right pad)
    var expected_min_w = widest_label + widest_shortcut + 6
    assert_true(dropdown.b.x - dropdown.a.x >= expected_min_w)


def test_walk_project_files_respects_gitignore() raises:
    """A directory-only ``.gitignore`` pattern (``vendored/``) excludes the
    entire subtree from the default walk; ``respect_gitignore=False``
    reaches into it. Self-contained temp fixture — previously this test
    depended on the repo's own ``tvision/`` subtree, which broke once
    that vendored copy stopped being checked out on every dev machine.
    Use a temp dir we fully control instead."""
    var root = _temp_path(String("_walk_gitignore"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var vend = join_path(root, String("vendored"))
    _ = external_call["mkdir", Int32](
        (vend + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(
        join_path(root, String(".gitignore")), String("vendored/\n"),
    ))
    assert_true(write_file(
        join_path(root, String("kept.txt")), String("real\n"),
    ))
    assert_true(write_file(
        join_path(vend, String("buried.txt")), String("noise\n"),
    ))

    var paths = walk_project_files(root)
    var saw_vendored = False
    for ref path in paths:
        if String("/vendored/") in path:
            saw_vendored = True
            break
    assert_false(saw_vendored)

    # Without gitignore respect, the walk reaches into vendored/.
    var all_paths = walk_project_files(root, respect_gitignore=False)
    var any_vendored = False
    for ref path in all_paths:
        if String("/vendored/") in path:
            any_vendored = True
            break
    assert_true(any_vendored)


def test_walk_project_files_include_ignored_files_keeps_files_prunes_dirs() raises:
    """``include_ignored_files=True`` is the QuickOpen mode: a gitignored
    *file* like ``settings_local.py`` must appear (so users can open it),
    while a gitignored *directory* like ``node_modules`` must still be
    pruned (so its contents don't flood the picker)."""
    var root = _temp_path(String("_walk_ignored_files"))
    _ = external_call["mkdir", Int32](
        (root + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    var node_modules = join_path(root, String("node_modules"))
    _ = external_call["mkdir", Int32](
        (node_modules + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(
        join_path(root, String(".gitignore")),
        String("settings_local.py\nnode_modules\n"),
    ))
    assert_true(write_file(
        join_path(root, String("settings.py")), String("# main\n"),
    ))
    assert_true(write_file(
        join_path(root, String("settings_local.py")), String("# local\n"),
    ))
    assert_true(write_file(
        join_path(node_modules, String("dep.js")), String("// noise\n"),
    ))

    # Default strict mode: ignored file is hidden, ignored dir is pruned.
    var strict = walk_project_files(root)
    var strict_saw_local = False
    var strict_saw_node = False
    for ref highlight in strict:
        if String("settings_local.py") in highlight:
            strict_saw_local = True
        if String("/node_modules/") in highlight:
            strict_saw_node = True
    assert_false(strict_saw_local)
    assert_false(strict_saw_node)

    # Picker mode: ignored file shows up; ignored dir still pruned.
    var picker = walk_project_files(root, include_ignored_files=True)
    var picker_saw_local = False
    var picker_saw_main = False
    var picker_saw_node = False
    for ref picker_row in picker:
        if String("settings_local.py") in picker_row:
            picker_saw_local = True
        if String("/settings.py") in picker_row:
            picker_saw_main = True
        if String("/node_modules/") in picker_row:
            picker_saw_node = True
    assert_true(picker_saw_local)
    assert_true(picker_saw_main)
    assert_false(picker_saw_node)

    _ = external_call["unlink", Int32](
        (join_path(node_modules, String("dep.js")) + String("\0")).unsafe_ptr(),
    )
    _ = external_call["rmdir", Int32]((node_modules + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32](
        (join_path(root, String("settings_local.py")) + String("\0"))
        .unsafe_ptr(),
    )
    _ = external_call["unlink", Int32](
        (join_path(root, String("settings.py")) + String("\0")).unsafe_ptr(),
    )
    _ = external_call["unlink", Int32](
        (join_path(root, String(".gitignore")) + String("\0")).unsafe_ptr(),
    )
    _ = external_call["rmdir", Int32]((root + String("\0")).unsafe_ptr())


def test_walk_project_files_git_fast_path_includes_ignored_files() raises:
    """Same contract as the manual-walk test above, but through the git
    fast path (``root`` is a real checkout, so ``walk_project_files``
    shells out to ``git ls-files``). ``include_ignored_files=True`` must
    surface a file the ``.gitignore`` names explicitly while still
    pruning the contents of an ignored *directory* — previously the fast
    path dropped the flag entirely and ignored files never made the
    quick-open list on git projects."""
    var root = _temp_path(String("_walk_git_ignored"))
    var init = List[String]()
    init.append(String("git"))
    init.append(String("init"))
    init.append(String("-q"))
    init.append(root)
    var cap = capture_command(init)
    assert_equal(Int(cap.status), 0)
    var node_modules = join_path(root, String("node_modules"))
    _ = external_call["mkdir", Int32](
        (node_modules + String("\0")).unsafe_ptr(), Int32(0o755),
    )
    assert_true(write_file(
        join_path(root, String(".gitignore")),
        String("settings_local.py\nnode_modules/\n"),
    ))
    assert_true(write_file(
        join_path(root, String("settings.py")), String("# main\n"),
    ))
    assert_true(write_file(
        join_path(root, String("settings_local.py")), String("# local\n"),
    ))
    assert_true(write_file(
        join_path(node_modules, String("dep.js")), String("// noise\n"),
    ))

    # Default strict mode: ignored file hidden, ignored dir pruned.
    var strict = walk_project_files(root)
    var strict_saw_local = False
    for ref highlight in strict:
        if String("settings_local.py") in highlight:
            strict_saw_local = True
    assert_false(strict_saw_local)

    # Picker mode: ignored file shows up; ignored dir contents stay out.
    var picker = walk_project_files(root, include_ignored_files=True)
    var picker_saw_local = False
    var picker_saw_main = False
    var picker_saw_node = False
    for ref picker_row in picker:
        if String("settings_local.py") in picker_row:
            picker_saw_local = True
        if String("/settings.py") in picker_row:
            picker_saw_main = True
        if String("/node_modules/") in picker_row:
            picker_saw_node = True
    assert_true(picker_saw_local)
    assert_true(picker_saw_main)
    assert_false(picker_saw_node)

    # ``.git`` is deep — clean up with rm -rf rather than unlink/rmdir.
    var remove_args = List[String]()
    remove_args.append(String("rm"))
    remove_args.append(String("-rf"))
    remove_args.append(root)
    _ = capture_command(remove_args)


def test_settings_open_seeds_state() raises:
    """Settings opens on General, not dirty; close resets it."""
    var settings = Settings()
    settings.open(TurbokodConfig())
    assert_true(settings.active)
    assert_equal(settings.section, 0)
    assert_false(settings.dirty)
    settings.close()
    assert_false(settings.active)


def _ui_node(root: UINode, key: String) raises -> UINode:
    """The node keyed ``key`` anywhere in the tree; raises if absent."""
    var stack = List[UINode]()
    stack.append(root.copy())
    while len(stack) > 0:
        var node = stack.pop()
        if node.key == key:
            return node^
        for ref child in node.children:
            stack.append(child.copy())
    raise Error(String("no UI node keyed ") + key)


def test_settings_language_server_section_seeds_and_toggles() raises:
    """The Language Features checkboxes show the config's ``lsp_*``
    values, and toggling one flips the working copy and the checkbox and
    raises dirty so the host's persistence loop writes it back."""
    var settings = Settings()
    var c = TurbokodConfig()
    c.lsp_format_on_save = True
    c.lsp_signature_help = False
    c.lsp_inlay_hints = True
    settings.open(c)
    assert_equal(_ui_node(settings.ui(), String("ls_format_on_save")).number, 1)
    assert_equal(_ui_node(settings.ui(), String("ls_signature_help")).number, 0)
    assert_equal(_ui_node(settings.ui(), String("ls_inlay_hints")).number, 1)
    assert_false(settings.dirty)
    settings.ui_set(String("ls_inlay_hints"), String("0"))
    assert_false(settings.config.lsp_inlay_hints)
    assert_equal(_ui_node(settings.ui(), String("ls_inlay_hints")).number, 0)
    assert_true(settings.dirty)


def test_settings_grid_layout_fits_the_screen() raises:
    """Every tab, through the grid projector, stays inside the screen —
    on a roomy one, an 80x24 terminal, and filling the host's window."""
    var settings = Settings()
    var fonts: List[String] = [String("IBM VGA 8x16 (built-in)"), String("Menlo")]
    settings.open(TurbokodConfig(), String(""), String("Menlo"), fonts^)
    settings.offer_native_ui = True
    for size in [(100, 40), (80, 24)]:
        for fill in [False, True]:
            var screen = Rect(0, 0, size[0], size[1])
            var grid = GridForm()
            grid.fill = fill
            for sec in range(6):
                settings.section = sec
                var canvas = Canvas(size[0], size[1])
                canvas.clear(default_attr())
                grid.paint(settings.ui(), canvas, screen)
                var f = grid.frame()
                assert_true(f.a.x >= 0 and f.a.y >= 0)
                assert_true(f.b.x <= size[0] and f.b.y <= size[1])


def test_project_settings_on_save_empty_parks_selection_at_minus_one() raises:
    """Project Settings on-save with an empty library: selection = -1 so
    Edit / Remove skip themselves in the focus walk."""
    var ps = _ps_open(List[OnSaveAction](), List[OnSaveAction]())
    assert_true(ps.active)
    assert_equal(len(ps._on_save_union()), 0)
    assert_equal(ps.selected_on_save_action, -1)


def test_project_settings_on_save_remove_marks_dirty() raises:
    """Removing the highlighted library entry shrinks the library, raises
    ``on_save_dirty``, and moves the selection to -1 when it empties."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var ps = _ps_open(library^, List[OnSaveAction]())
    ps.selected_on_save_action = 0
    ps._on_save_remove()
    assert_equal(len(ps.library), 0)
    assert_equal(ps.selected_on_save_action, -1)
    assert_true(ps.on_save_dirty)


def test_project_settings_on_save_editor_submit_appends_new_entry() raises:
    """Add → edit fields → submit appends to the library *and* enables it
    for the project (a copy into project_actions), raising on_save_dirty."""
    var ps = _ps_open(List[OnSaveAction](), List[OnSaveAction]())
    ps.ui_act(String("on_save_add"))
    assert_true(ps.action_editor.active)
    ps.action_editor.language_id = String("python")
    ps.action_editor.ui_set(String("program"), String("/usr/bin/black"))
    ps.action_editor.ui_act(String("save"))
    ps.consume_action_editor()
    assert_false(ps.action_editor.active)
    assert_equal(len(ps.library), 1)
    assert_equal(ps.library[0].language_id, String("python"))
    assert_equal(ps.library[0].program, String("/usr/bin/black"))
    assert_equal(len(ps.project_actions), 1)
    assert_true(ps.on_save_dirty)


def test_project_settings_on_save_editor_submit_replaces_existing_entry() raises:
    """Editing a library entry replaces it in place. With frozen-snapshot
    semantics an already-enabled project copy is left untouched, so the
    edited entry surfaces as a fresh (unticked) suggestion row alongside
    the still-ticked original."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var pa = List[OnSaveAction]()
    pa.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    var ps = _ps_open(library^, pa^)
    ps.selected_on_save_action = 0
    ps.ui_act(String("on_save_edit"))
    ps.action_editor.ui_set(String("program"), String("/opt/bin/black-edge"))
    ps.action_editor.ui_act(String("save"))
    ps.consume_action_editor()
    # Library entry replaced…
    assert_equal(len(ps.library), 1)
    assert_equal(ps.library[0].program, String("/opt/bin/black-edge"))
    # …project's frozen copy untouched (still the original black)…
    assert_equal(len(ps.project_actions), 1)
    assert_equal(ps.project_actions[0].program, String("/usr/bin/black"))
    # …so the union shows both: edited library row + frozen original.
    assert_equal(len(ps._on_save_union()), 2)
    assert_true(ps.on_save_dirty)


def test_settings_save_behavior_choice() raises:
    """Saving: the choice seeds from ``auto_save``; picking Automatic
    commits it and raises dirty, and picking Manual commits that back."""
    var settings = Settings()
    settings.open(TurbokodConfig())
    assert_true(settings.config.auto_save)
    settings.close()
    var manual = TurbokodConfig()
    manual.auto_save = False
    settings.open(manual)
    settings.ui_set(String("auto_save"), String("1"))
    assert_true(settings.config.auto_save)
    assert_true(settings.dirty)
    settings.ack_dirty()
    settings.ui_set(String("auto_save"), String("0"))
    assert_false(settings.config.auto_save)


def test_settings_editor_toggles() raises:
    """The on-save checkboxes show the config's values, and each toggle
    commits the working copy and raises dirty."""
    var settings = Settings()
    var c = TurbokodConfig()
    c.trim_trailing_whitespace = False
    c.ensure_final_newline = True
    settings.open(c)
    assert_equal(
        _ui_node(settings.ui(), String("trim_trailing_whitespace")).number, 0,
    )
    assert_equal(_ui_node(settings.ui(), String("ensure_final_newline")).number, 1)
    settings.ui_set(String("trim_trailing_whitespace"), String("1"))
    assert_true(settings.config.trim_trailing_whitespace)
    assert_true(settings.dirty)
    settings.ui_set(String("ensure_final_newline"), String("0"))
    assert_false(settings.config.ensure_final_newline)


def test_settings_max_open_windows_seeds_and_edits() raises:
    """Open documents: the cap shows as digits (empty = no limit), a
    typed value keeps only its leading four digits, and the host reads it
    back through ``max_open_windows_value``."""
    var settings = Settings()
    var c = TurbokodConfig()
    c.max_open_windows = 20
    settings.open(c)
    assert_equal(settings.max_windows_text, String("20"))
    assert_equal(settings.max_open_windows_value(), 20)
    settings.close()
    c.max_open_windows = 0
    settings.open(c)
    assert_equal(len(settings.max_windows_text.as_bytes()), 0)
    assert_equal(settings.max_open_windows_value(), 0)
    settings.ui_set(String("max_open_windows"), String("5x0"))
    assert_equal(settings.max_windows_text, String("50"))
    assert_true(settings.dirty)
    settings.ui_set(String("max_open_windows"), String("123456"))
    assert_equal(settings.max_windows_text, String("1234"))
    settings.ui_set(String("comma_threshold"), String(""))
    assert_equal(settings.comma_threshold_value(), -1)


def test_settings_languages_section_seeded() raises:
    """``open`` with a language-server override rebuilds the effective
    ``languages_view`` so the table has the language's row on first
    paint, marked ``*`` as the user's change."""
    var settings = Settings()
    var argvs = List[List[String]]()
    var argv = List[String]()
    argv.append(String("custom"))
    argvs.append(argv^)
    var override = LanguageServerOverride(
        String("xyzlang"), List[String](), argvs^,
    )
    var overrides = List[LanguageServerOverride]()
    overrides.append(override^)
    var c = TurbokodConfig()
    c.language_servers = overrides^
    settings.open(c)
    # ``xyzlang`` should appear in the effective view.
    var found = False
    for ref language in settings.languages_view:
        if language.language_id == String("xyzlang"):
            found = True
            break
    assert_true(found)
    var table = _ui_node(settings.ui(), String("languages"))
    var marked = False
    for ref row in table.rows:
        if row[0] == String("xyzlang *"):
            assert_equal(row[2], String("custom"))
            marked = True
    assert_true(marked)


def test_settings_open_selects_current_language() raises:
    """When ``open`` receives the focused editor's extension, the
    Languages section must pre-select the matching row so the user
    lands on the language they're editing."""
    var settings = Settings()
    settings.open(TurbokodConfig(), String("py"))
    var selected_id = settings.languages_view[settings.selected_language].language_id
    assert_equal(selected_id, String("python"))


def test_settings_open_unknown_extension_falls_back_to_first() raises:
    """An unrecognized extension shouldn't strand the selection on
    -1 — the user can still navigate the list. Fall back to row 0."""
    var settings = Settings()
    settings.open(TurbokodConfig(), String("zzzunknownext"))
    assert_equal(settings.selected_language, 0)


def test_settings_font_rows_require_host_fonts() raises:
    """Appearance only has Font and Size when the host registered fonts
    (the native macOS frontend); the terminal owns the font otherwise."""
    var settings = Settings()
    settings.open(TurbokodConfig())
    var plain = ui_to_json(settings.ui())
    assert_false(String("\"font_larger\"") in encode_json(plain))
    settings.close()
    var fonts: List[String] = [
        String("IBM VGA 8x16 (built-in)"), String("Classic"), String("Menlo"),
    ]
    settings.open(TurbokodConfig(), String(""), String("Menlo"), fonts^)
    assert_true(String("\"font_larger\"") in encode_json(ui_to_json(settings.ui())))
    settings.ui_set(String("font"), String("0"))
    assert_equal(settings.font_choice, String("IBM VGA 8x16 (built-in)"))
    assert_true(settings.dirty)


def test_settings_font_size_steps_and_ideal() raises:
    """Smaller / Larger step from the size shown (the explicit choice, or
    the host-reported effective size when it's 0), clamp, and dirty; Ideal
    Size snaps to the host-reported design size."""
    var settings = Settings()
    var fonts: List[String] = [String("IBM VGA 8x16 (built-in)")]
    settings.open(
        TurbokodConfig(), String(""), String("IBM VGA 8x16 (built-in)"),
        fonts^, 16, 16,
    )
    settings.ui_act(String("font_larger"))
    assert_equal(settings.config.font_size, 17)
    assert_true(settings.dirty)
    settings.ack_dirty()
    settings.ui_act(String("font_ideal"))
    assert_equal(settings.config.font_size, 16)
    assert_true(settings.dirty)
    settings.ack_dirty()
    settings.config.font_size = MIN_FONT_SIZE
    settings.ui_act(String("font_smaller"))
    assert_equal(settings.config.font_size, MIN_FONT_SIZE)
    assert_false(settings.dirty)
    # No ideal reported (a vector font): Ideal Size does nothing.
    settings.update_font_info(13, 0)
    settings.config.font_size = 20
    settings.ui_act(String("font_ideal"))
    assert_equal(settings.config.font_size, 20)


def test_settings_theme_choice_commits() raises:
    var settings = Settings()
    settings.open(TurbokodConfig())
    settings.ui_set(String("theme"), String("1"))
    assert_equal(settings.config.theme, String("Turbo C++ Modern"))
    assert_true(settings.dirty)


def test_settings_language_editor_round_trip() raises:
    """Edit opens the language editor on the selected language; adding a
    server, moving it to the top and saving stores an override with that
    priority."""
    var settings = Settings()
    settings.open(TurbokodConfig(), String("py"))
    settings.ui_act(String("lang_edit"))
    assert_true(settings.language_editor.active)
    assert_true(settings.language_editor.is_built_in)
    var length = len(settings.language_editor.candidates)
    var first = settings.language_editor.candidates[0]
    settings.language_editor.ui_act(String("add"))
    settings.language_editor.ui_set(String("command"), String("mylsp --stdio"))
    assert_equal(len(settings.language_editor.candidates), length + 1)
    assert_equal(settings.language_editor.candidates[0], first)
    for _ in range(length):
        settings.language_editor.ui_act(String("up"))
    assert_equal(settings.language_editor.selected, 0)
    settings.language_editor.ui_act(String("save"))
    settings.consume_language_editor()
    assert_false(settings.language_editor.active)
    assert_true(settings.dirty)
    assert_equal(len(settings.config.language_servers), 1)
    assert_equal(settings.config.language_servers[0].argvs[0][0], String("mylsp"))
    assert_equal(settings.languages_view[settings.selected_language].language_id, String("python"))


def test_settings_remove_language_override_marks_dirty() raises:
    """Removing the override for a custom language drops it from
    ``config.language_servers``, marks ``dirty``, and rebuilds the view so
    the row disappears (since the language has no built-in fallback)."""
    var settings = Settings()
    var argvs = List[List[String]]()
    var argv = List[String]()
    argv.append(String("custom"))
    argvs.append(argv^)
    var override = LanguageServerOverride(
        String("xyzlang"), List[String](), argvs^,
    )
    var overrides = List[LanguageServerOverride]()
    overrides.append(override^)
    var c = TurbokodConfig()
    c.language_servers = overrides^
    settings.open(c)
    # Find and select the custom row.
    for language_index in range(len(settings.languages_view)):
        if settings.languages_view[language_index].language_id == String("xyzlang"):
            settings.selected_language = language_index
            break
    settings._remove_language_override()
    assert_true(settings.dirty)
    assert_equal(len(settings.config.language_servers), 0)
    for ref language in settings.languages_view:
        assert_true(language.language_id != String("xyzlang"))


def test_list_box_paint_never_overflows_bounds() raises:
    """Framework guarantee: a ``ListBox`` whose item text is wider than
    its rect must clip at the rect boundary on every side. No paint
    pixel may land outside the list's ``bounds`` — that's what saves
    the surrounding dialog chrome (frame, padding, neighbor controls)
    from being damaged by a too-long entry.

    The test paints into a canvas pre-filled with a sentinel glyph,
    runs ``ListBox.paint`` on a 6-wide × 3-tall rect surrounded by the
    sentinel, and asserts every cell outside the rect still shows the
    sentinel. The selected-row fill, the row text, and a row that
    overflows on the right are all included so the assertion covers
    every code path that writes a cell.
    """
    var canvas = Canvas(20, 7)
    var sentinel = Cell(String("·"), Attr(WHITE, BLACK), 1)
    for y in range(canvas.height):
        for x in range(canvas.width):
            canvas.set(x, y, sentinel)
    var bounds = Rect(2, 2, 8, 5)
    var items = List[String]()
    items.append(String("short"))
    items.append(String("this-is-way-too-long-for-the-list"))
    items.append(String("mid"))
    var list_box = ListBox()
    list_box.set_selected(1)
    list_box.paint(canvas, bounds, items, True, Attr(BLACK, CYAN))
    for y in range(canvas.height):
        for x in range(canvas.width):
            var inside = (
                bounds.a.x <= x and x < bounds.b.x
                and bounds.a.y <= y and y < bounds.b.y
            )
            if not inside:
                assert_equal(canvas.get(x, y).glyph, String("·"))


def test_list_box_paint_empty_hint_clipped() raises:
    """``paint_empty_hint`` writes a single line inside the list rect;
    a hint longer than the rect must still not leak into the cells on
    the right."""
    var canvas = Canvas(20, 3)
    var sentinel = Cell(String("·"), Attr(WHITE, BLACK), 1)
    for y in range(canvas.height):
        for x in range(canvas.width):
            canvas.set(x, y, sentinel)
    var bounds = Rect(4, 1, 10, 2)
    var list_box = ListBox()
    list_box.paint_empty_hint(
        canvas, bounds,
        String("hint-far-too-wide-to-fit"),
        Attr(BLUE, LIGHT_GRAY),
    )
    for y in range(canvas.height):
        for x in range(canvas.width):
            var inside = (
                bounds.a.x <= x and x < bounds.b.x
                and bounds.a.y <= y and y < bounds.b.y
            )
            if not inside:
                assert_equal(canvas.get(x, y).glyph, String("·"))


def test_list_box_mouse_wheel_clamps_to_item_count() raises:
    """Wheel-down past the last visible row must not advance the
    scroll origin past ``items - height`` — otherwise the next paint
    sees an out-of-range index and silently shows nothing."""
    var list_box = ListBox()
    var items = List[String]()
    for _ in range(5):
        items.append(String("row"))
    var bounds = Rect(0, 0, 10, 3)
    # Five wheel-downs on a 3-row view over 5 items: clamp at 2.
    var down = Event.mouse_event(Point(5, 1), MOUSE_WHEEL_DOWN, True, False)
    for _ in range(5):
        _ = list_box.handle_mouse_press(down, bounds, len(items))
    assert_equal(list_box._scroll, 2)


def test_settings_languages_list_type_to_jump() raises:
    """The Languages table is type-to-jump: a letter selects the first
    language starting with it; a ⌘ / Ctrl / Alt chord is a command, not
    typing, and leaves the selection alone; a Shift-ed capital is typing."""
    var settings = Settings()
    settings.open(TurbokodConfig())
    settings.section = SECTION_LANGUAGES
    var expected = -1
    for language_index in range(len(settings.languages_view)):
        var lid = settings.languages_view[language_index].language_id
        if len(lid.as_bytes()) > 0:
            var first = lid.as_bytes()[0]
            if first == 0x72 or first == 0x52:  # 'r' / 'R'
                expected = language_index
                break
    assert_true(expected >= 0)
    var grid = GridForm()
    var screen = Rect(0, 0, 100, 40)
    var canvas = Canvas(100, 40)
    grid.paint(settings.ui(), canvas, screen)
    grid.focus_key = String("languages")
    var before = settings.selected_language
    for mods in [MOD_META, MOD_CTRL, MOD_ALT]:
        for e in grid.handle_event(settings.ui(), _key(UInt32(ord("r")), mods), screen):
            if e.key == String("languages"):
                settings.ui_set(e.key, e.value)
    assert_equal(settings.selected_language, before)
    grid._type_ahead.reset()
    for e in grid.handle_event(settings.ui(), _key(UInt32(ord("R")), MOD_SHIFT), screen):
        settings.ui_set(e.key, e.value)
    assert_equal(settings.selected_language, expected)


def test_project_settings_on_save_table_type_to_jump() raises:
    """Type-to-jump in the Project Settings On-save table (the grid
    projector's table type-ahead): typing a letter selects the first row
    whose language starts with it; a letter matching nothing keeps it."""
    var library = List[OnSaveAction]()
    library.append(OnSaveAction(
        String("python"), String("/usr/bin/black"),
        List[String](), String(""),
    ))
    library.append(OnSaveAction(
        String("rust"), String("/usr/bin/rustfmt"),
        List[String](), String(""),
    ))
    var ps = _ps_open(library^, List[OnSaveAction]())
    var grid = GridForm()
    var screen = Rect(0, 0, 100, 40)
    var canvas = Canvas(100, 40)
    grid.paint(ps.ui(), canvas, screen)
    grid.focus_key = String("os")
    for e in grid.handle_event(ps.ui(), _key(UInt32(ord("r"))), screen):
        ps.ui_set(e.key, e.value)
    assert_equal(ps.selected_on_save_action, 1)
    grid._type_ahead.reset()
    assert_equal(len(grid.handle_event(ps.ui(), _key(UInt32(ord("z"))), screen)), 0)
    assert_equal(ps.selected_on_save_action, 1)


def test_action_editor_language_choice_has_options() raises:
    """The language choice is sourced from ``built_in_servers()``. If that
    returns nothing (the bundled languages.json not reachable from cwd),
    the user would see a one-option "(any)" choice that looks broken, so
    an empty registry falls back to a hand-picked list."""
    var ed = ActionEditor()
    ed.open(OnSaveAction(), -1)
    assert_true(len(ed.language_options()) >= 2,
        msg=String("the language choice only has the empty sentinel"))
    ed.ui_set(String("language"), String("1"))
    assert_equal(ed.language_id, ed.language_options()[1])


def test_an_argument_line_reads_back_as_the_arguments_written() raises:
    var tricky: List[String] = [
        "-k", "test one", "", "it's", "say \"hi\"", "back\\slash", "tab\there",
    ]
    assert_equal(split_args(join_args(tricky)), tricky)
    assert_equal(join_args(["python", "-m", "foo"]), String("python -m foo"))
    assert_equal(
        split_args(String("a 'b c' \"d \\\" e\"  C:\\x")),
        ["a", "b c", "d \" e", "C:\\x"],
    )


def test_editing_a_target_keeps_its_arguments() raises:
    # They went through the text field split on whitespace: renaming the
    # target turned "test one" into two arguments and dropped the empty one
    var target = RunTarget()
    target.name = String("tests")
    target.program = String("pytest")
    target.args = ["-k", "test one", ""]
    var targets = ProjectTargets()
    targets.targets.append(target^)
    var ps = ProjectSettings()
    ps.open(
        String("/tmp"), targets^, List[GrammarOverride](),
        List[OnSaveAction](), List[OnSaveAction](),
    )
    ps.ui_set(String("target_name"), String("unit tests"))
    assert_equal(ps.targets_value().targets[0].args, ["-k", "test one", ""])


def test_editing_an_on_save_action_keeps_its_arguments() raises:
    var ed = ActionEditor()
    var act = OnSaveAction()
    act.program = String("sh")
    act.args = ["-c", "black \"$FILE\""]
    ed.open(act, 0)
    assert_equal(ed.value().args, act.args)


def test_dropdown_type_to_search_jumps_to_prefix() raises:
    """Typing while a popup is open jumps the highlight to the first
    option matching the accumulated prefix. Mirrors the file-list
    behavior so the muscle memory transfers."""
    var opts = List[String]()
    opts.append(String(""))
    opts.append(String("apple"))
    opts.append(String("banana"))
    opts.append(String("blueberry"))
    opts.append(String("cherry"))
    var dd = Dropdown(opts^, 0)
    dd.open()
    assert_true(dd.type_to_search(String("b")))
    assert_equal(dd.highlight, 2)  # banana
    assert_true(dd.type_to_search(String("l")))
    assert_equal(dd.highlight, 3)  # blueberry (prefix "bl")


def test_dropdown_type_to_search_skips_empty_sentinel() raises:
    """The empty "" option (most callers prepend one as the "(none)"
    sentinel) is not a search target. A user typing 'p' wants
    "python", not the blank row at index 0."""
    var opts = List[String]()
    opts.append(String(""))
    opts.append(String("python"))
    opts.append(String("rust"))
    var dd = Dropdown(opts^, 0)
    dd.open()
    assert_true(dd.type_to_search(String("p")))
    assert_equal(dd.highlight, 1)  # python, not the empty sentinel


def test_dropdown_type_to_search_recovers_from_stale_prefix() raises:
    """When the accumulated prefix doesn't match anything, retry with
    just the new char. Otherwise typing 'b' then 'z' would silently
    do nothing — confusing, since the user clearly intends to jump
    somewhere starting with 'z'."""
    var opts = List[String]()
    opts.append(String("apple"))
    opts.append(String("banana"))
    opts.append(String("zebra"))
    var dd = Dropdown(opts^, 0)
    dd.open()
    _ = dd.type_to_search(String("b"))
    assert_equal(dd.highlight, 1)  # banana
    # 'z' makes the buffer "bz" which matches nothing — fallback to
    # the single 'z' should jump to "zebra".
    assert_true(dd.type_to_search(String("z")))
    assert_equal(dd.highlight, 2)


def test_dropdown_type_to_search_resets_on_close() raises:
    """Closing the popup discards the type-to-search prefix so the
    next open starts fresh. A stale prefix surviving across reopens
    would silently misroute the first keystroke."""
    var opts = List[String]()
    opts.append(String("apple"))
    opts.append(String("banana"))
    var dd = Dropdown(opts^, 0)
    dd.open()
    _ = dd.type_to_search(String("b"))
    assert_equal(dd._type_ahead.buf, String("b"))
    dd.close()
    assert_equal(dd._type_ahead.buf, String(""))


def test_action_editor_args_field_accepts_spaces() raises:
    """Arguments stay one free-form string while editing — trailing space
    and all — and are split only on Save, so several can be typed."""
    var ed = ActionEditor()
    ed.open(OnSaveAction(), -1)
    ed.ui_set(String("args"), String("a b "))
    assert_equal(ed.args, String("a b "))
    ed.ui_set(String("args"), String("a b c"))
    ed.ui_act(String("save"))
    assert_true(ed.submitted)
    var v = ed.value()
    assert_equal(len(v.args), 3)
    assert_equal(v.args[2], String("c"))


def test_action_editor_args_buffer_seeded_from_entry() raises:
    """Editing an existing action seeds Arguments with the space-joined
    args, so saving it unchanged doesn't drop them."""
    var args = List[String]()
    args.append(String("--quiet"))
    args.append(String("$FilePath$"))
    var existing = OnSaveAction(
        String("python"), String("/usr/bin/black"), args^, String(""),
    )
    var ed = ActionEditor()
    ed.open(existing, 0)
    assert_equal(ed.args, String("--quiet $FilePath$"))
    assert_equal(len(ed.value().args), 2)


def test_quick_open_match_rules() raises:
    """Locked-in spec: the query is split on spaces into tokens, and each
    token is then split around every ``/`` (with ``/`` kept as its own
    one-byte part). Each part must appear as a case-insensitive substring
    of the path, in order."""
    var path = String("src/turbokod/cell.mojo")
    # `k/c` → parts ["k", "/", "c"] all present as substrings in order.
    assert_true(quick_open_match(path, String("k/c")))
    # Space-separated tokens — both substrings, in order.
    assert_true(quick_open_match(path, String("k c")))
    # `k/m` → "k" (in turbokod), "/" (after turbokod), "m" (in .mojo).
    assert_true(quick_open_match(path, String("k/m")))
    # `km/` → "km" then "/". "km" is not a substring of the path.
    assert_false(quick_open_match(path, String("km/")))

    # Multi-token across other shapes:
    assert_true(quick_open_match(String("job_call"),  String("j c")))
    assert_true(quick_open_match(String("jobCall"),   String("j c")))
    # Plain substring matching — `j` then `c` are both in "jack", in order.
    assert_true(quick_open_match(String("jack"),      String("j c")))

    # Empty query matches everything; tokens must keep their order.
    assert_true(quick_open_match(path, String("")))
    assert_false(quick_open_match(String("cell mojo"), String("mojo cell")))


def test_quick_open_match_case_and_separator_shapes() raises:
    # Case-insensitive substring matching across mixed case.
    assert_true(quick_open_match(String("HelloWorld"), String("h w")))
    assert_true(quick_open_match(String("Helloworld"), String("h")))
    # Substrings can sit on either side of any separator byte.
    assert_true(quick_open_match(String("foo-bar.baz"), String("f b b")))
    # Path-segment boundaries via slashes — each token a substring in order.
    assert_true(quick_open_match(String("a/b/c"), String("a b c")))


def test_quick_open_slash_in_query_requires_directory_separator() raises:
    """A space-separated query like ``foo bar`` matches when both ``foo``
    and ``bar`` appear as substrings of the path, in that order. A slash
    in the query — ``foo/bar`` — works the same way, except the slash
    itself is also a required substring between the two parts: it is
    equivalent to the three-part query ``foo`` / ``/`` / ``bar``, all
    matched as substrings in order. So ``foo/bar`` demands that ``foo``
    and ``bar`` straddle a real directory separator in the path.

    Worked example with ``pro/views``:

    * ``myapp/prospects/views.py`` — ``pro`` is in ``prospects``, then a
      ``/``, then ``views`` is in ``views.py``. Match.
    * ``myapp/homepage/cms/migrations/0003_snippet_preview_values.py`` —
      no segment contains ``pro`` (``preview_values`` has ``p``, ``r``,
      ``v``, ``i``, ``e``, ``w``, ``s`` only as a *subsequence*, not a
      contiguous substring; the literal text ``pro`` is absent), so the
      first part already fails. No match.
    """
    assert_true(quick_open_match(
        String("myapp/prospects/views.py"), String("pro/views"),
    ))
    assert_false(quick_open_match(
        String("myapp/homepage/cms/migrations/0003_snippet_preview_values.py"),
        String("pro/views"),
    ))


def test_quick_open_filters_as_you_type() raises:
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    var quick_open = QuickOpen()
    quick_open.open(root.value())
    assert_true(quick_open.active)
    # QuickOpen.open is async on git projects — it spawns ``git ls-files``
    # and the entries fill in via subsequent ``tick()`` calls (Desktop
    # pumps these every frame). Drive the same loop here, capped so a
    # silent indexer can't hang the test. ~5 s budget is comfortable for
    # any normal repo (~100 ms for this one).
    var deadline = monotonic_ms() + 5000
    while quick_open.indexing and monotonic_ms() < deadline:
        quick_open.tick()
        _ = external_call["usleep", Int32](Int32(5000))   # 5 ms
    var initial_count = len(quick_open.matched)
    assert_true(initial_count > 5)
    # Typing narrows the match list.
    quick_open.query.set_text(String("editor"))
    quick_open._refilter()
    assert_true(len(quick_open.matched) > 0)
    assert_true(len(quick_open.matched) < initial_count)
    var editor_row = -1
    for matched_item_index in range(len(quick_open.matched)):
        if quick_open.entries[quick_open.matched[matched_item_index]] == String("src/turbokod/editor.mojo"):
            editor_row = matched_item_index
            break
    assert_true(editor_row >= 0)
    # Submitting it gives the absolute path under the root.
    quick_open.select(editor_row, editor_row)
    quick_open.submit()
    assert_true(quick_open.submitted)
    assert_equal(
        quick_open.selected_path,
        join_path(root.value(), String("src/turbokod/editor.mojo")),
    )


def test_quick_open_preserves_query_across_close_and_reopen() raises:
    """``close()`` (whether triggered by ESC or by Desktop after submit)
    should stash the current query so the *next* ``open()`` restores it
    select-all'd. That way the user reopens to the same filter and can
    either keep going or replace it with the first keystroke."""
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    var quick_open = QuickOpen()
    quick_open.open(root.value())
    quick_open.query.set_text(String("editor"))
    quick_open._refilter()
    # Simulate "user picked a file" — same path Desktop runs after Enter.
    quick_open.close()
    assert_false(quick_open.active)
    # Reopen: the query and its filtered selection should come back.
    quick_open.open(root.value())
    assert_equal(quick_open.query.text, String("editor"))
    # Restored text is selected so the next keystroke replaces it.
    assert_equal(quick_open.query.anchor, 0)
    assert_equal(quick_open.query.cursor, len(quick_open.query.text.as_bytes()))
    # Drain the indexer so we can confirm the restored query actually
    # filters the freshly-indexed list (not just that the field text
    # came back).
    var deadline = monotonic_ms() + 5000
    while quick_open.indexing and monotonic_ms() < deadline:
        quick_open.tick()
        _ = external_call["usleep", Int32](Int32(5000))   # 5 ms
    quick_open._refilter()
    assert_true(len(quick_open.matched) > 0)
    var found_editor_module = False
    for ref matched_item in quick_open.matched:
        if quick_open.entries[matched_item] == String("src/turbokod/editor.mojo"):
            found_editor_module = True
            break
    assert_true(found_editor_module)


def test_quick_open_preserves_selection_across_close_and_reopen() raises:
    """The cursor row should come back on the
    next ``open()``, scoped to the same project root. Tracks against
    saved indices clamped into the current matched length, so a project
    where the file list grew slightly still lands close to where the
    user was."""
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    var quick_open = QuickOpen()
    quick_open.open(root.value())
    var deadline = monotonic_ms() + 5000
    while quick_open.indexing and monotonic_ms() < deadline:
        quick_open.tick()
        _ = external_call["usleep", Int32](Int32(5000))   # 5 ms
    assert_true(len(quick_open.matched) > 20)
    # User cursors down, then closes.
    quick_open.selected = 17
    quick_open.anchor = 17
    quick_open.close()
    # Reopen the same project — the selection should restore.
    quick_open.open(root.value())
    var deadline2 = monotonic_ms() + 5000
    while quick_open.indexing and monotonic_ms() < deadline2:
        quick_open.tick()
        _ = external_call["usleep", Int32](Int32(5000))   # 5 ms
    assert_equal(quick_open.selected, 17)
    # Selecting a row ends "restore mode" so the next tick (were one to
    # fire) wouldn't snap back to the saved row.
    quick_open.select(18, 18)
    assert_equal(quick_open.selected, 18)
    assert_false(quick_open._pending_restore)


def test_quick_open_resets_saved_state_when_project_root_changes() raises:
    """Saved indices belong to the previous tree; carrying them into a
    different project would land the cursor on an unrelated file. The
    query is remembered per project, so it comes back with its project."""
    var root_a = find_git_project(String("examples/hello.mojo"))
    assert_true(root_a)
    var quick_open = QuickOpen()
    quick_open.open(root_a.value())
    quick_open.query.set_text(String("editor"))
    quick_open._refilter()
    quick_open.selected = 12
    quick_open.close()
    # A different root invalidates the saved selection, and has a
    # query of its own (none yet).
    quick_open.open(String("/tmp"))
    assert_equal(quick_open.query.text, String(""))
    assert_equal(quick_open.selected, 0)
    quick_open.close()
    # Back in the first project: its query, fully selected.
    quick_open.open(root_a.value())
    assert_equal(quick_open.query.text, String("editor"))
    assert_equal(quick_open.query.anchor, 0)
    assert_equal(quick_open.query.cursor, len(quick_open.query.text.as_bytes()))
    quick_open.close()


def test_quick_open_range_selection_submits_every_row() raises:
    """``select(index, anchor)`` selects rows ``anchor..index``; submitting
    opens all of them in row order with the cursor row exposed as
    ``selected_path``. A single-row select collapses the range."""
    var root = find_git_project(String("examples/hello.mojo"))
    assert_true(root)
    var quick_open = QuickOpen()
    quick_open.open(root.value())
    var deadline = monotonic_ms() + 5000
    while quick_open.indexing and monotonic_ms() < deadline:
        quick_open.tick()
        _ = external_call["usleep", Int32](Int32(5000))   # 5 ms
    assert_true(len(quick_open.matched) > 3)
    quick_open.select(2, 0)
    assert_equal(quick_open.anchor, 0)
    assert_equal(quick_open.selected, 2)
    quick_open.submit()
    assert_true(quick_open.submitted)
    assert_equal(len(quick_open.selected_paths), 3)
    assert_equal(quick_open.selected_paths[0], quick_open.abs_at(quick_open.matched[0]))
    assert_equal(quick_open.selected_paths[2], quick_open.abs_at(quick_open.matched[2]))
    assert_equal(quick_open.selected_path, quick_open.abs_at(quick_open.matched[2]))
    quick_open.select(3, 3)
    quick_open.submit()
    assert_equal(len(quick_open.selected_paths), 1)
    assert_equal(quick_open.selected_paths[0], quick_open.abs_at(quick_open.matched[3]))


def test_dir_browser_long_name_does_not_overflow_listing() raises:
    """Regression: a directory entry far longer than the listing rect
    must not overwrite cells outside the rect, on any side. Drives the
    overflow with a 200-char synthetic entry — anything longer than
    the rect width would have leaked under the pre-Painter code only
    when callers forgot ``max_x``."""
    var canvas = Canvas(40, 5)
    var sentinel = Attr(BLACK, BLUE)
    canvas.fill(Rect(0, 0, 40, 5), String("·"), sentinel)
    var browser = DirBrowser(False)
    browser.entries = List[String]()
    browser.entry_is_dir = List[Bool]()
    var huge = String("")
    for _ in range(200):
        huge = huge + String("X")
    browser.entries.append(huge^)
    browser.entry_is_dir.append(False)
    browser.selected = 0
    var clip = Rect(5, 1, 15, 4)
    browser.paint(canvas, clip, True)
    # Every cell outside the clip must still be the sentinel.
    for y in range(5):
        for x in range(40):
            var inside = (
                clip.a.x <= x and x < clip.b.x
                and clip.a.y <= y and y < clip.b.y
            )
            if not inside:
                assert_equal(canvas.get(x, y).glyph, String("·"))


def test_file_dialog_lists_and_navigates() raises:
    var dialog = FileDialog()
    dialog.open(String("examples"))
    assert_true(dialog.active)
    # Should have at least ".." and a few example files.
    assert_true(len(dialog.browser.entries) >= 2)
    assert_equal(dialog.browser.entries[0], String(".."))
    # Navigate to second entry; arrow event-driven.
    _ = dialog.handle_key(Event.key_event(KEY_DOWN))
    assert_equal(dialog.browser.selected, 1)
    _ = dialog.handle_key(Event.key_event(KEY_UP))
    assert_equal(dialog.browser.selected, 0)


def test_file_dialog_selects_a_file() raises:
    var dialog = FileDialog()
    dialog.open(String("examples"))
    # Find hello.mojo in the listing and step to it.
    var target = -1
    for entry_index in range(len(dialog.browser.entries)):
        if dialog.browser.entries[entry_index] == String("hello.mojo"):
            target = entry_index
            break
    assert_true(target > 0)
    while dialog.browser.selected < target:
        _ = dialog.handle_key(Event.key_event(KEY_DOWN))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    assert_equal(dialog.selected_path, String("examples/hello.mojo"))


def test_file_dialog_mouse_click_selects() raises:
    var dialog = FileDialog()
    dialog.open(String("examples"))
    var screen = Rect(0, 0, 80, 24)
    # Geometry: width=60, height=18, x=10, y=3 → list_top=6.
    # Clicking row 7 (in-screen) maps to entry index = 0 + (7 - 6) = 1.
    _ = dialog.handle_mouse(
        Event.mouse_event(Point(20, 7), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_equal(dialog.browser.selected, 1)
    assert_false(dialog.submitted)


def test_file_dialog_double_click_opens() raises:
    var dialog = FileDialog()
    dialog.open(String("examples"))
    # Find hello.mojo, then click it twice.
    var target = -1
    for entry_index in range(len(dialog.browser.entries)):
        if dialog.browser.entries[entry_index] == String("hello.mojo"):
            target = entry_index
            break
    assert_true(target > 0)
    var screen = Rect(0, 0, 80, 24)
    var list_top = 6
    var visible_y = list_top + (target - dialog.browser.scroll)
    _ = dialog.handle_mouse(
        Event.mouse_event(Point(20, visible_y), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_equal(dialog.browser.selected, target)
    assert_false(dialog.submitted)
    _ = dialog.handle_mouse(
        Event.mouse_event(Point(20, visible_y), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_true(dialog.submitted)
    assert_equal(dialog.selected_path, String("examples/hello.mojo"))


def test_file_dialog_wheel_scrolls() raises:
    # Thirty files: more than the listing shows, so the wheel has room.
    var dir = _temp_path(String("_fd_wheel"))
    _ = capture_command([String("rm"), String("-rf"), dir])
    _ = capture_command([String("mkdir"), String("-p"), dir])
    for number in range(30):
        assert_true(write_file(dir + "/f" + String(number) + ".txt", String("")))
    var dialog = FileDialog()
    dialog.open(dir)
    var screen = Rect(0, 0, 80, 24)
    assert_equal(dialog.browser.scroll, 0)
    var down = Event.mouse_event(Point(20, 10), MOUSE_WHEEL_DOWN, True, False)
    assert_true(dialog.handle_mouse(down, screen))
    assert_equal(dialog.browser.scroll, 3)
    _ = dialog.handle_mouse(down, screen)
    assert_equal(dialog.browser.scroll, 6)
    var up = Event.mouse_event(Point(20, 10), MOUSE_WHEEL_UP, True, False)
    _ = dialog.handle_mouse(up, screen)
    assert_equal(dialog.browser.scroll, 3)
    _ = dialog.handle_mouse(up, screen)
    _ = dialog.handle_mouse(up, screen)
    assert_equal(dialog.browser.scroll, 0)              # clamped at the top
    _ = capture_command([String("rm"), String("-rf"), dir])


def test_file_dialog_directory_mode_picks_current_dir() raises:
    """``open_directory`` filters the listing to directories and sets
    up the right-aligned " Open Project " button. Clicking that
    button submits ``browser.dir`` (not a clicked entry), so the host
    can route the picked path through ``open_project``."""
    var dialog = FileDialog()
    dialog.open_directory(String("."))
    assert_true(dialog.active)
    assert_true(dialog.dirs_only)
    assert_equal(dialog.title, String(" Open Project "))
    assert_equal(dialog.browser.dir, String("."))
    # The repo root has plain files; the dirs-only filter should
    # leave only directories (plus ``..``) in the listing.
    var saw_real_entry = False
    for entry_index in range(len(dialog.browser.entries)):
        if dialog.browser.entries[entry_index] == String(".."):
            continue
        saw_real_entry = True
        assert_true(dialog.browser.entry_is_dir[entry_index])
    assert_true(saw_real_entry)
    # Geometry: width=60, height=18, dialog at x=10 / y=3 (centered in
    # 80×24). Buttons row at y=18; " Open Project " is 14-wide, so the
    # button face starts at x = (b.x - 1) - 14 = 55.
    var screen = Rect(0, 0, 80, 24)
    # Press on the button face — captures the click.
    _ = dialog.handle_mouse(
        Event.mouse_event(Point(56, 18), MOUSE_BUTTON_LEFT, True, False),
        screen,
    )
    assert_false(dialog.submitted)
    # Release inside the same button fires it; ``selected_path`` must
    # be the *current dir*, not whatever happened to be highlighted.
    _ = dialog.handle_mouse(
        Event.mouse_event(Point(56, 18), MOUSE_BUTTON_LEFT, False, False),
        screen,
    )
    assert_true(dialog.submitted)
    assert_equal(dialog.selected_path, String("."))


def test_file_dialog_directory_mode_enter_does_not_submit() raises:
    """In dirs-only mode every entry is navigable, so Enter on a
    directory descends rather than submitting. Submission goes
    exclusively through the Open button — otherwise the user could
    never browse past their starting directory."""
    var dialog = FileDialog()
    dialog.open_directory(String("."))
    # Step the selection off ``..`` and onto the first real directory,
    # then press Enter. The dialog should descend (browser.dir
    # changes) without flipping ``submitted``.
    _ = dialog.handle_key(Event.key_event(KEY_DOWN))
    var initial_dir = dialog.browser.dir
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_false(dialog.submitted)
    assert_true(dialog.browser.dir != initial_dir)


def test_color_convert_roundtrips() raises:
    """OkLab and HSL must round-trip an 8-bit color back to the same 8-bit
    color (the picker leans on this for non-destructive space switching)."""
    var samples = List[Tuple[Int, Int, Int]]()
    samples.append((255, 87, 51))
    samples.append((0, 0, 0))
    samples.append((255, 255, 255))
    samples.append((18, 52, 86))
    samples.append((127, 200, 9))
    for ref sample in samples:
        var s = rgb255_to_srgb(sample[0], sample[1], sample[2])
        var ok = srgb_to_oklab(s[0], s[1], s[2])
        var ok_srgb = oklab_to_srgb(ok[0], ok[1], ok[2])
        var ok_back = srgb_to_rgb255(ok_srgb[0], ok_srgb[1], ok_srgb[2])
        assert_equal(ok_back[0], sample[0])
        assert_equal(ok_back[1], sample[1])
        assert_equal(ok_back[2], sample[2])
        var hsl = srgb_to_hsl(s[0], s[1], s[2])
        var hsl_srgb = hsl_to_srgb(hsl[0], hsl[1], hsl[2])
        var hsl_back = srgb_to_rgb255(hsl_srgb[0], hsl_srgb[1], hsl_srgb[2])
        assert_equal(hsl_back[0], sample[0])
        assert_equal(hsl_back[1], sample[1])
        assert_equal(hsl_back[2], sample[2])


def test_color_convert_formatting() raises:
    """Literal formatters produce CSS syntax with the expected precision."""
    assert_equal(fmt_fixed(0.6279999, 3), String("0.628"))
    assert_equal(fmt_fixed(11.0, 0), String("11"))
    assert_equal(fmt_fixed(-0.0021, 3), String("-0.002"))
    assert_equal(format_rgb(255, 87, 51), String("rgb(255, 87, 51)"))
    assert_equal(format_hex(255, 87, 51), String("#ff5733"))
    assert_equal(format_hsl(11.0, 100.0, 60.0), String("hsl(11, 100%, 60%)"))
    # parse_float accepts clean numbers, rejects junk.
    assert_true(Bool(parse_float(String("0.42"))))
    assert_true(Bool(parse_float(String("-3"))))
    assert_false(Bool(parse_float(String("abc"))))
    assert_false(Bool(parse_float(String(""))))
    assert_false(Bool(parse_float(String("1.2.3"))))


def test_color_picker_opens_in_oklab() raises:
    """The picker defaults to the OkLab space and seeds its channels from
    the swatch color (focus starts on the first channel)."""
    var dialog = ColorPickerDialog()
    dialog.open(0xFF5733)
    assert_true(dialog.active)
    assert_equal(dialog.mode, MODE_OKLAB)
    assert_equal(dialog.focus, 1)
    # The formatted literal is #FF5733 as an oklab() call.
    assert_equal(dialog._format_current(), String("oklab(0.680 0.175 0.116)"))


def test_color_picker_mode_switch_preserves_color() raises:
    """Cycling the color space must keep the on-screen color identical —
    only its representation changes. Switching OkLab→RGB then applying
    yields the original 8-bit color."""
    var dialog = ColorPickerDialog()
    dialog.open(0xFF5733)
    dialog._set_mode(MODE_RGB)
    assert_equal(dialog.mode, MODE_RGB)
    assert_equal(dialog._format_current(), String("rgb(255, 87, 51)"))
    dialog._set_mode(MODE_HSL)
    # Back through HSL and on to apply still round-trips the color.
    var srgb = dialog._current_srgb()
    var rgb = srgb_to_rgb255(srgb[0], srgb[1], srgb[2])
    assert_equal(rgb[0], 255)
    assert_equal(rgb[1], 87)
    assert_equal(rgb[2], 51)


def test_color_picker_text_entry_commits_value() raises:
    """Typing digits into a focused channel and pressing Enter commits the
    exact value (clamped to range)."""
    var dialog = ColorPickerDialog()
    dialog.open(0xFF5733)
    dialog._set_mode(MODE_RGB)
    dialog.focus = 1  # R channel
    # Type "100" then Enter.
    _ = dialog.handle_key(Event.key_event(UInt32(ord("1"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("0"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("0"))))
    assert_true(dialog.editing)
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_false(dialog.editing)
    assert_equal(Int(dialog.chan[0] + 0.5), 100)
    # Over-range entry clamps to the channel max (255 for RGB).
    _ = dialog.handle_key(Event.key_event(UInt32(ord("9"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("9"))))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("9"))))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_equal(Int(dialog.chan[0] + 0.5), 255)


def test_color_picker_apply_and_cancel() raises:
    """Enter applies (accepted + result_text set); Esc cancels (not
    accepted)."""
    var dialog = ColorPickerDialog()
    dialog.open(0xFF5733)
    dialog._set_mode(MODE_RGB)
    dialog.focus = 1
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    assert_true(dialog.accepted)
    assert_equal(dialog.result_text, String("rgb(255, 87, 51)"))
    var d2 = ColorPickerDialog()
    d2.open(0xFF5733)
    _ = d2.handle_key(Event.key_event(KEY_ESC))
    assert_true(d2.submitted)
    assert_false(d2.accepted)


def test_find_doc_entry_exact_match_wins() raises:
    """Exact name match beats both case-insensitive and suffix matches.

    Without this priority a click on ``find`` (which has a top-level
    DevDocs entry in some languages) would land on a method like
    ``str.find`` instead of the canonical entry, even though both are
    plausible — the LSP couldn't resolve, so we don't know which one
    the user meant. Exact equality is the least surprising default.
    """
    var entries = List[DocEntry]()
    entries.append(DocEntry(
        String("str.find"), String("library/str"),
        String("find"), String("Methods"),
    ))
    entries.append(DocEntry(
        String("find"), String("library/find"),
        String(""), String("Built-in Functions"),
    ))
    var index = _find_doc_entry_for_word(entries, String("find"))
    # Exact "find" should win over the suffix match on "str.find".
    assert_equal(index, 1)


def test_find_doc_entry_falls_back_to_suffix_match() raises:
    """When no entry matches the bare word, ``foo`` should still resolve
    to ``Type.foo`` so a Cmd+click on ``s.find()`` opens ``str.find``."""
    var entries = List[DocEntry]()
    entries.append(DocEntry(
        String("dict.get"), String("library/stdtypes"),
        String("dict.get"), String("Methods"),
    ))
    entries.append(DocEntry(
        String("str.find"), String("library/stdtypes"),
        String("str.find"), String("Methods"),
    ))
    var index = _find_doc_entry_for_word(entries, String("find"))
    assert_equal(index, 1)


def test_find_doc_entry_returns_minus_one_when_no_match() raises:
    var entries = List[DocEntry]()
    entries.append(DocEntry(
        String("abs"), String("library/functions"),
        String("abs"), String("Built-in Functions"),
    ))
    assert_equal(
        _find_doc_entry_for_word(entries, String("nonexistent")),
        -1,
    )
    # Empty word never matches anything.
    assert_equal(_find_doc_entry_for_word(entries, String("")), -1)


def test_find_doc_entry_case_insensitive_when_no_exact() raises:
    """CSS / HTML docs spell some entries lowercase even if the source
    site uses TitleCase; a Cmd+click that comes back empty from the
    LSP should still find the entry. Exact match would have already
    been preferred (this case has none), so case-folded match is the
    next best signal."""
    var entries = List[DocEntry]()
    entries.append(DocEntry(
        String("Display"), String("css/display"),
        String(""), String("Properties"),
    ))
    var index = _find_doc_entry_for_word(entries, String("display"))
    assert_equal(index, 0)


def _doc_entries(*names: String) -> List[DocEntry]:
    var out = List[DocEntry]()
    for name in names:
        out.append(DocEntry(
            String(name), String("lib/") + String(name), String(""), String("Fns"),
        ))
    return out^


def test_doc_pick_reopen_reuses_its_entries_and_follows_a_new_docset() raises:
    """``DocPick`` keeps a docset's entries and haystacks across ``close``
    so a reopen doesn't copy thousands of them again — but a different
    docset (or a changed one) must still be what it lists."""
    var doc_pick = DocPick()
    var py = _doc_entries(String("abs"), String("print"), String("len"))
    doc_pick.open(String("Python"), py)
    assert_equal(len(doc_pick.matched), 3)
    doc_pick.set_query(String("pri"))
    assert_equal(len(doc_pick.matched), 1)
    assert_equal(doc_pick.entries[doc_pick.matched[0]].name, String("print"))
    doc_pick.close()
    assert_false(doc_pick.active)
    # Reopen: a fresh query over the same entries.
    doc_pick.open(String("Python"), py)
    assert_true(doc_pick.active)
    assert_equal(doc_pick.query.text, String(""))
    assert_equal(len(doc_pick.matched), 3)
    doc_pick.close()
    # Another docset with as many entries: its own names.
    doc_pick.open(String("Rust"), _doc_entries(String("Vec"), String("Box"), String("Rc")))
    doc_pick.set_query(String("Box"))
    assert_equal(len(doc_pick.matched), 1)
    assert_equal(doc_pick.entries[doc_pick.matched[0]].name, String("Box"))
    doc_pick.close()
    # Same docset, reinstalled with a changed list.
    doc_pick.open(String("Rust"), _doc_entries(String("Vec"), String("Box"), String("Arc")))
    doc_pick.set_query(String("Arc"))
    assert_equal(len(doc_pick.matched), 1)


def test_prompt_wrap_short_text_stays_on_one_line() raises:
    var lines = wrap_to_width(String("Find: "), 56)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], String("Find: "))


def test_prompt_wrap_breaks_at_last_space_within_budget() raises:
    var lines = wrap_to_width(
        String("Install rust LSP? 'rustup component add rust-analyzer' (y/N): "),
        20,
    )
    # Each line ends at the last space that keeps it within 20 cells.
    # The trailing space on the original is preserved on the final
    # line — the prompt renders the input strip after that space, so
    # leaving it in the wrap output keeps inline and wrapped layouts
    # visually consistent around the input.
    assert_equal(len(lines), 4)
    assert_equal(lines[0], String("Install rust LSP?"))
    assert_equal(lines[1], String("'rustup component"))
    assert_equal(lines[2], String("add rust-analyzer'"))
    assert_equal(lines[3], String("(y/N): "))


def test_prompt_wrap_hard_breaks_an_unbreakable_word() raises:
    # No spaces — the wrapper must still chop the input into width-sized
    # chunks rather than emit one giant overflowing line.
    var lines = wrap_to_width(String("aaaaaaaaaaaaaaaaaaaa"), 6)
    assert_equal(len(lines), 4)
    assert_equal(lines[0], String("aaaaaa"))
    assert_equal(lines[1], String("aaaaaa"))
    assert_equal(lines[2], String("aaaaaa"))
    assert_equal(lines[3], String("aa"))


def test_prompt_wrap_empty_returns_empty_list() raises:
    var lines = wrap_to_width(String(""), 60)
    assert_equal(len(lines), 0)


def test_prompt_paint_clamps_long_label_inside_dialog() raises:
    """The painted cells of a long-label prompt must all live inside
    the prompt's dialog rect — nothing leaks into the surrounding
    workspace cells the way the un-clamped ``put_text`` used to."""
    var screen = Rect(0, 0, 80, 24)
    var canvas = Canvas(80, 24)
    canvas.clear(Attr(BLACK, BLUE))
    var prompt = Prompt()
    prompt.open(
        String("Install rust LSP? 'rustup component add rust-analyzer' (y/N): "),
    )
    prompt.paint(canvas, screen)
    # The dialog centers itself; the only cells whose attr changed
    # from the (BLACK, BLUE) workspace fill are inside the dialog rect
    # *or* inside the drop-shadow strip directly to its right and
    # below. Anything else is a paint leak.
    var dialog_w = 60
    var dialog_x = (80 - dialog_w) // 2
    # Walk a generous outer band around the dialog and shadow and
    # confirm the workspace fill is intact: cells outside the dialog
    # rect (and outside the 2-cell right shadow / 1-row bottom shadow)
    # must still carry the original blue background.
    for y in range(24):
        for x in range(80):
            var inside_dialog = (
                x >= dialog_x and x < dialog_x + dialog_w and y >= 8 and y < 16
            )
            var in_right_shadow = (
                x >= dialog_x + dialog_w and x < dialog_x + dialog_w + 2
                and y >= 9 and y < 16
            )
            var in_bottom_shadow = (
                x >= dialog_x + 2 and x < dialog_x + dialog_w + 2 and y == 16
            )
            if inside_dialog or in_right_shadow or in_bottom_shadow:
                continue
            var c = canvas.get(x, y)
            assert_equal(c.attr.bg, BLUE)


def _underlined_glyphs(canvas: Canvas) -> String:
    var out = String("")
    for y in range(canvas.height):
        for x in range(canvas.width):
            if (canvas.get(x, y).attr.style & STYLE_UNDERLINE) != 0:
                out += canvas.get(x, y).glyph
    return out^


def test_confirm_dialog_action_key_confirms() raises:
    """Buttons answer to the first letter of their label — the action's
    name, never Y/N."""
    var dialog = ConfirmDialog()
    dialog.open(String("Install rust LSP?"), String("Install"))
    assert_true(dialog.active)
    _ = dialog.handle_key(Event.key_event(UInt32(ord("y"))))
    assert_false(dialog.submitted)
    _ = dialog.handle_key(Event.key_event(UInt32(ord("I"))))
    assert_true(dialog.submitted)
    assert_true(dialog.confirmed)
    assert_equal(dialog.choice, 1)


def test_confirm_dialog_cancel_key_and_esc_cancel() raises:
    var dialog = ConfirmDialog()
    dialog.open(String("Install rust LSP?"), String("Install"))
    _ = dialog.handle_key(Event.key_event(UInt32(ord("c"))))
    assert_true(dialog.submitted)
    assert_false(dialog.confirmed)
    assert_equal(dialog.choice, 0)
    dialog.open(String("Install rust LSP?"), String("Install"))
    _ = dialog.handle_key(Event.key_event(KEY_ESC))
    assert_true(dialog.submitted)
    assert_false(dialog.confirmed)
    assert_equal(dialog.choice, CONFIRM_DISMISSED)


def test_confirm_dialog_enter_uses_focused_button() raises:
    """Default focus is Cancel (safer for installs); Tab moves to the
    action; Enter resolves whichever is focused."""
    var dialog = ConfirmDialog()
    dialog.open(String("Download docs?"), String("Download"))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    assert_false(dialog.confirmed)
    var d2 = ConfirmDialog()
    d2.open(String("Download docs?"), String("Download"))
    _ = d2.handle_key(Event.key_event(KEY_TAB))
    _ = d2.handle_key(Event.key_event(KEY_ENTER))
    assert_true(d2.submitted)
    assert_true(d2.confirmed)


def test_confirm_dialog_default_action_focuses_action() raises:
    var dialog = ConfirmDialog()
    dialog.open(String("Review read-only?"), String("Review"), default_action=True)
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_true(dialog.submitted)
    assert_true(dialog.confirmed)


def test_confirm_dialog_marks_keys_and_destructive_button() raises:
    """Each button's key letter is underlined, and a destructive action
    is painted red."""
    var dialog = ConfirmDialog()
    dialog.open(String("Delete 'a.txt'?"), String("Delete"), destructive=True)
    var canvas = Canvas(80, 24)
    dialog.paint(canvas, Rect(0, 0, 80, 24))
    assert_equal(_underlined_glyphs(canvas), String("CD"))
    var found_red = False
    for y in range(24):
        for x in range(80):
            if canvas.get(x, y).glyph == String("D") \
                    and canvas.get(x, y).attr.bg == RED:
                found_red = True
    assert_true(found_red)


def test_confirm_dialog_choices() raises:
    """Cancel / Delete / Save: ``choice`` is the pressed button's index;
    Left walks focus back from the default."""
    var labels = List[String]()
    labels.append(String("Cancel"))
    labels.append(String("Delete"))
    labels.append(String("Save"))
    var dialog = ConfirmDialog()
    dialog.open_choices(String("'a.txt' has unsaved changes."), labels, 2, 1)
    var canvas = Canvas(80, 24)
    dialog.paint(canvas, Rect(0, 0, 80, 24))
    assert_equal(_underlined_glyphs(canvas), String("CDS"))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_equal(dialog.choice, 2)
    assert_false(dialog.confirmed)
    dialog.open_choices(String("'a.txt' has unsaved changes."), labels, 2, 1)
    _ = dialog.handle_key(Event.key_event(KEY_LEFT))
    _ = dialog.handle_key(Event.key_event(KEY_ENTER))
    assert_equal(dialog.choice, 1)
    dialog.open_choices(String("'a.txt' has unsaved changes."), labels, 2, 1)
    _ = dialog.handle_key(Event.key_event(UInt32(ord("d"))))
    assert_equal(dialog.choice, 1)


def test_confirm_dialog_paints_inside_dialog_rect() raises:
    """Same overflow guarantee as the Prompt: a long install hint
    must stay inside the centered dialog rect (plus the drop shadow)."""
    var screen = Rect(0, 0, 80, 24)
    var canvas = Canvas(80, 24)
    canvas.clear(Attr(BLACK, BLUE))
    var dialog = ConfirmDialog()
    dialog.open(
        String("Install rust LSP? 'rustup component add rust-analyzer'"),
        String("Install"),
    )
    dialog.paint(canvas, screen)
    var dialog_w = 60
    var dialog_x = (80 - dialog_w) // 2
    # The painted area covers the dialog rect itself plus the right-edge
    # shadow column (dx + dialog_w) and the bottom-shadow row. Cells
    # outside that band must still carry the workspace fill.
    for y in range(24):
        for x in range(80):
            var c = canvas.get(x, y)
            if c.attr.bg == BLUE:
                continue
            assert_true(x >= dialog_x and x < dialog_x + dialog_w + 2)


def test_find_misspelled_runs_keeps_unicode_letters_in_word() raises:
    """``Godkänn`` (Swedish ``approve``) used to tokenize as three runs:
    ``Godk`` (4 letters, flagged), the lone ``ä`` (skipped as non-letter),
    and ``nn`` (skipped as <4). After the UTF-8 fix the whole word is
    one token and either passes (if in dict) or is flagged as a single
    region — never as ``Godk`` alone."""
    var words = List[String]()
    words.append(String("godkänn"))
    var s = _spell_with_dict(words)
    var runs = find_misspelled_runs(s, String("Godkänn"))
    assert_equal(len(runs), 0)
    # And without "godkänn" in the dictionary, the run that gets flagged
    # is the whole word — not the ASCII prefix in isolation.
    var s2 = _spell_with_dict(List[String]())
    s2.load_words(List[String]())
    # Force loaded=True so check_word actually runs.
    var seed2 = List[String]()
    seed2.append(String("hello"))
    s2.load_words(seed2)
    var runs2 = find_misspelled_runs(s2, String("Godkänn"))
    assert_equal(len(runs2), 1)
    var run_range = runs2[0]
    # 8 bytes: G o d k (1 each), ä (2: 0xC3 0xA4), n n (1 each). The run
    # covers all of them.
    assert_equal(run_range[0], 0)
    assert_equal(run_range[1], 8)


def test_find_misspelled_runs_splits_identifiers() raises:
    """Spell checking doesn't care what language the text is in:
    identifiers split at underscores, digits and camelCase, and each
    piece is checked. Pieces under 4 letters and all-caps pieces
    (acronyms, constants) are skipped."""
    var words = List[String]()
    for w in ["hello", "world", "flush", "server", "parse"]:
        words.append(String(w))
    var s = _spell_with_dict(words)
    var text = String(
        "ok URL flushHighlghts foo_helo123 world hello HTTPServer "
        "parseJSON MAX_VALUE"
    )
    var runs = find_misspelled_runs(s, text)
    var bytes = text.as_bytes()
    var got = List[String]()
    for run_index in range(len(runs)):
        got.append(String(StringSpan(unsafe_from_utf8=bytes[runs[run_index][0]:runs[run_index][1]])))
    # ``flushHighlghts`` → ``flush`` (known) + ``Highlghts`` (typo);
    # ``foo_helo123`` → ``foo`` (short) + ``helo`` (typo); ``HTTPServer``
    # → ``HTTP`` (acronym) + ``Server``; ``parseJSON`` → ``parse`` +
    # ``JSON``; ``MAX_VALUE`` is all caps.
    assert_equal(len(got), 2)
    assert_equal(got[0], String("Highlghts"))
    assert_equal(got[1], String("helo"))


def test_find_misspelled_runs_splits_quote_apostrophes() raises:
    """``f'dryft`` is a quote character followed by a word, not a
    contraction: retry each side of the apostrophe, flag only the
    piece that fails, and leave real contractions alone."""
    var words = List[String]()
    for w in ["hello", "world", "dryft", "could"]:
        words.append(String(w))
    var s = _spell_with_dict(words)
    var text = String("f'dryft couldn't f'helo")
    var runs = find_misspelled_runs(s, text)
    # ``f'dryft``: ``f`` is too short to check and ``dryft`` is known.
    # ``couldn't`` is a contraction of the known ``could``, so it passes
    # whole (split at the apostrophe, ``couldn`` would be flagged). Only
    # ``helo`` of ``f'helo`` is flagged.
    assert_equal(len(runs), 1)
    assert_equal(runs[0][0], 19)
    assert_equal(runs[0][1], 23)


def test_text_field_types_non_ascii_letters() raises:
    """A dialog input strip accepts printable non-ASCII.

    Every input field in the app is a ``TextField``, and its printable
    branch gated on ASCII only: an ``ö`` (codepoint 0xF6, which is what
    both frontends deliver) fell through unconsumed and the caller
    swallowed it — no character, no beep. So no accented letter could be
    typed into Find in Project, Save As, Go to Line, Settings, any of
    them."""
    var field = TextField()
    var r = field.handle_key(_key(UInt32(0xF6)))          # ö
    assert_true(r.consumed)
    assert_true(r.changed)
    assert_equal(field.text, String("ö"))
    # Cursor advances by the codepoint's *bytes* — ö is two.
    assert_equal(field.cursor, 2)
    # A run of them, mixed with ASCII, and one above the BMP.
    _ = field.handle_key(_key(UInt32(0x6C)))              # l
    _ = field.handle_key(_key(UInt32(0xE4)))              # ä
    _ = field.handle_key(_key(UInt32(0x1F600)))           # emoji
    assert_equal(field.text, String("ölä😀"))
    # Backspace walks whole codepoints back off the end.
    _ = field.handle_key(_key(KEY_BACKSPACE))
    assert_equal(field.text, String("ölä"))
    _ = field.handle_key(_key(KEY_BACKSPACE))
    assert_equal(field.text, String("öl"))
    # Still excluded: C1 controls, surrogates (chr() on a lone one
    # aborts the process), and the PUA block the KEY_* sentinels use.
    var before = field.text
    for bad in [UInt32(0x9F), UInt32(0xD800), UInt32(0xE000), UInt32(0xF8FF)]:
        var result = field.handle_key(_key(bad))
        assert_false(result.changed)
    assert_equal(field.text, before)


def test_text_field_word_motion_matches_the_editor() raises:
    """Alt+Left / Alt+Right in a text field stop where the editor's word
    motion does: whitespace is skipped, a run of one repeated punctuation
    character is a token of its own."""
    var field = TextField()
    field.set_text(String("a <span class=\"x"))
    field.cursor = 0
    field.anchor = 0
    var stops = List[Int]()
    for _ in range(6):
        _ = field.handle_key(_key(KEY_RIGHT, MOD_ALT))
        stops.append(field.cursor)
    assert_equal(stops[0], 1)   # a
    assert_equal(stops[1], 3)   # <
    assert_equal(stops[2], 7)   # span
    assert_equal(stops[3], 13)  # class
    assert_equal(stops[4], 14)  # =
    assert_equal(stops[5], 15)  # "
    _ = field.handle_key(_key(KEY_LEFT, MOD_ALT))
    assert_equal(field.cursor, 14)
    _ = field.handle_key(_key(KEY_LEFT, MOD_ALT))
    _ = field.handle_key(_key(KEY_LEFT, MOD_ALT))
    assert_equal(field.cursor, 8)


def test_text_field_deletes_whole_words() raises:
    """Alt (or Ctrl) + Backspace / Delete remove a word, to where the same
    modifier with Left / Right goes, as one undo step; a multi-line input
    (the Claude chat's) gets it from the field."""
    var field = TextField()
    field.set_text(String("git commit -m"))
    _ = field.handle_key(_key(KEY_BACKSPACE, MOD_ALT))
    assert_equal(field.text, String("git commit -"))
    _ = field.handle_key(_key(KEY_BACKSPACE, MOD_ALT))
    _ = field.handle_key(_key(KEY_BACKSPACE, MOD_CTRL))
    assert_equal(field.text, String("git "))
    _ = field.undo()
    assert_equal(field.text, String("git commit "))
    field.cursor = 0
    field.anchor = 0
    _ = field.handle_key(_key(KEY_DELETE, MOD_ALT))
    assert_equal(field.text, String(" commit "))
    var area = TextArea()
    area.set_text(String("first line\nsecond word"))
    _ = area.handle_key(_key(KEY_BACKSPACE, MOD_ALT))
    assert_equal(area.text(), String("first line\nsecond "))


def test_cmd_backspace_and_delete_take_the_rest_of_the_line() raises:
    """Cmd+Backspace / Cmd+Delete delete to where Cmd+Left / Right go: the
    field's start / end; in a multi-line input the row's, and at a row's
    start the line break, as plain Backspace."""
    var field = TextField()
    field.set_text(String("one two three"))
    field.cursor = 7
    field.anchor = 7
    _ = field.handle_key(_key(KEY_DELETE, MOD_META))
    assert_equal(field.text, String("one two"))
    _ = field.handle_key(_key(KEY_BACKSPACE, MOD_META))
    assert_equal(field.text, String(""))
    _ = field.undo()
    assert_equal(field.text, String("one two"))
    var area = TextArea()
    area.set_text(String("first line\nsecond line"))
    var canvas = Canvas(40, 4)
    area.paint(canvas, Rect(0, 0, 40, 4), True)  # lays out its rows
    _ = area.handle_key(_key(KEY_BACKSPACE, MOD_META))
    assert_equal(area.text(), String("first line\n"))
    _ = area.handle_key(_key(KEY_BACKSPACE, MOD_META))
    assert_equal(area.text(), String("first line"))
    _ = area.handle_key(_key(KEY_LEFT, MOD_ALT))
    _ = area.handle_key(_key(KEY_DELETE, MOD_META))
    assert_equal(area.text(), String("first "))


def test_text_field_scrolls_to_keep_cursor_visible() raises:
    """Typing past the strip width must scroll horizontally so the
    caret stays inside the strip — otherwise the user can't see what
    they're typing once the field overflows."""
    var field = TextField()
    field.set_text(String("abcdefghijklmnop"))   # 16 chars
    var canvas = Canvas(20, 1)
    var rect = Rect(0, 0, 10, 1)
    field.paint(canvas, rect, True)
    # Cursor sits at the end of the text. Strip is 10 wide, so the
    # cursor must be at the rightmost cell (col 9) and the visible
    # window must show the *trailing* 10 cells of text.
    assert_equal(canvas.get(0, 0).glyph, String("h"))   # text cell 7
    assert_equal(canvas.get(8, 0).glyph, String("p"))   # last char
    # The caret cell sits past the last char (cursor at end-of-text).
    # Just assert the field hasn't scrolled past where text is visible.
    assert_true(field._scroll > 0)
    assert_equal(field._scroll, 7)   # 16 cells - 10 width + 1 caret cell


def test_text_field_scrolls_back_when_cursor_moves_left_of_view() raises:
    """Pressing Home on an overflowed field jumps the cursor to byte
    0; the visible window must follow so the user lands on the start
    of the text rather than staring at the (now-invisible) caret."""
    var field = TextField()
    field.set_text(String("abcdefghijklmnop"))
    var canvas = Canvas(20, 1)
    var rect = Rect(0, 0, 10, 1)
    field.paint(canvas, rect, True)
    assert_true(field._scroll > 0)
    _ = field.handle_key(_key(KEY_HOME))
    field.paint(canvas, rect, True)
    assert_equal(field._scroll, 0)
    assert_equal(canvas.get(0, 0).glyph, String("a"))
    assert_equal(canvas.get(9, 0).glyph, String("j"))


def test_text_field_click_maps_to_text_byte_via_scroll() raises:
    """A click on a scrolled field must land on the codepoint that's
    *visually* under the cursor — i.e. text cell = strip cell +
    scroll. If we ignored scroll the click would always land in the
    first chunk of the text regardless of how far it had scrolled."""
    var field = TextField()
    field.set_text(String("abcdefghijklmnop"))
    var canvas = Canvas(20, 1)
    var rect = Rect(0, 0, 10, 1)
    field.paint(canvas, rect, True)
    # The strip is now scrolled (cursor at end). Click on strip cell
    # 0 (which displays text cell 7 = 'h').
    _ = field.handle_mouse(
        Event.mouse_event(Point(0, 0), MOUSE_BUTTON_LEFT, True, False),
        rect,
    )
    assert_equal(field.cursor, 7)
    # Click on strip cell 5 (text cell 12 = 'm').
    _ = field.handle_mouse(
        Event.mouse_event(Point(5, 0), MOUSE_BUTTON_LEFT, True, False),
        rect,
    )
    assert_equal(field.cursor, 12)


def test_text_field_cmd_a_selects_all() raises:
    """Cmd+A should select the entire field on macOS — the same chord
    that triggers select-all in every other native input. Without the
    MOD_META branch in ``clipboard_chord``, only Ctrl+A worked."""
    var field = TextField()
    field.set_text(String("hello"))
    # Move cursor away from end so we can assert a real selection
    # change rather than an empty one.
    _ = field.handle_key(_key(KEY_HOME))
    var r = field.handle_key(_key(UInt32(ord("a")), MOD_META))
    assert_true(r.consumed)
    assert_true(field.has_selection())
    assert_equal(field.anchor, 0)
    assert_equal(field.cursor, 5)


def test_text_field_ctrl_a_still_selects_all() raises:
    """The Cmd+A fix must not regress the existing Ctrl+A behavior —
    both modifiers map to select-all (Linux/Windows + macOS muscle
    memory)."""
    var field = TextField()
    field.set_text(String("hello"))
    _ = field.handle_key(_key(KEY_HOME))
    var r = field.handle_key(_key(UInt32(ord("a")), MOD_CTRL))
    assert_true(r.consumed)
    assert_true(field.has_selection())
    assert_equal(field.anchor, 0)
    assert_equal(field.cursor, 5)


def test_text_field_cmd_letter_does_not_insert() raises:
    """Cmd+B (or any unbound Cmd chord) used to fall through the
    modifier check and insert ``b`` as plain text — the check at the
    bottom of ``handle_key`` only excluded MOD_CTRL / MOD_ALT and
    silently ignored MOD_META. Now Cmd+letter is always consumed and
    the field stays unchanged."""
    var field = TextField()
    field.set_text(String("hi"))
    var before = field.text
    var r = field.handle_key(_key(UInt32(ord("b")), MOD_META))
    assert_true(r.consumed)
    assert_true(not r.changed)
    assert_equal(field.text, before)


def test_text_field_ctrl_letter_does_not_insert() raises:
    """Ctrl+B with no clipboard / select-all chord match should also
    leave the field untouched — same reasoning as the Cmd+letter
    case, but on Linux/Windows the modifier is Ctrl."""
    var field = TextField()
    field.set_text(String("hi"))
    var before = field.text
    var r = field.handle_key(_key(UInt32(ord("b")), MOD_CTRL))
    assert_true(r.consumed)
    assert_true(not r.changed)
    assert_equal(field.text, before)


def test_text_field_paints_visible_window_after_scroll() raises:
    """When scrolled, ``paint`` must render the slice of text starting
    at ``_scroll`` and not draw the leading characters that fall
    before the strip — otherwise the off-screen text would smear into
    the strip's left edge."""
    var field = TextField()
    field.set_text(String("0123456789ABCDEF"))
    var canvas = Canvas(20, 1)
    var rect = Rect(2, 0, 10, 1)   # 8-wide strip starting at col 2
    field.paint(canvas, rect, True)
    # Cursor at end; scroll = 16 - 8 + 1 = 9. Visible text cells are
    # [9, 17), so strip col 2 shows text cell 9 = '9', strip col 9
    # shows text cell 16 = caret-only space.
    assert_equal(canvas.get(2, 0).glyph, String("9"))
    assert_equal(canvas.get(8, 0).glyph, String("F"))
    # Outside the strip on the left: untouched (still default blank).
    assert_equal(canvas.get(0, 0).glyph, String(" "))
    assert_equal(canvas.get(1, 0).glyph, String(" "))


def test_find_symbol_query_keeps_dot() raises:
    # The dot survives sanitization so the user can type a qualified
    # ``Class.member`` query (it used to be stripped, leaving the field
    # apparently ignoring the keypress).
    assert_equal(
        sanitize_symbol_query(String("User.has_permission")),
        String("User.has_permission"),
    )
    # All other punctuation is still stripped — the member is the only
    # thing that reaches rg's regex, so the injection guard holds.
    assert_equal(
        sanitize_symbol_query(String("-User.has*()")), String("User.has"),
    )


def test_find_symbol_query_split() raises:
    # Split on the last dot: everything after is the member rg searches
    # for, everything before is the container qualifier.
    assert_equal(
        _query_member(String("User.has_permission")),
        String("has_permission"),
    )
    assert_equal(_query_qualifier(String("User.has_permission")), String("User"))
    # No dot → the whole query is the member, no qualifier.
    assert_equal(_query_member(String("has_permission")), String("has_permission"))
    assert_equal(_query_qualifier(String("has_permission")), String(""))
    # Nested qualifier splits on the *last* dot.
    assert_equal(_query_member(String("pkg.User.method")), String("method"))
    assert_equal(_query_qualifier(String("pkg.User.method")), String("pkg.User"))


def _argv_index(argv: List[String], want: String) -> Int:
    """Index of ``want`` in ``argv``, or -1. Position matters for the
    flag/value pairs, so the tests below assert on it rather than just
    membership."""
    for argument_index in range(len(argv)):
        if argv[argument_index] == want:
            return argument_index
    return -1


def test_project_find_argv_searches_dotfiles_but_not_dot_git() raises:
    # rg skips dot-prefixed files and directories unless told otherwise,
    # so without ``--hidden`` a project-wide find never looked inside
    # ``.github/``, ``.env``, ``.claude/`` … — searching a repo for a
    # workflow job name returned zero hits with the text sitting in
    # ``.github/workflows/``. ``walk_project_files`` has always included
    # dotfiles, and the two surfaces have to agree on what the project is.
    var opts = SearchOptions(False, False, False)
    var argv = _project_find_argv(
        String("/proj"), String("prod_deploy"), String(""), String(""), opts,
    )
    assert_true(_argv_index(argv, String("--hidden")) >= 0)
    # ``--hidden`` also opens up ``.git`` itself (rg 13 doesn't special-case
    # it), whose packfiles and refs are never a search target.
    var gi = _argv_index(argv, String("!.git/"))
    assert_true(gi >= 1)
    assert_equal(argv[gi - 1], String("-g"))
    # The pattern and search root stay last, behind ``--``, so a query
    # starting with ``-`` can't be read as a flag.
    assert_equal(argv[len(argv) - 1], String("/proj"))
    assert_equal(argv[len(argv) - 2], String("prod_deploy"))
    assert_equal(argv[len(argv) - 3], String("--"))


def test_a_match_in_a_file_with_a_colon_in_its_name_is_found() raises:
    # rg's ``path:line:col:`` was split at the first colon: matches in
    # ``meeting: notes.md`` were dropped, or put on the wrong file and line
    var dir = _temp_path(String("_rg_colon"))
    _ = capture_command([String("rm"), String("-rf"), dir])
    _ = capture_command([String("mkdir"), String("-p"), dir + "/v2:10"])
    assert_true(write_file(dir + "/meeting: notes.md", String("x\nhello there\n")))
    assert_true(write_file(dir + "/v2:10/a.md", String("hello\n")))
    var out = capture_command(_project_find_argv(
        dir, String("hello"), String(""), String(""), SearchOptions(False, False, False),
    )).stdout
    var found = List[String]()
    for line in out.split("\n"):
        var m = _parse_rg_line(String(line), dir)
        if m:
            found.append(m.value().rel + ":" + String(m.value().line_no))
    sort(found)
    assert_equal(found, ["meeting: notes.md:2", "v2:10/a.md:1"])
    var symbol_output = capture_command(_rg_argv(String("hello"), dir, False)).stdout
    var paths = List[String]()
    for line in symbol_output.split("\n"):
        var m = parse_rg_row(String(line))
        if m:
            paths.append(m.value()[0] + ":" + String(m.value()[1]))
    sort(paths)
    assert_equal(paths, [dir + "/meeting: notes.md:2", dir + "/v2:10/a.md:1"])
    _ = capture_command([String("rm"), String("-rf"), dir])


def test_replace_all_in_project_keeps_to_the_scope_and_globs() raises:
    # It walked the whole project: a replace narrowed to docs/*.md also
    # changed every source file
    var dir = _temp_path(String("_replace_scope"))
    _ = capture_command([String("rm"), String("-rf"), dir])
    _ = capture_command([String("mkdir"), String("-p"), dir + "/docs", dir + "/src"])
    assert_true(write_file(dir + "/docs/a.md", String("foo\n")))
    assert_true(write_file(dir + "/docs/b.txt", String("foo\n")))
    assert_true(write_file(dir + "/src/c.md", String("foo\n")))
    var desktop = Desktop()
    desktop.open_project(dir)
    desktop.project_find.open_replace(dir, String("foo"))
    desktop.project_find.set_field(String("scope"), String("docs"), 0)
    desktop.project_find.set_field(String("glob"), String("*.md"), 0)
    desktop.project_find.set_field(String("replace"), String("bar"), 0)
    desktop.project_find.replace_all_requested = True
    desktop._after_project_find(Rect(0, 0, 100, 40))
    assert_equal(read_file(dir + "/docs/a.md"), String("bar\n"))
    assert_equal(read_file(dir + "/docs/b.txt"), String("foo\n"))
    assert_equal(read_file(dir + "/src/c.md"), String("foo\n"))
    _ = capture_command([String("rm"), String("-rf"), dir])


def test_project_find_argv_maps_options_scope_and_globs() raises:
    var opts = SearchOptions(True, True, True)
    var argv = _project_find_argv(
        String("/proj"), String("x"), String("src"),
        String("*.mojo,!*_test.py"), opts,
    )
    # A scope narrows rg's root; the parse side still reports paths
    # relative to the project root.
    assert_equal(argv[len(argv) - 1], String("/proj/src"))
    # Cc / W / .* map onto explicit rg flags — regex mode means no ``-F``.
    assert_true(_argv_index(argv, String("--case-sensitive")) >= 0)
    assert_true(_argv_index(argv, String("--ignore-case")) < 0)
    assert_true(_argv_index(argv, String("--word-regexp")) >= 0)
    assert_true(_argv_index(argv, String("-F")) < 0)
    # User globs coexist with the ``.git`` exclusion: rg's override
    # matcher lets a negation win regardless of order, so an include
    # glob like ``*.mojo`` can't re-admit ``.git/**``.
    assert_true(_argv_index(argv, String("*.mojo")) >= 0)
    assert_true(_argv_index(argv, String("!*_test.py")) >= 0)
    assert_true(_argv_index(argv, String("!.git/")) >= 0)


def test_find_symbol_enclosing_container() raises:
    # ty sends no ``containerName``, so the qualifier in
    # ``Filter.related`` is matched against the enclosing class read
    # off the source instead.
    var py = String(
        "class Filter(Part):\n"          # 0
        "    x = 1\n"                    # 1
        "\n"                             # 2
        "# a column-0 comment\n"         # 3
        "    @classmethod\n"             # 4
        "    def related(cls):\n"        # 5
        "        class Inner:\n"         # 6
        "            def m(self):\n"     # 7
        "                pass\n"         # 8
        "def top():\n"                   # 9
        "    pass\n"                     # 10
    )
    assert_equal(enclosing_container(py, 5), String("Filter"))
    assert_equal(enclosing_container(py, 7), String("Filter.Inner"))
    assert_equal(enclosing_container(py, 0), String(""))
    assert_equal(enclosing_container(py, 10), String(""))
    assert_equal(enclosing_container(py, 99), String(""))
    var rs = String("pub struct Foo {\n    x: i32,\n}\nimpl<T> Bar<T> {\n    fn m() {}\n}\n")
    assert_equal(enclosing_container(rs, 1), String("Foo"))
    assert_equal(enclosing_container(rs, 4), String("Bar"))


def test_find_symbol_container_match() raises:
    # Exact and case-insensitive container hits.
    assert_true(container_matches_qualifier(String("User"), String("User")))
    assert_true(container_matches_qualifier(String("user"), String("User")))
    # Either side may spell out more of the path than the other.
    assert_true(
        container_matches_qualifier(String("mypkg.User"), String("User")),
    )
    assert_true(
        container_matches_qualifier(String("User"), String("mypkg.User")),
    )
    # A different class is rejected — this is what disambiguates
    # ``User.has_permission`` from ``Account.has_permission``.
    assert_false(container_matches_qualifier(String("Account"), String("User")))
    # Empty qualifier matches anything (the unqualified path).
    assert_true(container_matches_qualifier(String("Account"), String("")))
    # A real qualifier against a container-less symbol can't match.
    assert_false(container_matches_qualifier(String(""), String("User")))


# --- ShadowButton + DirBrowser jump buttons ------------------------------
# Merged in from the former ``tests/test_buttons.mojo``, which had been
# unbuildable (and therefore unrun) since ``targets_dialog`` was replaced by
# ``project_settings``. Its two TargetsDialog tests went with that type.

def test_shadow_button_press_captures_and_release_fires() raises:
    """A press inside the hit rect captures the mouse; a release
    inside the same rect fires. The latch clears on release."""
    var button = ShadowButton(String(" OK "), 2, 1)
    var press = Event.mouse_event(Point(3, 1), MOUSE_BUTTON_LEFT)
    assert_equal(button.handle_mouse(press), BUTTON_CAPTURED)
    assert_true(button.pressed)
    assert_true(button.pressed_inside)
    var release = Event.mouse_event(
        Point(3, 1), MOUSE_BUTTON_LEFT, pressed=False,
    )
    assert_equal(button.handle_mouse(release), BUTTON_FIRED)
    assert_false(button.pressed)


def test_shadow_button_release_outside_cancels() raises:
    """Press inside, drag outside, release: button must NOT fire.
    The state machine returns ``BUTTON_CANCELED`` so the host can
    distinguish "ran the action" from "user backed out"."""
    var button = ShadowButton(String(" OK "), 2, 1)
    var press = Event.mouse_event(Point(3, 1), MOUSE_BUTTON_LEFT)
    assert_equal(button.handle_mouse(press), BUTTON_CAPTURED)
    # Drag-motion off the button: still captured, but inside flag clears.
    var drag_off = Event.mouse_event(
        Point(50, 1), MOUSE_BUTTON_LEFT, pressed=True, motion=True,
    )
    assert_equal(button.handle_mouse(drag_off), BUTTON_CAPTURED)
    assert_true(button.pressed)
    assert_false(button.pressed_inside)
    # Release outside.
    var release_off = Event.mouse_event(
        Point(50, 1), MOUSE_BUTTON_LEFT, pressed=False,
    )
    assert_equal(button.handle_mouse(release_off), BUTTON_CANCELED)
    assert_false(button.pressed)


def test_shadow_button_drag_back_in_re_fires() raises:
    """Press, drag out, drag back in, release: must fire — matches
    native button affordance where re-entering the held button
    re-arms it for the click."""
    var button = ShadowButton(String(" OK "), 2, 1)
    _ = button.handle_mouse(Event.mouse_event(Point(3, 1), MOUSE_BUTTON_LEFT))
    _ = button.handle_mouse(Event.mouse_event(
        Point(50, 1), MOUSE_BUTTON_LEFT, pressed=True, motion=True,
    ))
    assert_false(button.pressed_inside)
    _ = button.handle_mouse(Event.mouse_event(
        Point(3, 1), MOUSE_BUTTON_LEFT, pressed=True, motion=True,
    ))
    assert_true(button.pressed_inside)
    var release = Event.mouse_event(
        Point(3, 1), MOUSE_BUTTON_LEFT, pressed=False,
    )
    assert_equal(button.handle_mouse(release), BUTTON_FIRED)


def test_shadow_button_press_outside_returns_none() raises:
    """A press that doesn't land on the button is unconsumed —
    callers can then route it elsewhere without their own
    hit-test."""
    var button = ShadowButton(String(" OK "), 2, 1)
    var press = Event.mouse_event(Point(50, 50), MOUSE_BUTTON_LEFT)
    assert_equal(button.handle_mouse(press), BUTTON_NONE)
    assert_false(button.pressed)


def test_shadow_button_motion_without_capture_returns_none() raises:
    """Drag motion when no button is captured is not ours to
    consume — must return NONE so the host can route it to e.g.
    a title-bar drag."""
    var button = ShadowButton(String(" OK "), 2, 1)
    var drag = Event.mouse_event(
        Point(3, 1), MOUSE_BUTTON_LEFT, pressed=True, motion=True,
    )
    assert_equal(button.handle_mouse(drag), BUTTON_NONE)


def test_paint_shadow_button_pressed_omits_shadow() raises:
    """When the button is captured AND the cursor is over it, the
    drop-shadow cells are overpainted with the dialog body so the
    button reads as sunken-flush."""
    var canvas = Canvas(20, 4)
    canvas.fill(Rect(0, 0, 20, 4), String(" "), Attr(BLACK, LIGHT_GRAY))
    var button = ShadowButton(String(" OK "), 2, 1)
    button.pressed = True
    button.pressed_inside = True
    paint_shadow_button(canvas, button, Attr(BLACK, GREEN), LIGHT_GRAY)
    # Face row still carries the label on green.
    assert_equal(canvas.get(3, 1).glyph, String("O"))
    assert_equal(canvas.get(3, 1).attr.bg, GREEN)
    # Shadow column overpainted to body.
    assert_equal(canvas.get(2 + 4, 1).glyph, String(" "))
    assert_equal(canvas.get(2 + 4, 1).attr.bg, LIGHT_GRAY)
    # Bottom-shadow row collapses to body cells.
    assert_equal(canvas.get(3, 2).glyph, String(" "))
    assert_equal(canvas.get(2 + 4, 2).glyph, String(" "))


def test_paint_shadow_button_dragged_off_shows_shadow_again() raises:
    """While the button is captured but the cursor has moved off
    the hit rect, the shadow returns — the user sees the click is
    armed to cancel."""
    var canvas = Canvas(20, 4)
    canvas.fill(Rect(0, 0, 20, 4), String(" "), Attr(BLACK, LIGHT_GRAY))
    var button = ShadowButton(String(" OK "), 2, 1)
    button.pressed = True
    button.pressed_inside = False  # dragged off
    paint_shadow_button(canvas, button, Attr(BLACK, GREEN), LIGHT_GRAY)
    assert_equal(canvas.get(2 + 4, 1).glyph, String("▄"))
    assert_equal(canvas.get(3, 2).glyph, String("▀"))


def test_dir_browser_jump_button_release_inside_jumps() raises:
    """Press + release inside the Root jump button must navigate
    via ``jump_to``. Press alone must not navigate (release-fire
    semantics)."""
    var browser = DirBrowser()
    var start_dir = browser.dir
    var row = Rect(2, 10, 60, 12)
    var layout = jump_shortcuts(row.a.x)
    var index = len(layout) - 1
    var b = layout[index]
    var inside = Point(b.x + 1, row.a.y)
    var press = Event.mouse_event(inside, MOUSE_BUTTON_LEFT)
    assert_true(browser.handle_jump_click(press, row))
    # Press alone hasn't navigated.
    assert_true(browser.dir == start_dir)
    var release = Event.mouse_event(
        inside, MOUSE_BUTTON_LEFT, pressed=False,
    )
    assert_true(browser.handle_jump_click(release, row))
    assert_true(browser.dir == String("/"))


def test_dir_browser_jump_button_release_outside_cancels() raises:
    """Press inside Root, release way outside — must NOT navigate."""
    var browser = DirBrowser()
    var start_dir = browser.dir
    var row = Rect(2, 10, 60, 12)
    var layout = jump_shortcuts(row.a.x)
    var index = len(layout) - 1
    var b = layout[index]
    var inside = Point(b.x + 1, row.a.y)
    _ = browser.handle_jump_click(
        Event.mouse_event(inside, MOUSE_BUTTON_LEFT), row,
    )
    # Release in a clearly-outside cell.
    var release = Event.mouse_event(
        Point(row.b.x - 1, row.a.y), MOUSE_BUTTON_LEFT, pressed=False,
    )
    _ = browser.handle_jump_click(release, row)
    assert_true(browser.dir == start_dir)


def test_find_hit_whole_word_skips_mid_word_occurrences() raises:
    """``wait`` highlighted inside ``await`` on a line rg matched only
    for its other, whole-word ``wait``."""
    var line = String("await asyncio.wait(x)")
    var n = String("wait")
    assert_equal(find_hit(line.as_bytes(), n.as_bytes(), False), 1)
    assert_equal(find_hit(line.as_bytes(), n.as_bytes(), True), 14)
    var only = String("await foo()")
    assert_equal(find_hit(only.as_bytes(), n.as_bytes(), True), -1)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

"""The editor, on the phone (docs/remote.md).

The iOS app gets a file's text from the Mac (``read``) and shows it through
the Mac's own ``Editor``: highlighted by the same grammars, wrapped by the
same rules, painted by the same ``Editor.paint``. This is that, compiled
for iOS (``scripts/build_ios_core.sh``) and reached through the flat C ABI
below. Nothing here knows about iOS: the app draws the cells it gets.

Two handles: a core (the grammar registry and the theme's palette, one for
the app) and a doc (one file's ``Editor`` and its layout at a width).
``tk_ios_doc_layout`` wraps the whole file once per width; painting a
window of it is then one ``Editor.paint`` of those rows.
"""

from std.ffi import external_call
from std.sys import size_of

from turbokod.canvas import Canvas
from turbokod.colors import Attr, BG_TRUECOLOR, FG_TRUECOLOR
from turbokod.config import WRAP_NONE
from turbokod.editor import Editor
from turbokod.events import Event, MOD_NONE, MOUSE_BUTTON_LEFT
from turbokod.geometry import Point, Rect
from turbokod.highlight import GrammarRegistry
from turbokod.spell import Speller
from turbokod.string_utils import string_from_address
from turbokod.theme import built_in_themes, default_theme_name, theme_by_name


comptime _MAX_ROWS = 400_000
"""A layout stops here: past it, the rest of a file isn't shown."""


struct Core(Movable):
    var registry: GrammarRegistry
    var speller: Speller
    var palette: List[UInt32]

    def __init__(out self):
        self.registry = GrammarRegistry()
        self.speller = Speller()
        # The Mac's default theme until a Mac (or the phone's choice) says.
        self.palette = theme_by_name(default_theme_name()).palette.copy()


struct Doc(Movable):
    var ed: Editor
    var width: Int
    """Cells per row of the layout: the asked width when wrapping, the
    longest line plus the gutters when not."""
    var row_line: List[Int]
    """The buffer line each visual row shows."""
    var row_first: List[Int]
    """The visual row where that line's first segment is."""

    def __init__(out self, var editor: Editor):
        self.ed = editor^
        self.width = 0
        self.row_line = List[Int]()
        self.row_first = List[Int]()

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass


def _core(handle: Int) -> Pointer[Core, MutUnsafeUntrackedOrigin]:
    return Pointer[Core, MutUnsafeUntrackedOrigin](unsafe_from_address=handle)


def _doc(handle: Int) -> Pointer[Doc, MutUnsafeUntrackedOrigin]:
    return Pointer[Doc, MutUnsafeUntrackedOrigin](unsafe_from_address=handle)


@export
def tk_ios_core_new() abi("C") -> Int:
    var addr = external_call["malloc", Int](size_of[Core]())
    if addr == 0:
        return 0
    _core(addr).unsafe_write(Core())
    return addr


@export
def tk_ios_core_set_palette(core: Int, rgb_ptr: Int, n: Int) abi("C"):
    """The theme's 256 colors as ``0xRRGGBB`` (the Mac's ``theme``): the
    editor paints in palette indices, resolved here."""
    if core == 0:
        return
    var p = Pointer[UInt32, MutUnsafeUntrackedOrigin](unsafe_from_address=rgb_ptr)
    for slot in range(min(n, 256)):
        _core(core)[].palette[slot] = p.unsafe_offset(slot)[]


@export
def tk_ios_theme_count() abi("C") -> Int:
    """How many themes the Mac ships (``built_in_themes``): the phone can
    draw in any of them, not only the one the Mac has picked."""
    return len(built_in_themes())


@export
def tk_ios_theme_name(index: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """Theme ``index``'s name: its length in bytes, copied to ``out_ptr``
    when it fits in ``cap``; 0 past the list."""
    var themes = built_in_themes()
    if index < 0 or index >= len(themes):
        return 0
    var bytes = themes[index].name.as_bytes()
    if len(bytes) <= cap:
        var out = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
        for offset in range(len(bytes)):
            out.unsafe_offset(offset)[] = bytes[offset]
    return len(bytes)


@export
def tk_ios_theme_palette(index: Int, out_ptr: Int) abi("C") -> Int:
    """Theme ``index``'s 256 colors as ``0xRRGGBB``, into ``out_ptr``
    (room for 256); the count written, 0 past the list."""
    var themes = built_in_themes()
    if index < 0 or index >= len(themes):
        return 0
    var out = Pointer[UInt32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    ref palette = themes[index].palette
    for slot in range(len(palette)):
        out.unsafe_offset(slot)[] = palette[slot]
    return len(palette)


@export
def tk_ios_doc_new(
    core: Int, text_ptr: Int, text_len: Int, path_ptr: Int, path_len: Int,
) abi("C") -> Int:
    """A doc for ``text``, highlighted for ``path``'s language. Takes as
    long as tokenizing the file does: call it off the main thread."""
    if core == 0:
        return 0
    var editor = Editor(string_from_address(text_ptr, text_len))
    editor.file_path = string_from_address(path_ptr, path_len)
    editor.caret_visible = False
    editor.sticky_scroll = False
    editor.minimap_visible = False
    editor.dirty = False
    ref c = _core(core)[]
    editor.flush_highlights(c.registry, c.speller)
    var addr = external_call["malloc", Int](size_of[Doc]())
    if addr == 0:
        return 0
    _doc(addr).unsafe_write(Doc(editor^))
    return addr


@export
def tk_ios_doc_no_spelling(doc: Int) abi("C"):
    """Drop the spelling overlay: a diff or a log isn't prose, and its
    paths and hashes would all be flagged."""
    if doc == 0:
        return
    ref ed = _doc(doc)[].ed
    ed.spell_highlights.clear()
    ed.spell_lines.clear()


@export
def tk_ios_doc_free(doc: Int) abi("C"):
    if doc == 0:
        return
    _doc(doc).unsafe_deinit_pointee()
    _ = external_call["free", Int](doc)


@export
def tk_ios_doc_set_view(
    doc: Int, wrap_mode: Int, line_numbers: Int, comma_threshold: Int,
    compress_kwargs: Int, indent_size: Int,
) abi("C"):
    """The Mac's view settings (``read``'s ``view``). Takes effect at the
    next ``tk_ios_doc_layout``."""
    if doc == 0:
        return
    ref ed = _doc(doc)[].ed
    ed.wrap_mode = WRAP_NONE if ed._big_buffer else wrap_mode
    ed.line_numbers = line_numbers != 0
    ed.smart_wrap_comma_threshold = comma_threshold
    ed.compress_kwargs = compress_kwargs != 0
    if indent_size > 0:
        ed.editorconfig.indent_size = indent_size


@export
def tk_ios_doc_set_cursor(doc: Int, row: Int, col: Int) abi("C"):
    """Where the Mac's cursor is, for the current-line marks."""
    if doc == 0:
        return
    ref ed = _doc(doc)[].ed
    var r = max(0, min(row, ed.buffer.line_count() - 1))
    ed.move_to(r, max(0, min(col, ed.buffer.line_length(r))), False)


@export
def tk_ios_doc_follow(
    doc: Int, anchor_row: Int, anchor_col: Int, row: Int, col: Int,
) abi("C"):
    """The Mac's selection and caret, shown: the phone follows the Mac."""
    if doc == 0:
        return
    ref ed = _doc(doc)[].ed
    var last = ed.buffer.line_count() - 1
    var ar = max(0, min(anchor_row, last))
    var r = max(0, min(row, last))
    ed.move_to(ar, max(0, min(anchor_col, ed.buffer.line_length(ar))), False)
    ed.move_to(r, max(0, min(col, ed.buffer.line_length(r))), True)
    ed.caret_visible = True


@export
def tk_ios_doc_layout(doc: Int, cols: Int) abi("C") -> Int:
    """Lay the file out ``cols`` cells wide; the number of visual rows."""
    if doc == 0:
        return 0
    ref d = _doc(doc)[]
    d.ed.scroll_y = 0
    d.ed.scroll_x = 0
    d.ed.scroll_sub = 0
    d.ed.scroll_frac = 0.0
    var g = d.ed._gutters().total() + d.ed._right_gutter()
    var content_w: Int
    if d.ed.wrap_mode == WRAP_NONE:
        content_w = max(d.ed.longest_line_width() + 1, 1)
        d.width = g + content_w
    else:
        d.width = max(cols, g + 1)
        content_w = d.width - g
    var layout = d.ed._layout_lines(_MAX_ROWS, content_w)
    d.row_line = List[Int](capacity=len(layout))
    d.row_first = List[Int](capacity=len(layout))
    var first = 0
    for segment_index in range(len(layout)):
        var line = layout[segment_index].line_index
        if segment_index == 0 or line != layout[segment_index - 1].line_index:
            first = segment_index
        d.row_line.append(line)
        d.row_first.append(first)
    return len(layout)


@export
def tk_ios_doc_width(doc: Int) abi("C") -> Int:
    """Cells per row of the last layout."""
    return _doc(doc)[].width if doc != 0 else 0


@export
def tk_ios_doc_gutter(doc: Int) abi("C") -> Int:
    """Cells the left gutter (line numbers, marks) takes on each row."""
    return _doc(doc)[].ed._gutters().total() if doc != 0 else 0


@export
def tk_ios_doc_row_of_line(doc: Int, line: Int) abi("C") -> Int:
    """The visual row of buffer line ``line``'s first segment; -1 when the
    layout doesn't reach it."""
    if doc == 0:
        return -1
    ref d = _doc(doc)[]
    for row_line_index in range(len(d.row_line)):
        if d.row_line[row_line_index] >= line:
            return d.row_first[row_line_index]
    return -1


@export
def tk_ios_doc_highlights(doc: Int) abi("C") -> Int:
    """How many highlight spans the file has: 0 means its language has no
    grammar here, or the grammar didn't load."""
    return len(_doc(doc)[].ed.highlights) if doc != 0 else 0


@export
def tk_ios_doc_line_of_row(doc: Int, row: Int) abi("C") -> Int:
    """The buffer line visual row ``row`` shows; -1 past the layout."""
    if doc == 0:
        return -1
    ref d = _doc(doc)[]
    if row < 0 or row >= len(d.row_line):
        return -1
    return d.row_line[row]


@export
def tk_ios_doc_mouse(doc: Int, row: Int, x: Int, phase: Int) abi("C") -> Int:
    """A touch at visual row ``row``, cell ``x``, as the editor's own left
    button: ``phase`` 0 press, 1 drag, 2 release. Selecting is
    ``Editor.handle_mouse``'s, so it acts as on the Mac: presses in quick
    succession on one cell are a double click (a word) and a triple click
    (a line). The selection shows at the next paint. 1 if the editor took
    it."""
    if doc == 0:
        return 0
    ref d = _doc(doc)[]
    var length = len(d.row_line)
    if length == 0:
        return 0
    var r = max(0, min(row, length - 1))
    var base = d.row_first[r]
    d.ed.scroll_y = d.row_line[base]
    d.ed.scroll_x = 0
    d.ed.scroll_sub = 0
    d.ed.scroll_frac = 0.0
    # A few rows past the touch, so it never lands on the view's edge,
    # where a drag would scroll.
    var view = Rect(0, 0, d.width, r - base + 4)
    var pos = Point(max(0, min(x, d.width - 1)), r - base)
    var event = Event.mouse_event(
        pos, MOUSE_BUTTON_LEFT, phase != 2, phase == 1, MOD_NONE,
    )
    return 1 if d.ed.handle_mouse(event, view) else 0


@export
def tk_ios_doc_select_all(doc: Int) abi("C"):
    if doc != 0:
        _doc(doc)[].ed.select_all()


@export
def tk_ios_doc_selection(doc: Int, out_ptr: Int, cap: Int) abi("C") -> Int:
    """The selected text's length in bytes, copied to ``out_ptr`` when it
    fits in ``cap``; 0 when nothing is selected."""
    if doc == 0 or not _doc(doc)[].ed.has_selection():
        return 0
    var text = _doc(doc)[].ed.selection_text()
    var bytes = text.as_bytes()
    if len(bytes) <= cap:
        var out = Pointer[UInt8, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
        for offset in range(len(bytes)):
            out.unsafe_offset(offset)[] = bytes[offset]
    return len(bytes)


def _rgb(palette: List[UInt32], index: UInt8) -> UInt32:
    return palette[Int(index)]


@export
def tk_ios_doc_paint(
    core: Int, doc: Int, first: Int, n: Int, out_ptr: Int,
) abi("C") -> Int:
    """Paint visual rows ``[first, first + n)`` into ``out_ptr``: four
    ``UInt32`` a cell, ``tk_ios_doc_width`` cells a row — the codepoint
    (0 for the second half of a wide glyph), fg and bg as ``0xRRGGBB``,
    and the ``STYLE_*`` bits with the cell width above them (``<< 8``).
    Returns the rows painted."""
    if core == 0 or doc == 0:
        return 0
    ref d = _doc(doc)[]
    ref palette = _core(core)[].palette
    var total = len(d.row_line)
    if first < 0 or first >= total or n <= 0:
        return 0
    var rows = min(n, total - first)
    var skip = first - d.row_first[first]
    var h = skip + rows
    var w = d.width
    d.ed.scroll_y = d.row_line[d.row_first[first]]
    d.ed.scroll_x = 0
    d.ed.scroll_sub = 0
    d.ed.scroll_frac = 0.0
    var canvas = Canvas(w, h)
    d.ed.paint(canvas, Rect(0, 0, w, h), False)
    var out = Pointer[UInt32, MutUnsafeUntrackedOrigin](unsafe_from_address=out_ptr)
    var slot = 0
    for y in range(skip, h):
        for x in range(w):
            ref cell = canvas.cells[y * w + x]
            var cp = 0
            if cell.width > 0:
                cp = 32
                for codepoint in cell.glyph.codepoints():
                    cp = Int(codepoint)
                    break
            var a = cell.attr
            var fg = a.fg_rgb if (a.color_mode & FG_TRUECOLOR) != 0 \
                else _rgb(palette, a.fg)
            var bg = a.bg_rgb if (a.color_mode & BG_TRUECOLOR) != 0 \
                else _rgb(palette, a.bg)
            out.unsafe_offset(slot)[] = UInt32(cp)
            out.unsafe_offset(slot + 1)[] = fg
            out.unsafe_offset(slot + 2)[] = bg
            out.unsafe_offset(slot + 3)[] = UInt32(a.style) | (UInt32(cell.width) << 8)
            slot += 4
    return rows

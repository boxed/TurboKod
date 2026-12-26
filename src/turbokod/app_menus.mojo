"""The application menu bar, shared by every frontend.

``Desktop.menu_bar`` holds the menu *data*; how it's shown depends on the
host (painted in-grid by the terminal frontend, mirrored as a native
NSMenu by the macOS app — see docs/native-menu.md). Building it here, in
one place, is what keeps the two surfaces from drifting apart.
"""

from std.collections.list import List

from .desktop import (
    Desktop,
    APP_QUIT_ACTION, APP_SETTINGS,
    DEBUG_ADD_WATCH, DEBUG_CONDITIONAL_BP, DEBUG_START_OR_CONTINUE,
    DEBUG_RUN_TO_CURSOR, DEBUG_STEP_IN, DEBUG_STEP_OUT, DEBUG_STEP_OVER,
    DEBUG_STOP,
    DEBUG_TOGGLE_BREAKPOINT, DEBUG_TOGGLE_RAISED,
    DEBUG_FOCUS_PANE,
    EDITOR_BOOKMARK_CLEAR, EDITOR_BOOKMARK_COPY, EDITOR_BOOKMARK_CUT,
    EDITOR_BOOKMARK_DELETE, EDITOR_BOOKMARK_INVERT, EDITOR_BOOKMARK_NEXT,
    EDITOR_BOOKMARK_PREVIOUS, EDITOR_BOOKMARK_TOGGLE,
    EDITOR_COMPARE_CLIPBOARD, EDITOR_COPY, EDITOR_CUT, EDITOR_FILL,
    EDITOR_FIND, EDITOR_FIND_NEXT, EDITOR_FIND_PREVIOUS, EDITOR_FIND_SYMBOL,
    EDITOR_GOTO,
    EDITOR_GOTO_SYMBOL, EDITOR_LOOKUP_DOCS, EDITOR_NEW, EDITOR_OPEN,
    EDITOR_FORMAT_DOCUMENT, EDITOR_FORMAT_SELECTION,
    EDITOR_GOTO_DECL, EDITOR_GOTO_IMPL, EDITOR_GOTO_TYPE_DEF,
    EDITOR_NAV_BACK, EDITOR_NAV_FORWARD,
    EDITOR_OPEN_RECENT, EDITOR_PASTE, EDITOR_QUICK_OPEN, EDITOR_REDO,
    EDITOR_RENAME_SYMBOL,
    EDITOR_DUPLICATE, PROJECT_QUICK_OPEN,
    EDITOR_REPLACE, EDITOR_SAVE, EDITOR_SAVE_AS, EDITOR_SELECT_ALL,
    EDITOR_TOGGLE_BLAME,
    EDITOR_SORT_LINES, EDITOR_TOGGLE_CASE, EDITOR_TOGGLE_COMMENT, EDITOR_TOGGLE_COMPRESS_KWARGS,
    EDITOR_TOGGLE_GIT_CHANGES,
    EDITOR_TOGGLE_LINE_NUMBERS, EDITOR_TOGGLE_MINIMAP,
    EDITOR_TOGGLE_STICKY_SCROLL,
    EDITOR_TOGGLE_TAB_BAR, EDITOR_UNDO, VIEW_CLASSIC_UI, VIEW_NATIVE_UI, VIEW_PLATINUM_UI,
    VIEW_PROJECT_TABS,
    VIEW_DOCK_AUTO_HIDE, VIEW_DOCK_BOTTOM, VIEW_DOCK_FLOAT, VIEW_DOCK_LEFT,
    VIEW_DOCK_RIGHT, VIEW_DOCK_TOP,
    FILE_TREE_FOCUS, FILE_TREE_REVEAL,
    GIT_HISTORY_FILE, GIT_HISTORY_SELECTION, GIT_LOCAL_CHANGES,
    GIT_OPEN_ALL_CHANGED, GIT_REVIEW, GIT_REVIEW_NAMES,
    HELP_HOTKEYS,
    PROJECT_FIND, PROJECT_OPEN, PROJECT_REPLACE, PROJECT_TREE_ACTION,
    TARGET_RUN, TARGET_TEST, TASKS_TOGGLE, TERMINAL_CHAT, TERMINAL_CLAUDE,
    TERMINAL_NEW,
    WINDOW_CLOSE, WINDOW_CLOSE_ALL,
    WINDOW_ROTATE_NEXT, WINDOW_ROTATE_PREVIOUS,
    synth_key_action,
)
from .events import (
    KEY_DOWN, KEY_LEFT, KEY_RIGHT, KEY_UP, MOD_ALT, MOD_CTRL, MOD_META,
    MOD_SHIFT,
)
from .menu import Menu, MenuItem
from .tasks_pane import TASKS_NEW
from .window import (
    DOCK_AUTO_HIDE_ICON, EDGE_BOTTOM, EDGE_FLOAT, EDGE_LEFT, EDGE_RIGHT,
    EDGE_TOP, dock_edge_icon,
)


# Host action: open a new Desktop window (Desktop returns it unclaimed).
comptime NEW_WINDOW = String("app.new_window")
# Host action: float the git view's window off the project window, or dock
# it back over it (the same as its title bar's dock box). The host owns the
# window and its remembered placement, and reports the result through
# ``tk_desktop_set_git_docked``, which drives the View-menu checkmark.
comptime TOGGLE_FLOATING_GIT = String("app.toggle_floating_git")


def build_edit_items(has_extra_carets: Bool) -> List[MenuItem]:
    # Icons mark the first item of a group (see docs/native-menu.md) —
    # landmarks for scanning, not decoration on every row.
    var e = List[MenuItem]()
    e.append(MenuItem(String("Undo"),  EDITOR_UNDO, icon=String("arrow.uturn.backward")))
    e.append(MenuItem(String("Redo"),  EDITOR_REDO))
    e.append(MenuItem.separator())
    e.append(MenuItem(String("Cut"),   EDITOR_CUT, icon=String("scissors")))
    e.append(MenuItem(String("Copy"),  EDITOR_COPY))
    e.append(MenuItem(String("Paste"), EDITOR_PASTE))
    e.append(MenuItem(String("Select All"), EDITOR_SELECT_ALL))
    e.append(MenuItem(String("Compare selection with clipboard"), EDITOR_COMPARE_CLIPBOARD))
    if has_extra_carets:
        e.append(MenuItem(String("Fill..."), EDITOR_FILL))
    e.append(MenuItem.separator())
    e.append(MenuItem(String("Find..."),               EDITOR_FIND, icon=String("magnifyingglass")))
    e.append(MenuItem(String("Find Next"),             EDITOR_FIND_NEXT))
    e.append(MenuItem(String("Find Previous"),         EDITOR_FIND_PREVIOUS))
    e.append(MenuItem(String("Replace..."),            EDITOR_REPLACE))
    e.append(MenuItem(String("Find in project..."),    PROJECT_FIND))
    e.append(MenuItem(String("Replace in project..."), PROJECT_REPLACE))
    e.append(MenuItem.separator())
    e.append(MenuItem(String("Go to Line..."),         EDITOR_GOTO, icon=String("arrow.right.to.line")))
    e.append(MenuItem(String("Go to Symbol..."),       EDITOR_GOTO_SYMBOL))
    e.append(MenuItem(String("Go to Type Definition"), EDITOR_GOTO_TYPE_DEF))
    e.append(MenuItem(String("Go to Implementation"),  EDITOR_GOTO_IMPL))
    e.append(MenuItem(String("Go to Declaration"),     EDITOR_GOTO_DECL))
    e.append(MenuItem(String("Look up in docs..."),    EDITOR_LOOKUP_DOCS))
    e.append(MenuItem.separator())
    e.append(MenuItem(String("Rename Symbol..."),      EDITOR_RENAME_SYMBOL, icon=String("pencil")))
    e.append(MenuItem(String("Format Document"),       EDITOR_FORMAT_DOCUMENT))
    e.append(MenuItem(String("Format Selection"),      EDITOR_FORMAT_SELECTION))
    e.append(MenuItem(String("Toggle Comment"),        EDITOR_TOGGLE_COMMENT))
    e.append(MenuItem(String("Toggle Case"),           EDITOR_TOGGLE_CASE))
    e.append(MenuItem(String("Sort Lines"),            EDITOR_SORT_LINES))
    # Bookmarks. Marking the lines that match a search is the Find
    # dialog's Mark all / Unmark all.
    e.append(MenuItem.separator())
    e.append(MenuItem(String("Toggle Bookmark"),         EDITOR_BOOKMARK_TOGGLE, icon=String("bookmark")))
    e.append(MenuItem(String("Next Bookmark"),           EDITOR_BOOKMARK_NEXT))
    e.append(MenuItem(String("Previous Bookmark"),       EDITOR_BOOKMARK_PREVIOUS))
    e.append(MenuItem(String("Invert Bookmarks"),        EDITOR_BOOKMARK_INVERT))
    e.append(MenuItem(String("Clear All Bookmarks"),     EDITOR_BOOKMARK_CLEAR))
    e.append(MenuItem(String("Copy Bookmarked Lines"),   EDITOR_BOOKMARK_COPY))
    e.append(MenuItem(String("Cut Bookmarked Lines"),    EDITOR_BOOKMARK_CUT))
    e.append(MenuItem(String("Delete Bookmarked Lines"), EDITOR_BOOKMARK_DELETE))
    return e^


def build_menus(mut desktop: Desktop, native: Bool):
    """Populate ``desktop.menu_bar`` with the application menus. The single
    definition both frontends use — the terminal paints it in-grid, the
    macOS host mirrors it as an NSMenu — so a menu change shows up in both.
    ``native`` adds the items only a windowing host can act on (New
    window, Float Panel, Floating git window, the three looks, Projects
    as Tabs)."""
    var ham = List[MenuItem]()
    ham.append(MenuItem(String("Settings"), APP_SETTINGS, icon=String("gearshape")))
    ham.append(MenuItem.separator())
    ham.append(MenuItem(String("Quit"), APP_QUIT_ACTION))
    desktop.menu_bar.add(Menu(String("≡"), ham^, is_system=True))
    # Grouped the macOS way: create | open | project | close | save.
    var f = List[MenuItem]()
    f.append(MenuItem(String("New"), EDITOR_NEW, icon=String("doc.badge.plus")))
    if native:
        # The host opens another Desktop window.
        f.append(MenuItem(String("New window"), NEW_WINDOW))
    f.append(MenuItem(String("New terminal pane"), TERMINAL_NEW, icon=String("terminal")))
    f.append(MenuItem(String("New Claude pane"), TERMINAL_CLAUDE))
    f.append(MenuItem(String("New Claude chat"), TERMINAL_CHAT))
    f.append(MenuItem(String("New task..."), TASKS_NEW))
    f.append(MenuItem.separator())
    f.append(MenuItem(String("Open..."), EDITOR_OPEN, icon=String("folder")))
    f.append(MenuItem(String("Quick open..."), EDITOR_QUICK_OPEN))
    f.append(MenuItem(String("Open recent..."), EDITOR_OPEN_RECENT))
    f.append(MenuItem.separator())
    f.append(MenuItem(String("Open project..."), PROJECT_OPEN))
    f.append(MenuItem(String("Quick open project..."), PROJECT_QUICK_OPEN))
    f.append(MenuItem.separator())
    f.append(MenuItem(String("Close"), WINDOW_CLOSE))
    f.append(MenuItem(String("Close all"), WINDOW_CLOSE_ALL))
    f.append(MenuItem.separator())
    f.append(MenuItem(String("Save"), EDITOR_SAVE, icon=String("square.and.arrow.down")))
    f.append(MenuItem(String("Save as..."), EDITOR_SAVE_AS))
    f.append(MenuItem(String("Duplicate..."), EDITOR_DUPLICATE))
    desktop.menu_bar.add(Menu(String("File"), f^))
    desktop.menu_bar.add(Menu(String("Edit"), build_edit_items(False)))
    var v = List[MenuItem]()
    v.append(MenuItem(String("Line Numbers"), EDITOR_TOGGLE_LINE_NUMBERS, checkable=True))
    v.append(MenuItem(String("Git Changes"), EDITOR_TOGGLE_GIT_CHANGES, checkable=True))
    v.append(MenuItem(String("Tab Bar"), EDITOR_TOGGLE_TAB_BAR, checkable=True))
    v.append(MenuItem(String("Minimap"), EDITOR_TOGGLE_MINIMAP, checkable=True))
    v.append(MenuItem(
        String("Sticky Scroll"), EDITOR_TOGGLE_STICKY_SCROLL, checkable=True,
    ))
    v.append(MenuItem(
        String("Compress Keyword Args"), EDITOR_TOGGLE_COMPRESS_KWARGS,
        checkable=True,
    ))
    v.append(MenuItem.separator())
    # Three-way cycle (hidden → right → left); the label is re-stamped
    # from the live state every paint by ``_apply_view_config``, so this
    # initial text only has to match the no-tree default.
    v.append(MenuItem(
        String("File tree: hidden"), PROJECT_TREE_ACTION,
        icon=String("sidebar.left"),
    ))
    v.append(MenuItem(String("Show in file tree"), FILE_TREE_REVEAL))
    v.append(MenuItem(String("Tasks"), TASKS_TOGGLE))
    # Where the focused tool pane (or the last one focused) docks; its kind
    # follows. The same choices as a right-click on the pane's header.
    v.append(MenuItem.separator())
    # (The icons are the native menu's; ``dock_edge_icon`` has them.)
    v.append(MenuItem(
        String("Dock Panel Left"), VIEW_DOCK_LEFT, checkable=True,
        icon=dock_edge_icon(EDGE_LEFT),
    ))
    v.append(MenuItem(
        String("Dock Panel Right"), VIEW_DOCK_RIGHT, checkable=True,
        icon=dock_edge_icon(EDGE_RIGHT),
    ))
    v.append(MenuItem(
        String("Dock Panel Top"), VIEW_DOCK_TOP, checkable=True,
        icon=dock_edge_icon(EDGE_TOP),
    ))
    v.append(MenuItem(
        String("Dock Panel Bottom"), VIEW_DOCK_BOTTOM, checkable=True,
        icon=dock_edge_icon(EDGE_BOTTOM),
    ))
    if native:
        # The floating panels' window needs a host that owns windows.
        v.append(MenuItem(
            String("Float Panel"), VIEW_DOCK_FLOAT, checkable=True,
            icon=dock_edge_icon(EDGE_FLOAT),
        ))
    v.append(MenuItem(
        String("Auto-hide Panel"), VIEW_DOCK_AUTO_HIDE, checkable=True,
        icon=DOCK_AUTO_HIDE_ICON,
    ))
    if native:
        v.append(MenuItem.separator())
        v.append(MenuItem(
            String("Floating git window"), TOGGLE_FLOATING_GIT, checkable=True,
        ))
        # The three looks are one choice, so they get a section of their own.
        v.append(MenuItem.separator())
        v.append(MenuItem(
            String("Turbo Vision-style UI"), VIEW_CLASSIC_UI, checkable=True,
        ))
        v.append(MenuItem(
            String("macOS-style UI"), VIEW_NATIVE_UI, checkable=True,
        ))
        v.append(MenuItem(
            String("Mac OS 9-style UI"), VIEW_PLATINUM_UI, checkable=True,
        ))
        # Every project in one window, as tabs (docs/project-tabs.md).
        v.append(MenuItem.separator())
        v.append(MenuItem(
            String("Projects as Tabs"), VIEW_PROJECT_TABS, checkable=True,
        ))
    desktop.menu_bar.add(Menu(String("View"), v^))
    # Navigation — surfaces the cursor / window / symbol navigation hotkeys.
    # Items backed by a real action (Go to Line, Navigate Back, …) dispatch
    # directly; the editor-movement chords (Word Left, Grow Selection, …) use
    # ``synth_key_action`` so clicking them re-injects the chord into the
    # focused editor. Shortcut text auto-populates from ``_hotkeys`` via
    # ``_refresh_shortcuts``. Every item here matches a registered hotkey, so
    # the Keyboard Shortcuts page and this menu can't drift apart.
    var nav_items = List[MenuItem]()
    nav_items.append(MenuItem(
        String("Go to Line..."), EDITOR_GOTO, icon=String("arrow.right.to.line"),
    ))
    nav_items.append(MenuItem(String("Go to Symbol..."),  EDITOR_GOTO_SYMBOL))
    nav_items.append(MenuItem(String("Find Symbol..."),   EDITOR_FIND_SYMBOL))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(String("Find Next"),        EDITOR_FIND_NEXT))
    nav_items.append(MenuItem(String("Find Previous"),    EDITOR_FIND_PREVIOUS))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(
        String("Navigate Back"), EDITOR_NAV_BACK, icon=String("chevron.backward"),
    ))
    nav_items.append(MenuItem(String("Navigate Forward"), EDITOR_NAV_FORWARD))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(
        String("Next Bookmark"), EDITOR_BOOKMARK_NEXT, icon=String("bookmark"),
    ))
    nav_items.append(MenuItem(String("Previous Bookmark"), EDITOR_BOOKMARK_PREVIOUS))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(String("Word Left"),
        synth_key_action(KEY_LEFT, MOD_ALT)))
    nav_items.append(MenuItem(String("Word Right"),
        synth_key_action(KEY_RIGHT, MOD_ALT)))
    nav_items.append(MenuItem(String("Line Start"),
        synth_key_action(KEY_LEFT, MOD_META)))
    nav_items.append(MenuItem(String("Line End"),
        synth_key_action(KEY_RIGHT, MOD_META)))
    nav_items.append(MenuItem(String("Grow Selection"),
        synth_key_action(KEY_UP, MOD_META)))
    nav_items.append(MenuItem(String("Shrink Selection"),
        synth_key_action(KEY_DOWN, MOD_META)))
    nav_items.append(MenuItem(String("Add Caret Above"),
        synth_key_action(KEY_UP, MOD_CTRL | MOD_ALT)))
    nav_items.append(MenuItem(String("Add Caret Below"),
        synth_key_action(KEY_DOWN, MOD_CTRL | MOD_ALT)))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(String("Previous Change"),
        synth_key_action(KEY_UP, MOD_CTRL | MOD_SHIFT),
        icon=String("plus.forwardslash.minus")))
    nav_items.append(MenuItem(String("Next Change"),
        synth_key_action(KEY_DOWN, MOD_CTRL | MOD_SHIFT)))
    nav_items.append(MenuItem.separator())
    nav_items.append(MenuItem(
        String("Previous Window"), WINDOW_ROTATE_PREVIOUS, icon=String("macwindow"),
    ))
    nav_items.append(MenuItem(String("Next Window"),     WINDOW_ROTATE_NEXT))
    nav_items.append(MenuItem(String("Focus File Tree"), FILE_TREE_FOCUS))
    nav_items.append(MenuItem(String("Focus Debug Pane"), DEBUG_FOCUS_PANE))
    desktop.menu_bar.add(Menu(String("Navigation"), nav_items^))
    var g = List[MenuItem]()
    g.append(MenuItem(String("Show diff viewer"), GIT_LOCAL_CHANGES, icon=String("plus.forwardslash.minus")))
    g.append(MenuItem(String("Review changes…"), GIT_REVIEW))
    g.append(MenuItem(String("Review new names…"), GIT_REVIEW_NAMES))
    g.append(MenuItem(String("Open all with changes"), GIT_OPEN_ALL_CHANGED))
    g.append(MenuItem.separator())
    g.append(MenuItem(String("Show History for Selection"), GIT_HISTORY_SELECTION, icon=String("clock.arrow.circlepath")))
    g.append(MenuItem(String("Show History for File…"), GIT_HISTORY_FILE))
    g.append(MenuItem(String("Toggle Blame"), EDITOR_TOGGLE_BLAME))
    desktop.menu_bar.add(Menu(String("Git"), g^))
    var debug_items = List[MenuItem]()
    debug_items.append(MenuItem(String("Run"), TARGET_RUN, icon=String("play")))
    debug_items.append(MenuItem(String("Test"), TARGET_TEST))
    debug_items.append(MenuItem.separator())
    debug_items.append(MenuItem(String("Start / Continue"), DEBUG_START_OR_CONTINUE, icon=String("ladybug")))
    debug_items.append(MenuItem(String("Stop"), DEBUG_STOP))
    debug_items.append(MenuItem(String("Step Over"), DEBUG_STEP_OVER))
    debug_items.append(MenuItem(String("Step Into"), DEBUG_STEP_IN))
    debug_items.append(MenuItem(String("Step Out"), DEBUG_STEP_OUT))
    debug_items.append(MenuItem(String("Run to Cursor"), DEBUG_RUN_TO_CURSOR))
    debug_items.append(MenuItem.separator())
    debug_items.append(MenuItem(String("Toggle Breakpoint"), DEBUG_TOGGLE_BREAKPOINT, icon=String("smallcircle.filled.circle")))
    debug_items.append(MenuItem(String("Conditional Breakpoint..."), DEBUG_CONDITIONAL_BP))
    debug_items.append(MenuItem(String("Toggle Break on Raised"), DEBUG_TOGGLE_RAISED))
    debug_items.append(MenuItem.separator())
    debug_items.append(MenuItem(String("Add Watch..."), DEBUG_ADD_WATCH, icon=String("eye")))
    desktop.menu_bar.add(Menu(String("Debug"), debug_items^))
    # Help — rank 100, so it lands rightmost (see ``_menu_rank``). The
    # native frontend turns a menu titled "Help" into the standard macOS
    # Help menu (with the built-in menu-search field); see ``installMenu``
    # in TurboKod.swift. "Keyboard Shortcuts" opens the read-only
    # reference covering every binding, including the editor-level chords
    # (Cmd+Up/Down, …) that have no menu item of their own.
    var help = List[MenuItem]()
    help.append(MenuItem(
        String("Keyboard Shortcuts"), HELP_HOTKEYS, icon=String("keyboard"),
    ))
    desktop.menu_bar.add(Menu(String("Help"), help^))


def refresh_menu_visibility(mut desktop: Desktop):
    """Per-tick menu upkeep shared by both frontends: show Edit / View /
    Git only where they apply, keep the Dock Panel and Floating git window
    checkmarks in step,
    and add or drop Edit ▸ Fill... as the focused editor gains or loses
    extra carets."""
    # While a session restore is pending, the editor windows don't exist
    # yet — they're created in the first ``paint``/``_restore_session``,
    # which runs *after* this tick. Computing visibility now would see
    # ``focused_is_editor() == False`` and hide the Edit menu for one
    # frame, then the next tick re-shows it: a visible menu-bar flicker
    # right after the project window appears. Leave the menu in its built
    # default (Edit visible) until restore has run; the next tick computes
    # real visibility against the now-restored editor.
    if desktop._pending_restore:
        return
    var is_editor = desktop.windows.focused_is_editor()
    # A tool pane with the keyboard (a terminal with no file open) needs
    # Edit too: the native host only mirrors visible menus, so without it
    # Cmd+V / Cmd+C have no key equivalent and arrive as a typed letter.
    desktop.menu_bar.set_visible_by_label(
        String("Edit"), is_editor or desktop.key_target().is_tool_pane(),
    )
    # View stays reachable whenever a project is open (even with no
    # editor focused) — the file-tree cycle lives there now.
    var view_visible = is_editor
    if not view_visible and desktop.project:
        view_visible = True
    desktop.menu_bar.set_visible_by_label(String("View"), view_visible)
    # The Dock Panel checkmarks follow the pane they act on.
    var dock = desktop.dock_menu_state()
    desktop.menu_bar.set_item_checked(VIEW_DOCK_LEFT, dock[0] == Int(EDGE_LEFT))
    desktop.menu_bar.set_item_checked(VIEW_DOCK_RIGHT, dock[0] == Int(EDGE_RIGHT))
    desktop.menu_bar.set_item_checked(VIEW_DOCK_TOP, dock[0] == Int(EDGE_TOP))
    desktop.menu_bar.set_item_checked(VIEW_DOCK_BOTTOM, dock[0] == Int(EDGE_BOTTOM))
    desktop.menu_bar.set_item_checked(VIEW_DOCK_FLOAT, dock[0] == Int(EDGE_FLOAT))
    desktop.menu_bar.set_item_checked(VIEW_DOCK_AUTO_HIDE, dock[1])
    desktop.menu_bar.set_item_checked(TOGGLE_FLOATING_GIT, not desktop.git_window_docked)
    var git_visible = is_editor
    if not git_visible and desktop.project:
        git_visible = True
    desktop.menu_bar.set_visible_by_label(String("Git"), git_visible)
    if not desktop.menu_bar.is_open():
        var has_extras = desktop.focused_editor_has_extra_carets()
        for ref menu in desktop.menu_bar.menus:
            if menu.label == String("Edit"):
                # Only rebuild when the Fill item's presence actually
                # changes. Swapping in fresh items every tick would drop
                # the shortcut text ``_refresh_shortcuts`` stamped on the
                # previous pass — and that stamper short-circuits when the
                # action set is unchanged, so it never re-applies them.
                var has_fill = False
                for it in range(len(menu.items)):
                    if menu.items[it].action == EDITOR_FILL:
                        has_fill = True
                        break
                if has_fill != has_extras:
                    menu.items = build_edit_items(has_extras)
                break

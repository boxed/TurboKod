"""View ▸ Projects as Tabs: the project tab row (docs/project-tabs.md).

In the native app every project window can share one frame, one on
screen, with a row of tabs to switch between them. The tabs come from the
``TaskRegistry`` every Desktop already publishes into each frame: one tab
per repository (its tasks share it, and the Tasks panel switches between
those), one per project outside a repository, and one per window with no
project. A click asks the host to show the tab's Desktop — the member that
was last in front — through the registry's ``show`` request, as a task
switch does.
"""

from std.collections.list import List

from .file_io import basename
from .task_registry import TaskClaude, TaskSummary


comptime NO_PROJECT_PREFIX = String("#")
"""A ``show`` path naming a Desktop with no project by its owner id:
``#<owner>``."""


@fieldwise_init
struct ProjectTab(Copyable, Movable):
    var key: String
    """What the tab stands for: the repository's main checkout, the
    project, or ``#<owner>`` for a window with no project."""
    var title: String
    var show_path: String
    """The ``show`` request's path for a click: the member last in
    front (its project, or ``#<owner>``)."""
    var attention: Bool
    """A member wants the user: an unseen ping, or Claude blocked or
    failed."""
    var current: Bool
    """The asking Desktop is a member."""
    var _seq: Int


def summary_tab_key(summary: TaskSummary) -> String:
    """The tab a Desktop's summary belongs to."""
    if len(summary.group.as_bytes()) > 0:
        return summary.group
    if len(summary.root.as_bytes()) > 0:
        return summary.root
    return NO_PROJECT_PREFIX + String(summary.owner)


def _show_path(summary: TaskSummary) -> String:
    if len(summary.root.as_bytes()) > 0:
        return summary.root
    return NO_PROJECT_PREFIX + String(summary.owner)


def _wants_user(summary: TaskSummary) -> Bool:
    return summary.unseen > 0 or summary.claude == TaskClaude.blocked \
        or summary.claude == TaskClaude.failed


def _parent_name(path: String) -> String:
    var bytes = path.as_bytes()
    var length = len(bytes)
    while length > 1 and bytes[length - 1] == 0x2F:
        length -= 1
    var offset = length - 1
    while offset >= 0 and bytes[offset] != 0x2F:
        offset -= 1
    if offset <= 0:
        return String("")
    return basename(String(StringSpan(unsafe_from_utf8=bytes[:offset])))


def project_tabs(summaries: List[TaskSummary], own: Int) -> List[ProjectTab]:
    """The tabs, in the order their first member was opened. ``own`` is
    the asking Desktop's owner id: its tab is ``current`` and shows it."""
    var tabs = List[ProjectTab]()
    for ref summary in summaries:
        var key = summary_tab_key(summary)
        var at = -1
        for tab_index in range(len(tabs)):
            if tabs[tab_index].key == key:
                at = tab_index
                break
        if at < 0:
            tabs.append(ProjectTab(
                key, String(""), _show_path(summary), False, False, -1,
            ))
            at = len(tabs) - 1
        if _wants_user(summary):
            tabs[at].attention = True
        if summary.owner == own:
            tabs[at].current = True
            tabs[at].show_path = _show_path(summary)
            tabs[at]._seq = summary.focus_seq
        elif not tabs[at].current and summary.focus_seq > tabs[at]._seq:
            tabs[at].show_path = _show_path(summary)
            tabs[at]._seq = summary.focus_seq
    # Titles: the repository's (or project's) folder, then the task on
    # show when it isn't the main checkout; a window with no project goes
    # by its focused file.
    for ref tab in tabs:
        if tab.key.startswith(NO_PROJECT_PREFIX):
            var label = String("Untitled")
            for ref summary in summaries:
                if _show_path(summary) == tab.key:
                    if len(summary.label.as_bytes()) > 0:
                        label = summary.label
                    break
            tab.title = label
        else:
            tab.title = basename(tab.key)
    # Two folders of one name: tell them apart by their parents.
    var dup = List[Bool]()
    for current_tab_index in range(len(tabs)):
        var d = False
        for tab_index in range(len(tabs)):
            if tab_index != current_tab_index and tabs[tab_index].title == tabs[current_tab_index].title \
                    and not tabs[current_tab_index].key.startswith(NO_PROJECT_PREFIX):
                d = True
        dup.append(d)
    for tab_index in range(len(tabs)):
        if dup[tab_index]:
            var parent = _parent_name(tabs[tab_index].key)
            if len(parent.as_bytes()) > 0:
                tabs[tab_index].title = tabs[tab_index].title + String(" (") + parent \
                    + String(")")
        if not tabs[tab_index].key.startswith(NO_PROJECT_PREFIX) \
                and tabs[tab_index].show_path != tabs[tab_index].key \
                and len(tabs[tab_index].show_path.as_bytes()) > 0:
            tabs[tab_index].title = tabs[tab_index].title + String(" · ") \
                + basename(tabs[tab_index].show_path)
    return tabs^


def current_project_tab(tabs: List[ProjectTab]) -> Int:
    for tab_index in range(len(tabs)):
        if tabs[tab_index].current:
            return tab_index
    return -1

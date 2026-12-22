"""What every open task is doing, for the Tasks panel of each of them.

A task is a worktree open in a ``Desktop`` of its own (docs/tasks.md).
Each Desktop publishes a ``TaskSummary`` of its project every frame —
whether Claude is working in it, its unseen pings, uncommitted and
unpushed work — and the Tasks panel of any of them reads the lot. The
registry is shared the way the language-server pool is: the host makes
one per process (``tk_task_registry_new``) and hands it to every
Desktop. Hosts that hold several Desktops also drain its requests — show
this task, close that one — and act on them. A Desktop with no host
registry keeps a private one and switches tasks in place
(``Desktop._own_tasks``).
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call
from std.sys import size_of


enum TaskClaude(ImplicitlyCopyable, Equatable):
    """What the Claude panes of a task are doing, as one word."""

    case none
    """No Claude pane is running."""
    case idle
    """Claude is running and waiting for the user."""
    case working
    """Claude is in the middle of a turn."""
    case blocked
    """Claude can't go on until the user answers (a permission prompt, a
    question, a login) — only known from its status reports (OSC 7501)."""
    case failed
    """Claude's turn ended in an error (status reports only)."""

    def name(self) -> String:
        match self:
            case .none:
                return String("none")
            case .idle:
                return String("idle")
            case .working:
                return String("working")
            case .blocked:
                return String("blocked")
            case .failed:
                return String("failed")

    def urgency(self) -> Int:
        """Which of several panes' states a task shows: the one that most
        wants the user."""
        match self:
            case .none:
                return 0
            case .idle:
                return 1
            case .working:
                return 2
            case .failed:
                return 3
            case .blocked:
                return 4


struct TaskSummary(Copyable, Movable):
    """One open task, as its Desktop last published it. A Desktop with no
    project publishes too, with an empty ``root``: it is a project tab of
    its own in View ▸ Projects as Tabs (``project_tabs.mojo``), and no
    task."""

    var root: String
    var owner: Int
    """The publishing Desktop's id (``TaskRegistry.new_owner``)."""
    var claude: TaskClaude
    var unseen: Int
    """Attention pings nobody has looked at yet."""
    var dirty: Bool
    var unpushed: Int
    var group: String
    """The repository's main checkout (``Desktop.task_group``); empty with
    no project, or outside a repository."""
    var label: String
    """What a project tab calls a Desktop with no project: its focused
    file's name."""
    var focus_seq: Int
    """When the Desktop's window was last the key window
    (``TaskRegistry.next_seq``); 0 for never. A project tab shows the
    member most recently in front."""

    def __init__(
        out self,
        root: String,
        owner: Int,
        claude: TaskClaude,
        unseen: Int,
        dirty: Bool,
        unpushed: Int,
        group: String = String(""),
        label: String = String(""),
        focus_seq: Int = 0,
    ):
        self.root = root
        self.owner = owner
        self.claude = claude
        self.unseen = unseen
        self.dirty = dirty
        self.unpushed = unpushed
        self.group = group
        self.label = label
        self.focus_seq = focus_seq


enum TaskOp(ImplicitlyCopyable, Equatable):
    """What a ``TaskRequest`` asks the host to do."""

    case show
    """Bring the task forward, opening a Desktop for it if none has it."""
    case close
    """Close the task's Desktop, if one has it (it is being removed)."""

    def name(self) -> String:
        match self:
            case .show:
                return String("show")
            case .close:
                return String("close")


@fieldwise_init
struct TaskRequest(Copyable, Movable):
    var op: TaskOp
    var path: String


@fieldwise_init
struct _PendingStart(Copyable, Movable):
    var path: String
    var command: String


@fieldwise_init
struct _PendingRemoval(Copyable, Movable):
    var main_root: String
    var path: String


struct TaskRegistry(Movable):
    var summaries: List[TaskSummary]
    var requests: List[TaskRequest]
    var _starts: List[_PendingStart]
    var _removals: List[_PendingRemoval]
    var _next_owner: Int
    var _seq: Int

    def __init__(out self):
        self.summaries = List[TaskSummary]()
        self.requests = List[TaskRequest]()
        self._starts = List[_PendingStart]()
        self._removals = List[_PendingRemoval]()
        self._next_owner = 1
        self._seq = 0

    def next_seq(mut self) -> Int:
        """A stamp later than every one handed out before: what a Desktop
        publishes as its ``focus_seq`` while its window is key."""
        self._seq += 1
        return self._seq

    def new_owner(mut self) -> Int:
        """An id for a Desktop to publish under, unique in this
        registry."""
        var id = self._next_owner
        self._next_owner += 1
        return id

    def publish(mut self, var summary: TaskSummary):
        """Record ``summary``, replacing what its owner published before (the
        owner may have switched projects)."""
        for summary_index in range(len(self.summaries)):
            if self.summaries[summary_index].owner == summary.owner:
                self.summaries[summary_index] = summary^
                return
        self.summaries.append(summary^)

    def forget(mut self, owner: Int):
        """The Desktop ``owner`` has closed, or is leaving this registry
        for another."""
        var summary_index = 0
        while summary_index < len(self.summaries):
            if self.summaries[summary_index].owner == owner:
                _ = self.summaries.pop(summary_index)
            else:
                summary_index += 1

    def find(self, root: String) -> Optional[TaskSummary]:
        """The summary of the task at ``root``, when a Desktop has it
        open."""
        if len(root.as_bytes()) == 0:
            return None
        for ref summary in self.summaries:
            if summary.root == root:
                return summary.copy()
        return None

    def request(mut self, op: TaskOp, path: String):
        """Ask the host to act on the task at ``path``. A repeated
        request replaces the earlier one for the same path."""
        var request_index = 0
        while request_index < len(self.requests):
            if self.requests[request_index].path == path:
                _ = self.requests.pop(request_index)
            else:
                request_index += 1
        self.requests.append(TaskRequest(op, path))

    def take_request(mut self) -> Optional[TaskRequest]:
        """The oldest request, removed; empty when there is none."""
        if len(self.requests) == 0:
            return None
        return self.requests.pop(0)

    def set_start(mut self, path: String, command: String):
        """When a Desktop opens the task at ``path``, run ``command`` in a
        new terminal pane of it (``take_start``) — a new task's Claude
        session, started with the task's prompt."""
        self._starts.append(_PendingStart(path, command))

    def take_start(mut self, path: String) -> String:
        """The command waiting for ``path`` (``set_start``), removed;
        empty when there is none."""
        for start_index in range(len(self._starts)):
            if self._starts[start_index].path == path:
                return self._starts.pop(start_index).command
        return String("")


    def queue_removal(mut self, main_root: String, path: String):
        """Remove the worktree ``path`` of the repository ``main_root``,
        by whichever Desktop of that repository gets to it first that
        doesn't have ``path`` open (``take_removal``) — not the one that
        asked, when that one is the task going away: the host closes
        it."""
        for ref removal in self._removals:
            if removal.path == path:
                return
        self._removals.append(_PendingRemoval(main_root, path))

    def take_removal(mut self, main_root: String, own_root: String) -> String:
        """A removal queued for ``main_root``'s repository that a Desktop
        on ``own_root`` can run, removed; empty when there is none."""
        for removal_index in range(len(self._removals)):
            if self._removals[removal_index].main_root == main_root \
                    and self._removals[removal_index].path != own_root:
                return self._removals.pop(removal_index).path
        return String("")


def registry_at(addr: Int) -> Pointer[TaskRegistry, MutUnsafeUntrackedOrigin]:
    return Pointer[TaskRegistry, MutUnsafeUntrackedOrigin](unsafe_from_address=addr)


def new_task_registry() -> Int:
    """A process-wide registry on the heap, for the host to share between
    its Desktops; 0 on allocation failure. Lives for the process."""
    var addr = external_call["malloc", Int](size_of[TaskRegistry]())
    if addr == 0:
        return 0
    registry_at(addr).unsafe_write(TaskRegistry())
    return addr

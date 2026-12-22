"""Program status (OSC 7501): what the program in a terminal pane says it
is doing.

The Rex program status protocol
(https://www.superlogical.com/rex/docs/build/program-status) lets a
program — a coding agent, a build, a deploy — report ``idle`` /
``working`` / ``done`` / ``blocked`` / ``error`` with an optional kind
(what a blocked program needs), progress, app name, title and message.
libghostty-vt parses and validates the reports; the shim
(``tk_vt.c``) keeps the root record and ``Vt.program_status`` reads it
out as a ``ProgramStatus``.

A report is exact where screen-scraping (``claude_detect.mojo``) guesses,
so a terminal pane with a record shows it and fires its attention pings
from it, and falls back to the scraper only while there is none. Records
with an id (a program's sub-tasks) aren't kept: a pane shows one status.
"""

from std.collections.list import List


enum ProgramState(ImplicitlyCopyable, Equatable, Writable):
    """A record's state; ``none`` when the program has reported nothing
    (or cleared its record). Order matches the shim's (Ghostty's + 1)."""

    case none
    case idle
    """At rest, waiting for input."""
    case working
    case done
    """Finished; the result hasn't been seen yet."""
    case blocked
    """Can't go on until the user acts (``ProgramStatus.kind`` says how)."""
    case error
    """Failed and stopped."""

    def name(self) -> String:
        match self:
            case .none:
                return String("none")
            case .idle:
                return String("idle")
            case .working:
                return String("working")
            case .done:
                return String("done")
            case .blocked:
                return String("blocked")
            case .error:
                return String("error")


def program_state_from_int(n: Int) -> ProgramState:
    """The shim's ``TK_GET_STATUS_STATE`` value as a ``ProgramState``."""
    if n == 1:
        return ProgramState.idle
    if n == 2:
        return ProgramState.working
    if n == 3:
        return ProgramState.done
    if n == 4:
        return ProgramState.blocked
    if n == 5:
        return ProgramState.error
    return ProgramState.none


comptime BLOCKED_NONE = 0
comptime BLOCKED_PERMISSION = 1
"""Approval to do something."""
comptime BLOCKED_QUESTION = 2
"""The user has to type an answer."""
comptime BLOCKED_AUTH = 3
"""A login, token or credential."""


@fieldwise_init
struct ProgramStatus(Copyable, Movable):
    """A terminal's root status record (see the module docstring)."""

    var state: ProgramState
    var kind: Int
    """``BLOCKED_*``; only meaningful while ``blocked``."""
    var progress: Int
    """0..100, or -1 for none / indeterminate."""
    var app: String
    """A machine name such as ``claude-code`` or ``cargo``; not a label."""
    var title: String
    """A short label the program gave itself, decoded and untrusted."""
    var message: String
    """One line of detail, decoded and untrusted."""
    var gen: Int
    """Bumped by every report, so a reader can tell a new one."""

    @staticmethod
    def empty() -> ProgramStatus:
        return ProgramStatus(
            ProgramState.none, BLOCKED_NONE, -1,
            String(""), String(""), String(""), 0,
        )

    def present(self) -> Bool:
        return self.state != ProgramState.none

    def is_claude(self) -> Bool:
        return self.app == String("claude-code")

    def label(self) -> String:
        """Who is reporting: the program's title, else a name for its app,
        else empty."""
        if len(self.title.as_bytes()) > 0:
            return disarm_text(self.title)
        if self.is_claude():
            return String("Claude")
        return self.app

    def state_text(self) -> String:
        """The state in words, with the kind of a blocked program and the
        progress of a working one."""
        match self.state:
            case .none:
                return String("")
            case .idle:
                return String("waiting")
            case .working:
                if self.progress >= 0:
                    return String("working ") + String(self.progress) + "%"
                return String("working")
            case .done:
                return String("done")
            case .blocked:
                if self.kind == BLOCKED_PERMISSION:
                    return String("needs permission")
                if self.kind == BLOCKED_QUESTION:
                    return String("has a question")
                if self.kind == BLOCKED_AUTH:
                    return String("needs login")
                return String("needs you")
            case .error:
                return String("failed")

    def headline(self, fallback: String) -> String:
        """``<label> · <state>[: <message>]``, ``fallback`` standing in
        for a program that gave no label."""
        var who = self.label()
        if len(who.as_bytes()) == 0:
            who = fallback
        var out = who + String(" · ") + self.state_text()
        var msg = disarm_text(self.message)
        if len(msg.as_bytes()) > 0 and self.state != ProgramState.working:
            out = out + String(": ") + msg
        return out^

    def wants_user(self) -> Bool:
        """A state that should ping the user when it's reached: the program
        stopped (done, failed, back to waiting) or needs them."""
        return (
            self.state == ProgramState.done
            or self.state == ProgramState.error
            or self.state == ProgramState.blocked
            or self.state == ProgramState.idle
        )


def disarm_text(text: String) -> String:
    """``text`` without the invisible formatting characters a program could
    use to make its text read as something else outside the terminal:
    bidi embeddings / overrides / isolates (U+202A–202E, U+2066–2069), the
    zero-width and direction marks (U+200B–200F) and U+FEFF. Ghostty has
    already refused control characters."""
    var bytes = text.as_bytes()
    var out = List[UInt8](capacity=len(bytes))
    var offset = 0
    var length = len(bytes)
    var changed = False
    while offset < length:
        if offset + 2 < length and bytes[offset] == 0xE2 and bytes[offset + 1] == 0x80 \
                and ((bytes[offset + 2] >= 0x8B and bytes[offset + 2] <= 0x8F)
                     or (bytes[offset + 2] >= 0xAA and bytes[offset + 2] <= 0xAE)):
            offset += 3
            changed = True
            continue
        if offset + 2 < length and bytes[offset] == 0xE2 and bytes[offset + 1] == 0x81 \
                and bytes[offset + 2] >= 0xA6 and bytes[offset + 2] <= 0xA9:
            offset += 3
            changed = True
            continue
        if offset + 2 < length and bytes[offset] == 0xEF and bytes[offset + 1] == 0xBB and bytes[offset + 2] == 0xBF:
            offset += 3
            changed = True
            continue
        out.append(bytes[offset])
        offset += 1
    if not changed:
        return text
    return String(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=len(out))))

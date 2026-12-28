"""One conversation with Claude Code, as a viewer of its relay sees it.

The relay (``app/claude-relay``, ``docs/claude-relay.md``) owns the Claude
process and its event log. A ``ClaudeSession`` attaches to it through
``tk-claude attach``, turns the events into ``items`` (what was said, which
tools ran), the ``prompts`` waiting for an answer and the text being written,
and sends back what the user says. It draws nothing: ``claude_view.mojo`` does.

Everything shown comes from the log, the user's own messages included, so
every screen on a session shows the same thing.
"""

from std.collections.list import List
from std.collections.optional import Optional
from std.ffi import external_call

from .file_io import join_path, list_directory, read_file, stat_file, write_file
from .json import (
    JsonValue, encode_json, json_bool, json_get_bool, json_get_int, json_get_string,
    json_get_string_array, json_object, json_str, parse_json,
)
from .line_stream import LineStream
from .posix import getenv_value, monotonic_ms, realpath
from .string_utils import append_in_place, byte_slice
from .task_registry import TaskClaude


comptime _RETRY_MS = 1000
"""How long after the relay's connection drops to try again."""

comptime _TICK_MS = 8
"""How long one ``tick`` may read: a long conversation is replayed over
some frames."""


enum ClaudeItemKind(ImplicitlyCopyable, Equatable):
    case said
    """The user's message."""
    case text
    """Claude's, in markdown."""
    case tool
    case notice
    """About the conversation: interrupted, compacted, an error."""


enum ToolState(ImplicitlyCopyable, Equatable):
    case running
    case done
    case failed
    case stopped
    """The turn ended without a result."""


struct ClaudeItem(Copyable, Movable):
    var kind: ClaudeItemKind
    var text: String
    var tool: String
    var tool_id: String
    var input: JsonValue
    var result: String
    var state: ToolState

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self, kind: ClaudeItemKind, var text: String):
        self.kind = kind
        self.text = text^
        self.tool = String("")
        self.tool_id = String("")
        self.input = JsonValue()
        self.result = String("")
        self.state = ToolState.done


struct ClaudePrompt(Copyable, Movable):
    """A tool call waiting for the user: a permission, a question
    (``AskUserQuestion``) or a plan (``ExitPlanMode``)."""
    var request_id: String
    var tool: String
    var tool_id: String
    var input: JsonValue
    var suggestions: JsonValue
    """What Claude offers to allow from now on, too."""

    def __init__(out self, request_id: String, request: JsonValue):
        self.request_id = request_id
        self.tool = json_get_string(request, String("tool_name"))
        self.tool_id = json_get_string(request, String("tool_use_id"))
        self.input = _member(request, String("input"))
        self.suggestions = _member(request, String("permission_suggestions"))


@fieldwise_init
struct ClaudeModel(Copyable, Movable):
    """A model Claude offers (its ``initialize`` answer, through the
    relay's ``models``)."""
    var value: String
    """What ``set_model`` takes: an alias or a full name."""
    var name: String
    var description: String
    var more: Bool
    """An older one, not offered first."""
    var resolved: String
    """The full name it stands for now, as ``model`` says the one in use."""


def _member(value: JsonValue, key: String) -> JsonValue:
    var found = value.object_get(key)
    if found:
        return found.take()
    return JsonValue()


struct ClaudeSession(Copyable, Movable):
    """A copy isn't connected (``LineStream``)."""
    var dir: String
    """The relay's directory for the session; "" for none."""
    var cwd: String
    var project: String
    var resume: String
    """Claude's own session to continue, for a new session."""
    var stream: LineStream
    var next: Int
    """The log's first event not seen."""
    var live: Bool
    """Past the replay: what comes now is happening."""
    var gone: Bool
    """Ended, here or on another screen."""
    var problem: String
    """Why there's no connection, "" when nothing is wrong."""
    var _retry_ms: Int

    var items: List[ClaudeItem]
    var changed_from: Int
    """The first item changed since the view last looked (it resets it to
    ``len(items)``)."""
    var streaming: String
    """The message being written."""
    var streaming_changed: Bool
    var prompts: List[ClaudePrompt]
    var busy: Bool
    var busy_since_ms: Int
    var activity: String
    """What Claude is doing besides working: compacting, retrying."""
    var failed: Bool
    """The last turn ended in an error."""
    var model: String
    var mode: String
    var refused_modes: List[String]
    var _asked_mode: String
    var commands: List[String]
    var session_id: String
    var attention_events: Int
    var suggestion: String
    """Claude's guess at the user's next message, after a turn (its
    ``--prompt-suggestions``); "" once another turn starts."""
    var name: String
    """What the user called the chat (``rename``); "" for none."""
    var models: List[ClaudeModel]
    """What Claude offers, as the relay last said; empty until it has."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.dir = String("")
        self.cwd = String("")
        self.project = String("")
        self.resume = String("")
        self.stream = LineStream()
        self.next = 0
        self.live = False
        self.gone = False
        self.problem = String("")
        self._retry_ms = 0
        self.items = List[ClaudeItem]()
        self.changed_from = 0
        self.streaming = String("")
        self.streaming_changed = False
        self.prompts = List[ClaudePrompt]()
        self.busy = False
        self.busy_since_ms = 0
        self.activity = String("")
        self.failed = False
        self.model = String("")
        self.mode = String("")
        self.refused_modes = List[String]()
        self._asked_mode = String("")
        self.commands = List[String]()
        self.session_id = String("")
        self.attention_events = 0
        self.suggestion = String("")
        self.name = String("")
        self.models = List[ClaudeModel]()

    # --- connection -------------------------------------------------------

    def start(mut self):
        """Attach to the relay, starting it if it isn't running. With a
        ``cwd`` the session is created when it doesn't exist."""
        var relay = relay_binary()
        if len(relay.as_bytes()) == 0:
            self.problem = String("The Claude relay (tk-claude) isn't built")
            return
        var argv = List[String]()
        # ``LspProcess`` passes on a fixed set of variables; Claude and
        # what it runs need these too.
        argv.append(String("/usr/bin/env"))
        for name in ["SSH_AUTH_SOCK", "CLAUDE_CONFIG_DIR", "TK_CLAUDE"]:
            var value = getenv_value(String(name))
            if len(value.as_bytes()) > 0:
                argv.append(String(name) + "=" + value)
        argv.append(relay)
        argv.append(String("attach"))
        argv.append(self.dir)
        argv.append(String("--from"))
        argv.append(String(self.next))
        if len(self.cwd.as_bytes()) > 0:
            argv.append(String("--cwd"))
            argv.append(self.cwd)
            argv.append(String("--project"))
            argv.append(self.project)
            if len(self.resume.as_bytes()) > 0:
                argv.append(String("--resume"))
                argv.append(self.resume)
        self.live = False
        self._set_streaming(String(""))
        if not self.stream.start(argv):
            self.problem = String("Can't start the Claude relay")
            return
        self.problem = String("")
        external_call["tk_wake_watch", NoneType](self.stream.process.stdout_fd)

    def detach(mut self):
        """Stop looking. The session goes on."""
        self.stream.cancel()
        self.live = False

    def stop(mut self):
        """End the session, on every screen. Claude keeps its transcript."""
        self.stream.cancel()
        self.gone = True
        self.busy = False
        stop_claude_session(self.dir)

    def output_pending(self) -> Bool:
        return self.stream.output_pending()

    def tick(mut self):
        if self.gone or len(self.dir.as_bytes()) == 0:
            return
        if not self.stream.is_active():
            if len(self.problem.as_bytes()) == 0 and self._retry_ms > 0 \
                    and monotonic_ms() >= self._retry_ms:
                self._retry_ms = 0
                self.start()
            return
        var deadline = monotonic_ms() + _TICK_MS
        while True:
            var got = self.stream.tick()
            for ref line in got[0]:
                self._heard_line(line)
            if got[1]:
                self.live = False
                self._retry_ms = monotonic_ms() + _RETRY_MS
                return
            if monotonic_ms() >= deadline or not self.stream.output_pending():
                return

    def _heard_line(mut self, line: String):
        var tab = line.find("\t").or_else(-1)
        if tab < 0:
            return
        var event: JsonValue
        try:
            if tab != 1 or not line.startswith("-"):
                self.next = Int(byte_slice(line, 0, tab)) + 1
            event = parse_json(byte_slice(line, tab + 1, len(line.as_bytes())))
        except:
            return
        self.heard(event)

    # --- what the user does -----------------------------------------------

    def _send(mut self, message: JsonValue):
        if self.gone:
            return
        if not self.stream.is_active():
            self.start()
        self.stream.write_line(encode_json(message))

    def say(mut self, text: String):
        var message = _op("say")
        message.put(String("text"), json_str(text))
        self._send(message)

    def interrupt(mut self):
        self._send(_op("interrupt"))

    def set_model(mut self, model: String):
        var message = _op("model")
        message.put(String("model"), json_str(model))
        self._send(message)

    def rename(mut self, name: String):
        """Call the chat ``name`` on every screen ("" for its first
        message): the relay keeps it, and says ``renamed``."""
        var message = _op("rename")
        message.put(String("title"), json_str(name))
        self._send(message)

    def set_mode(mut self, mode: String):
        self._asked_mode = mode
        var message = _op("mode")
        message.put(String("mode"), json_str(mode))
        self._send(message)

    def allow(mut self, prompt: ClaudePrompt, input: JsonValue, permission: Optional[JsonValue]):
        """Answer ``prompt`` with yes: ``input`` is the tool's (an
        ``AskUserQuestion``'s with the answers in it), ``permission`` what
        to allow from now on as well."""
        var response = json_object()
        response.put(String("behavior"), json_str(String("allow")))
        response.put(String("updatedInput"), input)
        if permission:
            var permissions = parse_or_null(String("[]"))
            permissions.append(permission.value())
            response.put(String("updatedPermissions"), permissions)
        self._answer(prompt, response)

    def deny(mut self, prompt: ClaudePrompt, reason: String):
        """Answer with no. With a ``reason`` Claude goes on from that;
        without, it stops."""
        var response = json_object()
        response.put(String("behavior"), json_str(String("deny")))
        if len(reason.as_bytes()) > 0:
            response.put(String("message"), json_str(reason))
        else:
            response.put(String("message"), json_str(String("The user said no.")))
            response.put(String("interrupt"), json_bool(True))
        self._answer(prompt, response)

    def _answer(mut self, prompt: ClaudePrompt, response: JsonValue):
        var message = _op("answer")
        message.put(String("request_id"), json_str(prompt.request_id))
        message.put(String("response"), response)
        self._send(message)

    # --- events -----------------------------------------------------------

    def _changed(mut self, index: Int):
        self.changed_from = min(self.changed_from, index)

    def _add(mut self, var item: ClaudeItem):
        self._changed(len(self.items))
        self.items.append(item^)

    def _notice(mut self, var text: String):
        self._add(ClaudeItem(ClaudeItemKind.notice, text^))

    def _set_streaming(mut self, var text: String):
        self.streaming = text^
        self.streaming_changed = True

    def _set_busy(mut self, busy: Bool):
        if busy and not self.busy:
            self.busy_since_ms = monotonic_ms()
            self.failed = False
            self.suggestion = String("")
        self.busy = busy
        self.activity = String("")

    def _turn_over(mut self):
        self._set_busy(False)
        self._set_streaming(String(""))
        self.prompts = List[ClaudePrompt]()
        for item_index in range(len(self.items)):
            if self.items[item_index].kind == ClaudeItemKind.tool \
                    and self.items[item_index].state == ToolState.running:
                self.items[item_index].state = ToolState.stopped
                self._changed(item_index)

    def heard(mut self, event: JsonValue):
        """Take in one event of the relay's (see its ``events.rs``)."""
        var kind = json_get_string(event, String("type"))
        if kind == "relay":
            self._heard_relay(event)
        elif kind == "stream_event":
            self._heard_stream(_member(event, String("event")))
        elif kind == "assistant" or kind == "user":
            self._heard_message(kind == "assistant", event)
        elif kind == "control_request":
            self.prompts.append(ClaudePrompt(
                json_get_string(event, String("request_id")),
                _member(event, String("request")),
            ))
            if self.live:
                self.attention_events += 1
        elif kind == "control_cancel_request":
            self._drop_prompt(json_get_string(event, String("request_id")))
        elif kind == "result":
            self._turn_over()
            self.failed = json_get_bool(event, String("is_error"), False) \
                and json_get_string(event, String("subtype")) != "error_during_execution"
            if self.failed:
                var reason = json_get_string(event, String("result"))
                # Claude's last message usually says the same.
                if len(self.items) == 0 or self.items[len(self.items) - 1].text != reason:
                    self._notice(
                        reason if len(reason.as_bytes()) > 0
                        else json_get_string(event, String("subtype")),
                    )
            if self.live:
                self.attention_events += 1
        elif kind == "system":
            self._heard_system(event)
        elif kind == "prompt_suggestion" and not self.busy:
            self.suggestion = json_get_string(event, String("suggestion"))

    def _drop_prompt(mut self, request_id: String):
        var kept = List[ClaudePrompt]()
        for ref prompt in self.prompts:
            if prompt.request_id != request_id:
                kept.append(prompt.copy())
        self.prompts = kept^

    def _heard_relay(mut self, event: JsonValue):
        var what = json_get_string(event, String("event"))
        if what == "said":
            self._add(ClaudeItem(
                ClaudeItemKind.said, json_get_string(event, String("text")),
            ))
            self._set_busy(True)
        elif what == "resumed":
            # ``/resume``: another conversation from here on.
            self._turn_over()
            self.items = List[ClaudeItem]()
            self.changed_from = 0
            self.failed = False
            self.session_id = String("")
            self.suggestion = String("")
        elif what == "live":
            self.live = True
            # It exists. If another screen ends it, coming back mustn't
            # make a new one.
            self.cwd = String("")
            self.next = json_get_int(event, String("next"), self.next)
            if not self.busy:
                self._turn_over()
        elif what == "answered":
            self._drop_prompt(json_get_string(event, String("request_id")))
        elif what == "renamed":
            self.name = json_get_string(event, String("title"))
        elif what == "models":
            var models = List[ClaudeModel]()
            var listed = _member(event, String("models"))
            if listed.is_array():
                for ref model in listed.arr_v:
                    models.append(ClaudeModel(
                        json_get_string(model, String("value")),
                        json_get_string(model, String("name")),
                        json_get_string(model, String("description")),
                        json_get_bool(model, String("more"), False),
                        json_get_string(model, String("resolved")),
                    ))
            if len(models) > 0:
                self.models = models^
        elif what == "mode":
            self.mode = json_get_string(event, String("mode"))
        elif what == "model":
            self.model = json_get_string(event, String("model"))
        elif what == "refused":
            var message = json_get_string(event, String("message"))
            if len(self._asked_mode.as_bytes()) > 0 and self._asked_mode != self.mode:
                self.refused_modes.append(self._asked_mode)
                self._asked_mode = String("")
            self._notice(message^)
        elif what == "ended":
            var was_busy = self.busy
            self._turn_over()
            var message = json_get_string(event, String("message"))
            if json_get_bool(event, String("restarted"), False):
                if was_busy:
                    self._notice(String("Claude was stopped in the middle of this"))
            elif json_get_int(event, String("status"), 0) != 0 or was_busy:
                self.failed = True
                self._notice(
                    String("Claude stopped")
                    + (String(": ") + message if len(message.as_bytes()) > 0 else String("")),
                )
                if self.live:
                    self.attention_events += 1
        elif what == "failed":
            var message = json_get_string(event, String("message"))
            if String("no such session") in message:
                self.gone = True
            else:
                self.problem = message
            self._turn_over()

    def _heard_stream(mut self, event: JsonValue):
        var kind = json_get_string(event, String("type"))
        if kind == "message_start":
            if not self.busy:
                self._set_busy(True)
            self.activity = String("")
            self._set_streaming(String(""))
        elif kind == "content_block_delta":
            var delta = event.object_index(String("delta"))
            if delta >= 0:
                var text = json_get_string(event.obj_v[delta].value, String("text"))
                if len(text.as_bytes()) > 0:
                    append_in_place(self.streaming, text)
                    self.streaming_changed = True

    def _heard_message(mut self, from_claude: Bool, event: JsonValue):
        if from_claude:
            self._set_streaming(String(""))
        var content = _member(_member(event, String("message")), String("content"))
        var shown = not json_get_bool(event, String("isSynthetic"), False)
        if content.is_string():
            if from_claude:
                self._add(ClaudeItem(ClaudeItemKind.text, content.as_str()))
            elif shown:
                self._heard_user_text(content.as_str())
            return
        for ref block in content.arr_v:
            var kind = json_get_string(block, String("type"))
            if kind == "text":
                var text = json_get_string(block, String("text"))
                if from_claude:
                    if len(text.strip().as_bytes()) > 0:
                        self._add(ClaudeItem(ClaudeItemKind.text, text^))
                elif shown:
                    self._heard_user_text(text)
            elif kind == "tool_use":
                var item = ClaudeItem(ClaudeItemKind.tool, String(""))
                item.tool = json_get_string(block, String("name"))
                item.tool_id = json_get_string(block, String("id"))
                item.input = _member(block, String("input"))
                item.state = ToolState.running
                self._add(item^)
            elif kind == "tool_result":
                self._heard_result(block)
            elif kind == "image" and not from_claude:
                self._notice(String("[image]"))

    def _heard_user_text(mut self, text: String):
        """A user message Claude reports: from before the relay (a resumed
        transcript), or Claude Code's own words in the user's name."""
        if text.startswith("[Request interrupted"):
            self._notice(String("Interrupted"))
            return
        # How a transcript records a slash command and what it printed.
        for tag in ["local-command-stdout", "local-command-stderr"]:
            var inside = _between(text, String("<") + tag + ">", String("</") + tag + ">")
            if inside:
                if len(inside.value().strip().as_bytes()) > 0:
                    self._add(ClaudeItem(ClaudeItemKind.text, inside.take()))
                return
        var command = _between(text, String("<command-name>"), String("</command-name>"))
        if command:
            var arguments = _between(text, String("<command-args>"), String("</command-args>"))
            var said = command.take()
            if arguments and len(arguments.value().as_bytes()) > 0:
                said = said + " " + arguments.value()
            self._add(ClaudeItem(ClaudeItemKind.said, said^))
            return
        if text.startswith("<") and not self.live:
            return
        self._add(ClaudeItem(ClaudeItemKind.said, text))

    def _heard_result(mut self, block: JsonValue):
        var tool_id = json_get_string(block, String("tool_use_id"))
        var content = _member(block, String("content"))
        var text = String("")
        if content.is_string():
            text = content.as_str()
        for ref part in content.arr_v:
            if len(text.as_bytes()) > 0:
                text += "\n"
            if json_get_string(part, String("type")) == "image":
                text += "[image]"
            else:
                text += json_get_string(part, String("text"))
        # The latest is the likely one.
        for back in range(len(self.items)):
            var item_index = len(self.items) - 1 - back
            if self.items[item_index].tool_id == tool_id \
                    and self.items[item_index].kind == ClaudeItemKind.tool:
                self.items[item_index].result = text^
                self.items[item_index].state = (
                    ToolState.failed if json_get_bool(block, String("is_error"), False)
                    else ToolState.done
                )
                self._changed(item_index)
                return

    def _heard_system(mut self, event: JsonValue):
        var subtype = json_get_string(event, String("subtype"))
        if subtype == "init":
            var session_id = json_get_string(event, String("session_id"))
            if len(self.session_id.as_bytes()) > 0 and session_id != self.session_id:
                # ``/clear``: Claude has forgotten all that.
                self.items = List[ClaudeItem]()
                self.changed_from = 0
                self.suggestion = String("")
                self._notice(String("New conversation"))
            self.session_id = session_id
            self.model = json_get_string(event, String("model"))
            self.mode = json_get_string(event, String("permissionMode"))
            self.commands = json_get_string_array(event, String("slash_commands"))
        elif subtype == "status":
            var mode = json_get_string(event, String("permissionMode"))
            if len(mode.as_bytes()) > 0:
                self.mode = mode
            var status = json_get_string(event, String("status"))
            self.activity = String("Compacting the conversation") \
                if status == "compacting" else String("")
        elif subtype == "api_retry":
            self.activity = String("Can't reach Claude, trying again")
        elif subtype == "compact_boundary":
            self._notice(String("Conversation compacted"))
        elif subtype == "local_command_output":
            self._add(ClaudeItem(
                ClaudeItemKind.text, json_get_string(event, String("content")),
            ))

    # --- state ------------------------------------------------------------

    def task_claude(self) -> TaskClaude:
        if self.gone:
            return TaskClaude.none
        if len(self.prompts) > 0:
            return TaskClaude.blocked
        if self.busy:
            return TaskClaude.working
        if self.failed:
            return TaskClaude.failed
        return TaskClaude.idle


    def title(self) -> String:
        """What the conversation is called: its name, else the first thing
        said in it, "" when nothing has been."""
        if len(self.name.as_bytes()) > 0:
            return self.name
        for ref item in self.items:
            if item.kind == ClaudeItemKind.said:
                return _clip(item.text)
        return String("")

    def latest(self) -> String:
        """The end of the conversation in a line: Claude's last words."""
        for back in range(len(self.items)):
            ref item = self.items[len(self.items) - 1 - back]
            if item.kind == ClaudeItemKind.text or item.kind == ClaudeItemKind.notice:
                return _clip(item.text)
        return String("")


def _clip(text: String) -> String:
    """``text`` on one line, not all of it: for a list."""
    var out = String("")
    for word in text.split():
        if len(out.as_bytes()) > 0:
            out += " "
        out += String(word)
        if len(out.as_bytes()) > 160:
            return out + "…"
    return out^


def _op(name: StaticString) -> JsonValue:
    var message = json_object()
    message.put(String("op"), json_str(String(name)))
    return message^


def parse_or_null(text: String) -> JsonValue:
    try:
        return parse_json(text)
    except:
        return JsonValue()


def _between(text: String, start: String, end: String) -> Optional[String]:
    var lo = text.find(start)
    if not lo:
        return Optional[String]()
    var from_byte = lo.value() + len(start.as_bytes())
    var hi = text.find(end, from_byte)
    if not hi:
        return Optional[String]()
    return Optional[String](byte_slice(text, from_byte, hi.value()))


# --- where sessions are ----------------------------------------------------


def relay_binary() -> String:
    """The ``tk-claude`` to run, "" when there's none: next to the app's
    executable (the working directory is its Resources), or the checkout's."""
    for candidate in [
        "../MacOS/tk-claude", "app/claude-relay/target/release/tk-claude",
    ]:
        var path = realpath(String(candidate))
        if len(path.as_bytes()) > 0:
            return path
    return String("")


def claude_sessions_dir() -> String:
    return getenv_value(String("HOME")) + "/.config/turbokod/claude"


def new_claude_session_dir() -> String:
    """A directory for a new session (the relay makes it). Its name is
    short: a socket goes in it, and a socket's path can't be long."""
    var number = 1
    while True:
        var dir = join_path(claude_sessions_dir(), String(number))
        if not stat_file(dir).ok:
            return dir
        number += 1


struct ClaudeSessionInfo(Copyable, Movable):
    var dir: String
    var dock: String
    """Where its pane was docked (``dock_spec``), "" when unknown."""
    var auto_hide: Bool
    var created: Int

    def __init__(out self, dir: String, created: Int):
        self.dir = dir
        self.created = created
        self.dock = String("")
        self.auto_hide = False
        try:
            var words = List(read_file(join_path(dir, String("dock"))).split(" "))
            if len(words) == 2:
                self.dock = String(words[0])
                self.auto_hide = String(words[1]) == "1"
        except:
            pass


def claude_project_sessions(project: String) -> List[ClaudeSessionInfo]:
    """The sessions of ``project``, oldest first."""
    var out = List[ClaudeSessionInfo]()
    var root = claude_sessions_dir()
    for ref name in list_directory(root):
        var dir = join_path(root, name)
        var meta: JsonValue
        try:
            var text = read_file(join_path(dir, String("meta.json")))
            if len(text.as_bytes()) == 0:
                continue
            meta = parse_json(text)
        except:
            continue
        if json_get_string(meta, String("project")) != project:
            continue
        var found = ClaudeSessionInfo(dir, json_get_int(meta, String("created"), 0))
        var at = len(out)
        while at > 0 and out[at - 1].created > found.created:
            at -= 1
        out.insert(at, found^)
    return out^


def store_claude_dock(dir: String, spec: String, auto_hide: Bool):
    """Record where a session's pane is docked, for when it comes back."""
    # Not after the session went: that would make its directory again.
    if stat_file(join_path(dir, String("meta.json"))).ok:
        _ = write_file(
            join_path(dir, String("dock")), spec + (" 1" if auto_hide else " 0"),
        )


def stop_claude_session(dir: String):
    """Tell the relay to end the session in ``dir``. It's quick: the relay
    is told, not waited for."""
    var stream = LineStream()
    if not stream.start([relay_binary(), String("stop"), dir]):
        return
    # Reaped by the read of its end; it has nothing to say.
    var deadline = monotonic_ms() + 1000
    while stream.is_active() and monotonic_ms() < deadline:
        _ = stream.tick()
        _ = external_call["usleep", Int32](UInt32(1000))
    stream.cancel()


def tmux_claude_session(tmux_session: String) -> Tuple[String, String]:
    """``(session id, status)`` of the Claude Code running in a tmux
    session, from the files it keeps about its running sessions; empty when
    there's none."""
    var home = getenv_value(String("CLAUDE_CONFIG_DIR"))
    if len(home.as_bytes()) == 0:
        home = getenv_value(String("HOME")) + "/.claude"
    var root = join_path(home, String("sessions"))
    for ref name in list_directory(root):
        if not name.endswith(".json"):
            continue
        var session: JsonValue
        try:
            session = parse_json(read_file(join_path(root, name)))
        except:
            continue
        if json_get_string(session, String("tmux")).startswith(tmux_session + ":"):
            return (
                json_get_string(session, String("sessionId")),
                json_get_string(session, String("status")),
            )
    return (String(""), String(""))

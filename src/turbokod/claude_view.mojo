"""A Claude conversation drawn in cells: the text version of the chat pane.

Top to bottom: the transcript (markdown, one line per tool call, opened with
a click), a line saying what Claude is doing, the prompt that needs an answer
with its choices, the message being typed, and the model and mode.

``TerminalPane`` embeds one instead of a pty when it's a chat (``is_chat``).
What the conversation is lives in ``ClaudeSession``; this owns only what's
about looking at it: scrolling, which tools are open, the draft.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .canvas import Canvas, HOST_IMAGE, HostItem, SCALE_ONE
from .cell import Cell, FONT_TERMINAL
from .claude_session import (
    ClaudeItem, ClaudeItemKind, ClaudePrompt, ClaudeSession, ToolState, parse_or_null,
)
from .clipboard import CLIP_COPY, clipboard_chord, clipboard_copy
from .colors import (
    Attr, BLACK, ColorRun, CYAN, LIGHT_CYAN, LIGHT_GREEN, LIGHT_RED, LIGHT_YELLOW,
    PANE_BG, PANE_FG, STYLE_BOLD,
)
from .events import (
    Event, EVENT_KEY, EVENT_MOUSE, EVENT_PASTE, KEY_DOWN, KEY_ENTER,
    KEY_ESC, KEY_PAGEDOWN, KEY_PAGEUP, KEY_TAB, KEY_UP, MOD_ALT, MOD_CTRL,
    MOD_NONE, MOD_SHIFT, MOUSE_BUTTON_LEFT, MOUSE_WHEEL_DOWN, MOUSE_WHEEL_UP,
)
from .geometry import Point, Rect
from .grid_frame import GridFrame
from .highlight import GrammarRegistry, extension_of
from .json import (
    JsonValue, encode_json, json_get_bool, json_get_string, json_object, json_str,
)
from .markdown import (
    RichLine, RichLink, code_lines, inline_markdown, muted_attr, render_markdown, text_attr,
)
from .output_links import LinkLatch, OutputLink, paint_row_links
from .painter import Painter
from .file_io import join_path, stat_file
from .open_url import shows_as_image
from .posix import monotonic_ms
from .scrollbar import ScrollBarArea
from .string_utils import (
    byte_slice, cells_between, display_columns, split_lines, truncate_to_columns,
)
from .text_area import TextArea
from .text_view import TextLog


comptime _SHOWN_ITEMS = 300
"""Items laid out at first; "Earlier messages" shows as many more."""

comptime _RESULT_LINES = 200
"""Lines of an opened tool's result."""

comptime _PROMPT_SETTLE_MS = 500
"""A prompt takes no Enter or number for this long after it appears: it
may have come up under a message being sent."""

comptime _INPUT_ROWS = 8
comptime _KEY_J = UInt32(0x6A)


enum ChoiceKind(ImplicitlyCopyable, Equatable):
    case allow
    case suggestion
    """Allow, and what Claude suggested allowing from now on."""
    case deny
    case option
    """An answer to a question."""
    case submit
    """The checked answers of a question that takes several."""
    case model
    case mode


struct Choice(Copyable, Movable):
    var kind: ChoiceKind
    var label: String
    var detail: String
    var value: String
    """The model or mode, or a suggestion's JSON."""
    var checked: Bool

    def __init__(
        out self, kind: ChoiceKind, var label: String, var detail: String = String(""),
        var value: String = String(""),
    ):
        self.kind = kind
        self.label = label^
        self.detail = detail^
        self.value = value^
        self.checked = False


def mode_label(mode: String) -> String:
    if mode == "acceptEdits":
        return String("accept edits")
    if mode == "bypassPermissions":
        return String("allow everything")
    if mode == "default" or len(mode.as_bytes()) == 0:
        return String("ask first")
    return mode


def suggestion_label(suggestion: JsonValue) -> String:
    """What a permission suggestion allows from now on, as a choice."""
    var kind = json_get_string(suggestion, String("type"))
    var destination = json_get_string(suggestion, String("destination"))
    var scope = String(" in this session")
    if destination == "localSettings" or destination == "projectSettings":
        scope = String(" in this project")
    elif destination == "userSettings":
        scope = String(" everywhere")
    if kind == "setMode":
        var mode = json_get_string(suggestion, String("mode"))
        if mode == "acceptEdits":
            return String("Allow all edits") + scope
        return String("Allow, and switch to ") + mode_label(mode)
    var what = String("")
    var rules = suggestion.object_get(String("rules"))
    if rules:
        for ref rule in rules.value().arr_v:
            if len(what.as_bytes()) > 0:
                what += ", "
            what += json_get_string(rule, String("toolName"))
            var content = json_get_string(rule, String("ruleContent"))
            if len(content.as_bytes()) > 0:
                what += "(" + content + ")"
    var directories = suggestion.object_get(String("directories"))
    if directories:
        for ref directory in directories.value().arr_v:
            if len(what.as_bytes()) > 0:
                what += ", "
            what += directory.as_str()
    if len(what.as_bytes()) == 0:
        return String("Allow, and remember") + scope
    return String("Always allow ") + what + scope


def _relative(path: String, root: String) -> String:
    if len(root.as_bytes()) > 0 and path.startswith(root + "/"):
        return byte_slice(path, len(root.as_bytes()) + 1, len(path.as_bytes()))
    return path


def _first_line(text: String) -> String:
    return String(split_lines(text)[0].strip())


def tool_summary(tool: String, input: JsonValue, root: String) -> String:
    """What a tool call is about, in a line."""
    if tool == "TodoWrite":
        var todos = input.object_get(String("todos"))
        var done = 0
        if not todos:
            return String("")
        for ref todo in todos.value().arr_v:
            if json_get_string(todo, String("status")) == "completed":
                done += 1
        return String(done) + " of " + String(todos.value().array_len()) + " done"
    if tool == "AskUserQuestion":
        var questions = input.object_get(String("questions"))
        if questions and questions.value().array_len() > 0:
            return json_get_string(questions.value().arr_v[0], String("question"))
    for key in ["file_path", "notebook_path"]:
        var path = json_get_string(input, String(key))
        if len(path.as_bytes()) > 0:
            return _relative(path, root)
    for key in ["command", "pattern", "query", "url", "description", "skill", "prompt"]:
        var value = json_get_string(input, String(key))
        if len(value.as_bytes()) > 0:
            return _first_line(value)
    for ref member in input.obj_v:
        if member.value.is_string():
            return _first_line(member.value.as_str())
    return String("")


comptime _IMAGE_ROWS = 8
"""How tall a picture in the transcript is, in rows."""
comptime _IMAGE_COLUMNS = 40
"""How wide at most; the host fits the picture in, at the left."""


@fieldwise_init
struct _ChatImage(Copyable, Movable):
    """A picture in the transcript: blank log lines the host draws it over
    (``HOST_IMAGE``)."""
    var path: String
    """Absolute."""
    var first_line: Int
    var columns: Int


struct ClaudeView(Copyable, Movable):
    var session: ClaudeSession
    var draft: TextArea
    var link_click: LinkLatch

    # The transcript, laid out.
    var _log: TextLog
    var _bar: ScrollBarArea
    var _width: Int
    var _first_item: Int
    var _item_lines: List[Int]
    """Where in ``_log`` each laid-out item starts."""
    var _line_items: List[Int]
    """Per log line that opens or closes an item: which. -1 for others, -2
    for "Earlier messages"."""
    var _line_links: List[List[RichLink]]
    var _line_images: List[Int]
    """Per log line: the picture (``_images``) it is a row of, or -1."""
    var _images: List[_ChatImage]
    var _images_shown: Bool
    """Whether the last canvas drew pictures (``host_draws_images``): the
    layout has room for them only then."""
    var _items_end: Int
    """The log's lines before the message being written."""
    var _toggled: List[Bool]
    """Per item: opened or closed by hand, against its default."""
    var _asked_tool: String
    """The tool call the prompt is about, which is shown open."""

    # The prompt.
    var _prompt_id: String
    var _prompt_log: TextLog
    var _prompt_lines: List[Int]
    """Per line of ``_prompt_log``: its choice, or -1."""
    var _prompt_since_ms: Int
    var _choices: List[Choice]
    var _chosen: Int
    var _question: Int
    var _answers: JsonValue
    var _picking: Bool
    """The choices are ours (model, mode), not Claude's."""

    # What's on screen, for the mouse.
    var _frame: GridFrame
    var _log_rect: Rect
    var _prompt_rect: Rect
    var _model_rect: Rect
    var _mode_rect: Rect
    var _links: List[OutputLink]
    var _recalled: Int
    """How many messages back Up has gone; 0 for the draft."""

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self):
        self.session = ClaudeSession()
        self.draft = TextArea()
        self.link_click = LinkLatch()
        self._log = TextLog(text_attr())
        self._bar = ScrollBarArea()
        self._width = -1
        self._first_item = 0
        self._item_lines = List[Int]()
        self._line_items = List[Int]()
        self._line_links = List[List[RichLink]]()
        self._line_images = List[Int]()
        self._images = List[_ChatImage]()
        self._images_shown = False
        self._items_end = 0
        self._toggled = List[Bool]()
        self._asked_tool = String("")
        self._prompt_id = String("")
        self._prompt_log = TextLog(text_attr())
        self._prompt_lines = List[Int]()
        self._prompt_since_ms = 0
        self._choices = List[Choice]()
        self._chosen = 0
        self._question = 0
        self._answers = json_object()
        self._picking = False
        self._frame = GridFrame.empty(FONT_TERMINAL)
        self._log_rect = Rect.empty()
        self._prompt_rect = Rect.empty()
        self._model_rect = Rect.empty()
        self._mode_rect = Rect.empty()
        self._links = List[OutputLink]()
        self._recalled = 0

    # --- the transcript ---------------------------------------------------

    def _push(mut self, line: RichLine, item: Int = -1):
        self._line_items.append(item)
        self._line_links.append(line.links.copy())
        self._line_images.append(-1)
        self._log.push_rich(line.text, line.attr, line.runs.copy(), line.hang)

    def _push_image(mut self, path: String):
        """Room for a picture of ``path`` (relative to the project, or
        absolute), when the host draws them and the file is there."""
        if not self._images_shown or not shows_as_image(path):
            return
        var absolute = path if path.startswith("/") \
            else join_path(self.session.project, path)
        if not stat_file(absolute).ok:
            return
        var block = len(self._images)
        self._images.append(_ChatImage(
            absolute, len(self._line_items), max(1, min(self._width - 2, _IMAGE_COLUMNS)),
        ))
        for _ in range(_IMAGE_ROWS):
            self._push(RichLine(String(""), text_attr()))
            self._line_images[len(self._line_images) - 1] = block

    def _push_images(mut self, lines: List[RichLine]):
        """Pictures of the images the lines link to, each once."""
        var seen = List[String]()
        for ref line in lines:
            for ref link in line.links:
                if link.target in seen or not shows_as_image(link.target):
                    continue
                seen.append(link.target)
                self._push_image(link.target)

    def _cut(mut self, lines: Int):
        self._log.truncate(lines)
        self._line_items.shrink(min(lines, len(self._line_items)))
        self._line_links.shrink(min(lines, len(self._line_links)))
        self._line_images.shrink(min(lines, len(self._line_images)))
        while len(self._images) > 0 and self._images[len(self._images) - 1].first_line >= lines:
            _ = self._images.pop()

    def _lay_out(mut self, width: Int, mut registry: GrammarRegistry):
        """Bring ``_log`` up to date: from the first item that changed on,
        and the message being written."""
        ref items = self.session.items
        var asked = self.session.prompts[0].tool_id if len(self.session.prompts) > 0 \
            else String("")
        if asked != self._asked_tool:
            for item_index in range(len(items)):
                if items[item_index].kind == ClaudeItemKind.tool and (
                    items[item_index].tool_id == asked
                    or items[item_index].tool_id == self._asked_tool
                ):
                    self.session.changed_from = min(self.session.changed_from, item_index)
            self._asked_tool = asked
        if len(items) < self._first_item + len(self._item_lines) \
                and self.session.changed_from == 0:
            # Started over.
            self._first_item = 0
            self._toggled = List[Bool]()
            self._width = -1
        if self._width != width:
            self._width = width
            self._cut(0)
            self._item_lines = List[Int]()
            self._first_item = max(self._first_item, len(items) - _SHOWN_ITEMS) \
                if len(self._toggled) == 0 else self._first_item
            self.session.changed_from = 0
            if self._first_item > 0:
                self._push(RichLine(
                    String("▲ Earlier messages (") + String(self._first_item) + ")",
                    muted_attr(),
                ), -2)
            self._items_end = len(self._line_items)
        while len(self._toggled) < len(items):
            self._toggled.append(False)
        var first = max(self.session.changed_from, self._first_item)
        if first < len(items) or self.session.changed_from < len(items):
            var laid_out = first - self._first_item
            if laid_out < len(self._item_lines):
                self._cut(self._item_lines[laid_out])
                self._item_lines.shrink(laid_out)
            else:
                self._cut(self._items_end)
            for item_index in range(self._first_item + len(self._item_lines), len(items)):
                self._item_lines.append(len(self._line_items))
                self._push_item(item_index, registry)
            self._items_end = len(self._line_items)
            self.session.streaming_changed = True
        self.session.changed_from = len(items)
        if self.session.streaming_changed:
            self.session.streaming_changed = False
            self._cut(self._items_end)
            if len(self.session.streaming.strip().as_bytes()) > 0:
                self._push(RichLine(String(""), text_attr()))
                for ref line in render_markdown(self.session.streaming, width, registry):
                    self._push(line)

    def _is_open(self, item_index: Int) -> Bool:
        ref item = self.session.items[item_index]
        var by_default = item.tool == "TodoWrite" or item.tool == "ExitPlanMode" \
            or (len(self._asked_tool.as_bytes()) > 0 and item.tool_id == self._asked_tool)
        return by_default != self._toggled[item_index]

    def _push_item(mut self, item_index: Int, mut registry: GrammarRegistry):
        var item = self.session.items[item_index].copy()
        var after_tool = item_index > 0 \
            and self.session.items[item_index - 1].kind == ClaudeItemKind.tool
        if len(self._line_items) > 0 \
                and not (item.kind == ClaudeItemKind.tool and after_tool):
            self._push(RichLine(String(""), text_attr()))
        match item.kind:
            case .said:
                var attr = text_attr().add_style(STYLE_BOLD)
                var prefix = String("> ")
                for ref text in split_lines(item.text):
                    var line = RichLine(String(""), attr, 2)
                    line.add(prefix, Attr(LIGHT_YELLOW, PANE_BG, STYLE_BOLD))
                    line.add(text, attr)
                    self._push(line)
                    prefix = String("  ")
            case .text:
                var lines = render_markdown(item.text, self._width, registry)
                for ref line in lines:
                    self._push(line)
                self._push_images(lines)
            case .notice:
                for ref text in split_lines(item.text):
                    self._push(RichLine(text, muted_attr()))
            case .tool:
                self._push_tool(item_index, item, registry)

    def _push_tool(
        mut self, item_index: Int, item: ClaudeItem, mut registry: GrammarRegistry,
    ):
        var open = self._is_open(item_index)
        var color = LIGHT_CYAN
        var after = String("")
        if item.state == ToolState.running:
            color = LIGHT_YELLOW
            after = String(" …")
        elif item.state == ToolState.failed:
            color = LIGHT_RED
        elif item.state == ToolState.stopped:
            after = String(" (stopped)")
        var head = RichLine(String(""), text_attr(), 2)
        head.add(String("▼ " if open else "► "), muted_attr())
        head.add(item.tool, Attr(color, PANE_BG, STYLE_BOLD))
        var summary = tool_summary(item.tool, item.input, self.session.project)
        if not open:
            # One row each: the rest is a click away.
            summary = truncate_to_columns(
                summary, max(self._width - display_columns(item.tool) - 12, 8),
            )
        head.add(String(" ") + summary, text_attr())
        var change = _edit_strings(item.tool, item.input)
        if change:
            var counts = _change_counts(change.value()[0], change.value()[1])
            if counts[0] > 0:
                head.add(String(" +") + String(counts[0]), Attr(LIGHT_GREEN, PANE_BG))
            if counts[1] > 0:
                head.add(String(" -") + String(counts[1]), Attr(LIGHT_RED, PANE_BG))
        head.add(after, muted_attr())
        self._push(head, item_index)
        if item.tool == "Read":
            self._push_image(json_get_string(item.input, String("file_path")))
        if not open:
            if item.state == ToolState.failed and len(item.result.strip().as_bytes()) > 0:
                self._push(RichLine(
                    String("  ") + _first_line(String(item.result.strip())), muted_attr(), 2,
                ))
            return
        self._push_input(item, registry)
        if len(item.result.as_bytes()) > 0 and item.tool != "TodoWrite":
            var lines = split_lines(String(item.result.rstrip()))
            for line_index in range(min(len(lines), _RESULT_LINES)):
                self._push(RichLine(String("  ") + lines[line_index], muted_attr(), 2))
            if len(lines) > _RESULT_LINES:
                self._push(RichLine(
                    String("  … ") + String(len(lines) - _RESULT_LINES) + " more lines",
                    muted_attr(),
                ))

    def _push_input(mut self, item: ClaudeItem, mut registry: GrammarRegistry):
        """What an opened tool call was given."""
        if item.tool == "ExitPlanMode":
            for ref line in render_markdown(
                json_get_string(item.input, String("plan")), self._width, registry,
            ):
                self._push(line)
            return
        if item.tool == "TodoWrite":
            var todos = item.input.object_get(String("todos"))
            if todos:
                for ref todo in todos.value().arr_v:
                    var status = json_get_string(todo, String("status"))
                    var mark = String("  [ ] ")
                    if status == "completed":
                        mark = String("  [x] ")
                    elif status == "in_progress":
                        mark = String("  [>] ")
                    self._push(RichLine(
                        mark + json_get_string(todo, String("content")),
                        muted_attr() if status == "completed" else text_attr(), 6,
                    ))
            return
        var extension = String("")
        for key in ["file_path", "notebook_path"]:
            var path = json_get_string(item.input, String(key))
            if len(path.as_bytes()) > 0:
                extension = extension_of(path)
        var change = _edit_strings(item.tool, item.input)
        if change:
            if item.tool == "Write":
                for ref line in code_lines(
                    split_lines(change.value()[1]), extension, registry,
                ):
                    self._push(line)
                return
            for ref text in split_lines(change.value()[0]):
                self._push(RichLine(String("  - ") + text, Attr(LIGHT_RED, PANE_BG), 4))
            for ref text in split_lines(change.value()[1]):
                self._push(RichLine(String("  + ") + text, Attr(LIGHT_GREEN, PANE_BG), 4))
            return
        if item.tool == "Bash":
            for ref line in code_lines(
                split_lines(json_get_string(item.input, String("command"))),
                String("sh"), registry, String("  $ "),
            ):
                self._push(line)
            return
        for ref member in item.input.obj_v:
            var value = member.value.as_str() if member.value.is_string() \
                else encode_json(member.value)
            var prefix = String("  ") + member.key + ": "
            for ref text in split_lines(value):
                self._push(RichLine(prefix + text, text_attr(), 4))
                prefix = String("    ")

    def _toggle(mut self, item_index: Int):
        if item_index == -2:
            self._first_item = max(0, self._first_item - _SHOWN_ITEMS)
            self._width = -1
            self._log.autoscroll = False
            return
        self._toggled[item_index] = not self._toggled[item_index]
        self.session.changed_from = min(self.session.changed_from, item_index)
        # What was clicked stays where it is.
        self._log.autoscroll = False

    # --- the prompt -------------------------------------------------------

    def _sync_prompt(mut self):
        """The choices for the prompt that's first in line, when it isn't
        the one they were made for."""
        if self._picking:
            return
        var id = String("")
        if len(self.session.prompts) > 0:
            id = self.session.prompts[0].request_id
        if id == self._prompt_id:
            return
        self._prompt_id = id
        self._question = 0
        self._answers = json_object()
        self._make_choices()

    def _make_choices(mut self):
        self._choices = List[Choice]()
        self._chosen = 0
        self._prompt_since_ms = monotonic_ms()
        if len(self.session.prompts) == 0:
            return
        var prompt = self.session.prompts[0].copy()
        if prompt.tool == "AskUserQuestion":
            var question = self._current_question(prompt)
            var options = question.object_get(String("options"))
            if options:
                for ref option in options.value().arr_v:
                    self._choices.append(Choice(
                        ChoiceKind.option, json_get_string(option, String("label")),
                        json_get_string(option, String("description")),
                    ))
            if json_get_bool(question, String("multiSelect"), False):
                self._choices.append(Choice(ChoiceKind.submit, String("Send the checked ones")))
            return
        if prompt.tool == "ExitPlanMode":
            self._choices.append(Choice(
                ChoiceKind.suggestion, String("Start, and allow all edits"), String(""),
                String('{"type":"setMode","mode":"acceptEdits","destination":"session"}'),
            ))
            self._choices.append(Choice(
                ChoiceKind.suggestion, String("Start, and ask before each edit"), String(""),
                String('{"type":"setMode","mode":"default","destination":"session"}'),
            ))
            self._choices.append(Choice(
                ChoiceKind.deny, String("Keep planning"),
                String("or type what to change, then Enter"),
            ))
            return
        self._choices.append(Choice(ChoiceKind.allow, String("Allow")))
        for ref suggestion in prompt.suggestions.arr_v:
            self._choices.append(Choice(
                ChoiceKind.suggestion, suggestion_label(suggestion), String(""),
                encode_json(suggestion),
            ))
        self._choices.append(Choice(
            ChoiceKind.deny, String("Deny"), String("or type what to do instead, then Enter"),
        ))

    def _current_question(self, prompt: ClaudePrompt) -> JsonValue:
        var questions = prompt.input.object_get(String("questions"))
        if not questions:
            return JsonValue()
        return questions.value().array_at(self._question)

    def pick_model(mut self):
        """Choices for the model, where Claude's prompts go."""
        self._pick()
        for ref model in self.session.models:
            if not model.more:
                self._choices.append(Choice(
                    ChoiceKind.model, model.name, model.description, model.value,
                ))
        if len(self._choices) == 0:
            # Claude hasn't said what it offers yet.
            self._choices.append(Choice(ChoiceKind.model, String("Default"), String(""), String("default")))

    def pick_mode(mut self):
        self._pick()
        for mode in self._modes():
            var name = mode_label(mode)
            self._choices.append(Choice(
                ChoiceKind.mode, byte_slice(name, 0, 1).upper()
                    + byte_slice(name, 1, len(name.as_bytes())),
                String(""), mode,
            ))

    def _pick(mut self):
        self._picking = True
        self._choices = List[Choice]()
        self._chosen = 0
        self._prompt_since_ms = 0

    def _stop_picking(mut self):
        self._picking = False
        # Whatever Claude is asking comes back.
        self._prompt_id = String("")
        self._choices = List[Choice]()
        self._sync_prompt()

    def _modes(self) -> List[String]:
        var out = List[String]()
        for mode in ["default", "acceptEdits", "plan", "auto"]:
            if String(mode) not in self.session.refused_modes:
                out.append(String(mode))
        return out^

    def _next_mode(mut self):
        var modes = self._modes()
        var at = -1
        for mode_index in range(len(modes)):
            if modes[mode_index] == self.session.mode:
                at = mode_index
        self.session.set_mode(modes[(at + 1) % len(modes)])

    def _asking(self) -> Bool:
        return self._picking or len(self.session.prompts) > 0

    def _settled(self) -> Bool:
        return monotonic_ms() - self._prompt_since_ms >= _PROMPT_SETTLE_MS

    def _choose(mut self, index: Int):
        if index < 0 or index >= len(self._choices):
            return
        var choice = self._choices[index].copy()
        if choice.kind == ChoiceKind.model:
            self.session.set_model(choice.value)
            self._stop_picking()
            return
        if choice.kind == ChoiceKind.mode:
            self.session.set_mode(choice.value)
            self._stop_picking()
            return
        if len(self.session.prompts) == 0:
            return
        var prompt = self.session.prompts[0].copy()
        if choice.kind == ChoiceKind.allow:
            self.session.allow(prompt, prompt.input, Optional[JsonValue]())
        elif choice.kind == ChoiceKind.suggestion:
            self.session.allow(
                prompt, prompt.input, Optional[JsonValue](parse_or_null(choice.value)),
            )
        elif choice.kind == ChoiceKind.deny:
            self.session.deny(prompt, String(""))
        elif choice.kind == ChoiceKind.option:
            if json_get_bool(
                self._current_question(prompt), String("multiSelect"), False,
            ):
                self._choices[index].checked = not choice.checked
                self._chosen = index
                return
            self._answer_question(choice.label)
        else:
            var answer = String("")
            for ref option in self._choices:
                if option.checked:
                    if len(answer.as_bytes()) > 0:
                        answer += ", "
                    answer += option.label
            if len(answer.as_bytes()) > 0:
                self._answer_question(answer)

    def _answer_question(mut self, answer: String):
        """Note the answer to the question on screen; the last one's sends
        them all."""
        var prompt = self.session.prompts[0].copy()
        self._answers.put(
            json_get_string(self._current_question(prompt), String("question")),
            json_str(answer),
        )
        self._question += 1
        if self._question < prompt.input.object_get(String("questions")).value().array_len():
            self._make_choices()
            return
        var input = prompt.input.copy()
        input.put(String("answers"), self._answers)
        self.session.allow(prompt, input, Optional[JsonValue]())

    def _lay_out_prompt(mut self, width: Int):
        """The prompt and its choices as lines of ``_prompt_log``."""
        self._prompt_log = TextLog(text_attr())
        self._prompt_log.autoscroll = False
        self._prompt_lines = List[Int]()
        var title = Attr(LIGHT_YELLOW, PANE_BG, STYLE_BOLD)
        var lines = List[RichLine]()
        if self._picking:
            var for_model = len(self._choices) > 0 \
                and self._choices[0].kind == ChoiceKind.model
            lines.append(RichLine(String("Model" if for_model else "Permissions"), title))
        elif len(self.session.prompts) > 0:
            ref prompt = self.session.prompts[0]
            if prompt.tool == "AskUserQuestion":
                var question = self._current_question(prompt)
                lines.append(inline_markdown(
                    json_get_string(question, String("question")), title,
                ))
            elif prompt.tool == "ExitPlanMode":
                lines.append(RichLine(String("Go ahead with this plan?"), title))
            else:
                lines.append(RichLine(
                    String("Claude wants to use ") + prompt.tool + ": "
                    + tool_summary(prompt.tool, prompt.input, self.session.project), title, 2,
                ))
            if len(self.session.prompts) > 1:
                lines[0].add(
                    String(" (") + String(len(self.session.prompts) - 1) + " more waiting)",
                    muted_attr(),
                )
        for ref line in lines:
            self._prompt_lines.append(-1)
            self._prompt_log.push_rich(line.text, line.attr, line.runs.copy(), line.hang)
        var multiple = False
        for ref choice in self._choices:
            multiple = multiple or choice.kind == ChoiceKind.submit
        for choice_index in range(len(self._choices)):
            ref choice = self._choices[choice_index]
            var attr = Attr(BLACK, CYAN) if choice_index == self._chosen else text_attr()
            var line = RichLine(String(""), text_attr(), 3)
            line.add(String(choice_index + 1) + ". ", Attr(LIGHT_YELLOW, PANE_BG))
            if multiple and choice.kind == ChoiceKind.option:
                line.add(String("[x] " if choice.checked else "[ ] "), attr)
            line.add(choice.label, attr)
            if len(choice.detail.as_bytes()) > 0:
                line.add(String("  ") + choice.detail, muted_attr())
            self._prompt_lines.append(choice_index)
            self._prompt_log.push_rich(line.text, line.attr, line.runs.copy(), line.hang)
        # Wrapped here to know the height; painting it finds it done.
        var nowhere = Canvas(width, 1)
        self._prompt_log.paint(nowhere, Rect(0, 0, width, 1))

    # --- slash commands ---------------------------------------------------

    def _suggestion(self) -> String:
        """Claude's guess at the next message, while there's nothing else
        for the box to be: no question, nothing written."""
        if self._asking() or self._picking or not self.draft.is_empty():
            return String("")
        return self.session.suggestion

    def _completions(self) -> List[String]:
        """The slash commands that start as the draft does."""
        var out = List[String]()
        var text = self.draft.text()
        if not text.startswith("/") or String(" ") in text or String("\n") in text:
            return out^
        var typed = byte_slice(text, 1, len(text.as_bytes()))
        for ref command in self.session.commands:
            if command.startswith(typed) and command != typed:
                out.append(command)
                if len(out) == 6:
                    break
        return out^

    # --- paint ------------------------------------------------------------

    def paint(
        mut self, mut canvas: Canvas, area: Rect, focused: Bool,
        mut registry: GrammarRegistry,
    ):
        """The transcript in the terminal font, in a grid of its own
        (``_frame``); everything around it — the prompt, the input, the
        footer, the scroll bar — is the UI's, in the screen's cells.
        ``registry`` highlights the code in messages."""
        var width = area.width()
        var height = area.height()
        var left = area.a.x
        var top = area.a.y
        self._links = List[OutputLink]()
        self._log_rect = Rect.empty()
        self._prompt_rect = Rect.empty()
        self._frame = GridFrame.empty(FONT_TERMINAL)
        var painter = Painter(area)
        painter.fill(canvas, area, String(" "), text_attr())
        if width < 10 or height < 4:
            return
        self._sync_prompt()
        var bottom = area.b.y - 1
        self._paint_footer(canvas, painter, Rect(left, bottom, area.b.x, area.b.y))

        var draft_rows = min(
            self.draft.row_count(width - 2), max(1, min(_INPUT_ROWS, height // 3)),
        )
        bottom -= draft_rows
        _ = painter.put_text(
            canvas, Point(left, bottom), String(">"), Attr(LIGHT_YELLOW, PANE_BG, STYLE_BOLD),
        )
        self.draft.paint(
            canvas, Rect(left + 2, bottom, area.b.x, bottom + draft_rows), focused,
            self._suggestion(),
        )

        for ref command in self._completions():
            if bottom <= top + 2:
                break
            bottom -= 1
            _ = painter.put_text(
                canvas, Point(left + 2, bottom), String("/") + command, muted_attr(),
            )

        if self._asking():
            self._lay_out_prompt(width)
            var rows = min(len(self._prompt_log.last_visual), bottom - top - 1)
            bottom -= rows
            self._prompt_rect = Rect(left, bottom, area.b.x, bottom + rows)
            # Too tall for the pane: the choices are what has to show.
            self._prompt_log.autoscroll = True
            self._prompt_log.paint(canvas, self._prompt_rect)
        var status = self._status_line()
        if len(status.text.as_bytes()) > 0 and bottom > top + 1:
            bottom -= 1
            _ = painter.put_text(canvas, Point(left, bottom), status.text, status.attr)
        if bottom > top + 1:
            bottom -= 1
            for x in range(left, area.b.x):
                painter.set(canvas, x, bottom, Cell(String("─"), muted_attr(), 1))

        var grid = self._frame.begin(
            canvas, Rect(left, top, area.b.x - canvas.scroll_bar_cells, bottom),
            text_attr(),
        )
        self._log_rect = self._frame.grid
        if grid.host_draws_images != self._images_shown:
            self._images_shown = grid.host_draws_images
            self._width = -1
        self._lay_out(max(self._log_rect.width(), 1), registry)
        self._log.paint(grid, self._log_rect)
        if len(self._line_items) == 0:
            _ = Painter(self._log_rect).put_text(
                grid, self._log_rect.a,
                String("Starting…") if not self.session.live
                    else String("Ask Claude something."),
                muted_attr(),
            )
        self._paint_links(grid)
        self._paint_images(grid)
        self._frame.end(canvas, grid^)
        self._bar.paint(
            canvas, Rect(left, top, area.b.x, bottom), len(self._log.last_visual),
            self._log.last_first_visual, text_attr(),
        )

    def _status_line(self) -> RichLine:
        if self.session.gone:
            return RichLine(String("This conversation was ended"), muted_attr())
        if len(self.session.problem.as_bytes()) > 0:
            return RichLine(self.session.problem, Attr(LIGHT_RED, PANE_BG))
        if not self.session.busy or len(self.session.prompts) > 0:
            return RichLine(String(""), muted_attr())
        var seconds = (monotonic_ms() - self.session.busy_since_ms) // 1000
        var time = String(seconds % 60) + "s"
        if seconds >= 60:
            time = String(seconds // 60) + "m " + time
        var what = self.session.activity if len(self.session.activity.as_bytes()) > 0 \
            else String("Working")
        return RichLine(
            what + "… " + time + "   Esc: stop", Attr(LIGHT_YELLOW, PANE_BG),
        )

    def _paint_footer(mut self, mut canvas: Canvas, painter: Painter, row: Rect):
        var model = self.session.model
        if model.startswith("claude-"):
            model = byte_slice(model, 7, len(model.as_bytes()))
        if len(model.as_bytes()) == 0:
            model = String("model")
        var mode = mode_label(self.session.mode)
        var attr = muted_attr()
        var y = row.a.y
        var model_end = row.a.x + display_columns(model)
        _ = painter.put_text(canvas, row.a, model, attr)
        self._model_rect = Rect(row.a.x, y, model_end, y + 1)
        var mode_x = model_end + 3
        _ = painter.put_text(canvas, Point(mode_x - 3, y), String(" · "), attr)
        _ = painter.put_text(canvas, Point(mode_x, y), mode, attr)
        self._mode_rect = Rect(mode_x, y, mode_x + display_columns(mode), y + 1)
        var hint = String("Enter: send   Shift+Enter: new line   Shift+Tab: permissions")
        if self._picking:
            hint = String("Enter: choose   Esc: cancel")
        elif self._asking():
            hint = String("Enter or a number: answer   Esc: stop")
        elif len(self._completions()) > 0:
            hint = String("Tab: complete")
        elif len(self._suggestion().as_bytes()) > 0:
            hint = String("Tab: take the suggestion")
        var hint_x = row.b.x - display_columns(hint)
        if hint_x > self._mode_rect.b.x + 2:
            _ = painter.put_text(canvas, Point(hint_x, y), hint, attr)

    def _paint_links(mut self, mut canvas: Canvas):
        """Note where the links on screen are: markdown's own, and the
        ``path:N`` and web addresses in plain text."""
        ref log = self._log
        for row in range(self._log_rect.height()):
            var y = self._log_rect.a.y + row
            var visual_index = log.last_first_visual + row
            if visual_index >= len(log.last_visual):
                break
            var visual = log.last_visual[visual_index]
            ref line = log.lines[visual.line_index]
            for ref link in self._line_links[visual.line_index]:
                var lo = max(link.start, visual.byte_start)
                var hi = min(link.end, visual.byte_end)
                if lo >= hi:
                    continue
                var x = self._log_rect.a.x + visual.indent_cells \
                    + cells_between(line, visual.byte_start, lo)
                self._links.append(_output_link(
                    y, x, x + cells_between(line, lo, hi), link.target,
                ))
            if len(self._line_links[visual.line_index]) == 0:
                paint_row_links(
                    canvas, line, y, self._log_rect.a.x + visual.indent_cells,
                    self._log_rect.b.x,
                    Point(0, 0), self._links, visual.cell_start,
                    visual.cell_start + visual.cell_count,
                )

    def _paint_images(mut self, mut grid: Canvas):
        """Hand the host the pictures on screen (``HOST_IMAGE``): each once,
        clipped to the log, and a click on one opens it."""
        if not self._images_shown:
            return
        ref log = self._log
        var last_block = -1
        for row in range(self._log_rect.height()):
            var visual_index = log.last_first_visual + row
            if visual_index >= len(log.last_visual):
                break
            var line_index = log.last_visual[visual_index].line_index
            var block = self._line_images[line_index]
            if block < 0 or block == last_block:
                continue
            last_block = block
            var y = self._log_rect.a.y + row
            # Its rows are blank lines, one visual row each.
            var top = y - (line_index - self._images[block].first_line)
            var bottom = top + _IMAGE_ROWS
            var shown_bottom = min(bottom, self._log_rect.b.y)
            var x = self._log_rect.a.x + 2
            var columns = min(self._images[block].columns, self._log_rect.b.x - x)
            if columns <= 0:
                continue
            grid.add_host_item(HostItem(
                HOST_IMAGE, (x - grid.origin.x) * SCALE_ONE,
                (y - grid.origin.y) * SCALE_ONE,
                columns * SCALE_ONE, (shown_bottom - y) * SCALE_ONE,
                False, False,
                (top - grid.origin.y) * SCALE_ONE, (bottom - grid.origin.y) * SCALE_ONE,
                text_attr(), 0, self._images[block].path,
            ))
            for link_y in range(y, shown_bottom):
                self._links.append(OutputLink(
                    link_y, x, x + columns, self._images[block].path, 1, False,
                ))

    # --- input ------------------------------------------------------------

    def _send_draft(mut self):
        var text = String(self.draft.text().strip())
        if len(text.as_bytes()) == 0 or self.session.gone:
            return
        self._recalled = 0
        self._log.autoscroll = True
        if text == "/model":
            self.pick_model()
        elif text.startswith("/model "):
            self.session.set_model(String(byte_slice(text, 7, len(text.as_bytes())).strip()))
        else:
            self.session.say(text)
        self.draft.clear()

    def _recall(mut self, back: Int) -> Bool:
        """Put the message ``back`` before the draft in it (0: none)."""
        var seen = 0
        if back > 0:
            for steps in range(len(self.session.items)):
                ref item = self.session.items[len(self.session.items) - 1 - steps]
                if item.kind == ClaudeItemKind.said:
                    seen += 1
                    if seen == back:
                        self.draft.set_text(item.text)
                        self._recalled = back
                        return True
            return False
        self.draft.clear()
        self._recalled = 0
        return True

    def handle_key(mut self, event: Event) -> Bool:
        if event.kind == EVENT_PASTE:
            self.draft.insert(event.text)
            return True
        if event.kind != EVENT_KEY:
            return False
        self._sync_prompt()
        var key = event.key
        if key == KEY_ESC:
            if self._picking:
                self._stop_picking()
            elif self._log.has_selection():
                self._log.selection.active = False
            elif self.session.busy or len(self.session.prompts) > 0:
                self.session.interrupt()
            return True
        if key == KEY_PAGEUP or key == KEY_PAGEDOWN:
            var page = max(self._log_rect.height() - 2, 1)
            self._log.scroll_by(-page if key == KEY_PAGEUP else page)
            return True
        if key == KEY_TAB:
            if (event.mods & MOD_SHIFT) != 0:
                self._next_mode()
                return True
            var completions = self._completions()
            if len(completions) > 0:
                self.draft.set_text(String("/") + completions[0] + " ")
                return True
            if len(self._suggestion().as_bytes()) > 0:
                self.draft.set_text(self._suggestion())
                return True
            return event.mods == MOD_NONE
        if clipboard_chord(event) == CLIP_COPY and not self.draft.field.has_selection() \
                and self._log.has_selection():
            _ = self._log.copy_to_clipboard()
            return True
        if key == KEY_ENTER:
            if (event.mods & (MOD_SHIFT | MOD_ALT)) != 0:
                self.draft.insert(String("\n"))
                return True
            if event.mods != MOD_NONE:
                return False
            self._enter()
            return True
        if key == _KEY_J and event.mods == MOD_CTRL:
            # For a terminal that can't tell Shift+Enter apart.
            self.draft.insert(String("\n"))
            return True
        if self._asking() and self.draft.is_empty() and event.mods == MOD_NONE:
            if key == KEY_UP or key == KEY_DOWN:
                var step = -1 if key == KEY_UP else 1
                self._chosen = max(0, min(self._chosen + step, len(self._choices) - 1))
                return True
            if key >= 0x31 and key < 0x31 + UInt32(len(self._choices)):
                if self._settled():
                    self._choose(Int(key) - 0x31)
                return True
        if key == KEY_UP and event.mods == MOD_NONE \
                and (self.draft.is_empty() or self._recalled > 0) and self.draft.on_first_row():
            _ = self._recall(self._recalled + 1)
            return True
        if key == KEY_DOWN and event.mods == MOD_NONE and self._recalled > 0 \
                and self.draft.on_last_row():
            _ = self._recall(self._recalled - 1)
            return True
        var handled = self.draft.handle_key(event)
        if handled.changed:
            self._recalled = 0
        if key == KEY_UP or key == KEY_DOWN:
            return True
        return handled.consumed

    def _enter(mut self):
        var typed = String(self.draft.text().strip())
        if not self._asking() or (self._picking and len(typed.as_bytes()) > 0) \
                or (not self._settled() and len(typed.as_bytes()) > 0):
            if self._picking:
                self._stop_picking()
            self._send_draft()
            return
        if not self._settled():
            return
        if len(typed.as_bytes()) == 0:
            self._choose(self._chosen)
            return
        # Typed: the answer itself, or what to do instead.
        self.draft.clear()
        var prompt = self.session.prompts[0].copy()
        if prompt.tool == "AskUserQuestion":
            self._answer_question(typed)
        else:
            self.session.deny(prompt, typed)

    def handle_mouse(mut self, event: Event) -> Bool:
        """A mouse event over the view, or during a drag that started in
        it; in screen cells. The transcript's are mapped into its grid
        (``_frame``)."""
        if event.kind != EVENT_MOUSE:
            return False
        var scroll = self._bar.handle_mouse(event)
        if scroll >= 0:
            self._log.scroll_to_top_row(scroll)
            return True
        if self.draft.handle_mouse(event):
            return True
        var log_event = self._frame.map(event)
        if self._log.selection.dragging:
            return self._log.handle_mouse(log_event)
        if event.button == MOUSE_WHEEL_UP or event.button == MOUSE_WHEEL_DOWN:
            return self._log.handle_mouse(log_event)
        if event.button != MOUSE_BUTTON_LEFT or not event.pressed or event.motion:
            return True
        if self._model_rect.contains(event.pos):
            self.pick_model()
            return True
        if self._mode_rect.contains(event.pos):
            self.pick_mode()
            return True
        if self._prompt_rect.contains(event.pos):
            var line = self._prompt_log.position_at(event.pos)[0]
            if line < len(self._prompt_lines) and self._prompt_lines[line] >= 0 \
                    and self._settled():
                self._choose(self._prompt_lines[line])
            return True
        if not self._frame.contains(event) or not self._log_rect.contains(log_event.pos):
            return True
        if self.link_click.click(self._links, log_event.pos):
            return True
        var row = self._log.last_first_visual + log_event.pos.y - self._log_rect.a.y
        if row < len(self._log.last_visual):
            var item = self._line_items[self._log.last_visual[row].line_index]
            if item != -1:
                self._toggle(item)
                return True
        return self._log.handle_mouse(log_event)

    def dragging(self) -> Bool:
        return self._log.selection.dragging or self.draft._dragging or self._bar.dragging

    def has_selection(self) -> Bool:
        return self._log.has_selection() or self.draft.field.has_selection()

    def selected_text(self) -> String:
        if self.draft.field.has_selection():
            return self.draft.field.selection_text()
        return self._log.selected_text()

    def copy_selection_to_clipboard(self) -> Bool:
        if not self.has_selection():
            return False
        clipboard_copy(self.selected_text())
        return True


def _output_link(y: Int, x_start: Int, x_end: Int, target: String) -> OutputLink:
    """A markdown link: a web address, or a file with maybe a line
    (``a.py:12``, ``a.py#L12``)."""
    if String("://") in target or target.startswith("mailto:"):
        return OutputLink(y, x_start, x_end, target, 0, True)
    var path = target
    var line = 1
    for separator in ["#L", ":"]:
        var at = path.rfind(String(separator))
        if at:
            try:
                line = Int(byte_slice(
                    path, at.value() + len(String(separator).as_bytes()), len(path.as_bytes()),
                ))
                path = byte_slice(path, 0, at.value())
                break
            except:
                pass
    return OutputLink(y, x_start, x_end, path, line, False)


def _edit_strings(tool: String, input: JsonValue) -> Optional[Tuple[String, String]]:
    """The text before and after of a tool call that changes a file."""
    if tool == "Edit":
        return Optional[Tuple[String, String]]((
            json_get_string(input, String("old_string")),
            json_get_string(input, String("new_string")),
        ))
    if tool == "Write":
        return Optional[Tuple[String, String]]((
            String(""), json_get_string(input, String("content")),
        ))
    return Optional[Tuple[String, String]]()


def _change_counts(before: String, after: String) -> Tuple[Int, Int]:
    """Lines added and removed, the common start and end left out."""
    var old = split_lines(before) if len(before.as_bytes()) > 0 else List[String]()
    var new = split_lines(after) if len(after.as_bytes()) > 0 else List[String]()
    # The end of the last line isn't a line.
    if before.endswith("\n") and len(old) > 0 and old[len(old) - 1] == "":
        _ = old.pop()
    if after.endswith("\n") and len(new) > 0 and new[len(new) - 1] == "":
        _ = new.pop()
    var start = 0
    while start < len(old) and start < len(new) and old[start] == new[start]:
        start += 1
    var end = 0
    while end < len(old) - start and end < len(new) - start \
            and old[len(old) - 1 - end] == new[len(new) - 1 - end]:
        end += 1
    return (len(new) - start - end, len(old) - start - end)

"""Debug Adapter Protocol (DAP) client.

Sister module to ``lsp.mojo``. DAP and LSP share an identical wire
framing — ``Content-Length: N\\r\\n\\r\\n`` headers + a JSON body — but
the JSON envelope is different:

* LSP speaks JSON-RPC 2.0:  ``{"jsonrpc":"2.0","id":N,"method":...,"params":...}``
* DAP speaks its own shape: ``{"seq":N,"type":"request","command":...,"arguments":...}``

So we reuse ``LspProcess`` as a generic Content-Length-framed transport
(don't be fooled by the name — it's protocol-agnostic about the body)
and bolt a DAP-flavored envelope on top in ``DapClient``.

Three message types in DAP:

* ``request`` — client → adapter. Has ``seq``, ``command``, ``arguments``.
* ``response`` — adapter → client. Has ``request_seq`` (NOT ``id``),
  ``success``, ``command``, optional ``message``, optional ``body``.
* ``event`` — adapter → client. Has ``event``, optional ``body``.

Adapters can also send requests *to* the client (``runInTerminal``,
``startDebugging``); we surface those through the same ``DapIncoming``
classification so the dispatch layer can answer them.

The session logic — handshake, breakpoints, threads, stack frames,
scopes, variables, execution control — lives in ``dap_dispatch.mojo``.
"""

from std.collections.list import List
from std.collections.optional import Optional

from .json import (
    JsonObjectWriter, JsonValue, json_bool, json_object, json_str,
    parse_json, take_json,
)
from .lsp import LspProcess


# --- DapClient -------------------------------------------------------------


enum DapMsgKind(ImplicitlyCopyable, Equatable, Writable):
    """Which of DAP's three message shapes a ``DapIncoming`` is."""

    case response
    case event
    case request


comptime DAP_RESPONSE = DapMsgKind.response
comptime DAP_EVENT = DapMsgKind.event
comptime DAP_REQUEST = DapMsgKind.request


@fieldwise_init
struct DapIncoming(Copyable, Movable):
    """A classified message from the adapter.

    * ``DAP_RESPONSE``: ``request_seq``, ``success``, ``command``, optional
      ``message`` (error text), optional ``body``.
    * ``DAP_EVENT``: ``event`` + optional ``body``.
    * ``DAP_REQUEST``: ``seq``, ``command``, optional ``arguments`` —
      reverse requests like ``runInTerminal`` / ``startDebugging``.
    """
    var kind: DapMsgKind
    var seq: Int                 # adapter's own seq for this message
    var request_seq: Optional[Int]    # for responses
    var command: Optional[String]     # for requests + responses
    var event: Optional[String]       # for events
    var success: Optional[Bool]       # for responses
    var message: Optional[String]     # response error text (when success=false)
    var body: Optional[JsonValue]     # response.body or event.body
    var arguments: Optional[JsonValue]  # for reverse requests

    def ok(self) -> Bool:
        """A response's ``success``, treating an absent field as success
        (only an explicit ``false`` is a failure)."""
        return self.success.or_else(True)


struct DapClient(Copyable, Movable):
    """Adds DAP envelope handling on top of ``LspProcess``.

    Outgoing seq numbers start at 1 and increment monotonically.
    Responses are matched by ``request_seq`` against the seq we issued.

    ``Copyable`` is declared so the containing ``DapManager`` /
    ``SubprocessAttach`` can satisfy ``Copyable`` themselves; the manual
    ``__copyinit__`` produces a fresh inert sentinel rather than aliasing
    the underlying process / fd ownership — see
    ``LspProcess.__copyinit__`` for the same pattern.
    """
    var process: LspProcess
    var _next_seq: Int

    def __init__(out self, var process: LspProcess):
        self.process = process^
        self._next_seq = 1

    def __copyinit__(mut self, copy: Self):
        self.process = LspProcess()
        self._next_seq = 1

    @staticmethod
    def spawn(argv: List[String]) raises -> Self:
        var process = LspProcess.spawn(argv)
        return DapClient(process^)

    def send_request(
        mut self, command: String, arguments: JsonValue,
    ) raises -> Int:
        """Send a DAP request and return the issued seq number.

        Callers correlate responses by matching ``request_seq`` in the
        ``DapIncoming`` against the seq returned here.
        """
        var seq = self._next_seq
        self._next_seq += 1
        # Spliced as text: an envelope tree deep-copied ``arguments``.
        var writer = JsonObjectWriter()
        writer.put_int("seq", seq)
        writer.put_str("type", "request")
        writer.put_str("command", command)
        writer.put_value("arguments", arguments)
        self.process.write_payload(writer^.finish())
        return seq

    def send_response(
        mut self, request_seq: Int, command: String, success: Bool,
        body: JsonValue,
    ) raises:
        """Reply to a *reverse* request (adapter → client). The dispatch
        layer uses this to answer ``runInTerminal`` and friends."""
        var seq = self._next_seq
        self._next_seq += 1
        var writer = JsonObjectWriter()
        writer.put_int("seq", seq)
        writer.put_str("type", "response")
        writer.put_int("request_seq", request_seq)
        writer.put_bool("success", success)
        writer.put_str("command", command)
        writer.put_value("body", body)
        self.process.write_payload(writer^.finish())

    def poll(mut self, timeout_ms: Int32) raises -> Optional[DapIncoming]:
        var maybe = self.process.poll_message(timeout_ms)
        if not maybe:
            return Optional[DapIncoming]()
        var value = parse_json(maybe.value())
        return Optional[DapIncoming](classify_dap_message(value^))

    def terminate(mut self):
        self.process.terminate()


# --- classification --------------------------------------------------------


def classify_dap_message(var value: JsonValue) -> DapIncoming:
    """Examine a parsed DAP envelope and tag it as response / event /
    (reverse) request. Top-level utility for tests + clients.

    A malformed envelope with no recognizable ``type`` is reported as a
    response with seq 0 and no fields populated — callers ignore those
    rather than crashing the loop.
    """
    var seq: Int = 0
    var request_seq_opt = Optional[Int]()
    var command_opt = Optional[String]()
    var event_opt = Optional[String]()
    var success_opt = Optional[Bool]()
    var message_opt = Optional[String]()
    var body_opt = Optional[JsonValue]()
    var arguments_opt = Optional[JsonValue]()
    var type_str = String("")
    if value.is_object():
        # One pass over the members; ``body`` / ``arguments`` move out of
        # the envelope (it's ours): a stackTrace or variables response
        # must not be cloned per hop.
        for ref member in value.obj_v:
            if member.key == "seq":
                if member.value.is_int():
                    seq = member.value.int_v
            elif member.key == "type":
                if member.value.is_string():
                    type_str = member.value.str_v
            elif member.key == "command":
                if member.value.is_string():
                    command_opt = Optional[String](member.value.str_v)
            elif member.key == "event":
                if member.value.is_string():
                    event_opt = Optional[String](member.value.str_v)
            elif member.key == "request_seq":
                if member.value.is_int():
                    request_seq_opt = Optional[Int](member.value.int_v)
            elif member.key == "success":
                if member.value.is_bool():
                    success_opt = Optional[Bool](member.value.bool_v)
            elif member.key == "message":
                if member.value.is_string():
                    message_opt = Optional[String](member.value.str_v)
            elif member.key == "body":
                body_opt = Optional[JsonValue](take_json(member.value))
            elif member.key == "arguments":
                arguments_opt = Optional[JsonValue](take_json(member.value))
    var kind: DapMsgKind
    if type_str == String("event"):
        kind = DAP_EVENT
    elif type_str == String("request"):
        kind = DAP_REQUEST
    else:
        # ``response`` and anything malformed both land here. The
        # dispatch layer only acts on responses with a known
        # request_seq, so malformed messages are silently dropped.
        kind = DAP_RESPONSE
    return DapIncoming(
        kind, seq, request_seq_opt, command_opt, event_opt,
        success_opt, message_opt, body_opt^, arguments_opt^,
    )


# --- High-level helpers used by tests + dispatch ---------------------------


def dap_initialize_arguments(client_id: String, adapter_id: String) -> JsonValue:
    """Build the bare-minimum ``initialize`` arguments most adapters accept.

    ``adapterID`` is required by the spec; ``debugpy`` and ``lldb-dap``
    accept any non-empty string here. ``linesStartAt1`` /
    ``columnsStartAt1`` are set to ``false`` because the editor stores
    cursor positions 0-based — keeping the wire format aligned avoids
    off-by-one mistakes when surfacing breakpoint hits.
    """
    var args = json_object()
    args.put(String("clientID"), json_str(client_id))
    args.put(String("clientName"), json_str(String("turbokod")))
    args.put(String("adapterID"), json_str(adapter_id))
    args.put(String("locale"), json_str(String("en")))
    args.put(String("linesStartAt1"), json_bool(False))
    args.put(String("columnsStartAt1"), json_bool(False))
    args.put(String("pathFormat"), json_str(String("path")))
    args.put(String("supportsVariableType"), json_bool(True))
    args.put(String("supportsVariablePaging"), json_bool(False))
    args.put(String("supportsRunInTerminalRequest"), json_bool(False))
    args.put(String("supportsStartDebuggingRequest"), json_bool(False))
    args.put(String("supportsProgressReporting"), json_bool(False))
    args.put(String("supportsInvalidatedEvent"), json_bool(False))
    return args^

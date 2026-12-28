"""Open a URL in the user's default browser via the platform opener.

popen-spawns ``open`` (macOS) / ``xdg-open`` (Linux) the same FFI-friendly
way ``clipboard.mojo`` shells out to ``pbcopy``. Best-effort: a failure (no
opener installed, no display) silently no-ops. The URL is single-quote
escaped before reaching ``/bin/sh -c`` so output containing shell
metacharacters can't break out of the argument, and only ``http(s)://``
targets are honored so a stray click can't run an arbitrary command.
``open_in_viewer`` does the same for an image or a PDF on disk.
"""

from std.ffi import external_call
from std.sys.info import CompilationTarget

from .posix import getenv_value, strip_macos_malloc_debug_env
from .string_utils import shell_single_quote


def _starts_with_http(url: String) -> Bool:
    """True iff ``url`` begins with ``http://`` or ``https://``."""
    var bytes = url.as_bytes()
    var length = len(bytes)
    if length < 7 or bytes[0] != 0x68 or bytes[1] != 0x74 or bytes[2] != 0x74 or bytes[3] != 0x70:
        return False
    if bytes[4] == 0x3A and bytes[5] == 0x2F and bytes[6] == 0x2F:
        return True   # http://
    if length >= 8 and bytes[4] == 0x73 and bytes[5] == 0x3A and bytes[6] == 0x2F \
            and bytes[7] == 0x2F:
        return True   # https://
    return False


def open_url(url: String):
    """Open ``url`` in the system default browser. Best-effort, silent on
    failure. Only ``http(s)://`` URLs are launched.

    Bypassed when ``TURBOKOD_FAKE_BROWSER`` is set so the test suite doesn't
    pop a browser window during a run.
    """
    if not _starts_with_http(url):
        return
    if len(getenv_value(String("TURBOKOD_FAKE_BROWSER")).as_bytes()) > 0:
        return
    strip_macos_malloc_debug_env()
    var opener: String
    comptime if CompilationTarget.is_macos():
        opener = String("open")
    else:
        opener = String("xdg-open")
    # Background + redirect so a slow opener can't stall the UI loop.
    var cmd = opener + String(" ") + shell_single_quote(url) \
        + String(" >/dev/null 2>&1 &\0")
    var mode = String("r\0")
    var pipe = external_call["popen", Int](cmd.unsafe_ptr(), mode.unsafe_ptr())
    if pipe == 0:
        return
    _ = external_call["pclose", Int32](pipe)


def opens_in_viewer(path: String) -> Bool:
    """Whether ``path`` is a document to show in the system's viewer
    (Preview, for an image or a PDF) rather than load as text.

    An allowlist, not "anything binary": ``open`` on an ``.app``, a
    ``.command`` or a bare executable *runs* it, and a path from a chat
    or a tool pane's output is no reason to run anything."""
    var bytes = path.as_bytes()
    var dot = len(bytes) - 1
    while dot >= 0 and bytes[dot] != 0x2E:
        if bytes[dot] == 0x2F:
            return False
        dot -= 1
    if dot < 0:
        return False
    var extension = String(StringSpan(unsafe_from_utf8=bytes[dot + 1:])).lower()
    for known in [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "avif", "bmp", "tif",
        "tiff", "ico", "icns", "pdf",
    ]:
        if extension == known:
            return True
    return False


def shows_as_image(path: String) -> Bool:
    """Whether ``path`` is a picture (``opens_in_viewer`` but for a PDF):
    what a chat shows a thumbnail of."""
    return opens_in_viewer(path) and not path.lower().endswith(".pdf")


def open_in_viewer(path: String):
    """Open the file ``path`` in the app the system has for it. Only for
    what :func:`opens_in_viewer` accepts; silent on failure, and bypassed
    under ``TURBOKOD_FAKE_BROWSER`` as :func:`open_url` is."""
    if not opens_in_viewer(path):
        return
    if len(getenv_value(String("TURBOKOD_FAKE_BROWSER")).as_bytes()) > 0:
        return
    strip_macos_malloc_debug_env()
    var opener: String
    comptime if CompilationTarget.is_macos():
        opener = String("open")
    else:
        opener = String("xdg-open")
    # ``./`` keeps a relative path that starts with ``-`` from reading as
    # an option.
    var target = path if path.startswith("/") else String("./") + path
    var cmd = opener + String(" ") + shell_single_quote(target) \
        + String(" >/dev/null 2>&1 &\0")
    var mode = String("r\0")
    var pipe = external_call["popen", Int](cmd.unsafe_ptr(), mode.unsafe_ptr())
    if pipe == 0:
        return
    _ = external_call["pclose", Int32](pipe)

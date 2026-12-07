"""Application: owns the terminal, runs the paint/poll/handle loop.

Idiomatic usage::

    var app = Application()
    app.start()
    try:
        while app.running:
            app.clear()
            # paint widgets into app.back ...
            app.present()
            var ev = app.next_event(50)
            if ev:
                # dispatch ...
    finally:
        app.stop()

`Application` doesn't impose a widget hierarchy — it just owns the terminal
and a back canvas, and lets the caller decide how to paint and dispatch.
This is significantly less prescriptive than C++ TurboVision's `TApplication`,
which is the root of the entire view tree.
"""

from std.collections import Optional
from std.collections.list import List

from .canvas import Canvas
from .colors import default_attr
from .events import Event, EVENT_RESIZE
from .geometry import Rect
from .terminal import Terminal


struct Application:
    var terminal: Terminal
    var back: Canvas
    var running: Bool

    @no_inline
    def __deinit__(deinit self):
        """Destroys the fields out of line; see ``Desktop.__deinit__``."""
        pass

    def __init__(out self) raises:
        self.terminal = Terminal()
        self.back = Canvas(self.terminal.width, self.terminal.height)
        self.running = True

    def start(mut self) raises:
        self.terminal.start()
        # Terminal.start() may discover a more accurate size via the cursor
        # query that runs after raw mode is on. Sync the back canvas.
        if self.back.width != self.terminal.width or self.back.height != self.terminal.height:
            self.back.resize(self.terminal.width, self.terminal.height)

    def stop(mut self) raises:
        self.terminal.stop()

    def screen(self) -> Rect:
        return Rect(0, 0, self.back.width, self.back.height)

    def quit(mut self):
        self.running = False

    def clear(mut self):
        self.back.clear(default_attr())

    def present(mut self) raises:
        self.terminal.present(self.back)

    def set_palette(mut self, palette: List[UInt32]):
        """Push the active color theme's palette to the terminal so the
        truecolor renderer resolves indices through it. The Desktop loop
        calls this at startup and whenever ``Desktop.theme_version`` moves."""
        self.terminal.set_palette(palette)

    def next_event(mut self, timeout_ms: Int = 50) raises -> Optional[Event]:
        # Polled-cursor refresh stays as a fallback for real terminals where
        # the wrapper isn't around to push window-size updates.
        if self.terminal.refresh_size():
            self.back.resize(self.terminal.width, self.terminal.height)
            return Optional[Event](
                Event.resize_event(self.terminal.width, self.terminal.height)
            )
        var ev = self.terminal.poll_event(timeout_ms)
        if ev:
            var inner = ev.value()
            # Wrapper-pushed ``CSI 8 ; <rows> ; <cols> t`` lands here as an
            # ``EVENT_RESIZE``. Sync the back canvas before handing it off
            # so the next paint targets the new dimensions.
            if inner.kind == EVENT_RESIZE:
                self.back.resize(self.terminal.width, self.terminal.height)
            return Optional[Event](inner)
        return Optional[Event]()

"""Turbokod hello-world: a centered greeting in a window. Press q or ESC to quit.

Run with::

    ./run.sh examples/hello.mojo
"""

from turbokod import (
    Application, Attr, Frame, Label, Rect, BLUE, BLACK, CYAN, WHITE, YELLOW,
    EVENT_KEY, KEY_ESC, centered,
)
from turbokod.view import Fill


def main() raises:
    var app = Application()
    app.start()
    try:
        var bg = Fill(String("░"), Attr(CYAN, BLACK))
        var frame = Frame(String("Turbokod"), Attr(WHITE, BLUE), True)
        var greeting = Label(String("Hello from Mojo!"), Attr(YELLOW, BLUE))
        var hint = Label(String("press q or ESC to quit"), Attr(WHITE, BLUE))

        while app.running:
            app.clear()
            bg.paint(app.back, app.screen())
            var box = centered(app.screen(), 40, 7)
            frame.paint(app.back, box)
            greeting.paint(app.back, Rect(box.a.x + 1, box.a.y + 2, box.b.x - 1, box.a.y + 3))
            hint.paint(app.back, Rect(box.a.x + 1, box.a.y + 4, box.b.x - 1, box.a.y + 5))
            app.present()

            var maybe_event = app.next_event(100)
            if maybe_event:
                var event = maybe_event.value()
                if event.kind == EVENT_KEY:
                    if event.key == KEY_ESC or event.is_char(UInt32(ord("q"))):
                        app.quit()
    finally:
        app.stop()

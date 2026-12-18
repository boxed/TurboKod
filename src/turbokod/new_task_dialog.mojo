"""The New Task dialog: a name (the branch) and, optionally, what to tell
Claude first. Declarative, so every look draws it from ``ui()``; the
Desktop makes the worktree on submit (``Desktop._on_new_task_submit``).
"""

from std.collections.list import List

from .file_io import stat_file
from .ui_tree import (
    UIDialog, UI_CANCEL, UI_DEFAULT, UI_SECONDARY, UINode, ui_button,
    ui_buttons, ui_dialog, ui_form, ui_label, ui_row, ui_text, ui_vstack,
)
from .worktree import task_slug, task_worktree_path


struct NewTaskDialog(Movable, UIDialog):
    var active: Bool
    var submitted: Bool
    var main_root: String
    """The main checkout the task branches from."""
    var name: String
    var prompt: String
    var error: String

    def __init__(out self):
        self.active = False
        self.submitted = False
        self.main_root = String("")
        self.name = String("")
        self.prompt = String("")
        self.error = String("")

    def open(mut self, main_root: String):
        self = NewTaskDialog()
        self.active = True
        self.main_root = main_root

    def close(mut self):
        self = NewTaskDialog()

    def slug(self) -> String:
        return task_slug(self.name)

    def path(self) -> String:
        return task_worktree_path(self.main_root, self.slug())

    def ui(self) -> UINode:
        var rows = List[UINode]()
        rows.append(ui_row(String("Name"), ui_text(
            String("name"), self.name, String("fix-login-redirect"),
        )))
        rows.append(ui_row(String("Ask Claude"), ui_text(
            String("prompt"), self.prompt, String("optional first message"),
        )))
        var body = List[UINode]()
        body.append(ui_form(rows^))
        var note = self.error
        if len(note.as_bytes()) == 0:
            var slug = self.slug()
            note = String("Branch and worktree: ") + (
                slug if len(slug.as_bytes()) > 0 else String("—")
            )
        body.append(ui_label(note, UI_SECONDARY))
        var buttons = List[UINode]()
        buttons.append(ui_button(String("cancel"), String("Cancel"), UI_CANCEL))
        buttons.append(ui_button(String("ok"), String("Create"), UI_DEFAULT))
        body.append(ui_buttons(buttons^))
        return ui_dialog(String("New Task"), String("cancel"), ui_vstack(body^))

    def ui_set(mut self, key: String, value: String):
        if key == String("name"):
            self.name = value
        elif key == String("prompt"):
            self.prompt = value
        self.error = String("")

    def ui_act(mut self, id: String):
        if id == String("cancel"):
            self.close()
        elif id == String("ok"):
            if len(self.slug().as_bytes()) == 0:
                self.error = String("Give the task a name (letters or digits).")
            elif stat_file(self.path()).ok:
                self.error = self.path() + String(" already exists.")
            else:
                self.submitted = True

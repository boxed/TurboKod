"""Editor file I/O: load, save, external change, gutters.

One of the per-topic suites split out of the former
``test_basic.mojo``; shared fixtures live in ``tests/support.mojo``
and ``scripts/run_tests.sh`` runs every suite.
"""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.desktop import Desktop, EDITOR_DUPLICATE, _duplicate_name
from turbokod.editor import (
    EXT_CHANGE_CONFLICT, EXT_CHANGE_MERGED, EXT_CHANGE_NONE,
    EXT_CHANGE_RELOADED, Caret, Editor
)
from turbokod.file_io import (
    basename, read_file, stat_file, write_file, write_file_stamped,
)
from turbokod.git_blame import BlameLine
from turbokod.git_changes import (
    GIT_CHANGE_ADDED, GIT_CHANGE_MODIFIED, GIT_CHANGE_NONE, GitRevertBlock
)
from turbokod.highlight import GrammarRegistry, highlight_for_extension
from turbokod.posix import which
from turbokod.spell import Speller
from turbokod.settings import Settings
from turbokod.events import (
    Event, KEY_END, KEY_ENTER, KEY_RIGHT, MOUSE_BUTTON_LEFT
)
from turbokod.geometry import Point, Rect
from turbokod.merge_view import CHOICE_BOTH, MergeView

from turbokod.canvas import Canvas
from support import (
    _SCREEN, _VIEW, _blame, _canvas_row, _key, _temp_path, setup_test_env
)


def test_editor_dirty_flag() raises:
    var editor = Editor(String("hello"))
    assert_false(editor.dirty)
    _ = editor.handle_key(_key(KEY_RIGHT), _VIEW)        # navigation, not dirty
    assert_false(editor.dirty)
    _ = editor.handle_key(_key(UInt32(ord("X"))), _VIEW)  # insert, dirty
    assert_true(editor.dirty)


def test_editor_from_file() raises:
    var editor = Editor.from_file(String("examples/hello.mojo"))
    assert_true(editor.buffer.line_count() > 5)
    assert_false(editor.dirty)
    assert_true(Int(editor.disk_stat.size) > 0)
    # Initial check: nothing changed since open, so the status code is
    # EXT_CHANGE_NONE.
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_NONE)


def test_editor_save_clears_dirty() raises:
    var path = _temp_path(String("_save.txt"))
    assert_true(write_file(path, String("hello\nworld\n")))
    var editor = Editor.from_file(path)
    assert_false(editor.dirty)
    _ = editor.handle_key(Event.key_event(KEY_END), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("!"))), _VIEW)
    assert_true(editor.dirty)
    assert_true(editor.save())
    assert_false(editor.dirty)
    var contents = read_file(path)
    # First line was "hello"; cursor moved to its end before typing '!'.
    var first_line = String(StringSpan(
        unsafe_from_utf8=contents.as_bytes()[:6],
    ))
    assert_equal(first_line, String("hello!"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_save_as_adopts_path() raises:
    var path = _temp_path(String("_saveas.txt"))
    var editor = Editor(String("alpha\nbeta\n"))
    assert_equal(editor.file_path, String(""))
    assert_true(editor.save_as(path))
    assert_equal(editor.file_path, path)
    assert_false(editor.dirty)
    assert_equal(read_file(path), String("alpha\nbeta\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_clean_reload_when_buffer_clean() raises:
    """Buffer is clean: an external write triggers a verbatim reload."""
    var path = _temp_path(String("_ext_clean.txt"))
    assert_true(write_file(path, String("alpha\nbeta\n")))
    var editor = Editor.from_file(path)
    assert_false(editor.dirty)
    # Rewrite with different size so the stat-compare detects it even
    # within the same wall-clock second.
    assert_true(write_file(path, String("alpha\nbeta\nGAMMA\n")))
    var status = editor.check_for_external_change()
    assert_equal(status, EXT_CHANGE_RELOADED)
    assert_false(editor.dirty)
    assert_equal(editor.buffer.line_count(), 4)
    assert_equal(editor.buffer.line(2), String("GAMMA"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_undo_after_a_reload_takes_back_the_reload_first() raises:
    # It went back to before the last edit, past what changed on disk:
    # a git pull's lines vanished from the buffer, and the next save
    # wrote over them
    var path = _temp_path(String("_ext_undo.txt"))
    assert_true(write_file(path, String("one\ntwo\n")))
    var editor = Editor.from_file(path)
    editor.move_to(0, 3, False)
    editor.paste_text(String("X"))
    assert_true(editor.save())
    assert_true(write_file(path, String("oneX\ntwo\nfrom the pull\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_RELOADED)
    assert_true(editor.undo())
    assert_equal(editor.text_snapshot(), String("oneX\ntwo\n"))
    assert_true(editor.redo())
    assert_equal(editor.text_snapshot(), String("oneX\ntwo\nfrom the pull\n"))
    assert_true(editor.undo())
    assert_true(editor.undo())
    assert_equal(editor.text_snapshot(), String("one\ntwo\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_a_reload_that_shortens_the_file_keeps_every_caret_in_it() raises:
    # A second caret was left past the end, and the next keystroke
    # aborted the editor with every unsaved buffer in it
    var path = _temp_path(String("_ext_carets.txt"))
    assert_true(write_file(path, String("a\nb\nc\nd\ne\nf\n")))
    var editor = Editor.from_file(path)
    editor.selections = List[Caret]()
    # (row, col, desired col, anchor row, anchor col)
    editor.selections.append(Caret(0, 1, 1, 0, 1))
    editor.selections.append(Caret(5, 1, 1, 5, 1))
    assert_true(write_file(path, String("a\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_RELOADED)
    for selection in editor.selections:
        assert_true(selection.row < editor.buffer.line_count())
        assert_true(selection.anchor_row < editor.buffer.line_count())
    _ = editor.handle_key(Event.key_event(UInt32(ord("x"))), _VIEW)
    assert_equal(editor.buffer.line(0), String("ax"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_a_reload_keeps_bookmarks_and_the_caret_on_their_lines() raises:
    # Lines added above and below by a formatter or a pull
    var path = _temp_path(String("_ext_marks.txt"))
    assert_true(write_file(path, String("a\nb\nc\nd\ne\n")))
    var editor = Editor.from_file(path)
    editor.buffer.set_mark(1, True)
    editor.buffer.set_mark(3, True)
    editor.move_to(2, 1, False)
    assert_true(write_file(path, String("new\na\nb\nc\nmid\nd\nE\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_RELOADED)
    assert_true(editor.buffer.is_marked(2))
    assert_true(editor.buffer.is_marked(5))
    assert_equal(editor.buffer.mark_count, 2)
    assert_equal(editor.primary_caret().row, 3)
    assert_equal(editor.primary_caret().col, 1)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_reverting_a_change_leaves_no_caret_past_the_end() raises:
    var editor = Editor(String("a\nadded\nadded\nadded"))
    editor.selections = List[Caret]()
    editor.selections.append(Caret(1, 0, 0, 1, 0))
    editor.selections.append(Caret(3, 2, 2, 3, 2))
    editor.apply_revert_block(GitRevertBlock(1, 4, List[String]()))
    assert_equal(editor.text_snapshot(), String("a"))
    assert_equal(len(editor.selections), 1)
    _ = editor.handle_key(Event.key_event(UInt32(ord("x"))), _VIEW)
    assert_equal(editor.text_snapshot(), String("xa"))


def test_editor_external_change_detects_same_size_rewrite() raises:
    """Flipping between two branches rewrites a file with the same size
    inside the same second. ``st_mtime`` alone can't tell the two apart;
    the nanosecond stamp can, so the reload still fires."""
    var path = _temp_path(String("_ext_same_size.txt"))
    assert_true(write_file(path, String("alpha\nbeta\n")))
    var editor = Editor.from_file(path)
    assert_true(write_file(path, String("alpha\nbetz\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_RELOADED)
    assert_equal(editor.buffer.line(1), String("betz"))
    # Nothing new on disk: the refreshed stamp is quiet on the next tick.
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_NONE)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_skipped_in_review_mode() raises:
    """A review-hosted editor shows a pinned snapshot (commit / index
    blob), with ``file_path`` set only for identity. Its on-disk file
    can legitimately differ from the snapshot — e.g. reviewing a commit
    whose change was later reverted on disk. The external-change sweep
    must NOT reload the on-disk bytes over the snapshot, or the changes
    the review is meant to show vanish."""
    var path = _temp_path(String("_ext_review.txt"))
    # On disk: the "reverted" content. The review buffer below holds the
    # historical snapshot, which differs from this.
    assert_true(write_file(path, String("reverted\n")))
    var editor = Editor(String("snapshot line 1\nsnapshot line 2"))
    editor.file_path = path
    editor.review_mode = True
    editor.read_only = True
    # Even though disk differs (and stat info is unset, as for a transient
    # blob window), the review buffer is left untouched.
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_NONE)
    assert_equal(editor.buffer.line_count(), 2)
    assert_equal(editor.buffer.line(0), String("snapshot line 1"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_refreshes_highlights() raises:
    """Reload from disk must produce highlights matching the new
    content — not stale entries pointing into the previous buffer.
    Exercises a scope-changing case (block comment over multiple
    lines, then erased) so the cache's per-line post-stack actually
    matters.
    """
    var path = _temp_path(String("_ext_hl.rs"))
    assert_true(write_file(
        path,
        String("/* block start\nstill in block\nstill in block 2\n*/ end\n"),
    ))
    var editor = Editor.from_file(path)
    var registry = GrammarRegistry()
    var speller = Speller()
    editor.flush_highlights(registry, speller)
    assert_true(len(editor.highlights) > 0)
    # Same path, but the block comment is gone — the new buffer's
    # post-stacks differ from the cached ones at every row.
    assert_true(write_file(
        path,
        String("fn two() {}\nfn three() {}\n"),
    ))
    var status = editor.check_for_external_change()
    assert_equal(status, EXT_CHANGE_RELOADED)
    editor.flush_highlights(registry, speller)
    var post = editor.highlights.copy()
    var expected = highlight_for_extension(String("rs"), editor.buffer.lines)
    # Same shape as a full retokenize against the new buffer.
    assert_equal(len(post), len(expected))
    for post_item_index in range(len(post)):
        assert_equal(post[post_item_index].row, expected[post_item_index].row)
        assert_equal(post[post_item_index].col_start, expected[post_item_index].col_start)
        assert_equal(post[post_item_index].col_end, expected[post_item_index].col_end)
    # No highlight may point at a row past the new buffer's end.
    var max_row = editor.buffer.line_count() - 1
    for post_item_index in range(len(post)):
        assert_true(post[post_item_index].row <= max_row)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_auto_merges_disjoint_edits() raises:
    """Buffer edits and disk edits in different regions → silent merge."""
    var path = _temp_path(String("_ext_merge.txt"))
    assert_true(write_file(path, String("a\nb\nc\nd\ne\n")))
    var editor = Editor.from_file(path)
    # Local edit on the first line: type before the 'a'.
    _ = editor.handle_key(Event.key_event(UInt32(ord("X"))), _VIEW)
    assert_true(editor.dirty)
    assert_equal(editor.buffer.line(0), String("Xa"))
    # External edit on the last non-empty line.
    assert_true(write_file(path, String("a\nb\nc\nd\nEEE\n")))
    var status = editor.check_for_external_change()
    assert_equal(status, EXT_CHANGE_MERGED)
    # Both edits present, no conflict markers.
    assert_equal(editor.buffer.line(0), String("Xa"))
    assert_equal(editor.buffer.line(4), String("EEE"))
    # Buffer differs from disk now (disk lacks our 'X'), so still dirty.
    assert_true(editor.dirty)
    # No merge pending — the auto-merge resolved cleanly.
    assert_false(editor.merge_pending)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_clears_dirty_when_disk_already_has_our_edits() raises:
    """If disk happens to already match our buffer (someone applied
    the same edit externally), the merge resolves to clean and the
    buffer goes back to non-dirty."""
    var path = _temp_path(String("_ext_match.txt"))
    assert_true(write_file(path, String("alpha\n")))
    var editor = Editor.from_file(path)
    _ = editor.handle_key(Event.key_event(KEY_END), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("!"))), _VIEW)
    assert_true(editor.dirty)
    assert_equal(editor.buffer.line(0), String("alpha!"))
    # External writer produced the exact same content (different size
    # from baseline so stat fires).
    assert_true(write_file(path, String("alpha!\n")))
    var status = editor.check_for_external_change()
    assert_equal(status, EXT_CHANGE_MERGED)
    assert_false(editor.dirty)
    assert_equal(editor.buffer.line(0), String("alpha!"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_external_change_conflict_stashes_regions() raises:
    """Both buffer and disk modified the same line → the buffer is left
    untouched (no markers jammed in), and the structured merge regions
    are stashed for the host to resolve via a MergeView."""
    var path = _temp_path(String("_ext_conflict.txt"))
    assert_true(write_file(path, String("a\nb\nc\n")))
    var editor = Editor.from_file(path)
    # Local: cursor at start of "b", select line, replace with "OURS".
    editor.move_to(1, 0, False)
    editor.move_to(1, 1, True)
    _ = editor.handle_key(Event.key_event(UInt32(ord("O"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("U"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("R"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("S"))), _VIEW)
    assert_equal(editor.buffer.line(1), String("OURS"))
    assert_true(editor.dirty)
    # External: same line replaced with different content; size differs
    # so stat-compare fires.
    assert_true(write_file(path, String("a\nTHEIRS\nc\n")))
    var status = editor.check_for_external_change()
    assert_equal(status, EXT_CHANGE_CONFLICT)
    assert_true(editor.dirty)
    assert_true(editor.merge_pending)
    # Buffer is untouched: still our local edits, no conflict markers.
    assert_equal(editor.buffer.line(1), String("OURS"))
    for row in range(editor.buffer.line_count()):
        assert_true(String("<<<<<<<") not in editor.buffer.line(row))
    # The stashed regions carry exactly one conflict with both sides.
    var regions = editor.consume_merge_regions()
    assert_false(editor.merge_pending)
    var conflict_count = 0
    var saw_ours = False
    var saw_theirs = False
    for ref region in regions:
        if case .conflict(ref ours, ref theirs, _) = region:
            conflict_count += 1
            if String("OURS") in ours:
                saw_ours = True
            if String("THEIRS") in theirs:
                saw_theirs = True
    assert_equal(conflict_count, 1)
    assert_true(saw_ours)
    assert_true(saw_theirs)
    # consume_merge_regions is one-shot.
    var again = editor.consume_merge_regions()
    assert_equal(len(again), 0)
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_merge_resolve_writes_disk() raises:
    """End-to-end (no UI loop): a conflict is detected, the regions are
    fed to a MergeView, the user resolves them, and apply_resolved_merge
    lands the result in both the buffer and on disk."""
    var path = _temp_path(String("_ext_merge_resolve.txt"))
    assert_true(write_file(path, String("a\nb\nc\n")))
    var editor = Editor.from_file(path)
    # Local: replace "b" with "OURS".
    editor.move_to(1, 0, False)
    editor.move_to(1, 1, True)
    _ = editor.handle_key(Event.key_event(UInt32(ord("O"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("U"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("R"))), _VIEW)
    _ = editor.handle_key(Event.key_event(UInt32(ord("S"))), _VIEW)
    # External: same line replaced differently → conflict.
    assert_true(write_file(path, String("a\nTHEIRS\nc\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_CONFLICT)
    # Resolve the conflict by keeping both sides.
    var regions = editor.consume_merge_regions()
    var merge_view = MergeView()
    merge_view.open(regions^, 0, path)
    for ref state in merge_view.states:
        state.choice = CHOICE_BOTH
    var text = merge_view.resolved_text()
    assert_true(editor.apply_resolved_merge(text^))
    assert_false(editor.dirty)
    assert_false(editor.merge_pending)
    # Buffer holds the merged result...
    assert_equal(editor.buffer.line(0), String("a"))
    assert_equal(editor.buffer.line(1), String("OURS"))
    assert_equal(editor.buffer.line(2), String("THEIRS"))
    assert_equal(editor.buffer.line(3), String("c"))
    # ...and so does the on-disk file.
    assert_equal(read_file(path), String("a\nOURS\nTHEIRS\nc\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def _replace_line_1_with_ours(mut editor: Editor) raises:
    editor.move_to(1, 0, False)
    editor.move_to(1, 1, True)
    for c in String("OURS").codepoints():
        _ = editor.handle_key(Event.key_event(UInt32(c.to_u32())), _VIEW)
    assert_equal(editor.buffer.line(1), String("OURS"))


def _unlink(path: String):
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())


def test_editor_save_merges_an_unseen_disjoint_write() raises:
    """A save that lands before the poll has seen an outside write must
    not write over it: the change is merged in and both edits reach
    disk."""
    var path = _temp_path(String("_save_unseen_merge.txt"))
    assert_true(write_file(path, String("a\nb\nc\nd\ne\n")))
    var editor = Editor.from_file(path)
    _ = editor.handle_key(Event.key_event(UInt32(ord("X"))), _VIEW)
    assert_true(write_file(path, String("a\nb\nc\nd\nEEE\n")))
    # No check_for_external_change in between — straight to save.
    assert_true(editor.save())
    assert_false(editor.dirty)
    assert_equal(read_file(path), String("Xa\nb\nc\nd\nEEE\n"))
    _unlink(path)


def test_editor_save_refuses_an_unseen_conflicting_write() raises:
    var path = _temp_path(String("_save_unseen_conflict.txt"))
    assert_true(write_file(path, String("a\nb\nc\n")))
    var editor = Editor.from_file(path)
    _replace_line_1_with_ours(editor)
    assert_true(write_file(path, String("a\nTHEIRS\nc\n")))
    assert_false(editor.save())
    # Disk keeps the other writer's version; the buffer keeps ours.
    assert_equal(read_file(path), String("a\nTHEIRS\nc\n"))
    assert_equal(editor.buffer.line(1), String("OURS"))
    assert_true(editor.dirty)
    assert_true(editor.merge_pending)
    assert_true(editor.disk_conflict)
    _unlink(path)


def test_editor_save_refuses_while_merge_open_or_cancelled() raises:
    """Once the host has taken the regions (merge view open), and after
    the user cancels it, a save — e.g. autosave on focus-out — must
    re-run the merge rather than write the local text over the other
    change."""
    var path = _temp_path(String("_save_merge_cancelled.txt"))
    assert_true(write_file(path, String("a\nb\nc\nd\ne\n")))
    var editor = Editor.from_file(path)
    _replace_line_1_with_ours(editor)
    assert_true(write_file(path, String("a\nTHEIRS\nc\nd\ne\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_CONFLICT)
    _ = editor.consume_merge_regions()
    # Merge view is open: autosave fires.
    assert_false(editor.save())
    assert_equal(read_file(path), String("a\nTHEIRS\nc\nd\ne\n"))
    # Cancelled: the host clears merge_pending; the next save asks again.
    editor.merge_pending = False
    assert_false(editor.save())
    assert_true(editor.merge_pending)
    assert_equal(read_file(path), String("a\nTHEIRS\nc\nd\ne\n"))
    # Editing the conflict away makes the re-merge clean, and the save
    # goes through with both sides' lines, plus a local edit elsewhere.
    _ = editor.consume_merge_regions()
    editor.merge_pending = False
    editor.move_to(1, 0, False)
    editor.move_to(1, 4, True)
    for c in String("THEIRS").codepoints():
        _ = editor.handle_key(Event.key_event(UInt32(c.to_u32())), _VIEW)
    editor.move_to(4, 0, False)
    editor.move_to(4, 1, True)
    _ = editor.handle_key(Event.key_event(UInt32(ord("E"))), _VIEW)
    assert_true(editor.save())
    assert_false(editor.disk_conflict)
    assert_equal(read_file(path), String("a\nTHEIRS\nc\nd\nE\n"))
    _unlink(path)


def test_editor_merge_resolution_survives_a_write_during_the_merge() raises:
    """The resolution is merged against the disk text the user resolved
    against, so another write that lands while the merge view is open is
    merged in rather than lost or reported as a conflict, and a later
    save sees no spurious conflict."""
    var path = _temp_path(String("_save_after_resolve.txt"))
    assert_true(write_file(path, String("a\nb\nc\n")))
    var editor = Editor.from_file(path)
    _replace_line_1_with_ours(editor)
    assert_true(write_file(path, String("a\nTHEIRS\nc\n")))
    assert_equal(editor.check_for_external_change(), EXT_CHANGE_CONFLICT)
    var regions = editor.consume_merge_regions()
    var merge_view = MergeView()
    merge_view.open(regions^, 0, path)
    for ref state in merge_view.states:
        state.choice = CHOICE_BOTH
    # The other writer changes another line while the merge view is open.
    assert_true(write_file(path, String("a\nTHEIRS\nCC\n")))
    assert_true(editor.apply_resolved_merge(merge_view.resolved_text()))
    assert_false(editor.disk_conflict)
    assert_false(editor.merge_pending)
    assert_false(editor.dirty)
    assert_equal(read_file(path), String("a\nOURS\nTHEIRS\nCC\n"))
    assert_equal(editor.buffer.line(3), String("CC"))
    # A later save writes the same text again, with no conflict.
    assert_true(editor.save())
    assert_false(editor.disk_conflict)
    assert_false(editor.merge_pending)
    assert_equal(read_file(path), String("a\nOURS\nTHEIRS\nCC\n"))
    _unlink(path)


def test_editor_save_of_clean_buffer_adopts_unseen_write() raises:
    var path = _temp_path(String("_save_clean_unseen.txt"))
    assert_true(write_file(path, String("one\n")))
    var editor = Editor.from_file(path)
    assert_true(write_file(path, String("two two\n")))
    assert_true(editor.save())
    assert_equal(read_file(path), String("two two\n"))
    assert_equal(editor.buffer.line(0), String("two two"))
    _unlink(path)


def test_write_file_stamped_matches_the_written_file() raises:
    var path = _temp_path(String("_stamped.txt"))
    var stamp = write_file_stamped(path, String("hello\n"))
    assert_true(stamp.ok)
    assert_true(stamp.same_content_stamp(stat_file(path)))
    _unlink(path)


def test_editor_save_applies_editorconfig_transforms() raises:
    """``save`` should trim trailing whitespace and ensure a final newline
    when the editorconfig says to. The fixture's top-level ``[*]`` sets
    both, so saving a .txt file next to a copy of it exercises both."""
    var dir = _temp_path(String("_ec_save"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var config_path = dir + String("/.editorconfig")
    assert_true(write_file(
        config_path, read_file(String("tests/fixtures/editorconfig/.editorconfig")),
    ))
    var path = dir + String("/x.txt")
    # Bootstrap with a payload that ``trim`` + ``final newline`` will rewrite.
    assert_true(write_file(path, String("alpha   \nbeta")))
    var editor = Editor.from_file(path)
    assert_equal(editor.editorconfig.trim_trailing_whitespace, 1)
    assert_equal(editor.editorconfig.insert_final_newline, 1)
    assert_true(editor.save())
    var got = read_file(path)
    # ``alpha   `` → ``alpha`` (trailing spaces trimmed) and a final ``\n``
    # is appended even though the original file lacked one.
    assert_equal(got, String("alpha\nbeta\n"))
    _ = external_call["unlink", Int32]((path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((config_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_save_uses_editorconfig_line_endings() raises:
    """When ``end_of_line`` is ``crlf``, ``save`` should join lines with
    ``\\r\\n`` even though the buffer uses ``\\n`` internally."""
    var dir = _temp_path(String("_ec_eol"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var config_path = dir + String("/.editorconfig")
    assert_true(write_file(config_path, String(
        "root = true\n[*]\nend_of_line = crlf\n"
    )))
    var f_path = dir + String("/x.txt")
    assert_true(write_file(f_path, String("a\nb")))
    var editor = Editor.from_file(f_path)
    assert_equal(editor.editorconfig.end_of_line, String("crlf"))
    assert_true(editor.save())
    var got = read_file(f_path)
    assert_equal(got, String("a\r\nb"))
    _ = external_call["unlink", Int32]((f_path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((config_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_save_applies_global_transform_defaults() raises:
    """With no editorconfig opinion on trim / final-newline, ``save``
    must fall back to the per-editor global defaults (Settings ▸ Editor).
    The fixture's ``root = true`` editorconfig sets only ``charset``,
    so both transform properties stay unset and the defaults drive."""
    var dir = _temp_path(String("_global_defaults"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var config_path = dir + String("/.editorconfig")
    # ``root = true`` with no trim/final-newline keys → both stay unset.
    assert_true(write_file(config_path, String("root = true\n[*]\ncharset = utf-8\n")))
    var f_path = dir + String("/x.txt")
    assert_true(write_file(f_path, String("alpha   \nbeta")))
    var editor = Editor.from_file(f_path)
    assert_equal(editor.editorconfig.trim_trailing_whitespace, -1)
    assert_equal(editor.editorconfig.insert_final_newline, -1)
    # Globals on (the app default): trim trailing whitespace + add the
    # missing final newline.
    editor.default_trim_trailing_whitespace = 1
    editor.default_insert_final_newline = 1
    assert_true(editor.save())
    assert_equal(read_file(f_path), String("alpha\nbeta\n"))
    # Globals off → leave the file untouched (no trim, no forced newline).
    assert_true(write_file(f_path, String("alpha   \nbeta")))
    var ed2 = Editor.from_file(f_path)
    ed2.default_trim_trailing_whitespace = 0
    ed2.default_insert_final_newline = -1
    assert_true(ed2.save())
    assert_equal(read_file(f_path), String("alpha   \nbeta"))
    _ = external_call["unlink", Int32]((f_path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((config_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_editorconfig_overrides_global_transform_default() raises:
    """An explicit ``.editorconfig`` value wins over the global default:
    ``trim_trailing_whitespace = false`` keeps trailing spaces even when
    the global trim default is on."""
    var dir = _temp_path(String("_ec_wins"))
    _ = external_call["mkdir", Int32](
        (dir + String("\0")).unsafe_ptr(), UInt32(0o755),
    )
    var config_path = dir + String("/.editorconfig")
    assert_true(write_file(config_path, String(
        "root = true\n[*]\ntrim_trailing_whitespace = false\n"
    )))
    var f_path = dir + String("/x.txt")
    assert_true(write_file(f_path, String("alpha   \nbeta")))
    var editor = Editor.from_file(f_path)
    assert_equal(editor.editorconfig.trim_trailing_whitespace, 0)
    editor.default_trim_trailing_whitespace = 1  # global says trim…
    editor.default_insert_final_newline = -1
    assert_true(editor.save())
    # …but the editorconfig's explicit false wins: spaces survive.
    assert_equal(read_file(f_path), String("alpha   \nbeta"))
    _ = external_call["unlink", Int32]((f_path + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((config_path + String("\0")).unsafe_ptr())
    _ = external_call["rmdir", Int32]((dir + String("\0")).unsafe_ptr())


def test_editor_gutter_click_emits_breakpoint_toggle() raises:
    # Line-number gutter on → 2 cells of gutter at the left edge. A
    # left-click there must surface as a pending breakpoint toggle for
    # the corresponding buffer row, without moving the cursor.
    var editor = Editor(String("alpha\nbeta\ngamma"))
    editor.line_numbers = True
    var event = Event.mouse_event(
        Point(0, 1), MOUSE_BUTTON_LEFT,
        pressed=True, motion=False, mods=0,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 5))
    var request = editor.consume_breakpoint_toggle()
    assert_true(Bool(request))
    assert_equal(request.value(), 1)
    assert_equal(editor.selections[0].row, 0)
    assert_equal(editor.selections[0].col, 0)
    # Slot is one-shot.
    assert_false(Bool(editor.consume_breakpoint_toggle()))


def test_editor_gutter_click_below_eof_is_ignored() raises:
    # Click in the gutter on a screen row past the last buffer line —
    # no breakpoint should be toggled (matches "click on empty space"
    # being a no-op for cursor placement, just without the cursor side
    # effect).
    var editor = Editor(String("alpha\nbeta"))
    editor.line_numbers = True
    var event = Event.mouse_event(
        Point(0, 4), MOUSE_BUTTON_LEFT,
        pressed=True, motion=False, mods=0,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 6))
    assert_false(Bool(editor.consume_breakpoint_toggle()))


def test_editor_gutter_drag_motion_does_not_toggle() raises:
    # Drag motion through the gutter must not flood pending toggles.
    var editor = Editor(String("alpha\nbeta\ngamma"))
    editor.line_numbers = True
    var event = Event.mouse_event(
        Point(0, 1), MOUSE_BUTTON_LEFT,
        pressed=True, motion=True, mods=0,
    )
    _ = editor.handle_mouse(event, Rect(0, 0, 40, 5))
    assert_false(Bool(editor.consume_breakpoint_toggle()))


def test_editor_set_blame_sizes_the_blame_gutter() raises:
    """``set_blame`` enables the gutter and sizes it for
    ``<sha> <author>`` (8+1+14+1 = 24 cells); toggling off makes it
    zero-width."""
    var editor = Editor(String("alpha\nbeta\n"))
    var blame = List[BlameLine]()
    blame.append(_blame(String("12345678"), String("Anders")))
    blame.append(_blame(String("12345678"), String("Anders")))
    editor.set_blame(blame^)
    assert_true(editor.blame_visible)
    assert_equal(editor._blame_gutter(), 24)
    editor.toggle_blame()
    assert_false(editor.blame_visible)
    assert_equal(editor._blame_gutter(), 0)


def test_blame_gutter_layout_with_change_bar() raises:
    """Blame follows the line numbers' separator directly, the change bar
    sits between blame and the text (where it is without blame), and a
    long author is cut to its 14 cells so a blank separates it from the
    bar and the text."""
    var editor = Editor(String("alpha\nbeta\n"))
    editor.line_numbers = True
    editor.git_changes_visible = True
    var marks = List[Int]()
    marks.append(GIT_CHANGE_MODIFIED)
    marks.append(GIT_CHANGE_NONE)
    editor.set_git_changes(marks^)
    var blame = List[BlameLine]()
    blame.append(_blame(String("12345678"), String("Anders Hovmöller")))
    blame.append(_blame(String("12345678"), String("Anders Hovmöller")))
    editor.set_blame(blame^)
    var canvas = Canvas(60, 4)
    editor.paint(canvas, Rect(0, 0, 60, 4), True)
    assert_equal(
        _canvas_row(canvas, 0, 0, 32),
        String("1 12345678 Anders Hovmöll │alpha"),
    )
    assert_equal(
        _canvas_row(canvas, 1, 0, 31),
        String("2 12345678 Anders Hovmöll  beta"),
    )


def test_blame_gutter_click_requests_commit_details() raises:
    """A click on the blame columns stamps a ``BlameInfoRequest`` carrying
    the clicked row's record and the clicked cell — not a breakpoint
    toggle, which is what the rest of the gutter does."""
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    var blame = List[BlameLine]()
    blame.append(_blame(String("aaaaaaaa"), String("Alice")))
    blame.append(_blame(String("bbbbbbbb"), String("Bob")))
    blame.append(_blame(String("cccccccc"), String("Carol")))
    editor.set_blame(blame^)
    var view = Rect(0, 0, 80, 24)
    # Blame columns start right after the (here zero-width) debugger,
    # line-number and change gutters, so column 0 is inside them.
    _ = editor.handle_mouse(
        Event.mouse_event(Point(2, 1), MOUSE_BUTTON_LEFT, True, False), view,
    )
    var req_opt = editor.consume_blame_info_request()
    assert_true(Bool(req_opt))
    var request = req_opt.value()
    assert_equal(request.row, 1)
    assert_equal(request.blame.short_sha, String("bbbbbbbb"))
    assert_equal(request.blame.author, String("Bob"))
    assert_equal(request.anchor_x, 2)
    assert_equal(request.anchor_y, 1)
    # The click is a details request, not a breakpoint toggle.
    assert_false(Bool(editor.consume_breakpoint_toggle()))
    # Drained — a second poll is empty.
    assert_false(Bool(editor.consume_blame_info_request()))


def test_blame_gutter_click_past_blame_data_still_toggles_breakpoint() raises:
    """Lines added after the blame loaded have no attribution. Clicking
    their (blank) blame columns must fall through to the breakpoint
    toggle rather than opening an empty popup."""
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    var blame = List[BlameLine]()
    blame.append(_blame(String("aaaaaaaa"), String("Alice")))
    editor.set_blame(blame^)
    var view = Rect(0, 0, 80, 24)
    _ = editor.handle_mouse(
        Event.mouse_event(Point(2, 2), MOUSE_BUTTON_LEFT, True, False), view,
    )
    assert_false(Bool(editor.consume_blame_info_request()))
    var row = editor.consume_breakpoint_toggle()
    assert_true(Bool(row))
    assert_equal(row.value(), 2)


def test_editor_set_git_changes_sizes_the_change_gutter() raises:
    """``set_git_changes`` makes the change column one cell wide;
    ``invalidate_git_changes`` drops it again."""
    var editor = Editor(String("alpha\nbeta\ngamma\n"))
    editor.git_changes_visible = True
    var marks = List[Int]()
    marks.append(GIT_CHANGE_ADDED)
    marks.append(GIT_CHANGE_MODIFIED)
    marks.append(GIT_CHANGE_NONE)
    editor.set_git_changes(marks^)
    assert_equal(editor._git_changes_gutter(), 1)
    editor.invalidate_git_changes()
    # Visible flag still on, but no data → no column.
    assert_equal(editor._git_changes_gutter(), 0)


def test_duplicate_name_inserts_copy_before_extension() raises:
    assert_equal(_duplicate_name(String("foo.py")), String("foo copy.py"))
    assert_equal(_duplicate_name(String("a.tar.gz")), String("a.tar copy.gz"))
    assert_equal(_duplicate_name(String("Makefile")), String("Makefile copy"))
    assert_equal(_duplicate_name(String(".bashrc")), String(".bashrc copy"))


def test_desktop_duplicate_writes_buffer_and_opens_copy() raises:
    """File ▸ Duplicate… prompts for a name, writes the buffer (unsaved
    edits included) next to the source, and opens the copy. An existing
    target is refused, not overwritten."""
    var src = _temp_path(String("_dup_src.txt"))
    var dst_name = basename(_temp_path(String("_dup_dst.txt")))
    var dst = _temp_path(String("_dup_dst.txt"))
    _ = write_file(src, String("on disk\n"))
    var desktop = Desktop()
    desktop.open_file(src, _SCREEN)
    _ = desktop.handle_event(_key(UInt32(ord("X"))), _SCREEN)   # unsaved edit
    _ = desktop.dispatch_action(EDITOR_DUPLICATE, _SCREEN)
    assert_true(desktop.prompt.active)
    assert_equal(desktop.prompt.input.text, _duplicate_name(basename(src)))
    desktop.prompt.input.set_text(dst_name)
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_true(stat_file(dst).ok)
    assert_equal(read_file(dst), String("Xon disk\n"))
    assert_equal(read_file(src), String("on disk\n"))
    var index = desktop._focused_editor_index()
    assert_equal(desktop.windows.windows[index].editor.file_path, dst)
    # Duplicating onto an existing name leaves it untouched.
    _ = desktop.dispatch_action(EDITOR_DUPLICATE, _SCREEN)
    desktop.prompt.input.set_text(basename(src))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_equal(read_file(src), String("on disk\n"))
    desktop.shutdown()
    _ = external_call["unlink", Int32]((src + String("\0")).unsafe_ptr())
    _ = external_call["unlink", Int32]((dst + String("\0")).unsafe_ptr())


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

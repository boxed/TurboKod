"""Settings ▸ Projects and File ▸ Quick open project (Cmd+P).

Shared fixtures live in ``tests/support.mojo`` and
``scripts/run_tests.sh`` runs every suite.
"""

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from turbokod.config import TurbokodConfig, _config_from_json, _config_to_json
from turbokod.desktop import (
    Desktop, PROJECT_QUICK_OPEN, _abbreviate_home, _expand_home
)
from turbokod.events import Event, KEY_ENTER, MOD_META
from turbokod.file_io import join_path, write_file
from turbokod.settings import Settings

from support import _SCREEN, _ensure_dir, _key, _test_home, setup_test_env


def test_project_dirs_round_trip_through_config_json() raises:
    var config = TurbokodConfig()
    config.project_dirs.append(String("~/Projects"))
    config.project_dirs.append(String("/work"))
    var back = _config_from_json(_config_to_json(config))
    assert_equal(len(back.project_dirs), 2)
    assert_equal(back.project_dirs[0], String("~/Projects"))
    assert_equal(back.project_dirs[1], String("/work"))


def test_home_expansion_and_abbreviation() raises:
    var home = String("/Users/me")
    assert_equal(_expand_home(String("~"), home), home)
    assert_equal(_expand_home(String("~/src"), home), String("/Users/me/src"))
    assert_equal(_expand_home(String("~bob/x"), home), String("~bob/x"))
    assert_equal(_expand_home(String("/abs"), home), String("/abs"))
    assert_equal(
        _abbreviate_home(String("/Users/me/src/a"), home), String("~/src/a"),
    )
    assert_equal(
        _abbreviate_home(String("/Users/meow/a"), home),
        String("/Users/meow/a"),
    )


def test_settings_projects_add_and_remove() raises:
    """Adding a typed folder appends it (trailing slash dropped, duplicates
    just selected) and raises ``dirty``; Remove drops the selected row."""
    var existing = List[String]()
    existing.append(String("/work"))
    var settings = Settings()
    var c = TurbokodConfig()
    c.project_dirs = existing^
    settings.open(c)
    assert_equal(settings.selected_project_dir, 0)
    settings.ui_set(String("project_input"), String("~/Projects/"))
    settings.ui_act(String("proj_add"))
    assert_true(settings.dirty)
    assert_equal(len(settings.config.project_dirs), 2)
    assert_equal(settings.config.project_dirs[1], String("~/Projects"))
    assert_equal(settings.selected_project_dir, 1)
    assert_equal(settings.project_input, String(""))
    # Re-adding an existing folder just selects it.
    settings.ui_set(String("project_input"), String("/work"))
    settings.ui_act(String("proj_add"))
    assert_equal(len(settings.config.project_dirs), 2)
    assert_equal(settings.selected_project_dir, 0)
    settings.ui_act(String("proj_remove"))
    assert_equal(len(settings.config.project_dirs), 1)
    assert_equal(settings.config.project_dirs[0], String("~/Projects"))


def test_quick_open_project_lists_subdirectories() raises:
    """The picker lists the non-hidden subdirectories of every configured
    folder (files skipped), sorted, ``~``-abbreviated; Enter opens the
    picked one as the project."""
    var root = join_path(_test_home(), String("qop_projects"))
    _ensure_dir(join_path(root, String("beta")))
    _ensure_dir(join_path(root, String("alpha")))
    _ensure_dir(join_path(root, String(".hidden")))
    _ = write_file(join_path(root, String("notes.txt")), String("x"))
    var desktop = Desktop()
    desktop.config.project_dirs.append(String("~/qop_projects"))
    _ = desktop.dispatch_action(PROJECT_QUICK_OPEN, _SCREEN)
    assert_true(desktop.quick_open.active)
    assert_true(desktop.quick_open.picks_project)
    assert_equal(len(desktop.quick_open.entries), 2)
    assert_equal(desktop.quick_open.entries[0], String("~/qop_projects/alpha"))
    assert_equal(desktop.quick_open.entries[1], String("~/qop_projects/beta"))
    _ = desktop.handle_event(Event.key_event(KEY_ENTER), _SCREEN)
    assert_false(desktop.quick_open.active)
    assert_true(desktop.project)
    # ``open_project`` canonicalizes (``/tmp`` → ``/private/tmp``).
    assert_true(desktop.project.value().endswith(String("/qop_projects/alpha")))
    desktop.shutdown()


def test_cmd_p_opens_quick_open_project() raises:
    var root = join_path(_test_home(), String("qop_hotkey"))
    _ensure_dir(join_path(root, String("one")))
    var desktop = Desktop()
    desktop.config.project_dirs.append(root)
    _ = desktop.handle_event(Event.key_event(UInt32(ord("p")), MOD_META), _SCREEN)
    assert_true(desktop.quick_open.active)
    assert_true(desktop.quick_open.picks_project)


def test_quick_open_project_without_folders_does_not_open() raises:
    var desktop = Desktop()
    _ = desktop.dispatch_action(PROJECT_QUICK_OPEN, _SCREEN)
    assert_false(desktop.quick_open.active)


def main() raises:
    setup_test_env()
    TestSuite.discover_tests[__functions_in_module()]().run()

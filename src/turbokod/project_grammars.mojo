"""Per-project syntax-grammar overrides, persisted in
``<project>/.turbokod/grammars.json``.

The bundled extension → grammar map in ``highlight._grammar_path_for_ext``
is one-size-fits-all (``.html`` always means vanilla HTML, etc.). Some
projects want a different grammar for an extension — the canonical case
is a Django project whose ``.html`` files are templates that mix
``{% %}`` / ``{{ }}`` with HTML, where the vanilla HTML grammar misses
every Django scope.

Format on disk::

    {
      "extensions": {
        "html": "django-html",
        "txt":  "django-txt"
      }
    }

The values are ``language_id`` strings — the same identifier used by
``DownloadableGrammar.language_id`` and by the bundled grammar map.
Resolution is bundled-first, then user-installed; the user installs the
grammar through the normal "Install <lang> grammar?" prompt and then
adds the extension mapping to opt their project in.

Missing file, malformed JSON, or unknown language IDs all degrade to
"no override" rather than failing — the editor still highlights
something, just with the default grammar.
"""

from std.collections.list import List

from .per_user_store import project_config_path, write_project_config_json
from .file_io import load_json_object
from .json import json_object, json_str


comptime _GRAMMARS_FILE   = String("grammars.json")


@fieldwise_init
struct GrammarOverride(Copyable, Movable):
    """One ext → language_id mapping. ``ext`` is the bare extension
    without leading dot (``"html"``, not ``".html"``)."""
    var ext: String
    var language_id: String


def _grammars_path(project_root: String) -> String:
    return project_config_path(project_root, _GRAMMARS_FILE)


def load_project_grammar_overrides(
    project_root: String,
) -> List[GrammarOverride]:
    """Load ``<project>/.turbokod/grammars.json``. Returns an empty list
    on any failure (no project, missing file, malformed JSON, missing
    keys, non-string values). The editor stays usable in all of those
    cases — overrides are strictly additive."""
    var out = List[GrammarOverride]()
    var path = _grammars_path(project_root)
    if len(path.as_bytes()) == 0:
        return out^
    var loaded = load_json_object(path)
    guard case .some(root) = loaded else:
        return out^
    var extensions_value = root.object_get(String("extensions"))
    if not extensions_value or not extensions_value.value().is_object():
        return out^
    var extensions = extensions_value.value().copy()
    for ref member in extensions.obj_v:
        if not member.value.is_string():
            continue
        var ext = member.key
        var language = member.value.as_str()
        if len(ext.as_bytes()) == 0 or len(language.as_bytes()) == 0:
            continue
        out.append(GrammarOverride(ext, language))
    return out^


def write_grammar_overrides(
    project_root: String, overrides: List[GrammarOverride],
) -> Bool:
    """Rewrite ``<project>/.turbokod/grammars.json`` from ``overrides``.

    Inverse of ``load_project_grammar_overrides`` — emits the same
    ``{"extensions": {ext: language_id}}`` shape the loader reads.
    Rows with an empty extension or language are dropped (the dialog
    can hold half-filled rows mid-edit; they shouldn't reach disk).
    The first mapping for a given extension wins, matching
    ``GrammarRegistry.lookup_override``'s first-match semantics, so a
    duplicate ext added in the UI doesn't silently shadow the original.
    Returns False when there's no project root or the write fails."""
    var extensions = json_object()
    var seen = List[String]()
    for ref override in overrides:
        if len(override.ext.as_bytes()) == 0 or len(override.language_id.as_bytes()) == 0 \
                or override.ext in seen:
            continue
        seen.append(override.ext)
        extensions.put(override.ext, json_str(override.language_id))
    var root = json_object()
    root.put(String("extensions"), extensions)
    return write_project_config_json(project_root, _GRAMMARS_FILE, root)

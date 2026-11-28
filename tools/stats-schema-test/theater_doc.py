#!/usr/bin/env python3
"""Writes the theater JSON gg2_stats2 sends to stats_record_theater(), from a theater file.

A reference for the schema tests (run.sh): the plugin builds the same document from the file the
engine loaded (gg2_stats2.sp, "Theater capture"). Both:

  - merge #base as the engine does (tools/theater-build's Loader),
  - resolve "import" within a section the way tools/theater-build and the bot's loadouts do: the
    definition merged over the one it imports, recursively, derived side winning (build.merge),
  - leave out IsBase definitions, and take a conditional block ("?nightmap" { ... }) and the
    definitions in it as the section's own, with the condition as a fourth element. The game registers
    the block itself as an item named "?nightmap", and its contents only where the condition holds;
    the plugin keeps the ones gg2_theater_items says the game registered, this keeps all,
  - keep each definition's leaves and only the blocks stats_theater_rows reads, one level deep,
  - number definitions 1.. in file order, which is the engine's id (the plugin takes the id from
    gg2_theater_items instead, after checking the names match).

    theater_doc.py <dir> <file.theater>       prints the JSON
"""
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "theater-build"))
import build  # noqa: E402

# section -> blocks kept in each definition. Must match gg2_stats2.sp's g_keepBlocks.
SECTIONS = {
    "explosives": (),
    "weapons": ("explosives", "ammo_clip"),
    "weapon_upgrades": ("allowed_weapons", "excluded_upgrades"),
    "player_gear": ("weapon_slots",),
    "player_templates": ("allowed_items",),
}
NUMBERED = ("explosives", "weapons", "weapon_upgrades", "player_gear")


def leaf(kv, name):
    c = build.child(kv, name)
    return c.value if c is not None and c.children is None else None


def definitions(section):
    """[(definition, condition or None)] in file order, conditional blocks' contents in place."""
    out = []
    for d in section.children or ():
        if d.children is None:
            continue
        if d.name.startswith("?"):
            # The game registers the block itself as an item of that name, and its contents when
            # the condition holds.
            out.append((d, d.name))
            out.extend((c, d.name) for c in d.children if c.children is not None)
        else:
            out.append((d, None))
    return out


def resolve(section):
    defs = {}
    for d, _ in definitions(section):
        defs.setdefault(d.name.lower(), d)
    cache = {}

    def get(name, seen):
        key = name.lower()
        if key in cache:
            return cache[key]
        d = defs[key].copy()
        imp = leaf(d, "import")
        if imp and imp.lower() in defs and imp.lower() not in seen:
            build.merge(d, get(imp, seen | {key}), 2)
        cache[key] = d
        return d

    seen = set()
    out = []
    for d, cond in definitions(section):
        if d.name.lower() in seen or build.is_base(d):
            continue
        seen.add(d.name.lower())
        out.append((d.name, get(d.name, frozenset()), cond))
    return out


def pairs(kv, keep):
    out = []
    for c in kv.children or ():
        if c.children is None:
            out.append([c.name, c.value])
        elif c.name.lower() in keep:
            out.append([c.name, [[x.name, x.value] for x in c.children if x.children is None]])
    return out


def tree(kv):
    return [[c.name, c.value if c.children is None else tree(c)] for c in kv.children or ()]


def document(root):
    doc = {}
    for section, keep in SECTIONS.items():
        s = build.child(root, section)
        defs = resolve(s) if s is not None else []
        doc[section] = [[name, i + 1 if section in NUMBERED else None, pairs(d, keep)] + ([cond] if cond else [])
                        for i, (name, d, cond) in enumerate(defs)]
    teams = build.child(root, "teams")
    doc["teams"] = tree(teams) if teams is not None else []
    return doc


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    root = build.Loader([sys.argv[1]]).load(sys.argv[2])
    json.dump(document(root), sys.stdout, separators=(",", ":"))


if __name__ == "__main__":
    main()

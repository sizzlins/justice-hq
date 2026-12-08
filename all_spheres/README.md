# All Spheres

Part of the **Magic Substrate** package. Pairs with the `MAX MAGIC VARIETY`
worldgen preset in `prefs/world_gen.txt`.

Raw mod. Adds every sphere to the dwarven and human pantheons with
`[RELIGION_SPHERE:...]`, patched onto `MOUNTAIN` and `PLAINS` via
`[SELECT_ENTITY:...]`.

This is worldgen-native: the game's own pantheon generator creates the deities,
so they exist during worldgen and get normal history (prophets, religions,
worship, vaults/angels where applicable).

## Install

Copy the `all_spheres` folder into
`%APPDATA%\Bay 12 Games\Dwarf Fortress\mods\`, then enable **All Spheres** in
the worldgen mod list before creating a world.

## Caveat

DF hardcodes the size of a pantheon. `RELIGION_SPHERE` controls which spheres a
civ's gods can have, not how many gods it gets. A 130-entry list therefore may
not produce 130 deities. Test the generated world before relying on it.

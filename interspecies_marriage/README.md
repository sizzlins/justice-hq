# Interspecies Marriage

A DFHack mod that removes the same-species requirement from Dwarf Fortress's
marriage eligibility check. Sentient historical figures of different species can
become lovers and marry; the child still takes the mother's species.

## Requirements

- **DFHack** must be installed. DFHack is a separate application, not a Steam
  Workshop mod.
- Dwarf Fortress **v0.53.16 win64 STEAM**. The patch is a binary edit and is
  version-locked; the mod refuses to run on any other build.

## What it changes

DF's eligibility gate (`func_1414cf2b0`) compares the two figures' race at
`histfig+0x2`:

```
1414cf444  CMP word ptr [R14+2], AX
1414cf449  JNZ 0x1414cf68b      ; race mismatch -> reject
```

The mod replaces that `JNZ` with six NOPs at runtime, and restores it when the
world is unloaded. It does not modify the executable on disk.

Everything else is still enforced: adulthood, age gap, orientation, close
relatives, existing spouse/lover, sentience (`CAN_LEARN`), and the race
103/104 exclusion.

## Safety

- Applies only on `SC_WORLD_LOADED` and only if `dfhack.getDFVersion()` matches.
- Verifies the original six bytes before writing; refuses on a conflict.
- Reverts on `SC_MAP_UNLOADED` / `SC_WORLD_UNLOADED`.
- No persistent file changes.

## Known unknowns

- The gate is shared by three call sites (worldgen marriage executor, fort-mode
  pairing paths). Behavioral testing on a copied save is still required to
  confirm no second species filter exists downstream.

## Files

```
info.txt
scripts_modactive/interspecies-marriage.lua
README.md
```

## Building / testing

Copy the folder into `mods/` (or upload it via the DF Workshop uploader), make
sure it is active for the world, and load the world. DFHack will run the control
script automatically.

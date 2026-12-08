# Classic Glyph Toggle

A DFHack command that swaps the classic ASCII font in Dwarf Fortress. The mod ships 19 character sets from the DFgraphics packs and Vettlingr.

Tested on Windows with DF 53.16 and DFHack 53.16-r2 or newer.

## Requirements

- Dwarf Fortress 53.x, Premium or Classic
- DFHack
- Use Classic ASCII Glyphs set to Yes

## Install

Steam Workshop: subscribe. DFHack adds the mod's `scripts_modinstalled` folder to its script path, so the command works without enabling the mod in a world.

Manual install: copy the `classic_glyph_toggle` folder into `.../Dwarf Fortress/mods/`.

## Use

In a fortress, click **GLYPH** on the map, or run `gui/glyph-toggle` from the DFHack launcher. Choose a set from the list; selecting it applies the font. **Restore vanilla** is the first entry. Restart DF to see the change.

Large sets ask for confirmation first, and the confirmation explains the window-size risk.

The console command still works:

```
toggle-glyphs status
toggle-glyphs vettlingr
```

Restart DF. To switch again:

```
toggle-glyphs spacefox
```

Restart. To return to the original font:

```
toggle-glyphs vanilla
```

Restart.

Set names are case-insensitive. `toggle-glyphs list` prints the names. `toggle-glyphs help` prints the command help.

`status` shows the active set, the font file in use, its pixel size and cell size, and whether classic glyphs are on.

## Sets

| Set | Font file | Cell size |
| --- | --- | --- |
| Afro | Afro_text_16x16.png | 16x16 |
| AutoReiv | AutoReiv_20x20_font.png | 20x20 |
| CLA | CLA.png | 18x18 |
| GemSet | curses_1280x600.png | 16x24 |
| Ironhand | ironhand.png | 18x18 |
| Jolly-Bastion | jolly9x12.png | 9x12 |
| Mayday | mayday-no-highlight.png | 16x16 |
| Meph | font_Meph_embossed_12x24-v4.png | 12x24 |
| Obsidian | Obsidian_16x16.png | 16x16 |
| Phoebus | Phoebus_16x16_text.png | 16x16 |
| Rally-Ho | Rally_Ho_Text_Tileset.png | 16x16 |
| SpaceFox | Spacefox_16x16_text.png | 16x16 |
| Taffer | Taffer 9x - Sans-serif (straight walls).png | 9x9 |
| Tergel | 24x32_Tergel_Text.png | 24x32 |
| Vettlingr | Jecobus_10x16.png | 10x16 |
| Vettlingr12 | vettlingr_12x12.png | 12x12 |
| Vettlingr16 | vettlingr_16x16.png | 16x16 |
| Vettlingr32 | vettlingr_32x32.png | 32x32 |
| Wanderlust | wanderlust.png | 16x16 |

Vettlingr12 and Vettlingr16 are half- and quarter-size versions of the full Vettlingr tileset. They keep the interface usable while still showing the Vettlingr terrain, furniture, items, and workshops. Vettlingr32 has the full 32x32 detail but needs 1920x1080 or fullscreen, and the interface will be large.

## If the interface breaks

A 32x32 set needs a large window or fullscreen. If the Settings button stops responding or the menus are clipped:

1. Close Dwarf Fortress.
2. Run `restore-font.bat` in the mod folder. The mod creates this file when you apply a set, using your own paths.
3. Start DF again.

If the batch file is missing, run `toggle-glyphs vanilla` from the DFHack console and restart.

## How it works

The command reads `FONT`, `FULLFONT`, and `BASIC_FONT` from `data/init/init_default.txt` and `prefs/init.txt`. On the first switch it copies the current font files to `dfhack-config/glyph-toggle/original/`. It then copies the selected set's image over the active font filenames and keeps the original filenames. The game reads the image dimensions and builds the 16x16 grid from them, so no init file needs editing.

The active set is stored in `dfhack-config/glyph-toggle/state.txt`.

## Limits

- Restart required. DF loads the font at startup.
- Font only. The 32x32 creature and item graphics in those packs are a separate system. This mod does not add sprites.
- Global. The font applies to every world and the main menu.
- Bigger cells change the interface grid. 20x20 and 24x32 sets leave less room for menus. If the UI looks wrong, change Interface Scaling in Settings or use a 16x16 set.
- Steam file verification and updates can restore `data/art`. Run the command again.
- Run `toggle-glyphs vanilla` before removing the mod. The backup stays in `dfhack-config`, but the command is removed with the mod.

## Credits

The fonts come from DFgraphics (CC BY-SA 4.0) and Vettlingr. Each set folder has a `set.txt` with the source link.

The Vettlingr sets use the 1.6-1 release from DFFD, the current version. The DFgraphics GitHub fork is 1.2 from 2021 and is not used.

Vettlingr's readme restricts redistribution of its art. This build is for local testing. Ask before publishing a Workshop version that includes that font.

Script by LOQ.

## Version

1.0.0

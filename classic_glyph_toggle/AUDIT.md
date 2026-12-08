# Graphics set audit

All 19 sets are 256-glyph classic tilesets. The font image is just a 16x16 grid, so it loads in v50/v53 classic mode even when the source pack was built for 0.47.

The source packs are a different story. Their creature, item, and terrain sprite raws are 0.47-era and do not load as v50 graphics mods. Only the font image is portable.

## Font readiness

| Set | Cells | UI risk | Classic font | v50 sprites | Notes |
| --- | --- | --- | --- | --- | --- |
| Afro | 16x16 | ok | ready | no | Spacefox fork, 0.47-era |
| AutoReiv | 20x20 | large | ready | no | 0.47-era |
| CLA | 18x18 | large | ready | no | 0.47-era |
| GemSet | 16x24 | very large | ready | no | 0.47-era |
| Ironhand | 18x18 | large | ready | no | 0.47-era |
| Jolly-Bastion | 9x12 | safe | ready | no | 0.47-era |
| Mayday | 16x16 | ok | ready | no | 0.47-era |
| Meph | 12x24 | very large | ready | no | 0.47.05, retired over copyright concerns |
| Obsidian | 16x16 | ok | ready | no | 0.47 unofficial update |
| Phoebus | 16x16 | ok | ready | no | 0.47-era |
| Rally-Ho | 16x16 | ok | ready | no | 0.47-era |
| SpaceFox | 16x16 | ok | ready | no | 0.47-era |
| Taffer | 9x9 | safe | ready | no | 0.47-era |
| Tergel | 24x32 | very large | ready | no | 0.47-era |
| Vettlingr | 10x16 | ok | ready | no | 1.6-1, 0.47.05 |
| Vettlingr12 | 12x12 | safe | ready | no | downscale of 1.6-1 |
| Vettlingr16 | 16x16 | ok | ready | no | downscale of 1.6-1 |
| Vettlingr32 | 32x32 | very large | ready | no | 1.6-1, 0.47.05 |
| Wanderlust | 16x16 | ok | ready | no | 0.47-era |

## UI risk

- `safe`: 9x9, 9x12, 12x12. The title-screen Settings button works.
- `ok`: 16x16 and 10x16. Works in testing, including the title menu at 16x16.
- `large`: 18x18 and 20x20. Expect a big interface; the title hitboxes may misbehave.
- `very large`: 24x24 and larger. Use 1920x1080 or fullscreen; the title-screen Settings button can become unreachable.

## Licensing

- DFgraphics packs: CC BY-SA 4.0. Keep attribution and the license with any redistribution.
- Meph: retired due to copyright concerns. Do not put it in a public Workshop release.
- Vettlingr: the readme restricts redistribution of the art. Ask before publishing a build that includes it.
- Downscaled Vettlingr12/16 files inherit the same Vettlingr restriction.

## Recommendation

Ship the small and 16x16 fonts as classic tilesets, mark the large sets as "large UI", and do not claim they are v50 graphics mods. For actual v50 sprite replacements, use a v50 graphics pack such as HEWN, ribbitgfx, or Creature Graphics Extended, and either start a world with it or use the save-list injection on a copy.

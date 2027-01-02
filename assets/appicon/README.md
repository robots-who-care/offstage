# App icon

A white stage lamp hung on a rod from above the tile throws one fan of light from its lens, widening and running off the tile, on a warm orange plate. It carries the same "call a session into the spotlight" idea as the menubar glyph (`assets/menubar/`), drawn as a full icon and not stretched from that glyph. It follows macOS 27's icon guidance: one centered object, no baked shadow, glow or rim, a light and a dark version, and a light-off state for the About pane. Beads: `ofs-ml8.20`, `ofs-5gv`.

## Files

| File | What it is |
|---|---|
| `spotlight.svg` | The source: 1024-point canvas, 824-point body on Apple's macOS icon grid, no baked shadow. Layers back to front: background (the tile), lamp (rod, barrel, rim, face), light (`beam-glow`, `beam-cone`, `beam-pool`: one fan leaving the lens, its edges from the lens's two tips, in front of the rim, yellow at the lens fading to cream), `lens`. |
| `spotlight-dark.svg`, `spotlight-mono.svg` | The dark version (an amber lamp throwing warm cream light on a graphite plate) and the one-ink version for tinted and clear icons, kept for a later move to Icon Composer. Not shipped. |
| `AppIcon.icns` | What the bundle ships (`Contents/Resources/AppIcon.icns`, named by `CFBundleIconFile`). Rendered from `spotlight.svg` by `scripts/make-appicon.zsh`. |
| `AppIconBeamOff.png` | The same picture with the light off, for the About pane's beam toggle (`ofs-ml8.22`): `scripts/make-appicon.zsh` removes the light's elements (ids `beam-pool`, `beam-cone`, `beam-glow`) from `spotlight.svg` and fills the lens (id `lens`) with unlit glass, then renders 512 pixels square. Bundled as `Contents/Resources/AppIconBeamOff.png`. |
| `options.html` | The comparison sheet of the four earlier options (2026-12-23), before this icon replaced the Spotlight lantern. |

## License

Original artwork made for Offstage, under the project's license. It carries no third-party notices, so nothing goes into the Acknowledgments.

## Notes

- **Format:** Apple's layered Icon Composer format (`.icon`) needs Xcode's `actool`. The Command Line Tools lack it, so v1 ships a plain `.icns`. With Xcode, build a `.icon` from the three SVGs' layers.
- **Changing the icon:** edit `spotlight.svg`, run `scripts/make-appicon.zsh` (needs `rsvg-convert` from Homebrew's librsvg), and commit the new `AppIcon.icns` and `AppIconBeamOff.png`. Keep each light element on its own line with its id, and start no other id with `beam-`, or the beam-off picture cannot be derived (the script fails). Bundling itself needs no image tools.
- **Not the menubar glyph:** the status item keeps the Lucide spotlight (`assets/menubar/README.md`).

# App icon

Chosen by the user on 2026-12-23: option A, the **Spotlight**. A stage lantern on its batten throws a beam onto a dark stage floor, the same "call a session into the spotlight" idea as the menubar glyph (`assets/menubar/`), drawn as a full icon and not stretched from that glyph. Decision: `docs/decisions.md`, "App icon: the Spotlight" (`ofs-ml8.20`).

## Files

| File | What it is |
|---|---|
| `spotlight.svg` | The source: 1024-point canvas, 824-point body on Apple's macOS icon grid, with the drop shadow. Layers: background, floor, light, lantern. |
| `spotlight-dark.svg`, `spotlight-mono.svg` | Dark and mono variants, kept for a later move to Icon Composer. Not shipped. |
| `AppIcon.icns` | What the bundle ships (`Contents/Resources/AppIcon.icns`, named by `CFBundleIconFile`). Rendered from `spotlight.svg` by `scripts/make-appicon.zsh`. |
| `AppIconBeamOff.png` | The same picture with the light off, for the About pane's beam toggle (`ofs-ml8.22`): `scripts/make-appicon.zsh` removes the light's elements (ids `beam-pool`, `beam-cone`, `beam-glow`) from `spotlight.svg` and fills the lens (id `lens`) with unlit glass, then renders 512 pixels square. Bundled as `Contents/Resources/AppIconBeamOff.png`. |
| `options.html` | The comparison sheet of all four options (A Spotlight, B Curtain, C In the wings, D On stage), from which the SVGs were exported. |

## Licence

Original artwork made for Offstage, under the project's licence. It carries no third-party notices, so nothing goes into the Acknowledgements.

## Notes

- **Format:** Apple's layered Icon Composer format (`.icon`) needs Xcode's `actool`. The Command Line Tools lack it, so v1 ships a plain `.icns`. With Xcode, build a `.icon` from the three SVGs' layers.
- **Changing the icon:** edit `spotlight.svg`, run `scripts/make-appicon.zsh` (needs `rsvg-convert` from Homebrew's librsvg), and commit the new `AppIcon.icns` and `AppIconBeamOff.png`. Keep each light element on its own line with its id, or the beam-off picture cannot be derived (the script fails). Bundling itself needs no image tools.
- **Not the menubar glyph:** the status item keeps the Lucide spotlight (`assets/menubar/README.md`).

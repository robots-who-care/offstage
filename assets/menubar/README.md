# Menubar icon

Chosen by the user on 2026-12-17: the **stage spotlight**. "Calling a session into the spotlight" is exactly what clicking the menubar item does. It was picked from a real-size comparison of nine candidates (a private page, not in this repository).

## Files

| File | Source | License |
|---|---|---|
| `lucide-spotlight.svg` | `lucide-static` 1.94.0, `icons/spotlight.svg` | ISC, `LICENSE-lucide.txt` |
| `lucide-extended-spotlight-filled.svg` | `lucide-extended-static` 0.16.0 (Applifted), `icons/spotlight-filled.svg` | ISC, `LICENSE-lucide-extended.txt` |
| `states-preview.png` | Rendered from the two SVGs at 18 pt in a mock 24 pt menubar, 2x | - |

ISC requires keeping the copyright and permission notice. Both license files go into the app's Acknowledgements.

## States

![The five states in light and dark menubars](states-preview.png)

| State | Glyph | Rendering |
|---|---|---|
| No sessions | outline | template image, `appearsDisabled` (about 40% alpha) |
| Sessions waiting offstage | outline | template image |
| An agent is acting | filled | template image |
| A session needs you (handoff, 1Password approval) | filled | **not** a template: drawn in `systemOrange`, since template images cannot carry color |
| Paused or error | outline with a slash | template image at 75% alpha; the slash is added in code or in a derived asset |

## Notes for the build

- Ship the glyphs as template images (a vector PDF, or SVG on macOS 14 and later) so AppKit tints them for light, dark and tinted menubars. Draw at 18 pt on the 24 pt bar.
- The urgent state needs a non-template image: an `NSImage` drawing handler that picks the color, or a colored layer over the status button.
- The ray marks are the busiest detail at 1x. If they smudge on a non-Retina display, a custom redraw with heavier, shorter rays is the fix.
- Not a logo yet. If Offstage later needs a distinctive app icon or wordmark, draw one; do not stretch this glyph.

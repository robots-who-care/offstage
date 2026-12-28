# Menubar icon

Chosen by the user on 2026-12-17: the **stage spotlight**. "Calling a session into the spotlight" is exactly what clicking the menubar item does. It was picked from a real-size comparison of nine candidates (a private page, not in this repository).

## Files

| File | Source | License |
|---|---|---|
| `lucide-spotlight.svg` | `lucide-static` 1.94.0, `icons/spotlight.svg` | ISC, `LICENSE-lucide.txt` |
| `lucide-extended-spotlight-filled.svg` | `lucide-extended-static` 0.16.0 (Applifted), `icons/spotlight-filled.svg` | ISC, `LICENSE-lucide-extended.txt` |
| `states-preview.png` | Rendered by `StatusIconRenderer` from the two SVGs at 18 pt in a mock 24 pt menubar, 4x; see "Regenerating the preview" | - |

ISC requires keeping the copyright and permission notice. Both license files go into the app's Acknowledgements.

## States

![The five states, left to right, in light, dark, light Increase Contrast and dark Increase Contrast menubars](states-preview.png)

| State | Glyph | Rendering |
|---|---|---|
| No sessions | outline | template image, `appearsDisabled` (about 40% alpha) |
| Sessions waiting offstage | outline | template image |
| An agent is acting | filled | template image |
| A session needs you (handoff, 1Password approval) | filled, plus a dot | **not** a template: drawn in `systemOrange`, since template images cannot carry color. The dot (3 pt radius, in the top right corner where the glyph leaves the box empty) has a 1.1 pt gap cut out of the glyph around it, so "needs you" differs from "acting" in shape and not only colour (ofs-ml8.17) |
| Paused or error | outline with a slash | template image at 75% alpha; the slash is added in code or in a derived asset |

Each state also sets an accessibility description on the status button (`StatusIconState.accessibilityDescription`): "Offstage, no sessions", "Offstage, sessions are waiting", "Offstage, an agent is acting", "Offstage, a session needs you", "Offstage, paused or needs attention". `offstage-mcp status --json` reports the current one as `app.icon_description` and all five as `app.icon_descriptions`.

## Regenerating the preview

Offscreen only; nothing is captured from the screen and no window or status item is created. The unit test `StatusIconRenderingTests.rendersAllStates` draws the five icons with `StatusIconRenderer` into bitmaps, one row per menubar appearance (light, dark, light with Increase Contrast, dark with Increase Contrast), each drawn under that `NSAppearance` so `systemOrange` resolves as it would there. It writes `build/status-icon/states-preview.png`; copy it here:

```zsh
scripts/swiftpm.zsh test --filter StatusIconRenderingTests
cp build/status-icon/states-preview.png assets/menubar/states-preview.png
```

The bars are mock colours, and the no-sessions state is dimmed to 40% by hand, as `appearsDisabled` does. How the real menubar tints Increase Contrast is still to be checked by eye.

## Notes for the build

- Ship the glyphs as template images (a vector PDF, or SVG on macOS 14 and later) so AppKit tints them for light, dark and tinted menubars. Draw at 18 pt on the 24 pt bar.
- The urgent state needs a non-template image: an `NSImage` drawing handler that picks the color, or a colored layer over the status button.
- The ray marks are the busiest detail at 1x. If they smudge on a non-Retina display, a custom redraw with heavier, shorter rays is the fix.
- Not a logo yet. If Offstage later needs a distinctive app icon or wordmark, draw one; do not stretch this glyph.

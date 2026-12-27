# Native macOS design rules for Offstage's visible surfaces

Offstage is meant to show nothing most of the time. When it does show something, it should look and behave like part of macOS. This file collects the rules from Apple's Human Interface Guidelines (HIG) that apply to Offstage's few visible surfaces. The user adopted them on 2026-12-23 (docs/decisions.md, "Native design").

Sources were read on 2026-12-23. The HIG pages render with JavaScript, so their text was read from Apple's own JSON feed for the same pages (`developer.apple.com/tutorials/data/design/human-interface-guidelines/<page>.json`). Anything about macOS 27 specifically comes from secondary sources and is marked as such.

## Principles

- **Use standard AppKit controls and system materials, and draw no custom chrome.** Liquid Glass (macOS 26) is applied automatically to standard menus, windows, toolbars and controls. Apple says not to put it on content, and to use it sparingly on custom controls ([Materials](https://developer.apple.com/design/human-interface-guidelines/materials)). Reports say macOS 27 adjusts the look (opacity, corner radius, toolbars), and apps on standard components get those changes for free (secondary source). Never hard-code corner radii, translucency or tints.
- **Respect system settings rather than duplicating them:** Dark Mode, accent colour, Increase Contrast, Reduce Transparency, Reduce Motion and Focus. Semantic colours (`labelColor`, `systemOrange`) and standard materials adapt by themselves ([Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)).
- **Never show state by colour alone.** Add a shape, a glyph or words ([Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility), [Feedback](https://developer.apple.com/design/human-interface-guidelines/feedback)). This is also what the Apple Design Awards' Inclusivity winners are praised for.
- **Sound only adds to something visible, and people start it themselves.** Make no sound for routine events, and never change the system volume ([Playing audio](https://developer.apple.com/design/human-interface-guidelines/playing-audio)). This matches the user's rules: no beeps without a visible cue, and page audio muted by default.

## Menu bar icon

- **The icon is a template:** black and clear, recoloured by the system for light, dark and selected menu bars, 24 pt bar, glyph about 18 pt ([The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar)). The states are in `assets/menubar/README.md`.
- **"Needs you" differs from "acting" in shape, not only colour.** It is the filled spotlight plus a small dot or badge, in `systemOrange`.
- **VoiceOver:** every state sets an accessibility description, for example "Offstage, a session needs you".
- **Reduce Motion:** if a state is ever animated, it is static when Reduce Motion is on.
- **Don't count on the icon being there.** People can turn it off (System Settings has an "Allow in the Menu Bar" list on macOS 26, secondary source), and macOS hides icons when the bar is crowded.
  - Reopening Offstage from Finder or Spotlight shows its menu.
  - A first run explains the icon and how to bring it back.
  - Notifications still reach the person when a session needs them.

## The menu

- **A menu, not a popover** ([The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar)).
- **Order:**
  1. the sessions, with any that need the person first;
  2. Pause All Sessions;
  3. the Capabilities submenu (one level);
  4. About Offstage, Settings… (⌘,) and Quit Offstage (⌘Q), separated from the rest.

  Applying the app-menu order to a status menu is our inference.
- **Labels** ([Menus](https://developer.apple.com/design/human-interface-guidelines/menus)):
  - start with a verb, in title case, with no articles;
  - use one changeable label for a toggle ("Pause All Sessions" becomes "Resume All Sessions"), or a checkmark for something that is on;
  - add "…" only when the action asks for more input ("Keep Until…");
  - dim unavailable items rather than hiding them;
  - write "Mute Audio" or "Unmute Audio", never a bare "Audio On", which reads as either a state or an action.
- **Item icons:** every item in a group has one, or none do. The HIG's icon guidance changed on 2026-06-08, so re-read it before adding row icons.
- **Submenus:** one level, about five items, and a submenu stays openable even when its items are unavailable.

## Notifications (when a session needs the person)

Sources: [Notifications](https://developer.apple.com/design/human-interface-guidelines/notifications), [Managing notifications](https://developer.apple.com/design/human-interface-guidelines/managing-notifications) and [Privacy](https://developer.apple.com/design/human-interface-guidelines/privacy).

- **Permission:** ask the first time a session needs the person, not at launch. An optional explainer first has one button, which leads to the system prompt. If permission is denied, the orange icon and the menu row still work.
- **Interruption level:** a session waiting on the person is Time Sensitive; anything informational is Active or Passive. Time Sensitive may need an entitlement, which has not been checked. Never try to get around Focus.
- **One notification per event.** Replace it rather than posting it again, and remove it when the session is resolved. No reminders on a timer: the orange icon is the reminder that stays.
- **Text:** the session name plus the reason ("Sign-in code needed"). Never include page content, codes or URLs. Clicking the notification reveals the session. Add no action that only opens the app.
- **Sound:** none by default, unless the person turns it on.
- **Skip the notification** if the menu is open or the session is already revealed; update the row instead.
- **Errors** are not notifications. Show the slashed icon and a menu row with the reason. Never show an alert at launch.

## Reveal window

- **A titled panel:** the title is the session's name, with no minimize button and no Window-menu entry ([Panels](https://developer.apple.com/design/human-interface-guidelines/panels)). Its chrome and toolbar are standard, and the web page is the content, with no custom glass around it.
- **Hiding:** the HIG says panels hide when their app is inactive. That conflicts with a handoff, so decide it explicitly in `ofs-ml8.3`.
- **Position:** reopen at the last position and size for that session ([Launching](https://developer.apple.com/design/human-interface-guidelines/launching)).
- **Focus:** the HIG does not cover giving focus back to the previous app. It is Offstage's own design.

## Settings window

- **Opening:** "Settings…" with ⌘, in the status menu, since a menu-bar-only app has no app menu. Check that ⌘, works while the app is an accessory app.
- **Layout:** a standard window with a toolbar of panes. The title follows the pane ("Offstage Settings" if there is only one pane). Minimize and zoom are dimmed, and the last pane is restored ([Settings](https://developer.apple.com/design/human-interface-guidelines/settings)).
- **Contents:** few settings, with good defaults. Per-session options (audio, keep until) stay in the menu.

## First run

- **Short, optional and skippable,** and the app works without it ([Onboarding](https://developer.apple.com/design/human-interface-guidelines/onboarding)). Never show it again after it is skipped.
- **Permissions:** asked for when a feature first needs them, not during the first run.

## App icon

- **Still needed** with no Dock icon: notifications, Login Items, About and Settings all show it.
- **Chosen (user, 2026-12-23): the Spotlight** (`assets/appicon/`), a stage lantern throwing a beam onto the floor.
- **Format:** Apple's format is a layered Icon Composer file (`.icon`) with default, dark and mono variants ([App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons)). Compiling it needs Xcode's `actool`, which the Command Line Tools lack, so v1 ships a plain `.icns`. On macOS 27.3, NSWorkspace reports it for the built app in its own shape, with no grey plate. The dark and mono sources are kept for Icon Composer.
- **Not the menu bar glyph:** do not stretch it into the app icon (`assets/menubar/README.md`).

## What the Apple Design Awards add

Mac winners are mostly games, and no menu bar utility has won, so treat these as general lessons only ([awards](https://developer.apple.com/design/awards/), [2026 winners](https://www.apple.com/newsroom/2026/06/apple-reveals-winners-of-the-2026-apple-design-awards/)).

- **Interaction** ("intuitive interfaces and effortless controls perfectly tailored to the platform"): the 2026 winners were praised for clean use of the new system styling and for a clear first run.
- **Inclusivity:** winners support VoiceOver, larger text, Increase Contrast, and state that does not depend on colour.
- **Fit the user's toolchain** (2025 Innovation winner Play, which hands off to Xcode). For Offstage that means Claude Code: session names, and focus handed back after a reveal.
- **Show only what the current state needs** (2025 finalist Mela's cooking mode): put a session that needs the person first in the menu.

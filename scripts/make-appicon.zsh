#!/bin/zsh
# Renders assets/appicon/spotlight.svg into assets/appicon/AppIcon.icns (ofs-ml8.20).
#
# Usage: scripts/make-appicon.zsh
#
# The .icns is committed, so bundling needs no image tools; run this only after changing the SVG.
# Needs rsvg-convert (Homebrew librsvg) and iconutil (macOS). Apple's layered Icon Composer format
# needs Xcode's actool, which the Command Line Tools lack, so v1 ships a plain .icns
# (docs/decisions.md, "App icon: the Spotlight").
set -euo pipefail

root=${0:A:h:h}
source_svg=$root/assets/appicon/spotlight.svg
output=$root/assets/appicon/AppIcon.icns

command -v rsvg-convert >/dev/null || { print -u2 "make-appicon: rsvg-convert is missing (brew install librsvg)"; exit 1 }
[[ -f $source_svg ]] || { print -u2 "make-appicon: $source_svg is missing"; exit 1 }

work=$(mktemp -d -t offstage-appicon)
trap 'rm -rf $work' EXIT
iconset=$work/AppIcon.iconset
mkdir $iconset

# The ten images iconutil expects: 16, 32, 128, 256 and 512 points, each at 1x and 2x.
for points in 16 32 128 256 512; do
  rsvg-convert -w $points -h $points $source_svg -o $iconset/icon_${points}x${points}.png
  rsvg-convert -w $(( points * 2 )) -h $(( points * 2 )) $source_svg -o $iconset/icon_${points}x${points}@2x.png
done

iconutil -c icns -o $output $iconset
print "make-appicon: wrote ${output#$root/} ($(stat -f %z $output) bytes)"

#!/bin/zsh
# Renders assets/appicon/spotlight.svg into assets/appicon/AppIcon.icns (ofs-ml8.20) and the About pane's beam-off
# picture, assets/appicon/AppIconBeamOff.png (ofs-ml8.22).
#
# Usage: scripts/make-appicon.zsh [all|icns|beam-off]     (default all)
#
# Both outputs are committed, so bundling needs no image tools; run this only after changing the SVG.
# Needs rsvg-convert (Homebrew librsvg) and iconutil (macOS). Apple's layered Icon Composer format
# needs Xcode's actool, which the Command Line Tools lack, so v1 ships a plain .icns.
#
# The beam-off picture is the same source with the light switched off: the elements whose id starts with "beam-"
# (the pool on the floor, the cone and the glow around the lens) are removed, and the lens (id "lens") is filled with
# unlit glass instead of light. Clicking the icon in Settings' About pane swaps between AppIcon.icns and this picture.
set -euo pipefail

root=${0:A:h:h}
source_svg=$root/assets/appicon/spotlight.svg
output=$root/assets/appicon/AppIcon.icns
beam_off_output=$root/assets/appicon/AppIconBeamOff.png
# 512 pixels: the About pane shows the icon at 128 points, so this covers a 2x display with room to spare.
beam_off_pixels=512
unlit_lens='#3c404b'
what=${1:-all}

fail() {
  print -u2 "make-appicon: $1"
  exit 1
}

[[ $what == (all|icns|beam-off) ]] || fail "unknown argument '$what' (use all, icns or beam-off)"
command -v rsvg-convert >/dev/null || fail "rsvg-convert is missing (brew install librsvg)"
[[ -f $source_svg ]] || fail "$source_svg is missing"

work=$(mktemp -d -t offstage-appicon)
trap 'rm -rf $work' EXIT

render_icns() {
  local iconset=$work/AppIcon.iconset
  mkdir $iconset
  # The ten images iconutil expects: 16, 32, 128, 256 and 512 points, each at 1x and 2x.
  local points
  for points in 16 32 128 256 512; do
    rsvg-convert -w $points -h $points $source_svg -o $iconset/icon_${points}x${points}.png
    rsvg-convert -w $(( points * 2 )) -h $(( points * 2 )) $source_svg -o $iconset/icon_${points}x${points}@2x.png
  done
  iconutil -c icns -o $output $iconset
  print "make-appicon: wrote ${output#$root/} ($(stat -f %z $output) bytes)"
}

render_beam_off() {
  local id
  for id in beam-pool beam-cone beam-glow lens; do
    grep -q "id=\"$id\"" $source_svg || fail "$source_svg has no element with id \"$id\"; the beam-off picture is derived from it"
  done
  local derived=$work/beam-off.svg
  sed -E -e '/id="beam-[a-z]+"/d' -e "s/(id=\"lens\"[^>]*fill=\")#[0-9a-fA-F]{6}/\\1$unlit_lens/" $source_svg > $derived
  ! grep -q 'id="beam-' $derived || fail "a beam element is still in the derived picture (each must sit on its own line)"
  # Only the beam elements' own lines may go: a line that also holds other markup (defs, a gradient or clip path whose id
  # starts with "beam-") would take it along and break the picture.
  local removed=$(( $(wc -l < $source_svg) - $(wc -l < $derived) ))
  local beams=$(grep -c '<path id="beam-[a-z]*"' $source_svg)
  (( removed == beams )) || fail "deriving the beam-off picture removed $removed lines for $beams beam elements; give each beam element a line of its own and start no other id with \"beam-\""
  grep -q "id=\"lens\"[^>]*fill=\"$unlit_lens\"" $derived || fail "the lens was not switched off in the derived picture"
  rsvg-convert -w $beam_off_pixels -h $beam_off_pixels $derived -o $beam_off_output
  print "make-appicon: wrote ${beam_off_output#$root/} ($(stat -f %z $beam_off_output) bytes)"
}

if [[ $what == (all|icns) ]]; then
  command -v iconutil >/dev/null || fail "iconutil is missing"
  render_icns
fi
[[ $what == (all|beam-off) ]] && render_beam_off
exit 0

#!/bin/zsh
# Flags person-facing string literals that skip the localization helper (ofs-aoz; docs/architecture.md, "Localization").
#
# Usage: scripts/check-l10n.zsh
#
# Scope: the files listed in `converted` below. A file joins the list when its screen is converted, so the check grows
# with the conversion; a file off the list is not checked. In a listed file:
#   1. A string literal that looks like words (it has a space, or starts with an uppercase letter and has a lowercase
#      one) and sits outside a call of the helper (`string(`, `.plural(`, `.format(`, `localizedString(`, with the
#      call's own arguments and translator comment) fails. A line that carries the marker "l10n-ok" is skipped, for a
#      literal that is not person-facing on purpose (an identifier, a log line, text an agent reads). Comment lines
#      and the text of `#if`, `import` and `@available` lines are skipped.
#   2. A key named in a helper call (`"group.name"`) must exist in the English table of its file's table: the
#      `.strings` file, or the `.stringsdict` for a plural.
# Exit 0 when clean, 1 with file:line:literal for each hit.
set -uo pipefail
export LC_ALL=C

root=${0:A:h:h}
cd $root || exit 2

# Swift files whose person-facing text is converted, and the folder of their tables.
converted=(
  Sources/HostShell/FirstRunWindow.swift
  Sources/HostShell/PersonWindowContent.swift
  Sources/HostShell/RevealBar.swift
  Sources/HostShell/RevealCards.swift
  Sources/HostShell/RevealOrigin.swift
  Sources/HostShell/RevealOriginField.swift
  Sources/HostShell/RevealPage.swift
  Sources/HostShell/RevealSidebar.swift
  Sources/HostShell/RevealText.swift
  Sources/HostShell/RevealToolbar.swift
  Sources/HostShell/RevealWindow.swift
  Sources/HostShell/RevealWindowController.swift
  Sources/HostShell/RevealWindowModel.swift
  Sources/HostShell/StatusMenu.swift
  Sources/HostShell/StatusMenuActionRow.swift
  Sources/HostShell/StatusMenuCard.swift
  Sources/HostShell/StatusMenuEmpty.swift
  Sources/HostShell/StatusMenuFlow.swift
  Sources/HostShell/StatusMenuLayout.swift
  Sources/HostShell/StatusMenuStrings.swift
  Sources/HostShell/SessionMenuItems.swift
  Sources/HostShell/SessionMenuRow.swift
  Sources/HostShell/SessionMenuUnloadItem.swift
  Sources/HostShell/MenuHighlightHold.swift
  Sources/HostShell/QuestionWindow.swift
  Sources/HostShell/PersonNotifications.swift
  Sources/HostShell/LoginOfferNotification.swift
)
english=Sources/HostShell/Resources/en.lproj

hits=0
for file in $converted; do
  [[ -f $file ]] || { print -u2 "check-l10n: $file is listed but missing"; exit 2 }
  # Pass 1: literals outside helper calls. `depth` follows the parentheses of a helper call that spans lines.
  out=$(awk -v file=$file '
    function strip(s) { gsub(/\\"/, "", s); return s }
    {
      line = $0
      if (line ~ /l10n-ok/) next
      if (depth > 0) {
        n = gsub(/\(/, "(", line); m = gsub(/\)/, ")", line); depth += n - m
        next
      }
      if (line ~ /^[ \t]*\/\// || line ~ /^[ \t]*(import|@available|#if|#endif|#else)/) next
      if (line ~ /(string|plural|format|localizedString)\(/) {
        rest = line
        sub(/^.*(string|plural|format|localizedString)\(/, "(", rest)
        n = gsub(/\(/, "(", rest); m = gsub(/\)/, ")", rest)
        if (n > m) depth = n - m
        # Anything before the helper call on the line is still checked.
        sub(/(string|plural|format|localizedString)\(.*$/, "", line)
      }
      s = strip(line)
      while (match(s, /"[^"]*"/)) {
        lit = substr(s, RSTART + 1, RLENGTH - 2)
        s = substr(s, RSTART + RLENGTH)
        if (lit ~ / / || (lit ~ /^[A-Z]/ && lit ~ /[a-z]/)) print file ":" NR ":" lit
      }
    }' $file)
  if [[ -n $out ]]; then
    print -r -- $out
    hits=$((hits + $(print -r -- $out | wc -l)))
  fi
  # Pass 2: keys named in helper calls exist in the English table. The table is the file's `table:` or a `table`
  # constant; every table of the folder is searched, so a key that exists in none fails.
  for key in ${(u)${(f)"$(rg -o --no-line-number '(string|plural|format)\("[A-Za-z0-9_.]+"' $file | sed -E 's/^[a-z]+\("//; s/"$//')"}}; do
    if ! rg -q -F "\"$key\"" $english/*.strings 2>/dev/null && ! rg -q -F "<key>$key</key>" $english/*.stringsdict 2>/dev/null; then
      print "$file: key \"$key\" is in no English table of $english"
      hits=$((hits + 1))
    fi
  done
done

if (( hits > 0 )); then
  print -u2 "check-l10n: $hits finding(s). Route person-facing text through the Localizer, or mark a line that is not person-facing with l10n-ok."
  exit 1
fi
print "check-l10n: ${#converted} file(s) clean"

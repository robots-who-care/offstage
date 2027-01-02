#!/bin/zsh
# Prints the Claude Code hooks stanza that tells Offstage about /clear (ofs-faf.25). It installs
# nothing; `offstage-mcp register` installs it. Both use one definition (SessionHook in
# Sources/HelperRelay/SessionHookDefinition.swift), which the helper prints with `hook-stanza`.
#
# Usage: scripts/print-session-hook.zsh [path-to-offstage-mcp]
#   default path: the helper inside build/Offstage.app
#
# To try it without touching real settings, save the output to a temporary file and start Claude
# with `claude --settings <file>`; --settings adds to the user's settings and does not edit them.
set -uo pipefail

root=${0:A:h:h}
helper=${1:-$root/build/Offstage.app/Contents/MacOS/offstage-mcp}
[[ -x $helper ]] || { print -u2 "no executable helper at $helper"; exit 2 }

exec "$helper" hook-stanza "$helper"

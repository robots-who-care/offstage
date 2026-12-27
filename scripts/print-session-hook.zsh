#!/bin/zsh
# Prints the Claude Code hooks stanza that tells Offstage about /clear (ofs-faf.25). It installs
# nothing; `offstage-mcp register` (ofs-7cz.6) will do that later.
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

# The matcher covers every start that can bring a new session id. The 5 s timeout is only a ceiling:
# the command itself gives up after about 1 s and always exits 0.
exec python3 -I -c '
import json, shlex, sys
command = shlex.quote(sys.argv[1]) + " session-event"
stanza = {"hooks": {"SessionStart": [{"matcher": "startup|resume|clear|fork",
                                      "hooks": [{"type": "command", "command": command, "timeout": 5}]}]}}
print(json.dumps(stanza, indent=2))
' "$helper"

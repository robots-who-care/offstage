#!/bin/zsh
# Print the beads id whose external_ref is exactly roadmap:<key>.
#
#   scripts/bead_id.zsh tool-fill            -> ofs-xxx   (never tool-fill-totp's id)
#   scripts/bead_id.zsh milestone:M3         -> the M3 epic
#   scripts/bead_id.zsh exit-M3              -> the M3 exit bead
#
# Exit status: 0 one match, 1 no match or more than one, 2 usage or bd/jq failure.
# Issues filed by hand have no external_ref and are never matched.

setopt err_return pipe_fail no_unset

if (( $# != 1 )) || [[ -z ${1// /} ]]; then
  print -u2 "usage: ${0:t} <roadmap key>   (the key is required and must not be empty)"
  exit 2
fi

local key=$1
local root=${0:A:h:h}
local listing
listing=$(bd -C $root list --all -n 0 --json) || { print -u2 "${0:t}: bd list failed"; exit 2 }

# Compare the whole ref as a string so a key that prefixes another key cannot match it.
local -a matches
matches=( ${(f)"$(print -r -- $listing | jq -r --arg ref "roadmap:$key" \
  '.[] | select((.external_ref // "") == $ref) | .id')"} )

if (( ${#matches} == 0 )); then
  print -u2 "${0:t}: no bead has external_ref roadmap:$key"
  exit 1
fi
if (( ${#matches} > 1 )); then
  print -u2 "${0:t}: ${#matches} beads have external_ref roadmap:$key: ${matches[*]}"
  exit 1
fi
print -r -- ${matches[1]}

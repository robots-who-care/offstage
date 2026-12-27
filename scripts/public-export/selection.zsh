# Which repository paths go into the public tree. Sourced (not run) by scripts/public-export.zsh, which exports them,
# and scripts/public-sync.zsh, which refuses to publish while any of them has uncommitted changes, so both apply one
# rule: a path goes public when it is under an entry of `allowlist` (next to this file) and under no entry of
# `exclude`.
#
#   public_lists <config dir>   reads both lists into the arrays public_allow and public_exclude
#   public_selected <path>      status 0 when the repository-relative path goes public

# Non-blank lines that are not comments, into $reply.
public_read_list() {
  local line
  reply=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    reply+=($line)
  done < $1
}

public_lists() {
  public_read_list $1/allowlist; public_allow=($reply)
  public_read_list $1/exclude; public_exclude=($reply)
}

# An allowlist entry matches literally (a folder entry, ending in /, matches everything under it); an exclude entry
# is a folder the same way or a zsh pattern over the whole path.
public_selected() {
  local p=$1 entry listed=0
  for entry in $public_allow; do
    if [[ $entry == */ ]]; then [[ $p == ${entry}* ]] && { listed=1; break }
    else [[ $p == $entry ]] && { listed=1; break }
    fi
  done
  (( listed )) || return 1
  for entry in $public_exclude; do
    if [[ $entry == */ ]]; then [[ $p == ${entry}* ]] && return 1
    else [[ $p == ${~entry} ]] && return 1
    fi
  done
  return 0
}

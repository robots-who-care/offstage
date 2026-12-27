#!/bin/zsh
# Writes this repository's public tree into <dest-dir>, then checks it (docs/decisions.md, "Source repo: public
# under robots-who-care, MIT, a filtered public tree"; bead ofs-7cz.2). The public repository is this export, never
# a push of this history.
#
# Usage: scripts/public-export.zsh <dest-dir> [--from-worktree]
#
#   default          the source is HEAD (git archive), so only committed content is published
#   --from-worktree  the source is the working tree: tracked files plus untracked files git does not ignore, as they
#                    are on disk (to check a change before committing it)
#
# What goes out: the paths in scripts/public-export/allowlist, minus scripts/public-export/exclude (the harness's
# raw results, the recorded third-party corpus, the private patterns file, committed bytecode). Every plain file the
# allowlist names (LICENSE, README.md, ...) must be in the source. The public .gitignore gets
# scripts/public-export/gitignore-public appended.
#
# <dest-dir> must be missing, empty, or the top of a git work tree; in a work tree everything except .git is
# replaced, so deletions propagate. It may not be this repository, a folder inside it or above it, / or $HOME.
# The tree is built and checked (scripts/check-public-tree.zsh, with scripts/public-export/private-patterns.txt) in
# a staging folder first, so a tree that fails never reaches <dest-dir>; the check then runs again on <dest-dir>.
#
# Exit 0 when the export is written and passes, 1 when the check fails, 2 on a usage or setup error.
set -euo pipefail
export LC_ALL=C

root=${0:A:h:h}
config=$root/scripts/public-export
check=$root/scripts/check-public-tree.zsh
patterns=$config/private-patterns.txt

die() { print -u2 "public-export.zsh: $1"; exit 2 }

dest="" from_worktree=0
for arg in "$@"; do
  case $arg in
    --from-worktree) from_worktree=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $arg" ;;
    *) [[ -z $dest ]] || die "one destination only (usage: scripts/public-export.zsh <dest-dir> [--from-worktree])"
       dest=$arg ;;
  esac
done
[[ -n $dest ]] || die "usage: scripts/public-export.zsh <dest-dir> [--from-worktree]"
for f in $config/allowlist $config/exclude $config/gitignore-public $patterns $check; do
  [[ -f $f ]] || die "missing $f"
done

# The destination.
dest=${dest:A}
[[ $dest != / && $dest != ${HOME:A} ]] || die "refusing to write into $dest"
[[ $dest != $root && $dest != $root/* && $root != $dest/* ]] || die "$dest is this repository, inside it or above it"
dest_is_worktree=0
if [[ -e $dest ]]; then
  [[ -d $dest ]] || die "$dest is not a folder"
  if [[ -e $dest/.git ]]; then
    top=$(git -C $dest rev-parse --show-toplevel 2>/dev/null) || die "$dest has a .git but is not a git work tree"
    [[ ${top:A} == $dest ]] || die "$dest is not the top of its git work tree ($top)"
    dest_is_worktree=1
  elif [[ -n $(ls -A $dest) ]]; then
    die "$dest is neither empty nor a git work tree"
  fi
fi

# The lists: non-blank lines that are not comments.
read_list() {
  local line
  reply=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    reply+=($line)
  done < $1
}
read_list $config/allowlist; allow=($reply)
read_list $config/exclude; exclude=($reply)

# Whether a repository-relative path goes public: under an allowlist entry and under no exclude entry.
selected() {
  local p=$1 entry listed=0
  for entry in $allow; do
    if [[ $entry == */ ]]; then [[ $p == ${entry}* ]] && { listed=1; break }
    else [[ $p == $entry ]] && { listed=1; break }
    fi
  done
  (( listed )) || return 1
  for entry in $exclude; do
    if [[ $entry == */ ]]; then [[ $p == ${entry}* ]] && return 1
    else [[ $p == ${~entry} ]] && return 1
    fi
  done
  return 0
}

cd $root
if (( from_worktree )); then
  source_name="the working tree"
  candidates=("${(@0)$(git ls-files -z --cached --others --exclude-standard)}")
else
  source_name="HEAD ($(git rev-parse --short HEAD))"
  candidates=("${(@0)$(git ls-tree -r -z --name-only HEAD)}")
fi
chosen=()
for f in ${(u)candidates:#}; do
  selected $f || continue
  if (( from_worktree )) && [[ ! -f $f && ! -L $f ]]; then continue; fi
  chosen+=($f)
done
(( ${#chosen} )) || die "nothing to export from $source_name"
for entry in $allow; do
  [[ $entry == */ ]] && continue
  (( ${chosen[(Ie)$entry]} )) || die "$entry is not in $source_name (commit it first, or use --from-worktree)"
done

work=$(mktemp -d "${TMPDIR:-/tmp}/offstage-public-export.XXXXXX")
trap 'rm -rf $work' EXIT
staging=$work/tree
mkdir -p $staging
print -rN -- $chosen > $work/files

if (( from_worktree )); then
  source_dir=$root
else
  source_dir=$work/head
  mkdir -p $source_dir
  git archive --format=tar HEAD -- ${(u)chosen%%/*} | tar -x -f - -C $source_dir
fi
# Names come from the list, literally (create mode does not treat them as patterns), one file each.
tar -c -f - --no-xattrs --no-mac-metadata --no-acls -n -C $source_dir --null -T $work/files | tar -x -f - -C $staging
cat $config/gitignore-public >> $staging/.gitignore

if ! $check --patterns $patterns $staging; then
  print -u2 "public-export.zsh: the public tree fails the check; $dest was not changed"
  exit 1
fi

mkdir -p $dest
if (( dest_is_worktree )); then
  find $dest -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
fi
tar -c -f - --no-xattrs --no-mac-metadata --no-acls -C $staging . | tar -x -f - -C $dest

$check --patterns $patterns $dest || exit 1
count=$(find $dest -path $dest/.git -prune -o -type f -print | wc -l | tr -d ' ')
size=$(du -sk -I .git $dest | cut -f1)
print "public-export.zsh: wrote $count files ($(( size / 1024 )) MB) from $source_name to $dest"

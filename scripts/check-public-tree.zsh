#!/bin/zsh
# Checks a public tree, the output of scripts/public-export.zsh, for anything that must stay private
# (the public repository is a filtered tree under robots-who-care, MIT; bead ofs-7cz.2).
#
# Usage: scripts/check-public-tree.zsh [--patterns <file>] <dir>
#
# Exit 0 when the tree is clean, 1 on any finding, 2 on a usage error. Each finding is one line,
# `<path>[:<line>]: <rule>`, and never shows the matched text, so the report leaks nothing itself:
#   excluded-path    a path the export leaves out exists: research/, spikes/, harness/results/, harness/corpus/data/,
#                    CLAUDE.md, AGENTS.md, .claude/, .beads/, the private patterns or identity file
#                    (scripts/public-export/), or a __pycache__ folder
#   planning-path    (also: a prose file .md/.txt/.rst/.org/.adoc/.rtf not named in public_prose; parts starting
#                    brainstorm, ideas, todo, milestone, exit-)  planning and process material (the public tree holds code, tests and how the code
#                    works only): a file under docs/ other than docs/architecture.md; a path with a part (case ignored)
#                    starting with roadmap, decisions, pending-decisions, feasibility, progress-log, plan-line or
#                    feature-priorities, containing -sitting or dogfood, or named research or .beads; or
#                    harness/exit/, harness/exit.zsh, harness/manual.zsh, scripts/bead_id.zsh, scripts/progress.py,
#                    scripts/render_roadmap.py, scripts/roadmap_to_beads.py
#   home-path        a macOS home-folder path (one under the Users folder), in a file or a file path
#   email            an email address other than a placeholder at example.com, example.org or example.net (or a
#                    subdomain of one) or at a reserved name: .test, .example, .invalid, .localhost
#   private-ipv4     an IPv4 address in 10/8, 172.16/12, 192.168/16, 100.64/10 or 169.254/16 (loopback is fine),
#                    unless the private patterns file allows that exact address in that exact file
#                    (`!allow-ipv4 <path> <address>`: generic samples in code that handles local addresses)
#   private-literal  a literal from the private patterns file, case-insensitive, in a file or a file path
#   planning-citation  a text file that cites the decision log (the file name decisions.md), any other docs/*.md that the
#                    export does not select (by path, or by bare file name when the checkout has that file in docs/;
#                    docs/architecture.md stays citable; the list comes from scripts/public-export/allowlist), or speaks of the user's
#                    rulings, choices or decisions in the planning sense ("the user's ruling", "the user chose", "frozen
#                    by the user", "user pick", "the decided one", "the coordinator's default", ...): the log is never
#                    published, so such a citation dangles and points at planning material. State the rule or the
#                    measured reason in place instead. The user in the ordinary sense (the person at the Mac) is fine.
#                    This script, its self-test and the export's own allowlist and exclude files are exempt by path.
#   large-file       a file over 50 MB
#   link-dangling    a symbolic link whose target does not exist in the tree
#   planning-path-link  a symbolic link whose target is a planning path
#   link-outside-tree  a symbolic link whose target is absolute or outside the tree (targets are also searched by
#                    the rules above, since git publishes a link's target as its content)
# File paths are printed with any private literal or matched address masked as ***. Contents are searched as text,
# binaries included (rg -a). .git is skipped; ignore files are not honored, so an ignored file is still checked.
#
# The private literals live in scripts/public-export/private-patterns.txt (format in its header), which the export
# leaves out, so this script holds none. scripts/public-export.zsh passes it with --patterns. Without --patterns the
# check uses that file when it is present and otherwise skips the private-literal rule, saying so (as in a public
# clone). An explicit --patterns file that is missing is a usage error.
#
# Self-test: scripts/check-public-tree-selftest.zsh.
set -uo pipefail
setopt extendedglob
export LC_ALL=C

script_dir=${0:A:h}
patterns_file="" patterns_given=0
while (( $# )); do
  case $1 in
    --patterns) [[ $# -ge 2 ]] || { print -u2 "check-public-tree.zsh: --patterns needs a file"; exit 2 }
                patterns_file=$2; patterns_given=1; shift 2 ;;
    -h|--help) sed -n '2,/^set -uo/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) print -u2 "check-public-tree.zsh: unknown option $1"; exit 2 ;;
    *) break ;;
  esac
done
(( $# == 1 )) || { print -u2 "usage: scripts/check-public-tree.zsh [--patterns <file>] <dir>"; exit 2 }
[[ -d $1 ]] || { print -u2 "check-public-tree.zsh: not a folder: $1"; exit 2 }
dir=${1:A}
if (( patterns_given )); then
  [[ -f $patterns_file ]] || { print -u2 "check-public-tree.zsh: no patterns file at $patterns_file"; exit 2 }
  patterns_file=${patterns_file:A}
elif [[ -f $script_dir/public-export/private-patterns.txt ]]; then
  patterns_file=$script_dir/public-export/private-patterns.txt
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/check-public-tree.XXXXXX") || exit 2
trap 'rm -rf $work' EXIT

# The private literals and the lines allowed in spite of them.
literals=()
typeset -A allowed_lines allowed_files allowed_ipv4 allowed_ipv4_files
if [[ -n $patterns_file ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    if [[ $line == '!allow-ipv4 '* ]]; then
      rest=${line#'!allow-ipv4 '}
      allowed_ipv4[${rest%% *}$'\0'${rest#* }]=1
      allowed_ipv4_files[${rest%% *}]=1
      continue
    fi
    if [[ $line == '!allow-line '* ]]; then
      rest=${line#'!allow-line '}
      allowed_lines[${rest%% *}$'\0'${rest#* }]=1
      allowed_files[${rest%% *}]=1
      continue
    fi
    literals+=($line)
  done < $patterns_file
  print -rl -- $literals > $work/literals
fi

cd $dir || exit 2
findings=0
typeset -A seen

# Masks private literals and the given matched texts in a path before it is printed.
masked() {
  local text=$1 part
  shift
  for part in $literals $@; do text=${text//(#i)$part/***}; done
  print -r -- $text
}

report() {
  local where=$1 rule=$2
  [[ -n ${seen[$where$'\0'$rule]:-} ]] && return
  seen[$where$'\0'$rule]=1
  print -r -- "$where: $rule"
  (( findings += 1 ))
}

# Every file and link, relative, .git skipped.
files=("${(@0)$(find . -path ./.git -prune -o \( -type f -o -type l \) -print0)}")
files=(${${files:#}#./})

# Excluded paths.
for p in research spikes harness/results harness/corpus/data CLAUDE.md AGENTS.md .claude .beads \
         scripts/public-export/private-patterns.txt scripts/public-export/identity; do
  [[ -e $p || -L $p ]] && report $p excluded-path
done
for p in "${(@0)$(find . -path ./.git -prune -o -type d -name __pycache__ -print0)}"; do
  [[ -n $p ]] && report "$(masked ${p#./})" excluded-path
done

# Planning and process material. docs/ holds only the files in public_docs (adding one means listing it here and in
# scripts/public-export/allowlist). The name rules match one path part at a time, from its start (only -sitting and
# dogfood may sit anywhere in it), and use no broad words, so code such as InteractionPlan.swift or
# ScriptEvaluation.swift passes.
public_docs=(docs/architecture.md)
planning_paths=(harness/exit harness/exit.zsh harness/manual.zsh scripts/bead_id.zsh scripts/progress.py
                scripts/render_roadmap.py scripts/roadmap_to_beads.py)
planning_part() {
  local part=${(L)1}
  [[ $part == (roadmap|decisions|pending-decisions|feasibility|progress-log|plan-line|feature-priorities)* ||
     $part == (brainstorm|ideas|todo|milestone|exit-)* ||
     $part == *(-sitting|dogfood)* || $part == .beads ]]
}
# Prose files (notes, write-ups) are named one by one: a new one anywhere in the tree is a planning-path finding until
# it is listed here (and it is public). Code and fixtures are not prose files.
public_prose=(README.md LICENSE docs/architecture.md harness/bench.md harness/corpus/README.md
              harness/bench-native/README.md harness/gate/README.md harness/fixtures/README.md
              assets/menubar/LICENSE-lucide.txt assets/menubar/LICENSE-lucide-extended.txt assets/menubar/README.md
              assets/appicon/README.md harness/vendor/playwright/README.md harness/fixtures/notes/beforeunload.md
              harness/fixtures/notes/native-popups.md harness/fixtures/notes/select-change.md)
is_prose() {
  [[ ${(L)1} == *.(md|markdown|txt|rst|org|adoc|rtf|text) ]]
}
for p in $files; do
  hit=0
  [[ $p == docs/* ]] && (( ! ${public_docs[(Ie)$p]} )) && hit=1
  is_prose $p && (( ! ${public_prose[(Ie)$p]} )) && hit=1
  for q in $planning_paths; do [[ $p == $q || $p == $q/* ]] && hit=1; done
  for part in ${(s:/:)p}; do planning_part $part && hit=1; done
  [[ $p == (#i)research || $p == (#i)research/* ]] && hit=1
  (( hit )) && report "$(masked $p)" planning-path
done

# Large files.
for p in "${(@0)$(find . -path ./.git -prune -o -type f -size +50M -print0)}"; do
  [[ -n $p ]] && report "$(masked ${p#./})" large-file
done

# Symbolic links: git publishes a link's target as its content, and rg does not follow links, so each target is
# checked with the paths below, and one that is absolute or leaves the tree is a finding of its own.
names=(/${^files}) owners=(${files})
for p in $files; do
  [[ -L $p ]] || continue
  target=$(readlink ./$p)
  names+=($target) owners+=($p)
  resolved=$dir/${p:h}/$target
  if [[ $target == /* || ${resolved:a} != $dir/* ]]; then
    report "$(masked $p)" link-outside-tree
  elif [[ ! -e ${resolved:a} ]]; then
    report "$(masked $p)" link-dangling
  else
    rel=${${resolved:a}#$dir/}
    hit=0
    (( ! ${public_prose[(Ie)$rel]} )) && is_prose $rel && hit=1
    [[ $rel == docs/* ]] && (( ! ${public_docs[(Ie)$rel]} )) && hit=1
    for q in $planning_paths; do [[ $rel == $q || $rel == $q/* ]] && hit=1; done
    for part in ${(s:/:)rel}; do planning_part $part && hit=1; done
    [[ $rel == (#i)research || $rel == (#i)research/* ]] && hit=1
    (( hit )) && report "$(masked $p)" planning-path-link
  fi
done

# The content rules: name, then an rg regex. The home-folder pattern is spelled with a class so this file
# holds no such path itself.
home_regex='/User[s]/'
email_regex='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
ipv4_regex='\b(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3}|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}|169\.254\.[0-9]{1,3}\.[0-9]{1,3})\b'

# Whether every private address on a line of `file` is allowed there (`!allow-ipv4 <path> <address>`, one address per
# directive, exact). A line holding any other private address is reported.
ipv4_all_allowed() {
  local file=$1 text=$2 address
  for address in "${(@f)$(print -r -- $text | rg --no-config --only-matching -e $ipv4_regex)}"; do
    [[ -n $address ]] || continue
    [[ -n ${allowed_ipv4[$file$'\0'$address]:-} ]] || return 1
  done
  return 0
}

# Whether a matched address is an allowed placeholder.
allowed_email() {
  local domain=${(L)1##*@}
  [[ $domain == (*.|)example.(com|org|net) || $domain == *.(test|example|invalid|localhost) ]]
}

rg_files=(rg --no-config --no-ignore --hidden --text --no-messages --glob '!.git' --line-number --no-heading
          --with-filename --null --only-matching --color never)

# scan <rule> <rg pattern arguments...>: every match in the files' contents, then in their paths.
scan() {
  # (Not `path`: in zsh that is the PATH array.)
  local rule=$1 entry file rest number text line_text
  shift
  for entry in "${(@f)$("${rg_files[@]}" "$@" -- . 2>/dev/null)}"; do
    [[ -n $entry ]] || continue
    file=${${entry%%$'\0'*}#./}
    rest=${entry#*$'\0'}
    number=${rest%%:*}
    text=${rest#*:}
    if [[ $rule == email ]] && allowed_email $text; then continue; fi
    if [[ $rule == private-literal && -n ${allowed_files[$file]:-} ]]; then
      line_text=$(sed -n "${number}p" ./$file)
      [[ -n ${allowed_lines[$file$'\0'$line_text]:-} ]] && continue
    fi
    if [[ $rule == private-ipv4 && -n ${allowed_ipv4_files[$file]:-} ]] && ipv4_all_allowed $file $text; then continue; fi
    report "$(masked $file):$number" $rule
  done
  # Paths, one per line, each with a leading slash so a top-level folder is seen whole, then link targets.
  print -rl -- $names > $work/paths
  for entry in "${(@f)$(rg --no-config --text --line-number --no-heading --only-matching --color never "$@" -- $work/paths 2>/dev/null)}"; do
    [[ -n $entry ]] || continue
    number=${entry%%:*}
    text=${entry#*:}
    if [[ $rule == email ]] && allowed_email $text; then continue; fi
    if (( number > ${#files} )); then
      report "$(masked ${owners[$number]} $text)" "$rule (in the link target)"
    else
      report "$(masked ${owners[$number]} $text)" "$rule (in the path)"
    fi
  done
}

# Planning citations (case-insensitive, whole words). The decision log's file name in any citation; the user's
# rulings, choices and decisions with the user as the subject of a planning verb or noun; and the coordinator's
# defaults. "The user" as the person at the Mac (quit by the user, chrome the user asked for) matches none of these.
citation_regex='\bdecisions\.md\b|\bthe user.?s (ruling|rulings|decision|decisions|choice|choices|pick|picks|call|final)\b|\bthe user (chose|ruled|decided|picked|removed|froze|extended|rejected|approved|overruled)\b|\b(frozen|chosen|decided|picked|ruled|approved) by the user\b|\buser (pick|picks|decision|decisions|ruling|rulings|interview|interviews)\b|\bthe decided ones?\b|\bcoordinator.?s (default|defaults|note|revised)\b'
citation_exempt=(scripts/check-public-tree.zsh scripts/check-public-tree-selftest.zsh
                 scripts/public-export/allowlist scripts/public-export/exclude)
for entry in "${(@f)$("${rg_files[@]}" --ignore-case -e $citation_regex -- . 2>/dev/null)}"; do
  [[ -n $entry ]] || continue
  file=${${entry%%$'\0'*}#./}
  (( ${citation_exempt[(Ie)$file]} )) && continue
  rest=${entry#*$'\0'}
  report "$(masked $file):${rest%%:*}" planning-citation
done

# Citations of a planning document the export leaves out. The published documents come from the export's own
# allowlist and exclude files (scripts/public-export/, read through selection.zsh, so docs/architecture.md stays
# citable and a newly listed document needs no change here). A path citation is any docs/<name>.md that the export
# does not select. A bare file name is matched against the markdown files in this checkout's docs/ folder that the
# export does not select (nothing to match in a clone without that folder). The search is case-insensitive and the
# matched text never appears in the report. These files are exempt by path: the checks and their self-tests, the
# export's list files and the sync self-test, which build and name such paths on purpose.
if [[ -f $script_dir/public-export/selection.zsh && -f $script_dir/public-export/allowlist ]]; then
  source $script_dir/public-export/selection.zsh
  public_lists $script_dir/public-export
  unpublished=()
  for entry in $script_dir/../docs/*.md(N); do
    [[ -f $entry ]] && ! public_selected docs/${entry:t} && unpublished+=(${entry:t:r})
  done
  doc_exempt=(scripts/check-public-tree.zsh scripts/check-public-tree-selftest.zsh scripts/public-sync-selftest.zsh
              scripts/public-export/allowlist scripts/public-export/exclude)
  doc_args=(-e '\bdocs/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*\.md\b')
  if (( ${#unpublished} )); then
    doc_args+=(-e "(^|[^A-Za-z0-9_./-])(${(j:|:)unpublished})\\.md\\b")
  fi
  for entry in "${(@f)$("${rg_files[@]}" --ignore-case "${doc_args[@]}" -- . 2>/dev/null)}"; do
    [[ -n $entry ]] || continue
    file=${${entry%%$'\0'*}#./}
    (( ${doc_exempt[(Ie)$file]} )) && continue
    rest=${entry#*$'\0'}
    text=${rest#*:}
    if [[ ${(L)text} == *docs/*.md ]]; then
      cited=${(L)text}
      cited=docs/${cited#*docs/}
      public_selected $cited && continue
    fi
    report "$(masked $file):${rest%%:*}" planning-citation
  done
fi

# Citations of any other repository path the export leaves out (research/, spikes/, harness/exit/, planning scripts,
# CLAUDE.md, ...). Like the docs/ check, this derives from the export's own lists: every file the development checkout
# tracks and the export does not select is a path that dangles in the public tree. A top-level folder with nothing
# selected in it (research/, spikes/) is refused with anything after it; every other unselected file, and unselected
# folder inside a selected one, is refused by its exact name. docs/ is left to the check above, and the two output
# folders the scripts recreate (harness/results/, harness/corpus/data/) may be named. It needs git and the checkout,
# so a clone without them skips it. The matched text never appears in the report.
regex_quote() { print -r -- "$1" | sed 's/[][{}()*+?.^$|\\]/\\&/g' }
tracked=()
if [[ -f $script_dir/public-export/selection.zsh && -f $script_dir/public-export/allowlist ]]; then
  tracked=("${(@f)$(git -C $script_dir/.. ls-files 2>/dev/null)}")
  tracked=(${tracked:#})
fi
if (( ${#tracked} )); then
  source $script_dir/public-export/selection.zsh
  public_lists $script_dir/public-export
  output_folders=(harness/results harness/corpus/data)
  typeset -A top_selected top_seen
  dead_exact=()
  for entry in $tracked; do
    top_seen[${entry%%/*}]=1
    [[ $entry == docs/* ]] && continue
    if public_selected $entry; then top_selected[${entry%%/*}]=1; continue; fi
    skip=0
    for folder in $output_folders; do [[ $entry == $folder/* ]] && skip=1; done
    (( skip )) && continue
    dead_exact+=($entry)
    dir=${entry:h}
    while [[ $dir != . ]]; do
      public_selected $dir/ || dead_exact+=($dir)
      dir=${dir:h}
    done
  done
  dead_roots=()
  for top in ${(k)top_seen}; do
    [[ $top == docs || -n ${top_selected[$top]:-} ]] || dead_roots+=($top)
  done
  alternatives=()
  for entry in ${(u)dead_exact}; do
    (( ${dead_roots[(Ie)${entry%%/*}]} )) && continue
    alternatives+=($(regex_quote $entry))
  done
  for entry in $dead_roots; do
    # A top-level file by its name, or a top-level folder with anything after it.
    if (( ${tracked[(Ie)$entry]} )); then
      alternatives+=($(regex_quote $entry))
    else
      alternatives+=("$(regex_quote $entry)/[A-Za-z0-9_.-]*[A-Za-z0-9_-]|$(regex_quote $entry)/")
    fi
  done
  if (( ${#alternatives} )); then
    path_regex="(^|[^A-Za-z0-9_./-])(${(j:|:)alternatives})([^A-Za-z0-9_-]|\$)"
    path_exempt=(scripts/check-public-tree.zsh scripts/check-public-tree-selftest.zsh scripts/public-sync-selftest.zsh
                 scripts/public-export.zsh scripts/public-sync.zsh scripts/public-export/allowlist
                 scripts/public-export/exclude scripts/public-export/gitignore-public .gitignore)
    for entry in "${(@f)$("${rg_files[@]}" -e $path_regex -- . 2>/dev/null)}"; do
      [[ -n $entry ]] || continue
      file=${${entry%%$'\0'*}#./}
      (( ${path_exempt[(Ie)$file]} )) && continue
      rest=${entry#*$'\0'}
      report "$(masked $file):${rest%%:*}" planning-citation
    done
  fi
fi

scan home-path -e $home_regex
scan email -e $email_regex
scan private-ipv4 -e $ipv4_regex
if (( ${#literals} )); then
  scan private-literal --ignore-case --fixed-strings --file $work/literals
elif [[ -n $patterns_file ]]; then
  print -u2 "check-public-tree.zsh: note: $patterns_file lists no literals; the private-literal rule found nothing to look for"
else
  print -u2 "check-public-tree.zsh: note: no private patterns file (scripts/public-export/private-patterns.txt); private-literal rule skipped"
fi

if (( findings )); then
  print -u2 "check-public-tree.zsh: $findings finding(s) in $dir (${#files} files)"
  exit 1
fi
print "check-public-tree.zsh: clean: $dir (${#files} files)"
exit 0

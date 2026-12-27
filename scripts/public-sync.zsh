#!/bin/zsh
# Publishes this repository's public tree to github.com/robots-who-care/offstage, and is the only way to publish it
# (user decision 2026-12-27: standing approval to commit and push the public repository, provided guardrails keep only
# what it needs, with nothing personal and nothing about planning; bead ofs-7cz.18).
#
# Usage: scripts/public-sync.zsh <clone> -m <message> [--push] [--accept-new <file>] [--from-worktree]
#
#   <clone>              a clone of the public repository: outside this one, on main, clean, level with origin/main
#   -m <message>         the commit message, checked like the tree (no home paths, emails, private addresses or
#                        private literals)
#   --push               commit and push; without it the run is a dry run that leaves the clone as it was
#   --accept-new <file>  the paths new to the public repository that this push may add, one per line (blank lines and
#                        lines starting with # are ignored); --push refuses an added path that is not listed
#   --from-worktree      dry run only: export the working tree instead of HEAD, to preview a change before committing
#                        it (step 1 is skipped); refused with --push
#
# Steps; the first that fails refuses the run (exit 1), and a usage or setup error exits 2:
#   1. This repository has no uncommitted change to a path that goes public (scripts/public-export/selection.zsh),
#      since the export publishes HEAD.
#   2. The clone is outside this repository and the top of a git work tree; origin's fetch URL and every push URL
#      are exactly the public repository (its SSH URL, or https://github.com/robots-who-care/offstage with or
#      without .git); it is on main, clean, and after a fetch neither behind nor ahead of origin/main.
#   3. The message passes scripts/check-public-tree.zsh and mentions no planning material (bead id, roadmap, decision
#      log, milestone, plan). Git's user and system config, hooks and fsmonitor never apply to the clone, and a clone
#      whose own config sets a filter, attributes file or hooks path is refused. With --push, scripts/public-export/identity holds two lines,
#      a name and a users.noreply.github.com email; it is private (the export and the check keep it out of the tree).
#   4. scripts/public-export.zsh <clone> writes the public tree and checks it.
#   5. Prints the change (git status --short, git diff --stat), then the added paths (new to the public repository)
#      and the deleted ones. It refuses if the export holds a file the public .gitignore would leave uncommitted.
#   6. Dry run: puts the clone back and stops. --push: refuses unless every added path is in the --accept-new file
#      (deleted and changed paths need none), commits as the identity file's name and email (never git config's,
#      with no hooks or signing), checks the commit, pushes main to origin's main without --force and nothing else,
#      and prints the pushed commit.
# A refusal or a failed push after step 4 puts the clone back at its starting commit, clean: it was clean and level
# with origin/main, so nothing of its own is lost, and the next run starts over.
#
# PUBLIC_SYNC_ORIGIN_OVERRIDE (for scripts/public-sync-selftest.zsh and offline dry runs): an absolute path to a
# local bare repository that replaces the public repository's URLs, so nothing can reach GitHub.
set -euo pipefail
export LC_ALL=C
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

root=${0:A:h:h}
config=$root/scripts/public-export
export_script=$root/scripts/public-export.zsh
check=$root/scripts/check-public-tree.zsh
patterns=$config/private-patterns.txt
identity_file=$config/identity
usage="usage: scripts/public-sync.zsh <clone> -m <message> [--push] [--accept-new <file>] [--from-worktree]"

die() { print -u2 -r -- "public-sync.zsh: $1"; exit 2 }
refuse() { print -u2 -r -- "public-sync.zsh: refused: $1"; exit 1 }
say() { print -r -- "public-sync.zsh: $1" }

clone="" message="" message_given=0 push=0 accept_file="" from_worktree=0
while (( $# )); do
  case $1 in
    -m) (( $# >= 2 )) || die "-m needs a message ($usage)"
        message=$2; message_given=1; shift 2 ;;
    --push) push=1; shift ;;
    --from-worktree) from_worktree=1; shift ;;
    --accept-new) (( $# >= 2 )) || die "--accept-new needs a file ($usage)"
                  accept_file=$2; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $1 ($usage)" ;;
    *) [[ -z $clone ]] || die "one clone only ($usage)"
       clone=$1; shift ;;
  esac
done
[[ -n $clone ]] || die $usage
(( message_given )) && [[ -n ${message//[[:space:]]/} ]] || die "-m <message> is required ($usage)"
for f in $export_script $check $patterns $config/selection.zsh $config/allowlist $config/exclude; do
  [[ -f $f ]] || die "missing $f"
done
[[ -z $accept_file || -f $accept_file ]] || die "no --accept-new file at $accept_file"
(( ! (push && from_worktree) )) || die "--from-worktree is for dry runs only: --push publishes committed state"

# The public repository's URLs. The SSH form is spelled in two pieces so this file holds no address the check's email
# rule would flag.
at=@
public_urls=("git${at}github.com:robots-who-care/offstage.git" https://github.com/robots-who-care/offstage
             https://github.com/robots-who-care/offstage.git)
if [[ -n ${PUBLIC_SYNC_ORIGIN_OVERRIDE:-} ]]; then
  override=$PUBLIC_SYNC_ORIGIN_OVERRIDE
  [[ $override == /* && $override != *:* && -d $override &&
     $(git -C $override rev-parse --is-bare-repository 2>/dev/null) == true ]] ||
    die "PUBLIC_SYNC_ORIGIN_OVERRIDE must be an absolute path to a local bare repository (for tests and offline dry runs)"
  public_urls=($override)
  say "PUBLIC_SYNC_ORIGIN_OVERRIDE: the public repository is the local $override"
fi
public_url() { (( ${public_urls[(Ie)$1]} )) }

# 1. This repository: everything that goes public is committed.
source $config/selection.zsh
public_lists $config
uncommitted=()
for entry in "${(@0)$(git -C $root status --porcelain=v1 -z --untracked-files=all --no-renames)}"; do
  [[ -n $entry ]] || continue
  p=${entry[4,-1]}
  public_selected $p && uncommitted+=($p)
done
if (( from_worktree )); then
  source_name="the working tree of $root (HEAD $(git -C $root rev-parse --short HEAD) plus ${#uncommitted} uncommitted path(s))"
  export_args=(--from-worktree)
else
  if (( ${#uncommitted} )); then
    print -u2 -r -- "public-sync.zsh: uncommitted changes to paths that go public (the export publishes HEAD):"
    print -u2 -rl -- "  "${^uncommitted}
    refuse "commit them first (or preview them with --from-worktree)"
  fi
  source_name="HEAD $(git -C $root rev-parse --short HEAD) of $root"
  export_args=()
fi

# 2. The clone.
clone=${clone:A}
[[ -d $clone ]] || die "no folder at $clone"
[[ $clone != $root && $clone != $root/* && $root != $clone/* ]] || refuse "$clone is this repository, inside it or above it"
top=$(git -C $clone rev-parse --show-toplevel 2>/dev/null) || refuse "$clone is not a git work tree"
[[ ${top:A} == $clone ]] || refuse "$clone is not the top of its git work tree ($top)"
# The clone's own config, hooks and filters never apply: git ignores the user and system config files, no hook runs
# and no file system monitor starts, and a clone that sets a filter, attributes or a hooks path is refused below.
g() { git -C $clone -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@" }

fetch_urls=("${(@f)$(g remote get-url --all origin 2>/dev/null)}") || refuse "$clone has no remote named origin"
push_urls=("${(@f)$(g remote get-url --push --all origin 2>/dev/null)}")
raw_urls=("${(@f)$(g config --get-all remote.origin.url)}")
for u in $raw_urls $fetch_urls; do
  public_url $u || refuse "origin fetches from $u, not the public repository (${(j:, :)public_urls})"
done
for u in $push_urls; do
  public_url $u || refuse "origin pushes to $u, not the public repository (${(j:, :)public_urls})"
done
[[ $(g config --type=bool --get remote.origin.mirror 2>/dev/null || true) != true ]] || refuse "origin is a mirror remote"

branch=$(g symbolic-ref --quiet --short HEAD 2>/dev/null) || refuse "$clone is not on a branch"
[[ $branch == main ]] || refuse "$clone is on $branch, not main"
gitdir=$(g rev-parse --absolute-git-dir)
[[ -z $(g config --local --get-regexp '^(filter[.]|core[.](attributesfile|hookspath|fsmonitor|worktree|sparsecheckout)|include)' 2>/dev/null || true) ]] ||
  refuse "$clone's own git config sets a filter, attributes file, hooks path, fsmonitor, worktree, sparse checkout or include"
[[ ! -s $gitdir/info/attributes ]] || refuse "$gitdir/info/attributes is not empty"
for f in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
  [[ ! -e $gitdir/$f ]] || refuse "$clone is in the middle of a merge, rebase, cherry-pick or revert"
done
[[ -z $(g status --porcelain --untracked-files=all) ]] ||
  refuse "$clone has uncommitted changes or untracked files (git -C $clone status)"

g fetch --quiet --no-tags origin +refs/heads/main:refs/remotes/origin/main || refuse "could not fetch main from origin"
start=$(g rev-parse --verify main^{commit})
remote_main=$(g rev-parse --verify --quiet refs/remotes/origin/main^{commit}) || refuse "origin has no main"
if [[ $start != $remote_main ]]; then
  behind=$(g rev-list --count main..refs/remotes/origin/main)
  (( behind == 0 )) || refuse "$clone is $behind commit(s) behind origin/main (git -C $clone pull --ff-only)"
  ahead=$(g rev-list --count refs/remotes/origin/main..main)
  refuse "$clone has $ahead commit(s) that are not on origin/main, and this script pushes only the commit it makes (git -C $clone log origin/main..main)"
fi

# 3. The message, and with --push the identity.
work=$(mktemp -d "${TMPDIR:-/tmp}/offstage-public-sync.XXXXXX")
restore=0
cleanup() {
  if (( restore )); then
    if g reset --quiet --hard $start && g clean --quiet -f -d; then
      say "$clone is back at ${start[1,7]}, clean"
    else
      print -u2 -r -- "public-sync.zsh: could not put $clone back: git -C $clone reset --hard ${start[1,7]} && git -C $clone clean -fd"
    fi
  fi
  rm -rf $work
}
trap cleanup EXIT

# The message is published, so it holds no planning talk: no bead id, decision log, roadmap or the like. (Matches are
# never printed.)
if print -r -- $message | rg -qi --no-config -e '\bofs-[a-z0-9]+' -e 'docs/(decisions|roadmap|feasibility|pending|progress|feature)' \
     -e 'roadmap|\bbeads?\b|dogfood|brainstorm|decision log|milestone|pending decision|feature priorit|\bsitting\b|\bplan(ning)?\b'; then
  refuse "the commit message mentions planning or process material (a bead id, roadmap, decision log, milestone, plan); describe the code change only"
fi
mkdir $work/message
print -r -- $message > $work/message/commit-message
if ! $check --patterns $patterns $work/message > $work/message-check.txt 2>&1; then
  cat $work/message-check.txt >&2
  refuse "the commit message fails the check (the findings above never show the matched text)"
fi

identity_problem=""
id_name="" id_email=""
if [[ ! -f $identity_file ]]; then
  identity_problem="no identity file at $identity_file (two lines: a name, then a users.noreply.github.com email)"
else
  id_lines=("${(@f)$(<$identity_file)}")
  id_lines=(${id_lines%$'\r'})
  if (( ${#id_lines} != 2 )); then
    identity_problem="$identity_file must hold exactly two lines: a name, then an email"
  else
    id_name=$id_lines[1] id_email=$id_lines[2]
    if [[ -z ${id_name//[[:space:]]/} || $id_name == *[\<\>]* ]]; then
      identity_problem="the name in $identity_file is empty or holds < or >"
    elif [[ ! $id_email =~ '^([0-9]+[+])?[A-Za-z0-9](-?[A-Za-z0-9])*@users[.]noreply[.]github[.]com$' ]]; then
      identity_problem="the email in $identity_file is not a users.noreply.github.com address"
    fi
  fi
fi
if [[ -n $identity_problem ]]; then
  (( push )) && refuse $identity_problem
  say "note: --push would refuse: $identity_problem"
fi

accepted=()
if [[ -n $accept_file ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
    accepted+=($line)
  done < $accept_file
fi

# 4. The export. From here on, any exit before a successful push puts the clone back.
restore=1
say "exporting $source_name into $clone"
$export_script $clone $export_args || refuse "the export or its check failed (see above); nothing was committed"

# 5. The change. The clone held nothing but the last export, and the export replaced its whole work tree with the
# checked tree, so staging everything stages exactly that tree.
g add --all -- .
ignored=("${(@0)$(g ls-files -z --others --ignored --exclude-standard)}"); ignored=(${ignored:#})
if (( ${#ignored} )); then
  print -u2 -r -- "public-sync.zsh: the export holds files the public .gitignore ignores, so they would not be committed:"
  print -u2 -rl -- "  "${^ignored}
  refuse "change the export or the .gitignore so the commit is the checked tree"
fi
if g diff --cached --quiet $start; then
  say "the public repository already matches $source_name: nothing to publish"
  exit 0
fi
added=("${(@0)$(g diff --cached --name-only --no-renames --diff-filter=A -z $start)}"); added=(${added:#})
deleted=("${(@0)$(g diff --cached --name-only --no-renames --diff-filter=D -z $start)}"); deleted=(${deleted:#})
changed=("${(@0)$(g diff --cached --name-only --no-renames --diff-filter=MT -z $start)}"); changed=(${changed:#})

print -r -- "--- git status --short"
g status --short
print -r -- "--- git diff --stat"
g diff --cached --no-renames --stat $start
print -r -- "--- ${#added} added, ${#changed} changed, ${#deleted} deleted (against origin/main ${start[1,7]})"
if (( ${#added} )); then
  print -r -- "added (new to the public repository):"
  print -rl -- "  "${^added}
fi
if (( ${#deleted} )); then
  print -r -- "deleted:"
  print -rl -- "  "${^deleted}
fi

unaccepted=(${added:|accepted})
if (( ! push )); then
  if (( ${#added} )); then
    if (( ${#unaccepted} )); then
      say "note: --push would refuse ${#unaccepted} added path(s) not in ${accept_file:-an --accept-new file}"
    else
      say "every added path is in $accept_file"
    fi
  fi
  hint=""
  (( ${#added} )) && hint=" --accept-new <file listing the added paths>"
  say "dry run: nothing committed or pushed. To publish: scripts/public-sync.zsh $clone -m <message> --push$hint"
  exit 0
fi

# 6. Commit and push.
if (( ${#unaccepted} )); then
  print -u2 -r -- "public-sync.zsh: paths new to the public repository that ${accept_file:-no --accept-new file} lists:"
  print -u2 -rl -- "  "${^unaccepted}
  refuse "review them, list each in a file (one path per line) and pass it with --accept-new"
fi

tree=$(g write-tree)
print -r -- $message > $work/commit-message.txt
# The identity goes in through the environment (never git config, never the arguments); hooks and signing are off so
# nothing adds a trailer, an address or a key to the commit.
GIT_AUTHOR_NAME=$id_name GIT_AUTHOR_EMAIL=$id_email GIT_COMMITTER_NAME=$id_name GIT_COMMITTER_EMAIL=$id_email \
  g commit --quiet --no-verify --no-gpg-sign -F $work/commit-message.txt
commit=$(g rev-parse HEAD)
[[ $(g rev-parse HEAD^) == $start && $(g rev-parse HEAD^{tree}) == $tree ]] ||
  refuse "the commit is not the checked tree on top of origin/main; nothing was pushed"
[[ $(g log -1 --format='%an%n%ae%n%cn%n%ce' HEAD) == "$id_name"$'\n'"$id_email"$'\n'"$id_name"$'\n'"$id_email" ]] ||
  refuse "the commit's author or committer is not the identity file's; nothing was pushed"
[[ -z $(g cat-file commit HEAD | sed -n '/^$/q;/^gpgsig/p') ]] || refuse "the commit is signed; nothing was pushed"

# An explicit refspec without +: only main, fast-forward only, no tags.
if ! g push --quiet --no-follow-tags origin refs/heads/main:refs/heads/main; then
  refuse "the push failed; nothing was published"
fi
restore=0
pushed=$(g ls-remote origin refs/heads/main | cut -f1) || pushed=""
[[ $pushed == $commit ]] || { print -u2 -r -- "public-sync.zsh: origin's main is ${pushed:-missing} after pushing $commit"; exit 1 }
say "pushed $commit to origin main (${#added} added, ${#changed} changed, ${#deleted} deleted)"

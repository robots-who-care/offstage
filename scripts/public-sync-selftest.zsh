#!/bin/zsh
# Self-test of scripts/public-sync.zsh, offline. It builds a stand-in for this repository (copies of the publishing
# scripts and their lists, a made-up identity and patterns file, a few files) and a local bare repository standing in
# for the public one, then runs the sync against clones of it: refusals on a wrong origin or push URL, a clone that is
# off main, dirty, ahead or behind, an uncommitted public path, a commit message or tree that fails the check (a
# private literal, a planning path), a missing or wrong identity, an unacknowledged new path, --from-worktree with
# --push, and a failed push; dry runs (of HEAD and of the working tree) that change nothing; and a push that commits
# under the identity file (not git config's identity) and updates only main of the stand-in.
#
# It cannot reach GitHub: the stand-in is passed with PUBLIC_SYNC_ORIGIN_OVERRIDE, which replaces the public URLs;
# git may use local transports only (GIT_ALLOW_PROTOCOL=file, GIT_SSH_COMMAND=false, proxies at a closed loopback
# port), so the cases with GitHub's URLs as origin fail at the fetch without connecting; and git's global and system
# config are replaced by the test's own. The planted values are made up, and the noreply address is spelled in pieces
# so this file passes scripts/check-public-tree.zsh. Runs in a temporary folder; touches nothing else.
#
# Usage: scripts/public-sync-selftest.zsh
set -uo pipefail
export LC_ALL=C

root=${0:A:h:h}
work=$(mktemp -d "${TMPDIR:-/tmp}/public-sync-selftest.XXXXXX") || exit 2
work=${work:A}
trap 'rm -rf $work' EXIT

# Offline, isolated git: no system or user config, no network transports, no identity from the environment.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
      PUBLIC_SYNC_ORIGIN_OVERRIDE
export GIT_ALLOW_PROTOCOL=file GIT_SSH_COMMAND=false GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=$work/gitconfig
export http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 \
       HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 no_proxy="" NO_PROXY=""
# git config's identity: the sync must never commit under it.
print -r -- "[user]
	name = Config User
	email = config-user@example.com
[init]
	defaultBranch = main" > $GIT_CONFIG_GLOBAL

at=@
canary=walrus-canary-4k9p
id_name="Test Publisher"
id_email="12345+test-publisher"; id_email+="${at}users.noreply.github.com"
public_ssh="git${at}github.com:robots-who-care/offstage.git"

passed=0 failed=0
pass() { (( passed += 1 )) }
fail() { print -u2 -r -- "FAIL: $1"; (( failed += 1 )) }

# The stand-in for this repository.
src=$work/src
mkdir -p $src/scripts/public-export $src/docs $src/Sources/App $src/harness $src/spikes
cp -p $root/scripts/public-sync.zsh $root/scripts/public-export.zsh $root/scripts/check-public-tree.zsh $src/scripts/
cp -p $root/scripts/public-export/{allowlist,exclude,gitignore-public,selection.zsh} $src/scripts/public-export/
# The identity's name is a private literal too, so the check would also catch the identity file if it were exported.
print -r -- "# test patterns
$canary
$id_name" > $src/scripts/public-export/private-patterns.txt
print -r -- "$id_name
$id_email" > $src/scripts/public-export/identity
print -r -- "# Offstage (stand-in)" > $src/README.md
print -r -- "MIT License" > $src/LICENSE
print -r -- "// swift-tools-version: 6.0" > $src/Package.swift
print -r -- '{"pins": []}' > $src/Package.resolved
print -r -- "build/" > $src/.gitignore
print -r -- "# Architecture" > $src/docs/architecture.md
print -r -- "# Roadmap" > $src/docs/roadmap.md
print -r -- "print(1)" > $src/Sources/App/main.swift
print -r -- "#!/bin/zsh" > $src/harness/gate.zsh
print -r -- "notes" > $src/spikes/notes.md
git -C $src init -q
git -C $src add -- .
git -C $src commit -q -m "stand-in"
src_commit() { git -C $src add -- . && git -C $src commit -q -m "$1" }

# The stand-in for the public repository: the stand-in's export plus a planning document, as the public repository
# was before the guardrails, so a sync deletes it.
origin=$work/origin.git
git init -q --bare $origin
seed=$work/seed
git init -q $seed
$src/scripts/public-export.zsh $seed > /dev/null || { print -u2 "setup: the export into the seed failed"; exit 1 }
print -r -- "# Roadmap" > $seed/docs/roadmap.md
git -C $seed add -- .
git -C $seed commit -q -m "public: first export"
git -C $seed push -q $origin main
base=$(git -C $origin rev-parse main)
other=$work/other.git
git init -q --bare $other

n=0
fresh() { (( n += 1 )); REPLY=$work/clone-$n; git clone -q $origin $REPLY }
origin_main() { git -C $origin rev-parse main }
sync() { PUBLIC_SYNC_ORIGIN_OVERRIDE=$origin $src/scripts/public-sync.zsh "$@" }
nosync() { $src/scripts/public-sync.zsh "$@" }

# expect <name> <exit status> <text the output must hold, or ""> <command...>; the output is left in $out.
out=""
expect() {
  local name=$1 want=$2 text=$3 code
  shift 3
  out=$("$@" 2>&1); code=$?
  if (( code != want )); then fail "$name: exit $code, expected $want; output:"$'\n'"$out"; return 1; fi
  if [[ -n $text && $out != *"$text"* ]]; then fail "$name: no '$text' in the output:"$'\n'"$out"; return 1; fi
  pass
}
lacks() { [[ ${(L)out} != *${(L)2}* ]] && pass || fail "$1: the output holds '$2'" }
# untouched <name> <clone> <commit>: the clone is clean at that commit and origin's main is where it was.
untouched() {
  [[ -z $(git -C $2 status --porcelain --untracked-files=all) && $(git -C $2 rev-parse HEAD) == $3 ]] &&
    pass || fail "$1: the clone is not clean at ${3[1,7]}: $(git -C $2 status --short | head -5)"
  [[ $(origin_main) == $3 ]] && pass || fail "$1: origin's main moved"
}

# Usage.
fresh; c=$REPLY
expect "no message" 2 "-m <message> is required" sync $c
expect "unknown option" 2 "unknown option" sync $c -m x --force
expect "missing accept file" 2 "no --accept-new file" sync $c -m x --accept-new $work/none.txt

# The clone's origin.
fresh; c=$REPLY
expect "local origin without the override" 1 "not the public repository" nosync $c -m x
git -C $c remote set-url origin $other
expect "origin elsewhere" 1 "not the public repository" sync $c -m x
fresh; c=$REPLY
git -C $c remote set-url --push origin $other
expect "push URL elsewhere" 1 "pushes to $other" sync $c -m x
fresh; c=$REPLY
git -C $c config --add remote.origin.pushurl $origin
git -C $c config --add remote.origin.pushurl $other
expect "a second push URL elsewhere" 1 "pushes to $other" sync $c -m x
expect "override that is not a bare repository" 2 "PUBLIC_SYNC_ORIGIN_OVERRIDE" \
  env PUBLIC_SYNC_ORIGIN_OVERRIDE=$work/src $src/scripts/public-sync.zsh $c -m x
# GitHub's URLs pass the origin check and then fail at the fetch, which may not connect.
for url in $public_ssh https://github.com/robots-who-care/offstage https://github.com/robots-who-care/offstage.git; do
  fresh; c=$REPLY
  git -C $c remote set-url origin $url
  expect "public URL $url is accepted" 1 "could not fetch main from origin" nosync $c -m x && lacks "public URL $url" "not the public repository"
done
fresh; c=$REPLY
git -C $c remote set-url origin $public_ssh
expect "a public URL with the override" 1 "not the public repository" sync $c -m x

# The clone's state.
fresh; c=$REPLY
git -C $c switch -q -c topic
expect "not on main" 1 "is on topic, not main" sync $c -m x
fresh; c=$REPLY
print x > $c/untracked.txt
expect "untracked file in the clone" 1 "uncommitted changes or untracked files" sync $c -m x
fresh; c=$REPLY
print x >> $c/README.md
expect "changed file in the clone" 1 "uncommitted changes or untracked files" sync $c -m x
fresh; c=$REPLY
print x >> $c/README.md; git -C $c add README.md; git -C $c commit -q -m "local"
expect "clone ahead of origin" 1 "1 commit(s) that are not on origin/main" sync $c -m x
git clone -q $origin $src/inner
expect "clone inside the source repository" 1 "inside it or above it" sync $src/inner -m x
rm -rf $src/inner
mkdir $work/plain
expect "a folder that is not a work tree" 1 "not a git work tree" sync $work/plain -m x
expect "a folder inside a work tree" 1 "not the top of its git work tree" sync $work/seed/docs -m x

# This repository's state.
fresh; c=$REPLY
print "print(2)" > $src/Sources/App/main.swift
expect "uncommitted public file" 1 "Sources/App/main.swift" sync $c -m x
git -C $src checkout -q -- Sources/App/main.swift
print x > $src/Sources/App/Extra.swift
expect "untracked public file" 1 "Sources/App/Extra.swift" sync $c -m x
expect "preview of the working tree" 0 $'added (new to the public repository):\n  Sources/App/Extra.swift' \
  sync $c -m x --from-worktree
untouched "preview of the working tree" $c $base
expect "--from-worktree with --push" 2 "for dry runs only" sync $c -m x --push --from-worktree
rm $src/Sources/App/Extra.swift
print more >> $src/spikes/notes.md
expect "uncommitted private file does not block" 0 "dry run" sync $c -m x
git -C $src checkout -q -- spikes/notes.md

# The message.
expect "message with a private literal" 1 "commit message fails the check" sync $c -m "fix for ${(U)canary}" &&
  lacks "message with a private literal" $canary
mail="alice@corp-mail"; mail+=".io"
expect "message with an email" 1 "commit message fails the check" sync $c -m "thanks $mail" && lacks "message with an email" $mail
for bad in "Fix the cache (ofs-1t4.13)" "Follow the roadmap" "As the decision log says" "Start the dogfood run" "Close bead 12" "Brainstorm a layout" "Milestone M3 plan"; do
  expect "planning message: $bad" 1 "mentions planning or process material" sync $c -m $bad
done
expect "a plain message is fine" 0 "dry run" sync $c -m "Fix the cache eviction order"
untouched "message refusals" $c $base

# The clone's own config: a filter, an attributes file or a hooks path is refused.
fresh; c2=$REPLY
git -C $c2 config filter.x.clean cat
expect "clone with a filter" 1 "sets a filter" sync $c2 -m x
fresh; c2=$REPLY
git -C $c2 config core.hooksPath /nowhere
expect "clone with a hooks path" 1 "sets a filter" sync $c2 -m x
fresh; c2=$REPLY
print '* -text' > $c2/.git/info/attributes
expect "clone with info/attributes" 1 "info/attributes is not empty" sync $c2 -m x

# Dry run.
fresh; c=$REPLY
expect "dry run" 0 "dry run: nothing committed or pushed" sync $c -m "Publish"
[[ $out == *$'deleted:\n  docs/roadmap.md'* ]] && pass || fail "dry run: docs/roadmap.md is not listed as deleted"
[[ $out != *"added (new"* ]] && pass || fail "dry run: lists added paths when none are new"
untouched "dry run" $c $base

# The tree fails the check: a private literal, then a planning name the allowlist lets through.
print -r -- "let owner = \"$canary\"" > $src/Sources/App/Leak.swift; src_commit "leak"
expect "tree with a private literal" 1 "private-literal" sync $c -m x && lacks "tree with a private literal" $canary
untouched "tree with a private literal" $c $base
git -C $src rm -q Sources/App/Leak.swift; git -C $src commit -q -m "no leak"
print -r -- "# plan" > $src/harness/roadmap-notes.md; src_commit "planning"
expect "tree with a planning path" 1 "harness/roadmap-notes.md: planning-path" sync $c -m x
untouched "tree with a planning path" $c $base
git -C $src rm -q harness/roadmap-notes.md; git -C $src commit -q -m "no planning"

# The identity.
mv $src/scripts/public-export/identity $work/identity.saved
expect "no identity file" 1 "no identity file" sync $c -m x --push
expect "no identity file, dry run" 0 "--push would refuse: no identity file" sync $c -m x
print -r -- "Someone
someone@example.com" > $src/scripts/public-export/identity
expect "identity email not noreply" 1 "not a users.noreply.github.com address" sync $c -m x --push
print -r -- "$id_name" > $src/scripts/public-export/identity
expect "identity with one line" 1 "exactly two lines" sync $c -m x --push
mv $work/identity.saved $src/scripts/public-export/identity
untouched "identity refusals" $c $base

# A new path needs acknowledging; changed and deleted ones do not.
print -r -- "print(3)" > $src/Sources/App/New.swift
print -r -- "print(4)" > $src/Sources/App/main.swift
src_commit "new file"
expect "unacknowledged new path" 1 "review them" sync $c -m "Publish" --push
[[ $out == *"  Sources/App/New.swift"* ]] && pass || fail "unacknowledged new path: the path is not listed"
untouched "unacknowledged new path" $c $base
print -r -- "# reviewed
Sources/App/Other.swift" > $work/accept-wrong.txt
expect "new path missing from the accept file" 1 "Sources/App/New.swift" sync $c -m "Publish" --push --accept-new $work/accept-wrong.txt
untouched "new path missing from the accept file" $c $base
print -r -- "# reviewed

Sources/App/New.swift" > $work/accept.txt
expect "dry run with an accept file" 0 "every added path is in" sync $c -m "Publish" --accept-new $work/accept.txt
untouched "dry run with an accept file" $c $base

# A failed push puts the clone back.
print -r -- '#!/bin/sh
exit 1' > $origin/hooks/pre-receive; chmod +x $origin/hooks/pre-receive
expect "rejected push" 1 "the push failed" sync $c -m "Publish" --push --accept-new $work/accept.txt
untouched "rejected push" $c $base
rm $origin/hooks/pre-receive

# The push. A pre-push hook in the clone must not run.
print -r -- '#!/bin/sh
exit 1' > $c/.git/hooks/pre-push; chmod +x $c/.git/hooks/pre-push
message="Publish: a new file
Second line."
if expect "push" 0 "pushed " sync $c -m $message --push --accept-new $work/accept.txt; then
  new=$(origin_main)
  [[ $new != $base && $(git -C $c rev-parse HEAD) == $new && -z $(git -C $c status --porcelain) ]] &&
    pass || fail "push: the clone and origin disagree"
  [[ $out == *"pushed $new to origin main"* ]] && pass || fail "push: the pushed commit is not printed"
  [[ $(git -C $origin log -1 --format='%an%n%ae%n%cn%n%ce' $new) == "$id_name"$'\n'"$id_email"$'\n'"$id_name"$'\n'"$id_email" ]] &&
    pass || fail "push: the author or committer is not the identity file's: $(git -C $origin log -1 --format='%an <%ae> / %cn <%ce>' $new)"
  [[ $(git -C $origin log -1 --format=%B $new) == "$message" ]] && pass || fail "push: the message changed"
  [[ $(git -C $origin rev-parse $new^) == $base ]] && pass || fail "push: not one commit on top of the old main"
  [[ -z $(git -C $origin cat-file commit $new | sed -n '/^$/q;/^gpgsig/p') ]] && pass || fail "push: the commit is signed"
  [[ $(git -C $origin for-each-ref --format='%(refname)') == refs/heads/main ]] && pass || fail "push: refs other than main"
  tree=("${(@f)$(git -C $origin ls-tree -r --name-only $new)}")
  (( ${tree[(Ie)Sources/App/New.swift]} && ${tree[(Ie)docs/architecture.md]} )) && pass || fail "push: files missing"
  for p in docs/roadmap.md scripts/public-export/identity scripts/public-export/private-patterns.txt spikes/notes.md; do
    (( ! ${tree[(Ie)$p]} )) && pass || fail "push: $p was published"
  done
  [[ $(git -C $origin show $new:Sources/App/main.swift) == "print(4)" ]] && pass || fail "push: the changed file is not current"
fi

# Nothing left to publish, then a clone that fell behind.
new=$(origin_main)
fresh; c=$REPLY
expect "nothing to publish" 0 "nothing to publish" sync $c -m x --push
untouched "nothing to publish" $c $new
fresh; ahead=$REPLY
print x >> $ahead/README.md; git -C $ahead add README.md; git -C $ahead commit -q -m "elsewhere"
git -C $ahead push -q origin main
expect "clone behind origin" 1 "1 commit(s) behind origin/main" sync $c -m x --push
[[ $(git -C $c rev-parse HEAD) == $new ]] && pass || fail "clone behind origin: the clone moved"

# The one push in the script names main explicitly, without + or --force.
pushes=("${(@f)$(grep -E '(^|[[:space:];&|(])(g|git( -C [^[:space:]]+)?( -c [^[:space:]]+)*) push( |$)' $root/scripts/public-sync.zsh |
                   grep -v '^[[:space:]]*#')}")
(( ${#pushes} == 1 )) && [[ $pushes[1] == *" push --quiet --no-follow-tags origin refs/heads/main:refs/heads/main"* &&
  $pushes[1] != *(--force|+refs|--mirror|--all|--tags)* ]] && pass || fail "the script's push is not main only: ${(j:; :)pushes}"

print "public-sync selftest: $passed passed, $failed failed"
(( failed == 0 ))

#!/bin/zsh
# Refreshes the public suffix list the origin matcher compiles in (ofs-57v.4): Sources/Credentials/PublicSuffixData/.
#
# Usage: scripts/refresh-public-suffix-list.zsh                 download the list and write the pinned copy
#        scripts/refresh-public-suffix-list.zsh --from <file>   write the pinned copy from a list already downloaded
#        scripts/refresh-public-suffix-list.zsh --check <file>  derive the copy from a downloaded list and compare it
#                                                               with the checked-in one; writes nothing
#
# The list comes from https://publicsuffix.org/list/public_suffix_list.dat only, as its header asks (curl, over
# https). The build never downloads it: the public-suffix-compile build tool (PublicSuffixListPlugin) compiles the
# checked-in copy into the Credentials module, and fails when the copy does not match the checksum in pin.json.
#
# What is written:
#   public_suffix_list.dat  the upstream file's header kept verbatim (its MPL-2.0 notice, VERSION and COMMIT lines),
#                           one line saying how the copy was made, then only the section markers and the rules, in
#                           upstream order. Every other comment and blank line is dropped: the comments name the
#                           people who submitted each section, with their email addresses, which the public tree
#                           check refuses (scripts/check-public-tree.zsh, rule email).
#   pin.json                the source URL, VERSION, COMMIT, the date fetched, the upstream file's SHA-256 and size,
#                           the copy's SHA-256, the rule counts per section and the license file's SHA-256.
# LICENSE (the MPL-2.0 text from https://www.mozilla.org/media/MPL/2.0/index.txt) is not refreshed: the script fails
# when the upstream header stops naming MPL-2.0, so a license change gets a person's review.
#
# After a refresh: scripts/swiftpm.zsh build, then scripts/swiftpm.zsh test --filter PublicSuffix, then commit the
# two files together. The script prints the rules added and removed.
set -euo pipefail
export LC_ALL=C

root=${0:A:h:h}
data=$root/Sources/Credentials/PublicSuffixData
source_url=https://publicsuffix.org/list/public_suffix_list.dat
license_line_1='// This Source Code Form is subject to the terms of the Mozilla Public'
license_line_2='// License, v. 2.0. If a copy of the MPL was not distributed with this'
license_line_3='// file, You can obtain one at https://mozilla.org/MPL/2.0/.'
derivation_note='// Offstage copy (scripts/refresh-public-suffix-list.zsh): the header above as published; below it only the section markers and the rules, every other comment and blank line removed.'

fail() {
  print -u2 "refresh-public-suffix-list.zsh: $1"
  exit 1
}

(( $+commands[jq] )) || fail "jq is required"
(( $+commands[shasum] )) || fail "shasum is required"

mode=write upstream=""
case ${1:-} in
  "") mode=write ;;
  --from) [[ $# -eq 2 ]] || fail "usage: --from <file>"; upstream=${2:A}; mode=write ;;
  --check) [[ $# -eq 2 ]] || fail "usage: --check <file>"; upstream=${2:A}; mode=check ;;
  -h|--help) sed -n '2,/^set -euo/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) fail "unknown argument $1 (use --from <file>, --check <file>, or nothing to download)" ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/refresh-psl.XXXXXX")
trap 'rm -rf $work' EXIT

if [[ -z $upstream ]]; then
  upstream=$work/upstream.dat
  print -u2 "downloading $source_url"
  curl --fail --silent --show-error --location --proto '=https' --max-time 120 -o $upstream $source_url \
    || fail "the download failed"
fi
[[ -s $upstream ]] || fail "no list at $upstream"

# The upstream file: UTF-8 without carriage returns, the MPL-2.0 notice first, VERSION and COMMIT, the four markers.
iconv -f UTF-8 -t UTF-8 $upstream > /dev/null 2>&1 || fail "$upstream is not UTF-8"
if rg -q $'\r' $upstream; then fail "$upstream has carriage returns"; fi
lines=("${(@f)$(sed -n '1,3p' $upstream)}")
[[ ${lines[1]} == $license_line_1 && ${lines[2]} == $license_line_2 && ${lines[3]} == $license_line_3 ]] \
  || fail "the upstream header no longer starts with the MPL-2.0 notice; review the license before refreshing"
version=$(sed -n 's|^// VERSION: \([0-9A-Za-z_:-]*\)$|\1|p' $upstream | head -1)
commit=$(sed -n 's|^// COMMIT: \([0-9a-f]\{40\}\)$|\1|p' $upstream | head -1)
[[ -n $version ]] || fail "the upstream file has no '// VERSION: ' line"
[[ -n $commit ]] || fail "the upstream file has no '// COMMIT: <40 hex digits>' line"
markers=("${(@f)$(rg -N '^// ===(BEGIN|END) (ICANN|PRIVATE) DOMAINS===$' $upstream)}")
[[ ${(j:|:)markers} == '// ===BEGIN ICANN DOMAINS===|// ===END ICANN DOMAINS===|// ===BEGIN PRIVATE DOMAINS===|// ===END PRIVATE DOMAINS===' ]] \
  || fail "the upstream file does not have the four section markers, once each, in order"

# The copy: the header up to the first marker, the note, then markers and rules only. A rule is a line's text up to
# its first white space (publicsuffix.org's format); the list has none today, and the build tool refuses any.
derived=$work/public_suffix_list.dat
awk -v note=$derivation_note '
  !started && /^\/\/ ===BEGIN ICANN DOMAINS===$/ { started = 1; print note; print ""; print; next }
  !started { print; next }
  /^\/\/ ===(BEGIN|END) (ICANN|PRIVATE) DOMAINS===$/ { print; next }
  /^\/\// { next }
  { sub(/[ \t].*$/, ""); if ($0 != "") print }
' $upstream > $derived

count_rules() {
  awk -v section=$1 '
    $0 == "// ===BEGIN " section " DOMAINS===" { inside = 1; next }
    $0 == "// ===END " section " DOMAINS===" { inside = 0; next }
    inside && !/^\/\// && $0 != "" { n++ }
    END { print n + 0 }
  ' $derived
}
icann=$(count_rules ICANN)
private=$(count_rules PRIVATE)
(( icann > 1000 && private > 1000 )) || fail "the copy has $icann ICANN and $private private rules; that is not a whole list"

upstream_sha=$(shasum -a 256 $upstream | awk '{print $1}')
upstream_bytes=$(wc -c < $upstream | tr -d ' ')
derived_sha=$(shasum -a 256 $derived | awk '{print $1}')
license_sha=$(shasum -a 256 $data/LICENSE | awk '{print $1}')

if [[ $mode == check ]]; then
  if cmp -s $derived $data/public_suffix_list.dat; then
    print "the checked-in copy is what $upstream gives (VERSION $version, COMMIT $commit, $icann ICANN and $private private rules)"
    exit 0
  fi
  print -u2 "refresh-public-suffix-list.zsh: the checked-in copy differs from what $upstream gives:"
  diff $data/public_suffix_list.dat $derived | sed -n '1,20p' >&2
  exit 1
fi

# What changed, by rule.
old_rules=$work/old-rules new_rules=$work/new-rules
if [[ -f $data/public_suffix_list.dat ]]; then
  rg -v '^//|^$' $data/public_suffix_list.dat | sort > $old_rules || true
else
  : > $old_rules
fi
rg -v '^//|^$' $derived | sort > $new_rules || true
added=$(comm -13 $old_rules $new_rules | wc -l | tr -d ' ')
removed=$(comm -23 $old_rules $new_rules | wc -l | tr -d ' ')

mkdir -p $data
cp $derived $data/public_suffix_list.dat
jq -n --arg source $source_url --arg version $version --arg commit $commit --arg fetched "$(date -u +%Y-%m-%d)" \
      --arg upstreamSHA256 $upstream_sha --argjson upstreamBytes $upstream_bytes --arg sha256 $derived_sha \
      --argjson icannRules $icann --argjson privateRules $private --arg licenseSHA256 $license_sha '{
  name: "Public Suffix List",
  source: $source,
  version: $version,
  commit: $commit,
  fetched: $fetched,
  upstreamSHA256: $upstreamSHA256,
  upstreamBytes: $upstreamBytes,
  file: "public_suffix_list.dat",
  sha256: $sha256,
  icannRules: $icannRules,
  privateRules: $privateRules,
  license: "MPL-2.0",
  licenseFile: "LICENSE",
  licenseSHA256: $licenseSHA256,
  derivation: "scripts/refresh-public-suffix-list.zsh: the upstream header verbatim, a note, then only the section markers and the rules in upstream order"
}' > $data/pin.json

print "public suffix list: VERSION $version, COMMIT $commit"
print "  upstream sha256 $upstream_sha ($upstream_bytes bytes)"
print "  copy     sha256 $derived_sha"
print "  rules: $icann ICANN, $private private; $added added, $removed removed"
print "next: scripts/swiftpm.zsh build && scripts/swiftpm.zsh test --filter PublicSuffix, then commit both files"

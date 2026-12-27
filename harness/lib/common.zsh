#!/bin/zsh
# Shared helpers for harness scripts. Source it; do not run it.
#   source ${0:A:h}/lib/common.zsh
#
# harness_git_sha <root> <paths...>
#   The HEAD commit if the tree under <paths> is clean; otherwise
#   "uncommitted-<12 hex of a hash over those files' contents>", so a results
#   file still identifies the exact sources that produced it.
# harness_content_digest <paths...>  (run from the repo root)
#   12 hex of a hash over the files' contents. Skips results/, .DS_Store and __pycache__: running
#   a harness script writes bytecode next to it, which must not make its results look stale.
# harness_macos_build   -> sw_vers -buildVersion
# harness_webkit_version -> CFBundleVersion of the system WebKit framework

harness_git_sha() {
  local root=$1; shift
  local head dirty digest
  head=$(git -C $root rev-parse HEAD 2>/dev/null) || head=unknown
  dirty=$(git -C $root status --porcelain -- $@ 2>/dev/null)
  if [[ -z $dirty && $head != unknown ]]; then
    print -r -- $head
    return
  fi
  digest=$(cd $root && harness_content_digest $@)
  print -r -- "uncommitted-$digest"
}

harness_content_digest() {
  find $@ -type f ! -path '*/results/*' ! -path '*/__pycache__/*' ! -name '.DS_Store' -print0 2>/dev/null \
    | sort -z | xargs -0 shasum -a 256 2>/dev/null | shasum -a 256 | cut -c1-12
}

harness_macos_build() { sw_vers -buildVersion }

harness_webkit_version() {
  defaults read /System/Library/Frameworks/WebKit.framework/Resources/Info CFBundleVersion 2>/dev/null \
    || /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /System/Library/Frameworks/WebKit.framework/Resources/Info.plist 2>/dev/null \
    || print unknown
}

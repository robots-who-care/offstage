#!/bin/zsh
# Rebuilds harness/vendor/playwright/injectedScript.js: Playwright's injected script, bundled with
# esbuild from a pinned Playwright commit exactly as Playwright's utils/generate_injected.js does.
# Node and esbuild are build-time only. Work files go to build/reader-playwright/ (git-ignored).
#
#   harness/vendor/playwright/build.zsh
#
# Writes injectedScript.js and BUILD.json (commit, tool versions, sha256, and whether the bundle
# is byte-identical to the source Playwright's npm release ships for the same version).
set -euo pipefail
zmodload zsh/datetime

readonly playwright_tag=v1.66.0
readonly playwright_commit=3c14ce782706e0a5c474a7034e5eafbd4fe0b7a4
readonly esbuild_version=0.28.1   # Playwright's own pin in package.json at that commit

here=${0:A:h}
root=${here:h:h:h}
work=$root/build/reader-playwright
checkout=$work/src
esbuild_dir=$work/esbuild
output=$here/injectedScript.js
release_bundle=$root/harness/playwright/node_modules/playwright-core/lib/coreBundle.js

fetch_sources() {
  if [[ -d $checkout/.git ]] && [[ $(git -C $checkout rev-parse HEAD) == $playwright_commit ]]; then
    return
  fi
  rm -rf $checkout
  mkdir -p $work
  # Sparse, blob-less: only the injected package, its isomorphic imports and the root tsconfig
  # (esbuild resolves the @isomorphic/* path alias from it).
  git clone --quiet --filter=blob:none --no-checkout --depth 1 --branch $playwright_tag \
    https://github.com/microsoft/playwright.git $checkout
  git -C $checkout sparse-checkout init --no-cone
  git -C $checkout sparse-checkout set /packages/injected/ /packages/isomorphic/ /tsconfig.json \
    /LICENSE /NOTICE /package.json /utils/generate_injected.js
  git -C $checkout checkout --quiet $playwright_tag
  local head=$(git -C $checkout rev-parse HEAD)
  [[ $head == $playwright_commit ]] || { print -u2 "tag $playwright_tag is $head, expected $playwright_commit"; exit 1 }
}

install_esbuild() {
  [[ -f $esbuild_dir/node_modules/esbuild/package.json ]] \
    && [[ $(node -p "require('$esbuild_dir/node_modules/esbuild/package.json').version") == $esbuild_version ]] \
    && return
  mkdir -p $esbuild_dir
  npm install --prefix $esbuild_dir --no-audit --no-fund --save-exact esbuild@$esbuild_version >/dev/null
}

# The source string Playwright's npm release evaluates, when the pinned install is present.
release_source_sha() {
  [[ -f $release_bundle ]] || { print none; return }
  node -e '
    const fs = require("fs"), vm = require("vm"), crypto = require("crypto");
    const lines = fs.readFileSync(process.argv[1], "utf-8").split("\n");
    const marker = lines.findIndex(l => l.includes("packages/playwright-core/src/generated/injectedScriptSource.ts\""));
    const line = lines.slice(marker, marker + 5).find(l => /^\s*source\d* = /.test(l));
    if (!line) { console.log("not-found"); process.exit(0); }
    const literal = line.replace(/^\s*source\d* = /, "").replace(/;\s*$/, "");
    const source = vm.runInNewContext(literal);
    console.log(crypto.createHash("sha256").update(source).digest("hex"));
  ' $release_bundle
}

fetch_sources
install_esbuild
node $here/build-injected.mjs $checkout $esbuild_dir/node_modules/esbuild $output

sha=$(shasum -a 256 $output | cut -d' ' -f1)
release_sha=$(release_source_sha)
cp $checkout/LICENSE $here/LICENSE
cp $checkout/NOTICE $here/NOTICE
cat >$here/BUILD.json <<EOF
{
  "playwright_tag": "$playwright_tag",
  "playwright_commit": "$playwright_commit",
  "entry": "packages/injected/src/injectedScript.ts",
  "esbuild": "$esbuild_version",
  "esbuild_options": {"bundle": true, "format": "cjs", "platform": "browser", "target": "ES2019", "css": "inlined as minified text"},
  "node": "$(node --version)",
  "command": "harness/vendor/playwright/build.zsh",
  "output": "harness/vendor/playwright/injectedScript.js",
  "bytes": $(stat -f %z $output),
  "sha256": "$sha",
  "npm_release_source_sha256": "$release_sha",
  "identical_to_npm_release": $([[ $sha == $release_sha ]] && print true || print false),
  "built_at": "$(strftime -s stamp '%Y-%m-%dT%H:%M:%S%z' $EPOCHSECONDS; print $stamp)"
}
EOF
print "injectedScript.js $(stat -f %z $output) bytes, sha256 $sha (npm release: $release_sha)"

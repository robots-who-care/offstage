#!/bin/zsh
# Re-records the corpus from the live sites. Replaces harness/corpus/data/.
#   harness/corpus/record.zsh [--only bbc,github] [--settle-ms N] [--max-body-mb N]
set -euo pipefail
path=(/usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin $path)
here=${0:A:h}
browsers=${OFFSTAGE_PLAYWRIGHT_BROWSERS:-$HOME/Library/Caches/offstage/ms-playwright}
[[ -d $here/../playwright/node_modules/playwright && -d $browsers/webkit-2405 ]] || {
  print -u2 "run harness/playwright/install.zsh first"; exit 1 }
export PLAYWRIGHT_BROWSERS_PATH=$browsers
cd $here
node record.js "$@"
du -sh data

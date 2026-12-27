#!/bin/zsh
# Installs the pinned Playwright and its two browser builds into a durable
# cache that survives reboots and stays outside the repository (and any backup of it).
set -euo pipefail

here=${0:A:h}
browsers=${OFFSTAGE_PLAYWRIGHT_BROWSERS:-$HOME/Library/Caches/offstage/ms-playwright}

command -v npm >/dev/null || { print -u2 "npm not found; brew install node"; exit 1 }

mkdir -p $browsers
cd $here
npm ci --no-audit --no-fund
PLAYWRIGHT_BROWSERS_PATH=$browsers ./node_modules/.bin/playwright install webkit chromium-headless-shell

print "playwright $(node -p 'require("./node_modules/playwright/package.json").version') browsers in $browsers:"
ls $browsers

# Playwright's injected script (vendored)

`injectedScript.js` is Playwright's injected script, the in-page code behind Playwright's ARIA snapshot (`ariaSnapshot(document.body, { mode: 'ai' })`, the call behind Playwright MCP's snapshot). Offstage does not ship it. The development harness uses it as a reference reader:

- `harness/reader-bar.zsh` (through the dev-only `offstage-reader-bar`) compares the product's read with Playwright's on the same document.
- `Tests/ReaderBarTests` load it into a hidden web view.

## Origin

| | |
|---|---|
| Project | [microsoft/playwright](https://github.com/microsoft/playwright) |
| Version | tag `v1.66.0`, commit `3c14ce782706e0a5c474a7034e5eafbd4fe0b7a4` |
| Entry | `packages/injected/src/injectedScript.ts` |
| Bundler | esbuild 0.28.1, with the options and preamble of Playwright's own `utils/generate_injected.js` |
| Modifications | none. The bundle is byte-identical to the injected source that Playwright's npm release 1.66.0 ships (`BUILD.json`: `identical_to_npm_release: true`, sha256 `c4a5431a…`) |

`build.zsh` rebuilds it from the pinned commit (a sparse clone into `build/reader-playwright/`, which git ignores) and rewrites `BUILD.json`. `build-injected.mjs` is adapted from Playwright's `utils/generate_injected.js`. Node and esbuild are needed only to rebuild.

This folder was `spikes/06-reader/injected/` in the development repository, where the reader spike first vendored it.

## License

Apache License 2.0. `LICENSE` and `NOTICE` are Playwright's own, copied from the pinned commit. They cover `injectedScript.js` and `build-injected.mjs`. The rest of Offstage is MIT (see `LICENSE` at the repository root).

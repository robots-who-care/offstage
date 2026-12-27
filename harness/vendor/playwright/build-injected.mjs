// Bundles Playwright's injected script (packages/injected/src/injectedScript.ts) the way
// Playwright's own utils/generate_injected.js does at the pinned commit: esbuild, cjs, browser,
// ES2019, CSS inlined as text, and the esbuild preamble replaced by Playwright's builtin-free one.
// Only the injectedScript entry is built; the raw bundle is written (not wrapped in
// `export const source = ...`), because Offstage evaluates it directly.
//
//   node build-injected.mjs <playwright-checkout> <esbuild-package-dir> <output.js>
//
// Adapted from microsoft/playwright utils/generate_injected.js (Apache-2.0).

import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const [checkout, esbuildDir, outputFile] = process.argv.slice(2);
if (!checkout || !esbuildDir || !outputFile) {
  console.error('usage: node build-injected.mjs <playwright-checkout> <esbuild-package-dir> <output.js>');
  process.exit(64);
}

const esbuild = createRequire(path.join(esbuildDir, 'package.json'))('esbuild');

// Verbatim from generate_injected.js: replaces esbuild's helpers, which use builtins a page can
// tamper with (microsoft/playwright#17029).
const modulePrefix = `
var __commonJS = obj => {
  let required = false;
  let result;
  return function __require() {
    if (!required) {
      required = true;
      let fn;
      for (const name in obj) { fn = obj[name]; break; }
      const module = { exports: {} };
      fn(module.exports, module);
      result = module.exports;
    }
    return result;
  }
};
var __export = (target, all) => {for (var name in all) target[name] = all[name];};
var __toESM = mod => ({ ...mod, 'default': mod });
var __toCommonJS = mod => ({ ...mod, __esModule: true });
`;

function replaceEsbuildHeader(content) {
  let sourcesStart = content.indexOf('__toCommonJS');
  if (sourcesStart !== -1)
    sourcesStart = content.indexOf('\n', sourcesStart);
  if (sourcesStart === -1)
    throw new Error('did not find the start of the bundled code');
  const preamble = content.substring(0, sourcesStart);
  return preamble.indexOf('__toCommonJS') !== -1 ? modulePrefix + content.substring(sourcesStart) : content;
}

const inlineCSSPlugin = {
  name: 'inlineCSSPlugin',
  setup(build) {
    build.onLoad({ filter: /\.css$/ }, async (args) => {
      const css = await esbuild.transform(await fs.promises.readFile(args.path), { loader: 'css', minify: true });
      return { loader: 'text', contents: css.code };
    });
  },
};

// Playwright builds from its repository root, so esbuild's path comments read
// "packages/...". The same working directory keeps the output byte-identical.
const outdir = path.join(checkout, 'packages', 'injected', 'lib');
const result = await esbuild.build({
  absWorkingDir: checkout,
  entryPoints: [path.join(checkout, 'packages', 'injected', 'src', 'injectedScript.ts')],
  bundle: true,
  outdir,
  format: 'cjs',
  platform: 'browser',
  target: 'ES2019',
  plugins: [inlineCSSPlugin],
});
for (const message of [...result.errors, ...result.warnings])
  console.log(message.text);

const built = await fs.promises.readFile(path.join(outdir, 'injectedScript.js'), 'utf-8');
await fs.promises.writeFile(outputFile, replaceEsbuildHeader(built));
console.log(`wrote ${outputFile}`);

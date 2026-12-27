// Replays each corpus page in Playwright WebKit and Chromium headless-shell and reports
// requests that left the local origin (should be none), failed requests and how the
// loaded DOM compares with the live page measured at recording time.
//
//   node verify.js <port>
const fs = require('fs');
const path = require('path');
const { webkit, chromium } = require(path.join(__dirname, '../playwright/node_modules/playwright'));

const port = +process.argv[2] || 18770;
const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, 'data/manifest.json'), 'utf8'));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function loadPage(browser, page, localUrl) {
  const context = await browser.newContext({ viewport: { width: 1280, height: 720 } });
  const tab = await context.newPage();
  const external = new Set();
  const failed = [];
  const consoleErrors = [];
  tab.on('request', (request) => { if (!new URL(request.url()).hostname.endsWith('.localhost')) external.add(request.url().slice(0, 100)); });
  tab.on('requestfailed', (request) => failed.push(request.url().slice(0, 100)));
  tab.on('pageerror', (error) => consoleErrors.push(error.message.slice(0, 100)));
  const response = await tab.goto(localUrl, { waitUntil: 'load', timeout: 45000 });
  await sleep(6000);
  const metrics = await tab.evaluate(() => ({
    title: document.title, elements: document.querySelectorAll('*').length, scripts: document.scripts.length,
    images: document.images.length, textChars: document.body ? document.body.innerText.length : 0,
  }));
  await context.close();
  return { status: response.status(), metrics, external: [...external], failed, pageErrors: consoleErrors };
}

(async () => {
  const urls = await (await fetch(`http://127.0.0.1:${port}/__corpus/pages`)).json();
  const all = { webkit, 'chromium-shell': chromium };
  const wanted = (process.env.ENGINES || 'webkit,chromium-shell').split(',');
  const engines = Object.fromEntries(Object.entries(all).filter(([name]) => wanted.includes(name)));
  const report = [];
  for (const [name, type] of Object.entries(engines)) {
    const browser = await type.launch({ headless: true });
    for (const { id, url } of urls) {
      const live = manifest.pages.find((p) => p.id === id).live;
      const result = await loadPage(browser, { id }, url).catch((e) => ({ failure: e.message.split('\n')[0] }));
      report.push({ engine: name, id, live, ...result });
      const m = result.metrics;
      console.log(name.padEnd(15), id.padEnd(10), result.failure ? `FAIL ${result.failure}` :
        `status ${result.status} elements ${m.elements}/${live.elements} scripts ${m.scripts}/${live.scripts} text ${m.textChars}/${live.textChars}` +
        ` external ${result.external.length} failed ${result.failed.length} pageErrors ${result.pageErrors.length}`);
      for (const e of (result.external || []).slice(0, 8)) console.log('    external', e);
      for (const e of (result.failed || []).slice(0, 5)) console.log('    failed', e);
    }
    await browser.close();
  }
  const stats = await (await fetch(`http://127.0.0.1:${port}/__corpus/stats`)).json();
  console.log('server', JSON.stringify({ requests: stats.requests, served: stats.served, missCount: stats.missCount, unknownHosts: stats.unknownHostRequests }));
  for (const [what, n] of stats.misses.slice(0, 15)) console.log('    miss', n, what);
  fs.writeFileSync(process.env.VERIFY_OUT || path.join(__dirname, '../../build/harness/corpus/verify.json'), JSON.stringify({ report, stats }, null, 1));
})();

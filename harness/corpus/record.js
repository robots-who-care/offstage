// Records the corpus pages from the live web into harness/corpus/data/.
//
//   node record.js [--only id,id] [--settle-ms 8000] [--max-body-mb 6]
//
// Drives Playwright WebKit (Safari-class content, like the native bench's user
// agent) through each page with service workers blocked, and keeps every HTTP
// response the page triggers: decoded bodies in a content-addressed blob store
// and one manifest entry per (method, host, path+query). Cookies are dropped.
// See README.md for the replay side.
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');
const crypto = require('crypto');
const { webkit } = require(path.join(__dirname, '../playwright/node_modules/playwright'));

const DATA = path.join(__dirname, 'data');
const args = process.argv.slice(2);
const opt = (name, fallback) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : fallback; };
const only = opt('--only', '') ? opt('--only').split(',') : null;
const SETTLE_MS = +opt('--settle-ms', 8000);
const MAX_BODY = +opt('--max-body-mb', 6) * 1024 * 1024;
const KEEP_HEADERS = ['content-type', 'location', 'content-language', 'x-content-type-options'];

const sha256 = (buffer) => crypto.createHash('sha256').update(buffer).digest('hex');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function storeBlob(buffer) {
  const hash = sha256(buffer);
  const file = path.join(DATA, 'blobs', hash.slice(0, 2), hash);
  if (!fs.existsSync(file)) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, buffer);
  }
  return hash;
}

/** Playwright returns decoded bodies; guard anyway so a gzip blob is never replayed as text. */
function decodedBody(buffer, headers) {
  if (headers['content-encoding'] && buffer[0] === 0x1f && buffer[1] === 0x8b) {
    return { buffer: zlib.gunzipSync(buffer), wasEncoded: true };
  }
  return { buffer, wasEncoded: false };
}

/**
 * WebKit's inspector hands back some binary bodies mislabeled as text with every invalid
 * byte replaced by U+FFFD (found: react.dev's sandpack package blobs). Refetch those few
 * URLs with the page's own request headers to get the exact bytes.
 */
async function exactBytes(request, lossy, log) {
  if (!lossy.includes(Buffer.from([0xef, 0xbf, 0xbd]))) return lossy;
  const skip = new Set(['host', 'connection', 'content-length', 'accept-encoding', 'cookie']);
  const headers = Object.fromEntries(Object.entries(request.headers()).filter(([name]) => !skip.has(name)));
  try {
    const refetched = await fetch(request.url(), { headers, redirect: 'follow' });
    if (refetched.ok) {
      const bytes = Buffer.from(await refetched.arrayBuffer());
      if (!bytes.equals(lossy)) log.refetched.push(`${request.url().slice(0, 100)} ${lossy.length} -> ${bytes.length}`);
      return bytes;
    }
  } catch (error) { log.errors.push(`refetch ${request.url().slice(0, 80)}: ${error.message}`); }
  return lossy;
}

async function recordResponse(response, pageId, entries, log) {
  const request = response.request();
  const url = new URL(request.url());
  if (!/^https?:$/.test(url.protocol)) return;
  const status = response.status();
  const headers = response.headers();
  const entry = { m: request.method(), h: url.hostname, u: url.pathname + url.search, s: status, page: pageId };
  for (const name of KEEP_HEADERS) if (headers[name]) entry[name === 'content-type' ? 't' : name] = headers[name];
  const isRedirect = status >= 300 && status < 400;
  if (!isRedirect) {
    let buffer;
    try { buffer = await response.body(); } catch (error) {
      // Fire-and-forget beacons (analytics POSTs) never expose a body. Keep the entry empty:
      // replay answers them locally, so the page never reaches the real analytics hosts.
      log.emptied.push(`${request.method()} ${request.url().slice(0, 100)}`);
      entries.set(`${entry.m} ${entry.h}${entry.u}`, entry);
      log.total++;
      return;
    }
    const decoded = decodedBody(buffer, headers);
    if (decoded.wasEncoded) log.regunzipped++;
    decoded.buffer = await exactBytes(request, decoded.buffer, log);
    if (decoded.buffer.length > MAX_BODY) { log.skipped.push(`${request.url()} (${decoded.buffer.length} bytes over cap)`); return; }
    entry.b = storeBlob(decoded.buffer);
    entry.n = decoded.buffer.length;
  }
  entries.set(`${entry.m} ${entry.h}${entry.u}`, entry);
  log.total++;
}

/** Passes that lost a merge leave their blobs behind; keep only what the manifest references. */
function pruneUnreferencedBlobs(referenced) {
  const root = path.join(DATA, 'blobs');
  for (const shard of fs.readdirSync(root)) {
    for (const name of fs.readdirSync(path.join(root, shard))) {
      if (!referenced.has(name)) fs.rmSync(path.join(root, shard, name));
    }
  }
}

async function recordPass(browser, page, deviceScaleFactor) {
  const context = await browser.newContext({ serviceWorkers: 'block', viewport: { width: 1280, height: 720 }, deviceScaleFactor });
  const tab = await context.newPage();
  const entries = new Map();
  const pending = [];
  const log = { total: 0, skipped: [], regunzipped: 0, refetched: [], emptied: [], errors: [] };
  tab.on('response', (response) => pending.push(recordResponse(response, page.id, entries, log).catch((e) => log.errors.push(e.message))));
  const started = Date.now();
  const main = await tab.goto(page.url, { waitUntil: 'load', timeout: 60000 });
  await tab.waitForLoadState('networkidle', { timeout: 20000 }).catch(() => log.errors.push('networkidle timeout'));
  await sleep(SETTLE_MS);
  await Promise.allSettled(pending);
  const metrics = await tab.evaluate(() => ({
    title: document.title,
    finalUrl: location.href,
    elements: document.querySelectorAll('*').length,
    scripts: document.scripts.length,
    images: document.images.length,
    textChars: document.body ? document.body.innerText.length : 0,
  }));
  const mainStatus = main ? main.status() : 0;
  await context.close();
  return { entries, log, metrics: { ...metrics, mainStatus, recordMs: Date.now() - started } };
}

/**
 * Two passes per page: 1x (Playwright's default screen) and 2x (a native WKWebView on a Retina Mac
 * asks for the 2x image variants), merged so each engine finds the responses it asks for.
 */
async function recordPage(browser, page) {
  const first = await recordPass(browser, page, 1);
  const second = await recordPass(browser, page, 2);
  for (const [key, entry] of second.entries) if (!first.entries.has(key)) first.entries.set(key, entry);
  first.log.skipped.push(...second.log.skipped);
  first.log.emptied.push(...second.log.emptied);
  first.log.refetched.push(...second.log.refetched);
  first.log.errors.push(...second.log.errors);
  first.metrics.elements2x = second.metrics.elements;
  return first;
}

(async () => {
  const spec = JSON.parse(fs.readFileSync(path.join(__dirname, 'pages.json'), 'utf8'));
  const pages = spec.pages.filter((p) => !only || only.includes(p.id));
  const browser = await webkit.launch({ headless: true });
  const version = browser.version();
  fs.rmSync(DATA, { recursive: true, force: true });
  const all = new Map();
  const pageSummaries = [];
  for (const page of pages) {
    const result = await recordPage(browser, page).catch((error) => ({ failure: error.message.split('\n')[0] }));
    if (result.failure) { console.log(page.id, 'FAIL', result.failure); pageSummaries.push({ ...page, failure: result.failure }); continue; }
    for (const [key, entry] of result.entries) all.set(key, entry);
    const bytes = [...result.entries.values()].reduce((sum, e) => sum + (e.n || 0), 0);
    console.log(page.id, `status ${result.metrics.mainStatus}`, `${result.entries.size} responses`, `${(bytes / 1048576).toFixed(1)} MB`,
      `skipped ${result.log.skipped.length}`, `bodyless ${result.log.emptied.length}`, `errors ${result.log.errors.length}`, `elements ${result.metrics.elements}`);
    for (const line of result.log.skipped) console.log('  skipped', line);
    for (const line of result.log.refetched) console.log('  refetched', line);
    for (const line of result.log.errors) console.log('  error', line);
    pageSummaries.push({ ...page, responses: result.entries.size, bytes, skipped: result.log.skipped, emptied: result.log.emptied.length, refetched: result.log.refetched, errors: result.log.errors, live: result.metrics });
  }
  await browser.close();
  const entries = [...all.values()];
  const manifest = {
    schema: 1,
    recordedAt: new Date().toISOString(),
    recorder: { playwright: require(path.join(__dirname, '../playwright/node_modules/playwright/package.json')).version, webkit: version, node: process.version },
    settleMs: SETTLE_MS,
    beaconHosts: spec.beaconHosts || [],
    hosts: [...new Set([...entries.map((e) => e.h), ...(spec.beaconHosts || [])])].sort(),
    pages: pageSummaries,
    entries,
  };
  fs.mkdirSync(DATA, { recursive: true });
  pruneUnreferencedBlobs(new Set(entries.map((e) => e.b).filter(Boolean)));
  fs.writeFileSync(path.join(DATA, 'manifest.json'), JSON.stringify(manifest, null, 1));
  console.log(`recorded ${entries.length} responses from ${manifest.hosts.length} hosts into ${DATA}`);
})();

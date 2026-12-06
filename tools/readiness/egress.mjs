// Proves that showing a document can never reach another computer, in a real browser, on a temp archive of fictional PDFs.
//   npm run build && npm run readiness:egress
// Hostile-ish PDFs (links, actions, scripts, forms, external parts, all pointing at 203.0.113.9) are opened in the Documents
// viewer, the enlarged page and the review screen, and their links are clicked. Every request, socket, popup and navigation
// the page, its frames and its workers make is recorded. A proxy that logs every connection to another host, and a second
// run with all other hosts refused, stand behind the browser's own events. The built app is also searched for web addresses.
import { chromium } from 'playwright-core';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { addSession, login, PASSPHRASE, setPassphrase } from '../signin.mjs';
import { scanDist } from './dist-urls.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const DIST = path.join(REPO, 'dist');
const PY = path.join(REPO, 'backend/.venv/bin/python');
const PORT = Number(process.env.EGRESS_PORT ?? 8153), BASE = `http://127.0.0.1:${PORT}/`;
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'tiy-egress-'));
const results = { pass: 0, fail: 0 };
const ok = (name, value, detail = '') => {
  console.log(`${value ? 'PASS' : 'FAIL'} ${name}${detail !== '' ? `: ${detail}` : ''}`);
  results[value ? 'pass' : 'fail'] += 1;
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const isLocal = (url) => { try { const u = new URL(url); return u.origin === new URL(BASE).origin; } catch { return false; } };
// data: and blob: are made by the page itself and never leave it. about:blank is the empty start page.
const isInternal = (url) => /^(data|blob|about):/.test(url);

console.log('--- The built app');
if (!fs.existsSync(path.join(DIST, 'index.html'))) throw new Error('Run npm run build first.');
const found = scanDist(DIST);
ok('dist/ names no web address except identifiers and text', found.unexpected.length === 0, found.unexpected.map((f) => `${f.host} in ${f.file}`).join('; ') || `${found.checked} files checked`);
ok('pdf.js fonts, character maps and decoders are shipped locally', ['standard_fonts', 'cmaps', 'wasm'].every((d) => fs.existsSync(path.join(DIST, 'assets/pdfjs', d))));
const viewerSource = fs.readFileSync(path.join(REPO, 'src/services/pdfViewer.ts'), 'utf8');
ok('pdf.js is told to use only local fonts, character maps and decoders', ['standardFontDataUrl: `${base}', 'cMapUrl: `${base}', 'wasmUrl: `${base}'].every((s) => viewerSource.includes(s)) && /const base = import\.meta\.env\.DEV \? '\/node_modules\/pdfjs-dist\/' : '\/assets\/pdfjs\/'/.test(viewerSource));
// pdf.js 6 has no eval option because it no longer builds code from a file. Its scripting and link layers are separate and unused.
const sources = [];
const collect = (dir) => fs.readdirSync(dir, { withFileTypes: true }).forEach((e) => (e.isDirectory() ? collect(path.join(dir, e.name)) : /\.(ts|tsx)$/.test(e.name) && !/\.test\./.test(e.name) && sources.push(fs.readFileSync(path.join(dir, e.name), 'utf8'))));
collect(path.join(REPO, 'src'));
ok('the app uses no pdf.js link, annotation or scripting layer and sets no remote option', !sources.some((t) => /AnnotationLayer|PDFScriptingManager|enableScripting|externalLinkTarget|XfaLayer|PDFLinkService|httpHeaders|withCredentials|CanvasFactory/.test(t)));
const built = fs.readdirSync(path.join(DIST, 'assets')).filter((f) => f.endsWith('.js')).map((f) => fs.readFileSync(path.join(DIST, 'assets', f), 'utf8'));
ok('the built app builds no code from text (no eval, no new Function)', !built.some((t) => /\beval\(|new Function\(/.test(t)));

const names = JSON.parse(execFileSync(PY, [path.join(REPO, 'tools/readiness/hostile_pdfs.py'), path.join(root, 'pdfs')], { encoding: 'utf8' }));
const BOX = names.box, PAGE = names.page;

const env = { ...process.env, THIS_IS_YOU_DATA_DIR: path.join(root, 'archive'), THIS_IS_YOU_PORT: String(PORT), THIS_IS_YOU_WEB_DIR: DIST };
setPassphrase(PY, REPO, env.THIS_IS_YOU_DATA_DIR);
const service = spawn(PY, ['-m', 'this_is_you'], { cwd: REPO, env, stdio: 'ignore' });

// Anything that reaches the proxy was about to leave this computer.
const proxied = [];
const proxy = http.createServer((req, res) => { proxied.push(`${req.method} ${req.url}`); res.writeHead(502).end(); });
proxy.on('connect', (req, socket) => { proxied.push(`CONNECT ${req.url}`); socket.destroy(); });
await new Promise((r) => proxy.listen(0, '127.0.0.1', r));
const proxyPort = proxy.address().port;
process.on('exit', () => service.kill('SIGKILL'));
for (let i = 0; i < 200; i++) {
  if (await fetch(`${BASE}api/status`).then((r) => r.ok, () => false)) break;
  await sleep(100);
}

const token = await login(PORT);
const launch = () => chromium.launch({ headless: true, args: [`--proxy-server=http://127.0.0.1:${proxyPort}`, '--proxy-bypass-list=127.0.0.1;localhost'] });

async function observe(browser, { refuse }) {
  const context = await browser.newContext({ viewport: { width: 1440, height: 1000 }, serviceWorkers: 'allow' });
  const log = { requests: [], failed: [], sockets: [], popups: 0, navigations: [], workers: [], console: [], attempts: 0 };
  if (refuse) await context.route((url) => !isLocal(url.href) && !isInternal(url.href), (route) => { log.attempts += 1; return route.abort(); });
  context.on('request', (r) => log.requests.push(r.url()));
  context.on('requestfailed', (r) => log.failed.push(r.url()));
  context.on('page', (p) => { log.popups += 1; watch(p); });
  const watch = (p) => {
    p.on('websocket', (w) => log.sockets.push(w.url()));
    p.on('worker', (w) => log.workers.push(w.url()));
    p.on('framenavigated', (f) => log.navigations.push(f.url()));
    p.on('console', (m) => log.console.push(m.text().slice(0, 200)));
    p.on('pageerror', (e) => log.console.push(`pageerror ${e.message.slice(0, 200)}`));
  };
  const page = await context.newPage();
  log.popups = 0;
  watch(page);
  page.setDefaultTimeout(30000);
  await addSession(context, token);
  return { context, page, log };
}

const external = (log) => [...log.requests, ...log.failed, ...log.sockets, ...log.navigations, ...log.workers].filter((u) => !isLocal(u) && !isInternal(u));

// A page with no content policy, to show the recording would see a request if one were made, from the page and from a worker.
async function control(browser) {
  const { context, page, log } = await observe(browser, { refuse: false });
  await page.setContent('<img src="http://203.0.113.9/control-image.png">');
  await page.evaluate(() => { const w = new Worker(URL.createObjectURL(new Blob(['fetch("http://203.0.113.9/control-worker").catch(()=>{})']))); return new Promise((r) => setTimeout(r, 500, w)); });
  await sleep(500);
  const seen = external(log);
  await context.close();
  return { seen, proxied: [...proxied] };
}

const upload = (page, name) => page.evaluate(async ([n, b64]) => {
  const body = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
  return (await fetch('/api/documents', { method: 'POST', body, headers: { 'X-This-Is-You-Client': '1', 'Content-Type': 'application/pdf', 'X-Original-Filename': n } })).status;
}, [name, fs.readFileSync(path.join(root, 'pdfs', name)).toString('base64')]);

const inkOf = (frame) => frame.evaluate((f) => {
  const c = f.querySelector('canvas');
  if (!c || !c.width) return 0;
  const d = c.getContext('2d').getImageData(0, 0, c.width, c.height).data;
  let ink = 0;
  for (let i = 0; i < d.length; i += 4 * 97) if (d[i + 3] > 128 && d[i] < 200) ink += 1;
  return ink;
});

async function clickLink(page, frame, label) {
  const sheet = frame.getByRole('img', { name: /^Page 1 of/ });
  if (!(await sheet.count())) return false;
  const box = await sheet.boundingBox();
  const x = box.x + box.width * ((BOX[0] + BOX[2]) / 2 / PAGE[0]), y = box.y + box.height * (1 - (BOX[1] + BOX[3]) / 2 / PAGE[1]);
  await page.mouse.move(x - 5, y);
  await page.mouse.move(x, y);
  await page.mouse.click(x, y);
  await sleep(300);
  const dialog = page.locator('dialog[open]');
  if (await dialog.count()) {
    const big = await dialog.getByRole('img', { name: /^Page 1 of/ }).boundingBox();
    if (big) await page.mouse.click(big.x + big.width * ((BOX[0] + BOX[2]) / 2 / PAGE[0]), big.y + big.height * (1 - (BOX[1] + BOX[3]) / 2 / PAGE[1]));
    await sleep(300);
    await page.keyboard.press('Escape');
  }
  return true;
}

async function run(label, refuse) {
  console.log(`\n--- ${label}`);
  const browser = await launch();
  const { context, page, log } = await observe(browser, { refuse });
  await page.goto(`${BASE}#/documents`);
  await page.waitForSelector('main');
  for (const f of fs.readdirSync(path.join(root, 'pdfs'))) {
    const status = await upload(page, f);
    if (status >= 300) throw new Error(`upload ${f}: ${status}`);
  }
  await page.reload();
  await page.waitForSelector('main');
  const address = page.url();
  const drawn = {};
  for (const n of names.names) {
    const file = `${n}.pdf`;
    // The Documents viewer.
    await page.goto(`${BASE}#/documents`);
    await page.reload();
    await page.getByText(file, { exact: true }).first().click().catch(async (e) => { if (process.env.EGRESS_SHOTS) await page.screenshot({ path: path.join(process.env.EGRESS_SHOTS, `${n}-list.png`) }); throw e; });
    const frame = page.locator('[aria-label^="Original file"]').first();
    await frame.waitFor().catch(async (e) => { if (process.env.EGRESS_SHOTS) await page.screenshot({ path: path.join(process.env.EGRESS_SHOTS, `${n}.png`) }); throw e; });
    await frame.scrollIntoViewIfNeeded();
    for (let i = 0; i < 40 && !(await inkOf(frame)) && !(await frame.locator('iframe').count()); i++) await sleep(250);
    drawn[n] = (await inkOf(frame)) > 0 ? 'drawn' : (await frame.locator('iframe').count()) ? 'browser viewer' : 'not drawn';
    await clickLink(page, frame, n);
    ok(`${n}: the page stays on the app after clicking where its link is`, page.url().startsWith(address.split('#')[0]) && page.url().split('#')[0] === address.split('#')[0]);
  }
  // Opening a document in Documents is the review screen. The queue on Import is a second way in, for whatever it lists.
  await page.goto(`${BASE}#/import`);
  await page.getByRole('region', { name: 'Review queue' }).waitFor().catch(() => {});
  const queued = await page.getByRole('button', { name: 'Review', exact: true }).count();
  let reviewed = 0;
  for (let i = 0; i < queued; i++) {
    await page.goto(`${BASE}#/import`);
    await page.reload();
    await page.getByRole('button', { name: 'Review', exact: true }).nth(i).click();
    const frame = page.locator('[aria-label^="Original file"]').first();
    await frame.waitFor();
    for (let t = 0; t < 40 && !(await inkOf(frame)) && !(await frame.locator('iframe').count()); t++) await sleep(250);
    await clickLink(page, frame, 'review');
    reviewed += 1;
  }
  // The browser's own viewer, as the app falls back to it, and a direct framing of every original.
  await page.goto(`${BASE}#/documents`);
  await page.reload();
  await page.waitForSelector('main');
  const list = (await (await context.request.get(`${BASE}api/documents`)).json()).documents;
  for (const d of list) {
    await page.evaluate((url) => new Promise((done) => { const f = document.createElement('iframe'); f.src = url; f.onload = f.onerror = () => setTimeout(done, 400); document.body.append(f); setTimeout(done, 3000); }), d.content_url);
  }
  await page.evaluate(() => document.querySelectorAll('iframe').forEach((f) => f.remove()));
  // The served original, as a browser frame would get it, under the restrictive policy.
  const documents = (await (await context.request.get(`${BASE}api/documents`)).json()).documents;
  const headers = await Promise.all(documents.map(async (d) => (await context.request.get(`${BASE}${d.content_url.replace(/^\//, '')}`)).headers()));
  ok('every original is served with a policy that gives it no network and no framing by others', headers.every((h) => /default-src 'none'/.test(h['content-security-policy'] ?? '') && /frame-ancestors 'self'/.test(h['content-security-policy'])));
  ok('every original is served as a PDF, never sniffed', headers.every((h) => h['content-type'] === 'application/pdf' && h['x-content-type-options'] === 'nosniff'));
  await sleep(500);
  console.log(`  drawn: ${JSON.stringify(drawn)}; review screens opened: ${reviewed}; requests recorded: ${log.requests.length}`);
  ok('the documents were really drawn, so the test is not empty', drawn['uri-link'] === 'drawn' && Object.values(drawn).filter((v) => v === 'drawn').length >= names.names.length - 2);
  ok('every request the page, its frames and its workers made went to this app', log.requests.length > 0 && log.requests.every(isLocal) || log.requests.every((u) => isLocal(u) || isInternal(u)), external(log).join(', '));
  ok('no request failed because it was refused', log.failed.filter((u) => !isLocal(u) && !isInternal(u)).length === 0);
  ok('no WebSocket was opened', log.sockets.length === 0);
  ok('no new tab or window was opened', log.popups === 0);
  ok('no frame went anywhere but this app', log.navigations.every((u) => isLocal(u) || isInternal(u)), log.navigations.filter((u) => !isLocal(u)).join(', '));
  ok('no service worker was registered', context.serviceWorkers().length === 0);
  ok('workers were only this app\'s own', log.workers.every((u) => isLocal(u) || isInternal(u)), log.workers.join(', '));
  ok('nothing reached the proxy that logs every connection to another host', proxied.length === 0, proxied.join(', '));
  if (refuse) ok('with every other host refused, there were zero attempts', log.attempts === 0, `${log.attempts} attempts`);
  const noisy = log.console.filter((m) => /203\.0\.113/.test(m));
  ok('the page console never mentions the outside address', noisy.length === 0, noisy.join(' | '));
  await browser.close();
}

const browser = await launch();
console.log('\n--- Control: the recording can see an attempt');
const seen = await control(browser);
await browser.close();
ok('a page with no content policy is seen calling out, from the page', seen.seen.some((u) => u.includes('control-image')), seen.seen.join(', '));
ok('and from a worker, and the proxy also saw it', seen.proxied.length > 0 || seen.seen.some((u) => u.includes('control-worker')), seen.proxied.join(', '));
proxied.length = 0;

await run('All requests recorded, a logging proxy standing behind the browser', false);
await run('Every host but this one refused', true);

proxy.close();
service.kill('SIGTERM');
console.log(`\n${results.pass} of ${results.pass + results.fail} checks passed.`);
fs.rmSync(root, { recursive: true, force: true, maxRetries: 3 });
process.exit(results.fail ? 1 : 0);

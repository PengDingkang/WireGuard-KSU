// Browser regression test for the offline WebUI.
// Uses synthetic placeholder data only. Skipped when Chromium is unavailable,
// unless WGKSU_REQUIRE_CHROMIUM=1 is set. CHROMIUM selects the executable and
// WGKSU_WEBROOT can point at an alternate copy of webroot for A/B checks.
import http from 'node:http';
import vm from 'node:vm';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const webroot = process.env.WGKSU_WEBROOT
  ? path.resolve(process.env.WGKSU_WEBROOT)
  : path.join(repo, 'webroot');
const mockSource = fs.readFileSync(
  path.join(repo, 'tests/helpers/mock-ksu-webui.js'),
  'utf8'
);

const chromium = process.env.CHROMIUM || 'chromium';
const requireChromium = /^(1|true|yes|on)$/i.test(
  String(process.env.WGKSU_REQUIRE_CHROMIUM || '').trim()
);
const probe = spawnSync(chromium, ['--version'], { stdio: 'ignore' });
if (probe.error || probe.status !== 0) {
  if (requireChromium) {
    const reason = probe.error ? probe.error.message : `exit status ${probe.status}`;
    console.error(
      `ERROR: Chromium is required (WGKSU_REQUIRE_CHROMIUM=1) but '${chromium}' is unavailable (${reason}). ` +
        'Set CHROMIUM to a Chromium/Chrome executable.'
    );
    process.exit(1);
  }
  console.log(`SKIP: ${chromium} not found; WebUI runtime checks were not run`);
  process.exit(0);
}

const mime = {
  '.html': 'text/html; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8'
};
const server = http.createServer((req, res) => {
  const urlPath = (req.url || '/').split('?')[0];
  if (urlPath === '/favicon.ico') {
    res.writeHead(204);
    res.end();
    return;
  }
  const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
  const file = path.resolve(webroot, rel);
  if (!file.startsWith(webroot + path.sep) && file !== path.join(webroot, 'index.html')) {
    res.writeHead(403);
    res.end();
    return;
  }
  if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
    res.writeHead(404);
    res.end('Not found');
    return;
  }
  res.writeHead(200, {
    'Content-Type': mime[path.extname(file)] || 'application/octet-stream',
    'Cache-Control': 'no-store'
  });
  fs.createReadStream(file).pipe(res);
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const baseUrl = `http://127.0.0.1:${server.address().port}/`;

const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wgksu-webui-runtime-'));
const chrome = spawn(
  chromium,
  [
    '--headless=new',
    '--no-sandbox',
    '--disable-gpu',
    '--disable-dev-shm-usage',
    '--disable-background-networking',
    '--no-first-run',
    '--remote-debugging-port=0',
    '--remote-debugging-address=127.0.0.1',
    `--user-data-dir=${userDataDir}`,
    'about:blank'
  ],
  { stdio: 'ignore' }
);
process.on('exit', () => {
  try {
    chrome.kill('SIGKILL');
  } catch {}
});

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const activePortFile = path.join(userDataDir, 'DevToolsActivePort');
let debugPort = 0;
for (let i = 0; i < 100 && !debugPort; i++) {
  try {
    const lines = fs.readFileSync(activePortFile, 'utf8').trim().split(/\r?\n/);
    const parsed = Number(lines[0]);
    if (Number.isInteger(parsed) && parsed > 0) debugPort = parsed;
  } catch {}
  if (!debugPort) await sleep(120);
}
if (!debugPort) {
  chrome.kill('SIGKILL');
  server.close();
  throw new Error(`Chromium did not publish ${activePortFile}`);
}

// Create and attach to a target owned by this test only; never pick an
// arbitrary page from /json/list.
let ownTarget = null;
for (let i = 0; i < 50 && !ownTarget; i++) {
  try {
    const res = await fetch(`http://127.0.0.1:${debugPort}/json/new?about:blank`, {
      method: 'PUT'
    });
    if (res.ok) {
      const info = await res.json();
      if (info && info.id && info.webSocketDebuggerUrl) ownTarget = info;
    }
  } catch {}
  if (!ownTarget) await sleep(120);
}
if (!ownTarget) {
  chrome.kill('SIGKILL');
  server.close();
  throw new Error('Chromium did not create an owned test target');
}
const wsUrl = ownTarget.webSocketDebuggerUrl;

const ws = new WebSocket(wsUrl);
await new Promise((resolve, reject) => {
  ws.onopen = resolve;
  ws.onerror = reject;
});
let seq = 1;
const pending = new Map();
const consoleErrors = [];
const exceptions = [];
const logErrors = [];
ws.onmessage = (ev) => {
  const msg = JSON.parse(ev.data);
  if (msg.id && pending.has(msg.id)) {
    const p = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) p.reject(new Error(JSON.stringify(msg.error)));
    else p.resolve(msg.result);
    return;
  }
  if (
    msg.method === 'Runtime.consoleAPICalled' &&
    (msg.params.type === 'error' || msg.params.type === 'warning')
  ) {
    consoleErrors.push(
      msg.params.args.map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 200)
    );
  } else if (msg.method === 'Runtime.exceptionThrown') {
    exceptions.push(
      String(
        msg.params.exceptionDetails?.exception?.description ||
          msg.params.exceptionDetails?.text ||
          'exception'
      ).slice(0, 200)
    );
  } else if (msg.method === 'Log.entryAdded' && msg.params.entry.level === 'error') {
    logErrors.push(String(msg.params.entry.text || '').slice(0, 200));
  }
};
ws.onclose = () => {
  for (const p of pending.values()) p.reject(new Error('CDP WebSocket closed'));
  pending.clear();
};
function cdp(method, params = {}, timeoutMs = 20000) {
  const id = seq++;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`CDP timeout: ${method}`));
    }, timeoutMs);
    pending.set(id, {
      resolve: (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      reject: (err) => {
        clearTimeout(timer);
        reject(err);
      }
    });
    try {
      ws.send(JSON.stringify({ id, method, params }));
    } catch (err) {
      clearTimeout(timer);
      pending.delete(id);
      reject(err);
    }
  });
}
async function evalJS(expression) {
  const result = await cdp('Runtime.evaluate', {
    expression,
    awaitPromise: true,
    returnByValue: true
  });
  if (result.exceptionDetails) {
    throw new Error(
      'evaluate failed: ' +
        String(
          result.exceptionDetails.exception?.description ||
            result.exceptionDetails.text ||
            'unknown'
        ).slice(0, 200)
    );
  }
  return result.result.value;
}
async function waitFor(expression, timeoutMs = 7000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      if (await evalJS(expression)) return true;
    } catch {}
    await sleep(60);
  }
  throw new Error('waitFor timed out: ' + expression.slice(0, 100));
}

const passed = [];
const failed = [];
function check(name, condition, detail = '') {
  if (condition) passed.push(name);
  else failed.push({ name, detail: String(detail).slice(0, 240) });
}
async function step(name, fn) {
  try {
    const result = await fn();
    if (typeof result === 'string') check(name, false, result);
    else check(name, result !== false, '');
    return result;
  } catch (err) {
    check(name, false, err?.message || String(err));
    return false;
  }
}

await cdp('Page.enable');
await cdp('Page.bringToFront');
await cdp('Runtime.enable');
await cdp('Log.enable');
const timerTraceSource = `(() => {
  const originalSetTimeout = window.setTimeout.bind(window);
  const originalClearTimeout = window.clearTimeout.bind(window);
  window.__WGKSU_TIMER_TRACE__ = [];
  window.setTimeout = function(callback, delay, ...args) {
    let record = null;
    if (Number(delay) >= 29000) {
      record = {
        delay: Number(delay),
        scheduledDate: Date.now(),
        scheduledPerf: performance.now(),
        firedDate: null,
        firedPerf: null,
        clearedDate: null,
        clearedPerf: null
      };
      window.__WGKSU_TIMER_TRACE__.push(record);
    }
    const wrapped = typeof callback === 'function'
      ? function(...innerArgs) {
          if (record) {
            record.firedDate = Date.now();
            record.firedPerf = performance.now();
          }
          return callback.apply(this, innerArgs);
        }
      : callback;
    const id = originalSetTimeout(wrapped, delay, ...args);
    if (record) record.id = id;
    return id;
  };
  window.clearTimeout = function(id) {
    const record = window.__WGKSU_TIMER_TRACE__.find((entry) => entry.id === id);
    if (record && record.firedDate === null && record.clearedDate === null) {
      record.clearedDate = Date.now();
      record.clearedPerf = performance.now();
    }
    return originalClearTimeout(id);
  };
})();`;
await cdp('Page.addScriptToEvaluateOnNewDocument', { source: timerTraceSource });
await cdp('Page.addScriptToEvaluateOnNewDocument', { source: mockSource });
await cdp('Emulation.setDeviceMetricsOverride', {
  width: 360,
  height: 800,
  deviceScaleFactor: 2,
  mobile: true
});

async function navigate() {
  await cdp('Page.navigate', { url: baseUrl });
  await waitFor(
    `Boolean(window.__MOCK_STATE__ && document.querySelector('#overviewBody .hero-name') && document.getElementById('redactionToggle'))`,
    9000
  );
  await sleep(180);
}
async function setViewport(width, height, mobile = true) {
  await cdp('Emulation.setDeviceMetricsOverride', {
    width,
    height,
    deviceScaleFactor: mobile ? 2 : 1,
    mobile
  });
  await sleep(100);
}
async function openSettings() {
  await evalJS(
    `(() => { if (!document.getElementById('settingsModal').classList.contains('open')) document.getElementById('openSettingsBtn').click(); })()`
  );
  await waitFor(`document.getElementById('settingsModal').classList.contains('open')`);
  await evalJS(
    `(() => { const modal = document.querySelector('#settingsModal .modal'); if (modal) modal.scrollTop = 0; })()`
  );
  await sleep(90);
}
async function closeSettings() {
  await evalJS(
    `(() => { if (document.getElementById('settingsModal').classList.contains('open')) document.getElementById('closeSettingsBtn').click(); })()`
  );
  await waitFor(`!document.getElementById('settingsModal').classList.contains('open')`);
  await sleep(90);
}
async function setPersistentRedaction(on) {
  await openSettings();
  const checked = await evalJS(`document.getElementById('redactionToggle').checked`);
  if (checked !== Boolean(on)) {
    await evalJS(`document.getElementById('redactionToggle').click()`);
  }
  await waitFor(
    `document.getElementById('redactionToggle').checked === ${Boolean(on)} && localStorage.getItem('wgksu_redact') === '${on ? '1' : '0'}'`
  );
  await closeSettings();
}
async function setLang(loc) {
  await openSettings();
  await evalJS(`document.querySelector('[data-lang-val="${loc}"]').click()`);
  await waitFor(`document.documentElement.lang === '${loc}'`, 5000);
  await sleep(120);
  await closeSettings();
}
async function goTab(tab, mobile = true) {
  const selector = mobile
    ? `.bnav-btn[data-tab="${tab}"]`
    : `.desktop-tab[data-tab="${tab}"]`;
  await evalJS(`document.querySelector('${selector}').click()`);
  await waitFor(
    `document.getElementById('panel-${tab}').classList.contains('active')`,
    4000
  );
  await sleep(140);
}
async function goLogTab(tab) {
  await evalJS(`document.querySelector('#logSubTabs [data-logtab="${tab}"]').click()`);
  await waitFor(
    `document.querySelector('#logSubTabs [data-logtab="${tab}"]').getAttribute('aria-selected') === 'true'`,
    4000
  );
  await sleep(140);
}
// Leaves the editor and confirms the question asked for unsaved edits.
const DISCARD_EDITOR_JS = `(() => {
  if (document.getElementById('configEditWrap').style.display === 'none') return;
  document.getElementById('cancelEditBtn').click();
  if (document.getElementById('discardModal').classList.contains('open')) document.getElementById('modalDiscardConfirm').click();
})()`;
async function cancelDirtyEditor() {
  await clickReal('#cancelEditBtn');
  await waitFor(`document.getElementById('discardModal').classList.contains('open')`);
  await clickReal('#modalDiscardConfirm');
}
async function clickReal(selector, settleMs = 40) {
  const info = await evalJS(`(() => {
    const el = document.querySelector(${JSON.stringify(selector)});
    if (!el) return { ok: false, reason: 'missing' };
    el.scrollIntoView({ block: el.closest('.topbar') ? 'nearest' : 'center', inline: 'nearest' });
    const r = el.getBoundingClientRect();
    const x = r.left + r.width / 2;
    const y = r.top + r.height / 2;
    const hit = document.elementFromPoint(x, y);
    return {
      ok: !el.disabled && r.width > 0 && r.height > 0 &&
        x >= 0 && y >= 0 && x < window.innerWidth && y < window.innerHeight &&
        Boolean(hit && (hit === el || el.contains(hit))),
      disabled: Boolean(el.disabled),
      x, y,
      hit: hit ? (hit.id || hit.tagName) : null
    };
  })()`);
  if (!info.ok) throw new Error(`clickReal failed for ${selector}: ${JSON.stringify(info)}`);
  await cdp('Input.dispatchMouseEvent', {
    type: 'mousePressed', x: info.x, y: info.y, button: 'left', buttons: 1, clickCount: 1
  });
  await cdp('Input.dispatchMouseEvent', {
    type: 'mouseReleased', x: info.x, y: info.y, button: 'left', buttons: 0, clickCount: 1
  });
  if (settleMs > 0) await sleep(settleMs);
}
async function ensureMasked() {
  const checked = await evalJS(`document.getElementById('redactionToggle').checked`);
  if (!checked) await setPersistentRedaction(true);
  await evalJS(
    `(() => { const b = document.getElementById('tempRevealBtn'); if (!b.disabled && b.getAttribute('aria-pressed') === 'true') b.click(); })()`
  );
  await sleep(80);
}

await navigate();

const K = await evalJS('window.__MOCK_K__');
const S = await evalJS('window.__MOCK_S__');
const WG1_PRIV = await evalJS('window.__MOCK_STATE__.wg1Priv');
const confField = (text, key) => {
  const m = String(text || '').match(new RegExp('^' + key + '\\s*=\\s*(.+)$', 'm'));
  return m ? m[1].trim() : '';
};
const WG1_CONF_PRIV = confField(
  await evalJS(`window.__MOCK_STATE__.files['/data/adb/wireguard/wg1.conf']`),
  'PrivateKey'
);

const sensitivePairs = [
  ['ifacePriv', K.ifacePriv],
  ['ifacePub', K.ifacePub],
  ['peer1Pub', K.peer1Pub],
  ['peer1Psk', K.peer1Psk],
  ['peer2Pub', K.peer2Pub],
  ['peer3Pub', K.peer3Pub],
  ['wg1Priv', WG1_PRIV],
  ['genPriv', K.genPriv],
  ['genPub', K.genPub],
  ['editedPriv', K.editedPriv],
  ['injectedPsk', K.injectedPsK],
  ['domain1', S.domain1],
  ['domain2', S.domain2],
  ['domain3', S.domain3],
  ['fullIpv6', S.fullIpv6],
  ['endpoint1', S.domain1 + ':51837'],
  ['endpoint2', S.endpoint2 + ':51999'],
  ['endpoint2Ip', S.endpoint2],
  ['endpoint6', '[' + S.endpoint6 + ']:51823'],
  ['endpoint6Host', S.endpoint6],
  ['dns4', S.dns4],
  ['dns6', S.dns6],
  ['dnsExtra', S.dnsExtra],
  ['ssidNow', S.ssidNow],
  ['ssidHome', S.ssidHome],
  ['ssidOffice', S.ssidOffice],
  ['ssidSaved', S.ssidSaved],
  ['ssidManual', S.ssidManual],
  ['ssidLogOnly', S.ssidLogOnly],
  ['wg1ConfPriv', WG1_CONF_PRIV]
];

async function leakLabels(scope = 'document') {
  return evalJS(`(() => {
    const pairs = ${JSON.stringify(sensitivePairs)};
    const root = ${scope === 'document' ? 'document.documentElement' : `document.getElementById(${JSON.stringify(scope)})`};
    if (!root) return ['missing-scope'];
    const html = root.innerHTML || '';
    const text = root.innerText || root.textContent || '';
    const fields = [...root.querySelectorAll('input:not([type="checkbox"]):not([type="radio"]), textarea, select')];
    if (typeof root.value === 'string' && !fields.includes(root)) fields.push(root);
    const values = fields.map((el) => String(el.value || '')).join('\\n');
    const attrs = [...root.querySelectorAll('*')]
      .flatMap((el) => [...el.attributes].map((a) => a.value))
      .join('\\n');
    return pairs
      .filter(([, value]) => value && (html.includes(value) || text.includes(value) || attrs.includes(value) || values.includes(value)))
      .map(([label]) => label);
  })()`);
}

async function allContainerState() {
  return evalJS(`(() => {
    const pairs = ${JSON.stringify(sensitivePairs)};
    const ids = ['overviewBody', 'autoBody', 'configView', 'keyResult', 'logPanelDiag', 'runtimeLogBox', 'dnsLogBox'];
    return ids.map((id) => {
      const el = document.getElementById(id);
      if (!el) return { id, missing: true, leaks: [], empty: true, textLength: 0, hasMask: false };
      const html = el.innerHTML || '';
      const text = el.innerText || el.textContent || '';
      const fields = [...el.querySelectorAll('input:not([type="checkbox"]):not([type="radio"]), textarea, select')];
      const values = fields.map((field) => String(field.value || '')).join('\\n');
      const attrs = [...el.querySelectorAll('*')]
        .flatMap((child) => [...child.attributes].map((a) => a.value))
        .join('\\n');
      const leaks = pairs
        .filter(([, value]) => value && (html.includes(value) || text.includes(value) || attrs.includes(value) || values.includes(value)))
        .map(([label]) => label);
      return {
        id,
        missing: false,
        leaks,
        empty: html.trim() === '',
        textLength: text.trim().length,
        hasMask: text.includes('•')
      };
    });
  })()`);
}

async function checkNoLeaks(name, scope = 'document') {
  const labels = await leakLabels(scope);
  check(name, labels.length === 0, labels.join(','));
}

async function layoutInfo(label) {
  return evalJS(`(() => {
    const visible = (el) => {
      const cs = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden';
    };
    const outside = [...document.querySelectorAll('body *')]
      .filter((el) => {
        if (!visible(el) || el.closest('.iface-bar')) return false;
        if (el.closest('.backdrop') && !el.closest('.backdrop.open')) return false;
        const r = el.getBoundingClientRect();
        return r.left < -1 || r.right > window.innerWidth + 1;
      })
      .slice(0, 6)
      .map((el) => (el.id ? '#' + el.id : el.tagName + '.' + String(el.className).split(' ')[0]));
    const targets = [...document.querySelectorAll('button, .switch, input[type="checkbox"], .radio-opt')]
      .filter((el) => visible(el) && (!el.closest('.backdrop') || el.closest('.backdrop.open')));
    const small = targets
      .map((el) => {
        const r = el.getBoundingClientRect();
        return { id: el.id || el.tagName, w: Math.round(r.width), h: Math.round(r.height) };
      })
      .filter((x) => x.h < 44 || x.w < 40)
      .slice(0, 6);
    return {
      label: ${JSON.stringify(label)},
      innerWidth: window.innerWidth,
      scrollWidth: document.documentElement.scrollWidth,
      overflowX: document.documentElement.scrollWidth > window.innerWidth + 1,
      outside,
      small
    };
  })()`);
}
async function checkLayout(label) {
  const info = await layoutInfo(label);
  check(
    'layout:' + label,
    !info.overflowX && info.outside.length === 0 && info.small.length === 0,
    JSON.stringify({ overflowX: info.overflowX, outside: info.outside, small: info.small })
  );
}

// 1. Default state: masking on, no persistent write, readable status/traffic.
await setLang('en');
await step('default-masked-state', async () => {
  const info = await evalJS(`(() => {
    const toggle = document.getElementById('redactionToggle');
    return {
      checked: toggle.checked,
      role: toggle.getAttribute('role'),
      ariaChecked: toggle.getAttribute('aria-checked'),
      inSettings: Boolean(toggle.closest('#settingsModal')),
      topbarHasPersistentSwitch: Boolean(document.querySelector('header.topbar input[type="checkbox"]')),
      tempDisabled: document.getElementById('tempRevealBtn').disabled,
      mode: document.documentElement.dataset.redaction,
      stored: localStorage.getItem('wgksu_redact'),
      rx: document.getElementById('liveRx')?.textContent || '',
      tx: document.getElementById('liveTx')?.textContent || '',
      xfer: document.getElementById('peerXfer_0')?.textContent || '',
      status: document.getElementById('heroStatusTag')?.textContent || ''
    };
  })()`);
  const labels = await leakLabels();
  return (
    info.checked === true &&
    info.role === 'switch' &&
    info.ariaChecked === 'true' &&
    info.inSettings &&
    !info.topbarHasPersistentSwitch &&
    info.tempDisabled === false &&
    info.mode === 'masked' &&
    info.stored === null &&
    labels.length === 0 &&
    Boolean(info.rx && info.tx) &&
    !info.rx.includes('•') &&
    !info.tx.includes('•') &&
    !info.xfer.includes('•') &&
    info.status.includes('Running')
  );
});

await step('masked-all-tabs-and-logs', async () => {
  const leaks = [];
  for (const [name, fn] of [
    ['auto', async () => goTab('auto')],
    ['config', async () => goTab('config')],
    ['logs-diag', async () => { await goTab('logs'); await goLogTab('diag'); }],
    ['logs-runtime', async () => goLogTab('runtime')],
    ['logs-dns', async () => goLogTab('dns')]
  ]) {
    await fn();
    const labels = await leakLabels();
    if (labels.length) leaks.push(`${name}:${labels.join(',')}`);
  }
  await goTab('config');
  const configInfo = await evalJS(`({
    text: document.getElementById('configView').innerText,
    hasMask: document.getElementById('configView').innerText.includes('•')
  })`);
  await goTab('logs');
  await goLogTab('runtime');
  const runtimeInfo = await evalJS(`document.getElementById('runtimeLogBox').innerText`);
  await goLogTab('dns');
  const dnsInfo = await evalJS(`document.getElementById('dnsLogBox').innerText`);
  await goTab('overview');
  return (
    leaks.length === 0 &&
    configInfo.hasMask &&
    configInfo.text.includes('MTU = 1420') &&
    configInfo.text.includes('PersistentKeepalive = 25') &&
    runtimeInfo.includes('Interface wg0 is up') &&
    runtimeInfo.includes('Traffic summary bytes=123456') &&
    runtimeInfo.includes('10:00:01') &&
    runtimeInfo.includes('•') &&
    dnsInfo.includes('10:00:05') &&
    dnsInfo.includes('•')
  );
});

// 2. Masked copy is guarded; temporary reveal is memory-only.
await step('masked-config-copy-does-not-leak-keys', async () => {
  await goTab('config');
  await evalJS(`window.__COPIED__ = []`);
  await evalJS(`document.getElementById('copyConfigBtn').click()`);
  await sleep(120);
  const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  await goTab('overview');
  return copied.includes('•') && !copied.includes(K.ifacePriv) && !copied.includes(K.peer1Psk);
});

await step('temporary-reveal-scope-and-reset', async () => {
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealed = await evalJS(`({
    text: document.getElementById('overviewBody').innerText,
    html: document.getElementById('overviewBody').innerHTML,
    toggleChecked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
  })`);
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const hiddenLabels = await leakLabels('overviewBody');

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await openSettings();
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const afterOpen = await leakLabels('overviewBody');
  await closeSettings();

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await navigate();
  const afterReload = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    checked: document.getElementById('redactionToggle').checked,
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
  })`);
  const reloadLabels = await leakLabels('overviewBody');
  return (
    revealed.toggleChecked === true &&
    revealed.stored === null &&
    revealed.pressed === 'true' &&
    revealed.text.includes(S.domain1) &&
    revealed.text.includes(S.ip4) &&
    revealed.html.includes(K.ifacePub) &&
    hiddenLabels.length === 0 &&
    afterOpen.length === 0 &&
    afterReload.mode === 'masked' &&
    afterReload.checked === true &&
    afterReload.pressed === 'false' &&
    reloadLabels.length === 0
  );
});

// 3. Persistent preference: explicit off survives reload; temporary state does not.
await step('settings-persistent-off-survives-reload', async () => {
  await openSettings();
  await evalJS(
    `document.getElementById('redactionToggle').scrollIntoView({ block: 'center' })`
  );
  await sleep(80);
  const visible = await evalJS(`(() => {
    const r = document.getElementById('redactionToggle').getBoundingClientRect();
    const m = document.querySelector('#settingsModal .modal').getBoundingClientRect();
    return r.width >= 40 && r.height >= 44 && r.top >= m.top && r.bottom <= m.bottom;
  })()`);
  await evalJS(`document.getElementById('redactionToggle').focus()`);
  await cdp('Input.dispatchKeyEvent', {
    type: 'keyDown',
    key: ' ',
    code: 'Space',
    windowsVirtualKeyCode: 32
  });
  await cdp('Input.dispatchKeyEvent', {
    type: 'keyUp',
    key: ' ',
    code: 'Space',
    windowsVirtualKeyCode: 32
  });
  await waitFor(
    `document.getElementById('redactionToggle').checked === false && localStorage.getItem('wgksu_redact') === '0'`
  );
  const offModal = await evalJS(`({
    notice: document.getElementById('redactOffNotice').textContent,
    noticeShown: getComputedStyle(document.getElementById('redactOffNotice')).display !== 'none',
    tempDisabled: document.getElementById('tempRevealBtn').disabled,
    ariaChecked: document.getElementById('redactionToggle').getAttribute('aria-checked')
  })`);
  await closeSettings();
  await waitFor(`document.documentElement.dataset.redaction === 'unmasked'`);
  const offText = await evalJS(`document.getElementById('overviewBody').innerText`);
  const offHtml = await evalJS(`document.getElementById('overviewBody').innerHTML`);
  await navigate();
  const afterReload = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction,
    tempDisabled: document.getElementById('tempRevealBtn').disabled,
    toast: document.getElementById('toast').textContent,
    text: document.getElementById('overviewBody').innerText,
    html: document.getElementById('overviewBody').innerHTML
  })`);
  await goTab('config');
  const configText = await evalJS(`document.getElementById('configView').innerText`);
  await goTab('overview');
  const bad = [];
  if (!visible) bad.push('toggle-visible');
  if (!offModal.noticeShown) bad.push('notice-hidden');
  if (!offModal.notice.toLowerCase().includes('plain text')) bad.push('notice-text');
  if (offModal.tempDisabled !== true) bad.push('temp-not-disabled');
  if (offModal.ariaChecked !== 'false') bad.push('aria-checked');
  if (!offText.includes(S.domain1)) bad.push('off-domain');
  if (!offText.includes(S.ip4)) bad.push('off-ip');
  if (!offHtml.includes(K.ifacePub)) bad.push('off-pub');
  if (afterReload.checked !== false) bad.push('reload-checked');
  if (afterReload.stored !== '0') bad.push('reload-stored');
  if (afterReload.mode !== 'unmasked') bad.push('reload-mode');
  if (afterReload.tempDisabled !== true) bad.push('reload-temp-disabled');
  if (afterReload.toast !== '') bad.push('reload-toast');
  if (!afterReload.text.includes(S.domain1)) bad.push('reload-domain');
  if (!afterReload.html.includes(K.ifacePub)) bad.push('reload-pub');
  if (!configText.includes(K.ifacePriv)) bad.push('config-priv');
  if (!configText.includes(K.peer1Psk)) bad.push('config-psk');
  return bad.length ? bad.join(',') : true;
});

await step('settings-reenable-persists-masking', async () => {
  await setPersistentRedaction(true);
  const on = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction
  })`);
  await navigate();
  const reloaded = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    mode: document.documentElement.dataset.redaction
  })`);
  const labels = await leakLabels();
  return (
    on.checked === true &&
    on.stored === '1' &&
    on.mode === 'masked' &&
    reloaded.checked === true &&
    reloaded.stored === '1' &&
    reloaded.mode === 'masked' &&
    labels.length === 0
  );
});

// 4. Storage failure / invalid values always fail closed.
await step('invalid-and-missing-storage-defaults-masked', async () => {
  await evalJS(`localStorage.setItem('wgksu_redact', 'garbage')`);
  await navigate();
  const invalid = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    raw: localStorage.getItem('wgksu_redact')
  })`);
  const invalidLabels = await leakLabels();
  await evalJS(`localStorage.removeItem('wgksu_redact')`);
  await navigate();
  const missing = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    raw: localStorage.getItem('wgksu_redact')
  })`);
  const missingLabels = await leakLabels();
  return (
    invalid.checked === true &&
    invalid.mode === 'masked' &&
    invalid.raw === 'garbage' &&
    invalidLabels.length === 0 &&
    missing.checked === true &&
    missing.mode === 'masked' &&
    missing.raw === null &&
    missingLabels.length === 0
  );
});

await step('storage-read-and-write-errors-fail-closed', async () => {
  await evalJS(`localStorage.setItem('wgksu_redact', '0')`);
  const injected = await cdp('Page.addScriptToEvaluateOnNewDocument', {
    source: `(() => {
      const proto = Storage.prototype;
      const original = proto.getItem;
      window.__wgksuOrigGetItem = original;
      proto.getItem = function(key) {
        if (key === 'wgksu_redact') throw new Error('synthetic storage read failure');
        return original.call(this, key);
      };
    })();`
  });
  await navigate();
  const readThrow = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    mode: document.documentElement.dataset.redaction,
    underlying: window.__wgksuOrigGetItem.call(localStorage, 'wgksu_redact')
  })`);
  const readLabels = await leakLabels();
  await evalJS(`Storage.prototype.getItem = window.__wgksuOrigGetItem; delete window.__wgksuOrigGetItem;`);
  await cdp('Page.removeScriptToEvaluateOnNewDocument', { identifier: injected.identifier });
  await evalJS(`localStorage.setItem('wgksu_redact', '1')`);
  await navigate();
  await openSettings();
  await evalJS(`(() => {
    const proto = Storage.prototype;
    window.__wgksuOrigSetItem = proto.setItem;
    proto.setItem = function(key, value) {
      if (key === 'wgksu_redact') throw new Error('synthetic storage write failure');
      return window.__wgksuOrigSetItem.call(this, key, value);
    };
  })()`);
  await evalJS(`document.getElementById('redactionToggle').click()`);
  await sleep(150);
  const writeThrow = await evalJS(`({
    checked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact'),
    toast: document.getElementById('toast').textContent
  })`);
  await evalJS(`Storage.prototype.setItem = window.__wgksuOrigSetItem; delete window.__wgksuOrigSetItem;`);
  await closeSettings();
  const after = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    stored: localStorage.getItem('wgksu_redact')
  })`);
  return (
    readThrow.checked === true &&
    readThrow.mode === 'masked' &&
    readThrow.underlying === '0' &&
    readLabels.length === 0 &&
    writeThrow.checked === true &&
    writeThrow.stored === '1' &&
    writeThrow.toast.toLowerCase().includes('local storage') &&
    after.mode === 'masked' &&
    after.stored === '1'
  );
});

// 5. Config preview vs real editor, mask-write guard, real save path.
await step('config-preview-editor-and-save-integrity', async () => {
  await ensureMasked();
  await goTab('config');
  await evalJS(`document.getElementById('toggleSecretBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealedConfig = await evalJS(`document.getElementById('configView').innerText`);
  await evalJS(`document.getElementById('editConfigBtn').click()`);
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  await sleep(100);
  const editState = await evalJS(`({
    mode: document.documentElement.dataset.redaction,
    value: document.getElementById('configEditor').value,
    bannerShown: getComputedStyle(document.getElementById('editorModeBanner')).display !== 'none',
    tempDisabled: document.getElementById('tempRevealBtn').disabled
  })`);
  const rawValue = editState.value;

  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ed.value.replace(/^PrivateKey[ \\t]*=.*$/m, 'PrivateKey = ••••••••••••');
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  await evalJS(`document.getElementById('saveConfigBtn').click()`);
  await sleep(250);
  const maskedTry = await evalJS(`({
    writes: window.__MOCK_STATE__.writeEvents.length,
    validation: document.getElementById('editorValidation').textContent,
    stillEditing: document.getElementById('configEditWrap').style.display !== 'none'
  })`);

  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ${JSON.stringify(rawValue)}
      .replace(${JSON.stringify(K.ifacePriv)}, ${JSON.stringify(K.editedPriv)})
      .replace(${JSON.stringify(S.domain1 + ':51837')}, '198.51.100.99:51820');
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  await evalJS(`document.getElementById('saveConfigBtn').click()`);
  await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBefore}`, 6000);
  await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`, 6000);
  await sleep(250);
  const saved = await evalJS(`(() => {
    const writes = window.__MOCK_STATE__.writeEvents;
    const last = writes[writes.length - 1];
    return {
      content: last ? last.content : '',
      preview: document.getElementById('configView').innerText,
      editorValue: document.getElementById('configEditor').value
    };
  })()`);
  await goTab('overview');
  return (
    revealedConfig.includes(K.ifacePriv) &&
    revealedConfig.includes(S.domain1) &&
    editState.mode === 'masked' &&
    editState.bannerShown &&
    editState.tempDisabled === true &&
    rawValue.includes(K.ifacePriv) &&
    rawValue.includes(K.peer1Psk) &&
    !rawValue.includes('•') &&
    maskedTry.writes === writesBefore &&
    maskedTry.stillEditing &&
    Boolean(maskedTry.validation) &&
    saved.content.includes(K.editedPriv) &&
    saved.content.includes('198.51.100.99:51820') &&
    !saved.content.includes('•') &&
    saved.preview.includes('•') &&
    !saved.preview.includes(K.editedPriv) &&
    !saved.preview.includes('198.51.100.99') &&
    saved.editorValue === ''
  );
});

await step('save-and-restart-writes-real-values-and-masks-preview', async () => {
  await goTab('config');
  await evalJS(`document.getElementById('editConfigBtn').click()`);
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ed.value.replace(/^PresharedKey[ \\t]*=.*$/m, 'PresharedKey = ' + ${JSON.stringify(K.injectedPsK)});
    ed.dispatchEvent(new Event('input', { bubbles: true }));
  })()`);
  await evalJS(`document.getElementById('saveRestartBtn').click()`);
  await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBefore}`, 6000);
  await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`, 6000);
  await sleep(250);
  const result = await evalJS(`(() => {
    const writes = window.__MOCK_STATE__.writeEvents;
    const last = writes[writes.length - 1];
    const restarted = window.__MOCK_STATE__.execCalls.some((c) => c.includes("restart 'wg0'"));
    return {
      content: last ? last.content : '',
      preview: document.getElementById('configView').innerText,
      restarted
    };
  })()`);
  await goTab('overview');
  return (
    result.content.includes(K.injectedPsK) &&
    !result.content.includes('•') &&
    result.preview.includes('•') &&
    !result.preview.includes(K.injectedPsK) &&
    result.restarted
  );
});

await step('config-edit-tab-switch-remasks-and-keeps-reveal-usable', async () => {
  await ensureMasked();
  await goTab('config');
  const wg0PrivNow = confField(
    await evalJS(`window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf']`),
    'PrivateKey'
  );
  const draftMarker = `WGKSU-UNSAVED-TAB-DRAFT-${Date.now()}`;
  const snapshot = () => evalJS(`({
    mode: document.documentElement.dataset.redaction,
    btnState: document.getElementById('tempRevealBtn').dataset.state,
    disabled: document.getElementById('tempRevealBtn').disabled,
    pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed'),
    text: document.getElementById('tempRevealBtn').textContent,
    editLabel: document.getElementById('editConfigBtn').textContent,
    editingShown: document.getElementById('configEditWrap').style.display !== 'none',
    previewShown: document.getElementById('configViewWrap').style.display !== 'none',
    editorValue: document.getElementById('configEditor').value,
    previewText: document.getElementById('configView').innerText
  })`);
  try {
    const initial = await snapshot();
    const initialLeaks = await leakLabels('configView');
    if (initial.mode !== 'masked' || initial.disabled || initial.pressed !== 'false' ||
        !initial.previewText.includes('•') || initialLeaks.length) {
      return `bad initial config state: ${JSON.stringify({ initial, initialLeaks })}`;
    }

    // Opening and leaving without edits must not create a draft prompt.
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    await goTab('overview');
    await goTab('config');
    const cleanLeave = await snapshot();
    if (cleanLeave.editLabel !== 'Edit Config' || cleanLeave.editingShown || cleanLeave.editorValue !== '') {
      return `unchanged editor produced a draft: ${JSON.stringify(cleanLeave)}`;
    }

    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    const revealedText = await evalJS(`document.getElementById('configView').innerText`);
    if (!revealedText.includes(wg0PrivNow)) return 'config temporary reveal did not reveal key';

    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const editing = await snapshot();
    if (editing.mode !== 'masked' || !editing.disabled || editing.pressed !== 'false' ||
        !editing.editorValue.includes(wg0PrivNow)) {
      return `bad active editor state: ${JSON.stringify(editing)}`;
    }

    const expectedDraft = await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${draftMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      return ed.value;
    })()`);
    await goTab('overview');
    const onOverview = await snapshot();
    const overviewLeaks = await leakLabels();
    const draftInDom = await evalJS(`document.documentElement.innerHTML.includes(${JSON.stringify(draftMarker)}) || document.getElementById('configEditor').value.includes(${JSON.stringify(draftMarker)})`);
    if (onOverview.mode !== 'masked' || onOverview.disabled || onOverview.pressed !== 'false' ||
        onOverview.btnState !== 'masked' || onOverview.editorValue !== '' ||
        onOverview.editingShown || !onOverview.previewShown ||
        overviewLeaks.length || draftInDom) {
      return `stale editor/reveal state after tab switch: ${JSON.stringify({ onOverview, overviewLeaks, draftInDom })}`;
    }

    // Real pointer click on the header control must reveal Overview after leaving edit mode.
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    const overviewRevealed = await leakLabels('overviewBody');
    if (!overviewRevealed.length) return 'temp reveal button did not reveal Overview after tab switch';

    await goTab('logs');
    const logsState = await snapshot();
    if (logsState.mode !== 'masked' || logsState.disabled || logsState.pressed !== 'false') {
      return `reveal not cleared on logs tab: ${JSON.stringify(logsState)}`;
    }
    await goTab('config');
    const returned = await snapshot();
    const returnedLeaks = await leakLabels('configView');
    if (returned.mode !== 'masked' || returned.disabled || returned.pressed !== 'false' ||
        returned.editingShown || !returned.previewText.includes('•') ||
        returned.previewText.includes(draftMarker) || returnedLeaks.length ||
        returned.editLabel !== 'Continue Editing') {
      return `config return not masked or draft marker missing: ${JSON.stringify({ returned, returnedLeaks })}`;
    }

    // Explicit Continue Editing resumes the memory-only draft; Cancel discards it.
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const resumed = await snapshot();
    const banner = await evalJS(`document.getElementById('editorModeBanner').textContent`);
    if (resumed.editorValue !== expectedDraft || !resumed.editorValue.includes(wg0PrivNow) ||
        !resumed.disabled || !/draft/i.test(banner)) {
      return `draft was not resumed safely: ${JSON.stringify({ resumed, banner })}`;
    }
    await cancelDirtyEditor();
    await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`);
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const freshEditor = await snapshot();
    const freshOk = (
      !freshEditor.editorValue.includes(draftMarker) &&
      freshEditor.editorValue.includes(wg0PrivNow)
    );
    return freshOk || `explicit cancel did not discard draft: ${JSON.stringify(freshEditor)}`;
  } finally {
    await evalJS(`(() => {
      ${DISCARD_EDITOR_JS};
    })()`);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('interface-switch-masks-immediately-and-keeps-drafts-per-interface', async () => {
  await ensureMasked();
  await goTab('config');
  await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
  const [wg0ConfSaved, wg1ConfSaved] = await evalJS(`[
    window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf'],
    window.__MOCK_STATE__.files['/data/adb/wireguard/wg1.conf']
  ]`);
  const wg0PrivNow = confField(wg0ConfSaved, 'PrivateKey');
  const wg1PrivNow = confField(wg1ConfSaved, 'PrivateKey');
  const draftMarker = `WGKSU-UNSAVED-IFACE-DRAFT-${Date.now()}`;
  const readState = () => evalJS(`(() => {
    const cv = document.getElementById('configView');
    return {
      mode: document.documentElement.dataset.redaction,
      disabled: document.getElementById('tempRevealBtn').disabled,
      pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed'),
      title: document.getElementById('configFileTitle').textContent,
      previewText: cv.innerText,
      editLabel: document.getElementById('editConfigBtn').textContent,
      editingShown: document.getElementById('configEditWrap').style.display !== 'none',
      editorValue: document.getElementById('configEditor').value
    };
  })()`);
  const noRawConfigKeys = (s) =>
    !s.previewText.includes(wg0PrivNow) && !s.previewText.includes(wg1PrivNow);
  try {
    // Preview reveal on wg0 must be cancelled before switching to wg1.
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    if (!(await evalJS(`document.getElementById('configView').innerText.includes(${JSON.stringify(wg0PrivNow)})`))) {
      return 'wg0 preview was not positively revealed before interface switch';
    }
    await clickReal('#ifaceBar [data-switch="wg1"]', 0);
    const immediateWg1 = await readState();
    const immediateLeaks = await leakLabels('configView');
    if (immediateWg1.mode !== 'masked' || immediateWg1.disabled || immediateWg1.pressed !== 'false' ||
        !noRawConfigKeys(immediateWg1) || immediateLeaks.length) {
      return `interface switch leaked synchronously: ${JSON.stringify({ immediateWg1, immediateLeaks })}`;
    }
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg1.conf' && document.getElementById('configView').innerText.includes('•')`);
    const wg1Masked = await readState();
    if (wg1Masked.mode !== 'masked' || wg1Masked.disabled || wg1Masked.pressed !== 'false' ||
        !noRawConfigKeys(wg1Masked) || (await leakLabels('configView')).length) {
      return `wg1 preview not masked: ${JSON.stringify(wg1Masked)}`;
    }

    // Reveal wg1, then switch to wg1's real editor and dirty it.
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    if (!(await evalJS(`document.getElementById('configView').innerText.includes(${JSON.stringify(wg1PrivNow)})`))) {
      return 'wg1 temporary reveal failed';
    }
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const expectedWg1Draft = await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${draftMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      return ed.value;
    })()`);
    await clickReal('#ifaceBar [data-switch="wg0"]', 0);
    const immediateWg0 = await readState();
    if (immediateWg0.mode !== 'masked' || immediateWg0.disabled || immediateWg0.pressed !== 'false' ||
        immediateWg0.editorValue !== '' || immediateWg0.editingShown ||
        !noRawConfigKeys(immediateWg0) || (await leakLabels()).length) {
      return `switching away from dirty editor leaked: ${JSON.stringify(immediateWg0)}`;
    }
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
    const wg0Masked = await readState();
    if (wg0Masked.editLabel !== 'Edit Config' || wg0Masked.previewText.includes(draftMarker) ||
        !noRawConfigKeys(wg0Masked) || (await leakLabels('configView')).length) {
      return `draft leaked across interfaces or wg0 masked preview wrong: ${JSON.stringify(wg0Masked)}`;
    }
    const wg1UnchangedOnDisk = await evalJS(`window.__MOCK_STATE__.files['/data/adb/wireguard/wg1.conf'] === ${JSON.stringify(wg1ConfSaved)}`);
    if (!wg1UnchangedOnDisk) return 'switching interface wrote unsaved draft to file';

    // Create a second, different draft on wg0 so A/B coexist in memory.
    const wg0DraftMarker = `WGKSU-WG0-ONLY-DRAFT-${Date.now()}`;
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const expectedWg0Draft = await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${wg0DraftMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      return ed.value;
    })()`);
    await clickReal('#ifaceBar [data-switch="wg1"]');
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg1.conf' && document.getElementById('configView').innerText.includes('•')`);
    const backOnWg1 = await readState();
    if (backOnWg1.mode !== 'masked' || backOnWg1.disabled || backOnWg1.editingShown ||
        backOnWg1.editLabel !== 'Continue Editing' || backOnWg1.previewText.includes(draftMarker) ||
        backOnWg1.previewText.includes(wg0DraftMarker) || !noRawConfigKeys(backOnWg1)) {
      return `return to draft interface not masked by default: ${JSON.stringify(backOnWg1)}`;
    }
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const resumed = await readState();
    if (resumed.editorValue !== expectedWg1Draft || resumed.editorValue.includes(wg0DraftMarker)) {
      return 'interface-switch wg1 draft content mixed with wg0 draft';
    }
    await cancelDirtyEditor();
    await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`);
    const afterCancel = await readState();
    if (afterCancel.editLabel !== 'Edit Config' || afterCancel.editorValue !== '' ||
        afterCancel.previewText.includes(draftMarker) || afterCancel.disabled) {
      return `explicit cancel failed for wg1 draft: ${JSON.stringify(afterCancel)}`;
    }

    // Cancelling wg1's draft must leave wg0's independent draft intact.
    await clickReal('#ifaceBar [data-switch="wg0"]');
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
    const backOnWg0 = await readState();
    if (backOnWg0.editLabel !== 'Continue Editing' || backOnWg0.previewText.includes(wg0DraftMarker)) {
      return `wg1 cancel wrongly discarded wg0 draft: ${JSON.stringify(backOnWg0)}`;
    }
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const resumedWg0 = await readState();
    if (resumedWg0.editorValue !== expectedWg0Draft || resumedWg0.editorValue.includes(draftMarker)) {
      return 'wg0 draft was lost or mixed with wg1 draft';
    }
    await cancelDirtyEditor();
    await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`);
    const draftsInStorage = await evalJS(`Object.values(localStorage).some((v) => v.includes(${JSON.stringify(draftMarker)}) || v.includes(${JSON.stringify(wg0DraftMarker)}))`);
    if (draftsInStorage || (await readState()).editLabel !== 'Edit Config') {
      return 'drafts leaked to localStorage or remained after cancel';
    }

    // Also cover Overview reveal -> interface pill switch with no plaintext window.
    await goTab('overview');
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    if (!(await leakLabels('overviewBody')).length) return 'overview positive reveal missing';
    await clickReal('#ifaceBar [data-switch="wg1"]', 0);
    const immediateOverview = await evalJS(`({
      mode: document.documentElement.dataset.redaction,
      disabled: document.getElementById('tempRevealBtn').disabled,
      pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
    })`);
    const immediateOverviewLeaks = await leakLabels('overviewBody');
    if (immediateOverview.mode !== 'masked' || immediateOverview.disabled ||
        immediateOverview.pressed !== 'false' || immediateOverviewLeaks.length) {
      return `overview interface switch leaked: ${JSON.stringify({ immediateOverview, immediateOverviewLeaks })}`;
    }
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg1'`);
    return (await leakLabels('overviewBody')).length === 0;
  } finally {
    await evalJS(`(() => {
      ${DISCARD_EDITOR_JS};
    })()`);
    if (await evalJS(`document.querySelector('#ifaceBar [data-switch="wg0"]')?.getAttribute('aria-selected') !== 'true'`)) {
      await clickReal('#ifaceBar [data-switch="wg0"]', 60);
      await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg0' || document.getElementById('configFileTitle').textContent === 'wg0.conf'`);
    }
    await goTab('overview');
    await ensureMasked();
  }
});

await step('draft-external-change-conflict-keeps-draft-and-warns', async () => {
  await ensureMasked();
  await goTab('config');
  await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
  const confPath = '/data/adb/wireguard/wg0.conf';
  const originalConf = await evalJS(`window.__MOCK_STATE__.files[${JSON.stringify(confPath)}]`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  const draftMarker = `WGKSU-CONFLICT-DRAFT-${Date.now()}`;
  try {
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const expectedDraft = await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${draftMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      return ed.value;
    })()`);
    await goTab('overview');

    // Simulate another writer changing the file on disk, then sync snapshot.
    await evalJS(`window.__MOCK_STATE__.files[${JSON.stringify(confPath)}] = ${JSON.stringify(originalConf + '\n# external disk change\n')}`);
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await sleep(250);
    await goTab('config');
    const preview = await evalJS(`({
      label: document.getElementById('editConfigBtn').textContent,
      banner: document.getElementById('configPreviewBanner').textContent,
      text: document.getElementById('configView').innerText,
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      mode: document.documentElement.dataset.redaction
    })`);
    if (preview.label !== 'Continue Editing' || !/changed elsewhere/i.test(preview.banner) ||
        preview.editing || preview.mode !== 'masked' || preview.text.includes(draftMarker) ||
        !preview.text.includes('•') || (await leakLabels('configView')).length ||
        (await evalJS(`window.__MOCK_STATE__.writeEvents.length`)) !== writesBefore) {
      return `external conflict not surfaced safely in preview: ${JSON.stringify(preview)}`;
    }

    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const resumed = await evalJS(`({
      value: document.getElementById('configEditor').value,
      banner: document.getElementById('editorModeBanner').textContent,
      writes: window.__MOCK_STATE__.writeEvents.length
    })`);
    if (resumed.value !== expectedDraft || !/changed elsewhere/i.test(resumed.banner) ||
        resumed.writes !== writesBefore) {
      return `conflict resume overwrote draft or wrote silently: ${JSON.stringify(resumed)}`;
    }
    await cancelDirtyEditor();
    await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`);
    return (await evalJS(`document.getElementById('editConfigBtn').textContent`)) === 'Edit Config';
  } finally {
    await evalJS(`window.__MOCK_STATE__.files[${JSON.stringify(confPath)}] = ${JSON.stringify(originalConf)}`);
    await evalJS(`(() => {
      ${DISCARD_EDITOR_JS};
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('config-save-failure-retains-draft-and-success-clears-it', async () => {
  await ensureMasked();
  await goTab('config');
  await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
  const confPath = '/data/adb/wireguard/wg0.conf';
  const originalConf = await evalJS(`window.__MOCK_STATE__.files[${JSON.stringify(confPath)}]`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  const draftMarker = `WGKSU-FAILED-SAVE-${Date.now()}`;
  try {
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    // Include non-ASCII input and save before the 150ms input debounce fires.
    const expectedDraft = await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${draftMarker}\\n中';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      window.__MOCK_STATE__.failNext = {
        match: "cat > '/data/adb/wireguard/wg0.conf'",
        errno: 1,
        stderr: 'synthetic disk full'
      };
      document.getElementById('saveConfigBtn').click();
      return ed.value;
    })()`);
    await waitFor(`window.__MOCK_STATE__.failNext === null`, 4000);
    await waitFor(`!document.getElementById('configEditor').readOnly && !document.getElementById('saveConfigBtn').disabled`, 4000);
    const failed = await evalJS(`({
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      value: document.getElementById('configEditor').value,
      disk: window.__MOCK_STATE__.files[${JSON.stringify(confPath)}],
      writes: window.__MOCK_STATE__.writeEvents.length
    })`);
    if (!failed.editing || failed.value !== expectedDraft || failed.disk !== originalConf || failed.writes !== writesBefore) {
      return `failed save lost draft/editor state or wrote file: ${JSON.stringify(failed)}`;
    }

    // Suspend after the failure and resume: the failed draft must survive too.
    await goTab('overview');
    await goTab('config');
    if ((await evalJS(`document.getElementById('editConfigBtn').textContent`)) !== 'Continue Editing') {
      return 'failed save draft not available after tab switch';
    }
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    if ((await evalJS(`document.getElementById('configEditor').value`)) !== expectedDraft) {
      return 'failed save draft changed on resume';
    }

    // Retry succeeds and clears both the active editor and stored draft.
    await evalJS(`document.getElementById('saveConfigBtn').click()`);
    await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBefore}`, 5000);
    await waitFor(`document.getElementById('configEditWrap').style.display === 'none'`, 5000);
    await sleep(250);
    const saved = await evalJS(`({
      label: document.getElementById('editConfigBtn').textContent,
      value: document.getElementById('configEditor').value,
      preview: document.getElementById('configView').innerText,
      hasMask: document.getElementById('configView').innerText.includes('•')
    })`);
    return (
      saved.label === 'Edit Config' &&
      saved.value === '' &&
      saved.preview.includes(draftMarker) &&
      saved.hasMask &&
      (await leakLabels('configView')).length === 0
    ) || `successful retry left stale draft or unmasked preview: ${JSON.stringify(saved)}`;
  } finally {
    await evalJS(`window.__MOCK_STATE__.files[${JSON.stringify(confPath)}] = ${JSON.stringify(originalConf)}`);
    await evalJS(`(() => {
      window.__MOCK_STATE__.failNext = null;
      ${DISCARD_EDITOR_JS};
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('config-save-inflight-navigation-keeps-target-and-no-stale-draft', async () => {
  await ensureMasked();
  await goTab('config');
  await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
  const wg0Path = '/data/adb/wireguard/wg0.conf';
  const wg1Path = '/data/adb/wireguard/wg1.conf';
  const [wg0Orig, wg1Orig] = await evalJS(`[window.__MOCK_STATE__.files[${JSON.stringify(wg0Path)}], window.__MOCK_STATE__.files[${JSON.stringify(wg1Path)}]]`);
  try {
    // 1) Navigation in the same task as Save (before nextPaint/write) aborts the
    // write, never targets B, and keeps A's unsaved draft in memory.
    const abortMarker = `WGKSU-ABORT-BEFORE-WRITE-${Date.now()}`;
    const writesBeforeAbort = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${abortMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      document.getElementById('saveConfigBtn').click();
      document.querySelector('#ifaceBar [data-switch="wg1"]').click();
    })()`);
    await sleep(300);
    const afterAbort = await evalJS(`({
      writes: window.__MOCK_STATE__.writeEvents.length,
      wg0Same: window.__MOCK_STATE__.files[${JSON.stringify(wg0Path)}] === ${JSON.stringify(wg0Orig)},
      wg1Same: window.__MOCK_STATE__.files[${JSON.stringify(wg1Path)}] === ${JSON.stringify(wg1Orig)},
      activeWg1: document.querySelector('#ifaceBar [data-switch="wg1"]')?.getAttribute('aria-selected') === 'true',
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      mode: document.documentElement.dataset.redaction
    })`);
    if (afterAbort.writes !== writesBeforeAbort || !afterAbort.wg0Same || !afterAbort.wg1Same ||
        !afterAbort.activeWg1 || afterAbort.editing || afterAbort.mode !== 'masked') {
      return `same-task navigation before write failed: ${JSON.stringify(afterAbort)}`;
    }
    await clickReal('#ifaceBar [data-switch="wg0"]');
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
    if ((await evalJS(`document.getElementById('editConfigBtn').textContent`)) !== 'Continue Editing') {
      return 'aborted pre-write save lost unsaved draft';
    }
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    const resumedAbort = await evalJS(`document.getElementById('configEditor').value`);
    await cancelDirtyEditor();
    if (!resumedAbort.includes(abortMarker)) return 'aborted pre-write draft content mismatch';

    // 2) Slow bridge callbacks during Save & Restart: navigating to wg1 config
    // stays on wg1 masked preview and never leaves A's saved draft behind.
    const inflightMarker = `WGKSU-INFLIGHT-RESTART-${Date.now()}`;
    const writesBeforeSlow = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
    const execStartSlow = await evalJS(`window.__MOCK_STATE__.execCalls.length`);
    await clickReal('#editConfigBtn');
    await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
    await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value += '\\n# ${inflightMarker}\\n';
      ed.dispatchEvent(new Event('input', { bubbles: true }));
      window.__WGKSU_ORIG_EXEC_FOR_TEST__ = window.ksu.exec;
      const orig = window.__WGKSU_ORIG_EXEC_FOR_TEST__;
      window.ksu.exec = (cmd, opts, cbName) => {
        const s = String(cmd || '');
        if (s.includes("cat > '/data/adb/wireguard/wg0.conf'") || s.includes("restart 'wg0'")) {
          const cb = window[cbName];
          window[cbName] = function(...args) {
            setTimeout(() => { if (typeof cb === 'function') cb.apply(this, args); }, 180);
          };
        }
        return orig(cmd, opts, cbName);
      };
      document.getElementById('saveRestartBtn').click();
    })()`);
    await waitFor(`window.__MOCK_STATE__.execCalls.slice(${execStartSlow}).some((c) => c.includes("cat > '/data/adb/wireguard/wg0.conf'"))`, 4000);
    await evalJS(`document.querySelector('#ifaceBar [data-switch="wg1"]').click()`);
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg1.conf' && document.getElementById('configView').innerText.includes('•')`);
    const duringRestart = await evalJS(`({
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      editorValue: document.getElementById('configEditor').value,
      editDisabled: document.getElementById('editConfigBtn').disabled,
      mode: document.documentElement.dataset.redaction
    })`);
    await evalJS(`document.getElementById('editConfigBtn').click()`);
    if (duringRestart.editing || duringRestart.editorValue !== '' || !duringRestart.editDisabled ||
        duringRestart.mode !== 'masked' ||
        (await evalJS(`document.getElementById('configEditWrap').style.display !== 'none'`))) {
      return `edit allowed or editor reopened during save/restart: ${JSON.stringify(duringRestart)}`;
    }

    await waitFor(`window.__MOCK_STATE__.writeEvents.length > ${writesBeforeSlow}`, 5000);
    await waitFor(`window.__MOCK_STATE__.execCalls.slice(${execStartSlow}).some((c) => c.includes("restart 'wg0'"))`, 5000);
    await waitFor(`!document.getElementById('editConfigBtn').disabled && document.getElementById('configFileTitle').textContent === 'wg1.conf' && document.getElementById('configView').innerText.includes('•')`, 6000);
    await sleep(120);
    const afterSlowWg1 = await evalJS(`({
      title: document.getElementById('configFileTitle').textContent,
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      editorValue: document.getElementById('configEditor').value,
      mode: document.documentElement.dataset.redaction,
      wg1Same: window.__MOCK_STATE__.files[${JSON.stringify(wg1Path)}] === ${JSON.stringify(wg1Orig)},
      wg0Saved: window.__MOCK_STATE__.files[${JSON.stringify(wg0Path)}].includes(${JSON.stringify(inflightMarker)})
    })`);
    if (afterSlowWg1.title !== 'wg1.conf' || afterSlowWg1.editing || afterSlowWg1.editorValue !== '' ||
        afterSlowWg1.mode !== 'masked' || !afterSlowWg1.wg1Same || !afterSlowWg1.wg0Saved) {
      return `slow save/restart altered wrong UI or target: ${JSON.stringify(afterSlowWg1)}`;
    }
    await clickReal('#ifaceBar [data-switch="wg0"]');
    await waitFor(`document.getElementById('configFileTitle').textContent === 'wg0.conf' && document.getElementById('configView').innerText.includes('•')`);
    return (
      (await evalJS(`document.getElementById('editConfigBtn').textContent`)) === 'Edit Config' &&
      (await leakLabels('configView')).length === 0
    );
  } finally {
    await evalJS(`(() => {
      if (window.__WGKSU_ORIG_EXEC_FOR_TEST__) {
        window.ksu.exec = window.__WGKSU_ORIG_EXEC_FOR_TEST__;
        delete window.__WGKSU_ORIG_EXEC_FOR_TEST__;
      }
    })()`);
    await sleep(500);
    await evalJS(`(() => {
      window.__MOCK_STATE__.files[${JSON.stringify(wg0Path)}] = ${JSON.stringify(wg0Orig)};
      window.__MOCK_STATE__.files[${JSON.stringify(wg1Path)}] = ${JSON.stringify(wg1Orig)};
      ${DISCARD_EDITOR_JS};
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    if (await evalJS(`document.querySelector('#ifaceBar [data-switch="wg0"]')?.getAttribute('aria-selected') !== 'true'`)) {
      await clickReal('#ifaceBar [data-switch="wg0"]', 60);
    }
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg0'`, 5000);
    await ensureMasked();
  }
});

await step('log-subtab-and-desktop-tab-switch-sync-reveal-button', async () => {
  await ensureMasked();
  try {
    await setViewport(1280, 800, false);
    await goTab('logs', false);
    await goLogTab('diag');
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    if (!(await leakLabels('logPanelDiag')).length) return 'diag positive reveal missing';

    await goLogTab('runtime');
    const onRuntime = await evalJS(`({
      mode: document.documentElement.dataset.redaction,
      disabled: document.getElementById('tempRevealBtn').disabled,
      pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed'),
      hasMask: document.getElementById('runtimeLogBox').innerText.includes('•')
    })`);
    if (onRuntime.mode !== 'masked' || onRuntime.disabled || onRuntime.pressed !== 'false' ||
        !onRuntime.hasMask || (await leakLabels('runtimeLogBox')).length ||
        (await leakLabels('logPanelDiag')).length) {
      return `log subtab did not reset reveal/mask state: ${JSON.stringify(onRuntime)}`;
    }

    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    if (!(await leakLabels('runtimeLogBox')).length) return 'runtime log positive reveal missing';

    await goTab('config', false);
    const onConfig = await evalJS(`({
      mode: document.documentElement.dataset.redaction,
      disabled: document.getElementById('tempRevealBtn').disabled,
      pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed'),
      hasMask: document.getElementById('configView').innerText.includes('•')
    })`);
    if (onConfig.mode !== 'masked' || onConfig.disabled || onConfig.pressed !== 'false' ||
        !onConfig.hasMask || (await leakLabels('configView')).length ||
        (await leakLabels('runtimeLogBox')).length) {
      return `desktop switch from revealed log leaked: ${JSON.stringify(onConfig)}`;
    }

    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    await goTab('auto', false);
    const onAuto = await evalJS(`({
      mode: document.documentElement.dataset.redaction,
      disabled: document.getElementById('tempRevealBtn').disabled,
      pressed: document.getElementById('tempRevealBtn').getAttribute('aria-pressed')
    })`);
    if (onAuto.mode !== 'masked' || onAuto.disabled || onAuto.pressed !== 'false' ||
        (await leakLabels('autoBody')).length) {
      return `auto tab not masked after config reveal: ${JSON.stringify(onAuto)}`;
    }
    await clickReal('#tempRevealBtn');
    await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
    return (await leakLabels('autoBody')).length > 0;
  } finally {
    await setViewport(360, 800, true);
    await ensureMasked();
    await goTab('overview');
  }
});

await step('topbar-privacy-icon-states-and-spacing-geometry', async () => {
  await ensureMasked();
  await goTab('overview');
  const base = await evalJS(`(() => {
    const r = (sel) => {
      const el = document.querySelector(sel);
      if (!el) return null;
      const b = el.getBoundingClientRect();
      return { top: b.top, left: b.left, right: b.right, w: b.width, h: b.height };
    };
    const btn = document.getElementById('tempRevealBtn');
    const status = document.getElementById('headerStatus');
    const live = document.getElementById('redactionStatusText');
    return {
      stripGone: !document.getElementById('privacyStrip'),
      inTopbarActions: Boolean(document.querySelector('header.topbar .topbar-row .icon-actions #tempRevealBtn')),
      tempRect: r('#tempRevealBtn'), refreshRect: r('#refreshBtn'), settingsRect: r('#openSettingsBtn'),
      brandRect: r('.brand'), actionsRect: r('.topbar .icon-actions'),
      statusW: status ? status.getBoundingClientRect().width : 0,
      statusFits: status ? status.scrollWidth <= status.clientWidth + 1 : false,
      mode: document.documentElement.dataset.redaction,
      btnState: btn.dataset.state,
      icon: btn.querySelector('.privacy-icon')?.dataset.icon,
      bg: getComputedStyle(btn).backgroundColor,
      pressed: btn.getAttribute('aria-pressed'), disabled: btn.disabled,
      label: btn.getAttribute('aria-label') || '',
      live: live && live.getAttribute('aria-live')
    };
  })()`);
  if (!base.stripGone || !base.inTopbarActions || base.mode !== 'masked' || base.btnState !== 'masked' ||
      base.icon !== 'masked' || base.pressed !== 'false' || base.disabled || base.live !== 'polite' ||
      base.tempRect.w < 44 || base.tempRect.h < 44 || base.refreshRect.h < 44 || base.settingsRect.h < 44 ||
      Math.abs(base.tempRect.top - base.refreshRect.top) > 1 || Math.abs(base.refreshRect.top - base.settingsRect.top) > 1 ||
      base.brandRect.right > base.actionsRect.left || base.statusW < 40 || !base.statusFits || !base.label.includes('Reveal')) {
    return `bad masked topbar baseline: ${JSON.stringify(base)}`;
  }

  await clickReal('#tempRevealBtn');
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const tempFirst = await evalJS(`(() => {
    const btn = document.getElementById('tempRevealBtn'), cd = document.getElementById('tempRevealCountdown');
    return {
      state: btn.dataset.state, icon: btn.querySelector('.privacy-icon')?.dataset.icon,
      pressed: btn.getAttribute('aria-pressed'), disabled: btn.disabled,
      bg: getComputedStyle(btn).backgroundColor,
      label: btn.getAttribute('aria-label') || '',
      cdText: cd.textContent, cdVisible: !cd.hidden && getComputedStyle(cd).display !== 'none' && cd.getBoundingClientRect().width > 0
    };
  })()`);
  await sleep(1150);
  const cdAfter = await evalJS(`document.getElementById('tempRevealCountdown').textContent`);
  const firstSec = parseInt(tempFirst.cdText, 10), afterSec = parseInt(cdAfter, 10);
  if (tempFirst.state !== 'temp' || tempFirst.icon !== 'temp' || tempFirst.pressed !== 'true' || tempFirst.disabled ||
      tempFirst.bg === base.bg || !tempFirst.cdVisible || !(firstSec >= 28 && firstSec <= 30) ||
      !/^\d+s$/.test(cdAfter) || !(afterSec < firstSec) || !tempFirst.label.includes(tempFirst.cdText)) {
    return `bad temp topbar state/countdown: ${JSON.stringify({ tempFirst, cdAfter })}`;
  }

  await clickReal('#tempRevealBtn');
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const hiddenCd = await evalJS(`(() => {
    const cd = document.getElementById('tempRevealCountdown');
    return cd.hidden || getComputedStyle(cd).display === 'none';
  })()`);
  if (!hiddenCd) return 'countdown remained visible after hiding';

  await setPersistentRedaction(false);
  const offState = await evalJS(`(() => {
    const btn = document.getElementById('tempRevealBtn');
    return {
      mode: document.documentElement.dataset.redaction, state: btn.dataset.state,
      icon: btn.querySelector('.privacy-icon')?.dataset.icon, disabled: btn.disabled,
      pressed: btn.getAttribute('aria-pressed'), bg: getComputedStyle(btn).backgroundColor
    };
  })()`);
  if (offState.mode !== 'unmasked' || offState.state !== 'unmasked' || offState.icon !== 'unmasked' ||
      !offState.disabled || offState.pressed !== 'false' || offState.bg === base.bg) {
    return `bad unmasked topbar state: ${JSON.stringify(offState)}`;
  }
  await setPersistentRedaction(true);

  // 360px Russian labels must not ellipsize status even while countdown is shown.
  await setLang('ru');
  await clickReal('#tempRevealBtn');
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const ruTempFit = await evalJS(`(() => {
    const st = document.getElementById('headerStatus'), txt = st.querySelector('span:last-child');
    const brand = document.querySelector('.brand').getBoundingClientRect(), actions = document.querySelector('.topbar .icon-actions').getBoundingClientRect();
    const tr = document.getElementById('tempRevealBtn').getBoundingClientRect();
    return { statusFits: txt.scrollWidth <= txt.clientWidth + 1, brandClear: brand.right <= actions.left + 0.5, w: tr.width, h: tr.height };
  })()`);
  await clickReal('#tempRevealBtn');
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  await setLang('en');
  if (!ruTempFit.statusFits || !ruTempFit.brandClear || ruTempFit.w < 44 || ruTempFit.h < 44) {
    return `360px ru temp topbar squeezed status: ${JSON.stringify(ruTempFit)}`;
  }

  // Wi-Fi and SIM section headings share spacing and Wi-Fi segment options keep equal sizes.
  await goTab('auto');
  const spacing = await evalJS(`(() => {
    const wrap = document.querySelector('.auto-rules-wrap');
    const heads = wrap ? [...wrap.querySelectorAll(':scope > .sec-head')] : [];
    const allSheets = [...document.querySelectorAll('#autoBody .sheet')].filter((el) => el.getBoundingClientRect().height > 0);
    const headInfo = heads.slice(0, 2).map((h) => {
      const hr = h.getBoundingClientRect();
      const prev = allSheets.filter((s) => s.getBoundingClientRect().bottom <= hr.top + 1).pop();
      let n = h.nextElementSibling;
      while (n && n.getBoundingClientRect().height === 0) n = n.nextElementSibling;
      return {
        gapAbove: prev ? +(hr.top - prev.getBoundingClientRect().bottom).toFixed(1) : null,
        gapBelow: n ? +(n.getBoundingClientRect().top - hr.bottom).toFixed(1) : null,
        marginBottom: getComputedStyle(h).marginBottom
      };
    });
    const segs = [...document.querySelectorAll('.seg-wifi .seg-btn')].map((b) => {
      const r = b.getBoundingClientRect(), range = document.createRange();
      range.selectNodeContents(b);
      const tr = range.getBoundingClientRect();
      return { w: r.width, h: r.height, centerOffset: Math.abs((tr.top + tr.height / 2) - (r.top + r.height / 2)) };
    });
    const stackSubMargin = [...document.querySelectorAll('#autoBody .cell.stack > .cell-sub')].map((el) => getComputedStyle(el).marginTop);
    const cellPadDiff = [...document.querySelectorAll('#autoBody .cell')].filter((el) => el.getBoundingClientRect().height > 0)
      .map((el) => Math.abs(parseFloat(getComputedStyle(el).paddingTop) - parseFloat(getComputedStyle(el).paddingBottom)));
    return { headCount: heads.length, headInfo, segs, stackSubMargin, maxPadDiff: Math.max(0, ...cellPadDiff) };
  })()`);
  const ws = spacing.segs.map((x) => x.w), hs = spacing.segs.map((x) => x.h);
  const wifiHead = spacing.headInfo[0], simHead = spacing.headInfo[1];
  if (spacing.headCount < 2 || !wifiHead || !simHead || wifiHead.gapAbove < 18 || Math.abs(wifiHead.gapAbove - simHead.gapAbove) > 1 ||
      wifiHead.gapBelow < 7 || wifiHead.gapBelow > 9 ||
      spacing.segs.length !== 5 || Math.max(...ws) - Math.min(...ws) > 1 || Math.max(...hs) - Math.min(...hs) > 1 ||
      Math.min(...hs) < 44 || spacing.segs.some((x) => x.centerOffset > 2) ||
      spacing.stackSubMargin.some((m) => m !== '0px') || spacing.maxPadDiff > 0.5) {
    return `auto spacing/segment geometry failed: ${JSON.stringify(spacing)}`;
  }

  await goTab('logs');
  await goLogTab('runtime');
  const tsHeights = await evalJS(`[...document.querySelectorAll('#runtimeLogBox .log-ts')].filter((el) => el.getBoundingClientRect().height > 0).map((el) => el.getBoundingClientRect().height)`);
  await goTab('overview');
  return tsHeights.length > 0 && Math.max(...tsHeights) <= 20 || `log timestamps wrapped internally: ${JSON.stringify(tsHeights)}`;
});

await step('wifi-seg-wide-five-columns-narrow-three-two-no-truncation', async () => {
  try {
    for (const width of [681, 1280]) {
      await setViewport(width, 800, false);
      for (const loc of ['en', 'zh-CN', 'ru']) {
        await setLang(loc);
        await goTab('auto', false);
        const wide = await evalJS(`(() => {
          const seg = document.querySelector('.seg-wifi');
          const btns = [...seg.querySelectorAll('.seg-btn')];
          return {
            cols: getComputedStyle(seg).gridTemplateColumns.split(/\\s+/).filter(Boolean).length,
            rects: btns.map((b) => { const r = b.getBoundingClientRect(); return { top: r.top, w: r.width, h: r.height }; }),
            clipped: btns.filter((b) => b.scrollWidth > b.clientWidth + 1 || b.scrollHeight > b.clientHeight + 1).length,
            docOverflow: document.documentElement.scrollWidth > window.innerWidth + 1
          };
        })()`);
        const tops = wide.rects.map((r) => r.top), ws = wide.rects.map((r) => r.w), hs = wide.rects.map((r) => r.h);
        if (wide.cols !== 5 || wide.rects.length !== 5 || Math.max(...tops) - Math.min(...tops) > 1 ||
            Math.max(...ws) - Math.min(...ws) > 1 || Math.max(...hs) - Math.min(...hs) > 1 ||
            Math.min(...hs) < 44 || wide.clipped !== 0 || wide.docOverflow) {
          return `wide wifi seg failed at ${width} ${loc}: ${JSON.stringify(wide)}`;
        }
      }
    }

    // Narrow viewport keeps exactly 3+2 buttons with equal cell sizes and no truncation.
    await setViewport(360, 800, true);
    for (const loc of ['en', 'zh-CN', 'ru']) {
      await setLang(loc);
      await goTab('auto');
      const narrow = await evalJS(`(() => {
        const seg = document.querySelector('.seg-wifi');
        const btns = [...seg.querySelectorAll('.seg-btn')];
        const rows = {};
        const rects = btns.map((b) => { const r = b.getBoundingClientRect(); return { top: Math.round(r.top), w: r.width, h: r.height }; });
        for (const r of rects) rows[r.top] = (rows[r.top] || 0) + 1;
        return {
          cols: getComputedStyle(seg).gridTemplateColumns.split(/\\s+/).filter(Boolean).length,
          rowCounts: Object.values(rows), ws: rects.map((r) => r.w), hs: rects.map((r) => r.h),
          clipped: btns.filter((b) => b.scrollWidth > b.clientWidth + 1 || b.scrollHeight > b.clientHeight + 1).length
        };
      })()`);
      const rowCounts = narrow.rowCounts.join(',');
      if (narrow.cols !== 3 || rowCounts !== '3,2' || Math.max(...narrow.ws) - Math.min(...narrow.ws) > 1 ||
          Math.max(...narrow.hs) - Math.min(...narrow.hs) > 1 || narrow.clipped !== 0) {
        return `narrow wifi seg failed at ${loc}: ${JSON.stringify(narrow)}`;
      }
    }
    return true;
  } finally {
    await setViewport(360, 800, true);
    await setLang('en');
    await goTab('overview');
    await ensureMasked();
  }
});

await step('keypair-generation-masked-until-temporary-reveal', async () => {
  await goTab('config');
  await ensureMasked();
  await evalJS(`document.getElementById('genKeyBtn').click()`);
  await waitFor(`document.getElementById('keyResult').style.display !== 'none'`, 6000);
  const masked = await evalJS(`({
    priv: document.getElementById('keyPriv').textContent,
    pub: document.getElementById('keyPub').textContent
  })`);
  await evalJS(`document.getElementById('keyRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const revealed = await evalJS(`({
    priv: document.getElementById('keyPriv').textContent,
    pub: document.getElementById('keyPub').textContent,
    toggleChecked: document.getElementById('redactionToggle').checked,
    stored: localStorage.getItem('wgksu_redact')
  })`);
  await evalJS(`document.getElementById('keyRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  await goTab('overview');
  return (
    masked.priv.includes('•') &&
    masked.pub.includes('•') &&
    !masked.priv.includes(K.genPriv) &&
    revealed.priv === K.genPriv &&
    revealed.pub === K.genPub &&
    revealed.toggleChecked === true &&
    revealed.stored === '1'
  );
});

await step('masked-copy-diag-is-redacted', async () => {
  await ensureMasked();
  await goTab('logs');
  await goLogTab('diag');
  await evalJS(`window.__COPIED__ = []`);
  await evalJS(`document.querySelector('[data-copy-diag]').click()`);
  await sleep(150);
  const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  const leaks = sensitivePairs
    .filter(([, value]) => copied.includes(value))
    .map(([label]) => label);
  await goTab('overview');
  return (
    copied.includes('Interface:') &&
    copied.includes('•') &&
    leaks.length === 0
  );
});

await step('error-toast-redacts-keys-and-endpoints', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`window.__MOCK_STATE__.failNext = {
    match: "wgksu' restart 'wg0'",
    stderr: 'synthetic restart failure PrivateKey = ' + ${JSON.stringify(K.ifacePriv)} +
      ' Endpoint=' + ${JSON.stringify(S.domain1)} + ':51837'
  }`);
  await evalJS(`document.querySelector('[data-ctrl="restart"]').click()`);
  await waitFor(
    `document.getElementById('toast').classList.contains('show') && document.getElementById('toast').textContent.length > 0`,
    7000
  );
  await sleep(100);
  const toastInfo = await evalJS(`({
    text: document.getElementById('toast').textContent,
    className: document.getElementById('toast').className
  })`);
  const leaks = sensitivePairs
    .filter(([, value]) => toastInfo.text.includes(value))
    .map(([label]) => label);
  await navigate();
  return (
    toastInfo.className.includes('error') &&
    toastInfo.text.includes('•') &&
    leaks.length === 0
  );
});

await step('ssid-html-is-escaped-and-saved-raw', async () => {
  await ensureMasked();
  await goTab('auto');
  const payload = '  "><img src=x onerror=window.__XSS_RAN__=1>  ';
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await evalJS(`(() => {
    const input = document.getElementById('ssidInput');
    input.value = ${JSON.stringify(payload)};
    input.focus();
    document.getElementById('tempRevealBtn').click();
    document.getElementById('addSsidBtn').click();
  })()`);
  await sleep(100);
  await evalJS(`document.getElementById('saveAutoBtn').click()`);
  await waitFor(
    `window.__MOCK_STATE__.files['/data/adb/wireguard/autotunnel.wg0.ssids'].includes('onerror=window.__XSS_RAN__=1>')`,
    7000
  );
  await sleep(150);
  const result = await evalJS(`({
    ran: Boolean(window.__XSS_RAN__),
    images: document.querySelectorAll('#autoBody img').length,
    file: window.__MOCK_STATE__.files['/data/adb/wireguard/autotunnel.wg0.ssids'],
    html: document.getElementById('autoBody').innerHTML
  })`);
  await navigate();
  return (
    result.ran === false &&
    result.images === 0 &&
    result.file.includes(payload) &&
    !result.file.includes('&quot;') &&
    !result.html.includes('onerror=window.__XSS_RAN__=1')
  );
});

await step('ssid-edge-spaces-show-on-chips-and-save-raw', async () => {
  await ensureMasked();
  await goTab('auto');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await sleep(100);
  await evalJS(`(() => {
    document.getElementById('ssidInput').value = '  Cafe ';
    document.getElementById('addSsidBtn').click();
  })()`);
  await sleep(100);
  const shown = await evalJS(`(() => {
    const input = document.getElementById('ssidInput');
    return {
      chip: [...document.querySelectorAll('.ssid-chip span')].map((s) => s.textContent).find((t) => t.includes('Cafe')) || '',
      attrs: ['autocapitalize', 'autocorrect', 'spellcheck'].map((a) => input.getAttribute(a)).join(',')
    };
  })()`);
  await evalJS(`document.getElementById('saveAutoBtn').click()`);
  const saved = await waitFor(
    `(window.__MOCK_STATE__.files['/data/adb/wireguard/autotunnel.wg0.ssids'] || '').split('\\n').includes('  Cafe ')`,
    7000
  ).then(() => true, () => false);
  await navigate();
  return (shown.chip.endsWith(' \u2420\u2420Cafe\u2420') && shown.attrs === 'off,off,false' && saved) ||
    JSON.stringify({ ...shown, saved });
});


await step('redaction-policy-log-table-matches-display-and-copy', async () => {
  await ensureMasked();
  await goTab('logs');
  await goLogTab('runtime');
  const rows = [["c01", "query unlisted-alpha.example.test failed", "query •••••••• failed"], ["c02", "cannot reach standalone-only.example.net", "cannot reach ••••••••"], ["c03", "search domains: sub.corp-example.org", "search domains: ••••••••"], ["c04", "wg0: bare-reresolve.example.com 198.51.100.9 -> 198.51.100.10 via wlan0", "wg0: •••••••• 198.51.•.• -> 198.51.•.• via wlan0"], ["c05", "wg0.conf service.sh 1.3.1 com.xxx 2026-12-24 10:00:05", "wg0.conf service.sh 1.3.1 com.xxx 2026-12-24 10:00:05"], ["c06", "io.github.pengdingkang.wgstatus io.github.pengdingkang.wgstatus com.android.wifi me.weishu.kernelsu me.bmax.apatch io.github.a13e300.ksuwebui com.rifsxd.ksunext", "io.github.pengdingkang.wgstatus io.github.pengdingkang.wgstatus com.android.wifi me.weishu.kernelsu me.bmax.apatch io.github.a13e300.ksuwebui com.rifsxd.ksunext"], ["c07", "com.example.com com.foo.net com.foo.org io.github.otherproject.endpoint io.randomvendor.vpnhost me.unrelatedproject.vpnhost net.someispendpoint", "•••••••• •••••••• •••••••• •••••••• •••••••• •••••••• ••••••••"], ["c08", "net.ipv4.conf.all.rp_filter net.ipv6.conf.all.forwarding /opt/vpn.example.com foo_bar.example.com vpn.example.sh", "net.ipv4.conf.all.rp_filter net.ipv6.conf.all.forwarding /opt/vpn.example.com foo_bar.example.com ••••••••"], ["c09", "url https://edge-vpn.example.test:8443/wg0.conf", "url https://••••••••:8443/wg0.conf"], ["c10", "10.1.2.3 172.16.5.6 172.31.255.1 192.168.1.2 100.64.1.1 100.127.1.1 127.0.0.1 169.254.1.1 0.0.0.0 224.0.0.1 255.255.255.255", "10.1.2.3 172.16.5.6 172.31.255.1 192.168.1.2 100.64.1.1 100.127.1.1 127.0.0.1 169.254.1.1 0.0.0.0 224.0.0.1 255.255.255.255"], ["c11", "172.15.1.1 172.32.1.1 100.63.1.1 100.128.1.1 203.0.113.8:51820", "172.15.•.• 172.32.•.• 100.63.•.• 100.128.•.• 203.0.•.•:51820"], ["c12", ":: ::1 fe80::1 fc00::1 fd00:dead:beef::42 ff00::5", ":: ::1 fe80::1 fc00::1 fd00:dead:beef::42 ff00::5"], ["c13", "[fe80::1%wlan0]:51820 fe80::2%eth0", "[fe80::1%wlan0]:51820 fe80::2%eth0"], ["c14", "2408:8207:1:2::3 [2408:8207:1:2::3]:51820 2408:8207:1:2::3/64", "2408:8207:•••• [2408:8207:••••]:51820 2408:8207:••••/64"], ["c15", "::ffff:203.0.113.8 ::ffff:cb00:7108 ::ffff:192.168.1.5", "::ffff:203.0.•.• ::ffff:203.0.•.• ::ffff:192.168.1.5"], ["c16", "DNS = 10.0.0.53, 8.8.8.8, dns.other-example.test servers=10.1.1.1,1.1.1.1 ok", "DNS = 10.0.0.53, 8.8.•.•, •••••••• servers=10.1.1.1,1.1.•.• ok"], ["c17", "resolved unlisted-dns.example.org -> 198.51.100.9 from 10.0.0.2", "resolved •••••••• -> 198.51.•.• from 10.0.0.2"], ["c18", "(wifi:Unknown Free WiFi 5G)", "(wifi:••••••••)"], ["c19", "Wi-Fi: Another Free WiFi 6G", "Wi-Fi: ••••••••"], ["c20", "SSID: 历史 网络 (5G)", "SSID: ••••••••"], ["c21", "bare known ssids C5 家 Cafe (5G)+中国 here", "bare known ssids •••••••• •••••••• •••••••• here"], ["c22", "SIM names SynthCarrierOne SynthCarrierTwo stay visible", "SIM names SynthCarrierOne SynthCarrierTwo stay visible"], ["c23", "keys PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= PublicKey CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=", "keys PrivateKey = •••••••••••• PublicKey ••••••••••••"], ["c24", "defaults 0.0.0.0/0 ::/0 stay and 192.168.1.0/24 stays", "defaults 0.0.0.0/0 ::/0 stay and 192.168.1.0/24 stays"], ["c25", "known endpoint domain edge-vpn.example.test standalone", "known endpoint domain •••••••• standalone"], ["c26", "T8INJECTREADY ordinary status text", "T8INJECTREADY ordinary status text"], ["c27", "log v6 2001:0db8:53::53 and 2001:db8:53::53", "log v6 2001:db8:•••• and 2001:db8:••••"], ["c28", "cidr v6 2001:0db8:85a3:1::2/128", "cidr v6 2001:db8:••••/128"]];
  const injected = rows.map(([id, input]) => `${id} | ${input}`).join('\n');
  const origAutoSsids = await evalJS(`window.__MOCK_STATE__.autotunnel.wg0.ssids.slice()`);
  await evalJS(`(() => {
    window.__MOCK_STATE__.autotunnel.wg0.ssids.push('C5', '家', 'Cafe (5G)+中国');
    window.__T8_INJECT_LOG__ = ${JSON.stringify(injected)};
    window.__T8_ORIG_EXEC__ = window.ksu.exec;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (/===WGKSU_SEC_[0-9a-f]+:LOG===/.test(String(cmd))) {
        const cb = window[cbName];
        window[cbName] = function(errno, stdout, stderr) {
          const extra = window.__T8_INJECT_LOG__ || '';
          const patched = String(stdout || '').replace(
            /(===WGKSU_SEC_[0-9a-f]+:LOG===\\n)([\\s\\S]*?)(\\n===WGKSU_SEC_[0-9a-f]+:RRLOG===)/,
            (m, h, body, tail) => h + body + '\\n' + extra + tail
          );
          if (typeof cb === 'function') return cb(errno, patched, stderr);
        };
      }
      return window.__T8_ORIG_EXEC__(cmd, opts, cbName);
    };
    document.getElementById('logFilterInput').value = '';
    document.getElementById('refreshBtn').click();
  })()`);
  try {
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('T8INJECTREADY')`, 6000);
    await sleep(150);
    const domLines = await evalJS(`document.getElementById('runtimeLogBox').innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyRuntimeLogBtn').click()`);
    await sleep(180);
    const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    const copyLines = copied.split('\n').map((s) => s.trim()).filter(Boolean);
    const mismatches = [];
    for (const [id, , expected] of rows) {
      const want = `${id} | ${expected}`;
      const domLine = domLines.find((line) => line.includes(`${id} |`)) || '';
      const copyLine = copyLines.find((line) => line.includes(`${id} |`)) || '';
      if (domLine !== want || copyLine !== want) mismatches.push({ id, domLine, copyLine, want });
    }
    return mismatches.length === 0 || `policy table mismatches: ${JSON.stringify(mismatches.slice(0, 5))}`;
  } finally {
    await evalJS(`(() => {
      if (window.__T8_ORIG_EXEC__) {
        window.ksu.exec = window.__T8_ORIG_EXEC__;
        delete window.__T8_ORIG_EXEC__;
      }
      window.__MOCK_STATE__.autotunnel.wg0.ssids = ${JSON.stringify(origAutoSsids)};
      delete window.__T8_INJECT_LOG__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('redaction-policy-cross-view-sim-ip-port-and-mask-guard', async () => {
  await ensureMasked();
  // Overview and config preview use the same IP/endpoint/port policy.
  await goTab('overview');
  const ov = await evalJS(`({
    text: document.getElementById('overviewBody').innerText,
    listenVisible: document.getElementById('overviewBody').innerText.includes('52888')
  })`);
  const ovLeaks = await leakLabels('overviewBody');
  if (!ov.text.includes(S.ip4) || !ov.listenVisible || !ov.text.includes('203.0.•.•:51999') || !ov.text.includes('2001:db8:••••') || ov.text.includes('2001:0db8') || ov.text.includes(S.domain1) || ovLeaks.length) {
    return `overview policy mismatch: ${JSON.stringify({ ov, ovLeaks })}`;
  }
  await goTab('config');
  const pv = await evalJS(`document.getElementById('configView').innerText`);
  if (!pv.includes('ListenPort = 52888') || !pv.includes(S.ip4 + '/32') || !pv.includes('192.0.•.•') || !pv.includes('2001:db8:••••') || pv.includes('2001:0db8') || (await leakLabels('configView')).length) {
    return `config preview policy mismatch: ${JSON.stringify(pv)}`;
  }
  await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
  await sleep(150);
  const copiedConf = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  if (!copiedConf.includes('ListenPort = 52888') || !copiedConf.includes(S.ip4) ||
      !copiedConf.includes('192.0.•.•') || copiedConf.includes(K.ifacePriv) || copiedConf.includes(S.domain1)) {
    return `masked config copy inconsistent with preview: ${JSON.stringify(copiedConf)}`;
  }

  // SIM carrier names stay visible in auto titles, mobile current network, diag and copy.
  await evalJS(`(() => {
    window.__T8_NET_ORIG_EXEC__ = window.ksu.exec;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (/===WGKSU_SEC_[0-9a-f]+:NETINFO===/.test(String(cmd))) {
        const cb = window[cbName];
        window[cbName] = function(errno, stdout, stderr) {
          const patched = String(stdout || '').replace('TRANSPORT=wifi', 'TRANSPORT=mobile');
          if (typeof cb === 'function') return cb(errno, patched, stderr);
        };
      }
      return window.__T8_NET_ORIG_EXEC__(cmd, opts, cbName);
    };
    document.getElementById('refreshBtn').click();
  })()`);
  try {
    await sleep(200);
    await goTab('auto');
    const simInfo = await evalJS(`({
      curNet: document.querySelector('#autoBody .sheet .cell .cell-val')?.textContent || '',
      labels: [...document.querySelectorAll('#autoBody .cell-label')].map((el) => el.textContent).join('\\n')
    })`);
    if (!simInfo.curNet.includes(S.sim1) || !simInfo.labels.includes(S.sim1) || !simInfo.labels.includes(S.sim2)) {
      return `SIM names masked or missing in auto UI: ${JSON.stringify(simInfo)}`;
    }
    await goTab('logs');
    await goLogTab('diag');
    const diagText = await evalJS(`document.getElementById('logPanelDiag').innerText`);
    await evalJS(`window.__COPIED__ = []; document.querySelector('[data-copy-diag]').click()`);
    await sleep(150);
    const diagCopy = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    if (!diagText.includes(S.sim1) || !diagCopy.includes(S.sim1) || !diagCopy.includes('•')) {
      return `SIM name masked in diag or copy: ${JSON.stringify({ diagText, diagCopy })}`;
    }
  } finally {
    await evalJS(`(() => {
      if (window.__T8_NET_ORIG_EXEC__) {
        window.ksu.exec = window.__T8_NET_ORIG_EXEC__;
        delete window.__T8_NET_ORIG_EXEC__;
      }
    })()`);
  }

  // Toast redaction masks key/SSID/bare domain while keeping carrier name.
  await goTab('overview');
  await evalJS(`(() => {
    document.getElementById('toast').classList.remove('show');
    window.__MOCK_STATE__.failNext = {
    match: "wgksu' restart 'wg0'",
    stderr: 'SIM ' + ${JSON.stringify(S.sim1)} + ' PrivateKey = ' + ${JSON.stringify(K.ifacePriv)} +
      ' SSID: ' + ${JSON.stringify(S.ssidNow)} + ' bare fail-toast.example.test'
  };
  })()`);
  await evalJS(`document.querySelector('#overviewBody [data-ctrl="restart"]').click()`);
  await waitFor(`document.getElementById('toast').classList.contains('show') && document.getElementById('toast').classList.contains('error')`, 6000);
  const toastText = await evalJS(`document.getElementById('toast').textContent`);
  if (!toastText.includes(S.sim1) || toastText.includes(K.ifacePriv) || toastText.includes(S.ssidNow) || toastText.includes('fail-toast.example.test')) {
    return `toast policy mismatch: ${JSON.stringify(toastText)}`;
  }

  // New partial IP mask format must also be blocked by the editor save guard.
  await goTab('config');
  await ensureMasked();
  await evalJS(`document.getElementById('editConfigBtn').click()`);
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  await evalJS(`(() => {
    const ed = document.getElementById('configEditor');
    ed.value = ed.value.replace(/^Address[ \\t]*=.*$/m, 'Address = 203.0.•.•/24');
    ed.dispatchEvent(new Event('input', { bubbles: true }));
    document.getElementById('saveConfigBtn').click();
  })()`);
  await sleep(200);
  const guard = await evalJS(`({
    writes: window.__MOCK_STATE__.writeEvents.length,
    editing: document.getElementById('configEditWrap').style.display !== 'none',
    error: document.getElementById('editorValidation').textContent
  })`);
  await cancelDirtyEditor();
  await goTab('overview');
  await ensureMasked();
  return guard.writes === writesBefore && guard.editing && Boolean(guard.error) || `partial mask write guard failed: ${JSON.stringify(guard)}`;
});

await step('redaction-context-servers-colon-ssid-mapped-boundaries', async () => {
  await ensureMasked();
  await goTab('logs');
  await goLogTab('runtime');
  const M = '••••••••';
  const rows = [
    ['r01', 'strict tunnel DNS active (servers=192.0.2.53,2001:db8:53::53, v4=nat, v6=nat)',
      `strict tunnel DNS active (servers=192.0.•.•,2001:db8:••••, v4=nat, v6=nat)`],
    ['r02', 'servers=10.0.0.53,192.0.2.53,,', 'servers=10.0.0.53,192.0.•.•,,'],
    ['r03', 'endpoint wg0.conf: retrying', `endpoint ${M}: retrying`],
    ['r04', 'endpoint service.sh: retrying', `endpoint ${M}: retrying`],
    ['r05', 'resolved service.sh: 1.2.3.4', `resolved ${M}: 1.2.•.•`],
    ['r06', 'resolved 2001:db8:: and fe80::', 'resolved 2001:db8:•••• and fe80::'],
    ['r07', 'connected to CurrentWiFi.', `connected to ${M}.`],
    ['r08', 'connected to CurrentWiFi. Next step', `connected to ${M}. Next step`],
    ['r09', 'via CurrentWiFi->mobile now', `via ${M}->mobile now`],
    ['r10', 'file CurrentWiFi.conf name CurrentWiFi-5G', 'file CurrentWiFi.conf name CurrentWiFi-5G'],
    ['r11', '::ffff:192.168.1.5/128 ::ffff:10.1.2.3/128', '::ffff:192.168.1.5/128 ::ffff:10.1.2.3/128'],
    ['r12', '::ffff:203.0.113.8/128 [::ffff:192.168.1.5]:51820', '::ffff:203.0.•.•/128 [::ffff:192.168.1.5]:51820'],
    ['r13', 'src:203.0.113.8 a:203.0.113.8 src:192.168.1.5', 'src:203.0.•.• a:203.0.•.• src:192.168.1.5'],
    ['r14', 'dead:beef:203.0.113.8 and 203.0.113.9:51820', 'dead:beef:203.0.•.• and 203.0.•.•:51820'],
    ['r15', 'multi ::ffff:192.168.1.5/128 ::ffff:10.1.2.3/128 ::ffff:203.0.113.8/128',
      'multi ::ffff:192.168.1.5/128 ::ffff:10.1.2.3/128 ::ffff:203.0.•.•/128'],
    ['r16', 'url https://203.0.113.8:51820/x', 'url https://203.0.•.•:51820/x'],
    ['r17', 'url6 https://[2408:8207:1:2::3]:51820/wg0.conf', 'url6 https://[2408:8207:••••]:51820/wg0.conf'],
    ['r18', 'Endpoint = •real.example.com:51820', 'Endpoint = ••••••••:51820'],
    ['r19', 'Endpoint = 203.0.•.•evil.example.test:51820', 'Endpoint = ••••••••:51820'],
    ['r20', 'https://203.0.•.•/24:51820 203.0.•.•/24', 'https://203.0.•.•/24:51820 203.0.•.•/24'],
    ['r21', 'SSID: UnknownCafe endpoint 203.0.113.8:51820', `SSID: ${M}`],
    ['r22', 'wifi: UnknownCafe endpoint vpn.example.com:51820', `wifi: ${M}`],
    ['r23', 'ssid=UnknownCafe servers=203.0.113.8', `ssid=${M}`],
    ['r24', 'SSID: Unknown•Cafe', `SSID: ${M}`],
    ['r25', 'DNS = 203.0.•.•, service.sh', `DNS = 203.0.•.•, ${M}`],
    ['r26', 'servers=203.0.•.•,service.sh,10.1.1.1,', `servers=203.0.•.•,${M},10.1.1.1,`],
    ['r27', '(wifi:Free Coffee) endpoint 203.0.113.8:51820', `(wifi:${M}) endpoint 203.0.•.•:51820`]
  ];
  const origAutoSsids = await evalJS(`window.__MOCK_STATE__.autotunnel.wg0.ssids.slice()`);
  await evalJS(`(() => {
    if (!window.__MOCK_STATE__.autotunnel.wg0.ssids.includes('CurrentWiFi')) {
      window.__MOCK_STATE__.autotunnel.wg0.ssids.push('CurrentWiFi');
    }
    window.__T8C_INJECT_LOG__ = ${JSON.stringify(rows.map(([id, input]) => `${id} | ${input}`).join('\n'))};
    window.__T8C_INJECT_CONF__ = ['Endpoint = •real.example.com:51820', 'Endpoint = 203.0.•.•evil.example.test:51820'].join(String.fromCharCode(10));
    window.__T8C_ORIG_EXEC__ = window.ksu.exec;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (/===WGKSU_SEC_[0-9a-f]+:LOG===/.test(String(cmd))) {
        const cb = window[cbName];
        window[cbName] = function(errno, stdout, stderr) {
          const extra = window.__T8C_INJECT_LOG__ || '';
          let patched = String(stdout || '').replace(
            /(===WGKSU_SEC_[0-9a-f]+:LOG===\\n)([\\s\\S]*?)(\\n===WGKSU_SEC_[0-9a-f]+:RRLOG===)/,
            (m, h, body, tail) => h + body + '\\n' + extra + tail
          );
          const extraConf = window.__T8C_INJECT_CONF__ || '';
          const confSi = patched.search(/===WGKSU_SEC_[0-9a-f]+:SETTINGS===/);
          if (extraConf && confSi > 0) patched = patched.slice(0, confSi) + extraConf + String.fromCharCode(10) + patched.slice(confSi);
          if (typeof cb === 'function') return cb(errno, patched, stderr);
        };
      }
      return window.__T8C_ORIG_EXEC__(cmd, opts, cbName);
    };
    document.getElementById('logFilterInput').value = '';
    document.getElementById('refreshBtn').click();
  })()`);
  try {
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('r01 |')`, 6000);
    await sleep(180);
    const readRows = () => evalJS(`document.getElementById('runtimeLogBox').innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
    const dom1 = await readRows();
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyRuntimeLogBtn').click()`);
    await sleep(150);
    const copied = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    const copy1 = copied.split('\n').map((s) => s.trim()).filter(Boolean);
    const bad = [];
    const firstPassLines = [];
    for (const [id, , expected] of rows) {
      const want = `${id} | ${expected}`;
      const d = dom1.find((line) => line.startsWith(`${id} |`)) || '';
      const c = copy1.find((line) => line.startsWith(`${id} |`)) || '';
      firstPassLines.push(d);
      if (d !== want || c !== want) bad.push({ id, dom: d, copy: c, want });
    }
    if (bad.length) return `boundary mismatches: ${JSON.stringify(bad.slice(0, 6))}`;

    // Feed the already-redacted lines back through the UI redactor: idempotence check.
    const marker = `R43B-IDEMPOTENT-${Date.now()}`;
    await evalJS(`(() => {
      window.__T8C_INJECT_LOG__ = ${JSON.stringify(firstPassLines.join('\n'))} + '\\n' + ${JSON.stringify(marker)};
      document.getElementById('refreshBtn').click();
    })()`);
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes(${JSON.stringify(marker)})`, 6000);
    await sleep(120);
    const dom2 = await readRows();
    const idemBad = rows.filter(([id], i) => (dom2.find((line) => line.startsWith(`${id} |`)) || '') !== firstPassLines[i]).map(([id]) => id);
    if (idemBad.length) return `redaction not idempotent for rows: ${idemBad.join(',')}`;

    // Config preview calls redactConfigText/maskEndpointValue directly: mixed
    // bullet-bearing strings must NOT bypass masking via a naive bullet check.
    await goTab('config');
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await sleep(250);
    const preview = await evalJS(`document.getElementById('configView').innerText`);
    return (
      preview.includes('Endpoint = ••••••••:51820') &&
      !preview.includes('real.example.com') &&
      !preview.includes('evil.example.test')
    ) || `mixed bullet endpoint leaked in config preview: ${JSON.stringify(preview)}`;
  } finally {
    await evalJS(`(() => {
      if (window.__T8C_ORIG_EXEC__) {
        window.ksu.exec = window.__T8C_ORIG_EXEC__;
        delete window.__T8C_ORIG_EXEC__;
      }
      window.__MOCK_STATE__.autotunnel.wg0.ssids = ${JSON.stringify(origAutoSsids)};
      delete window.__T8C_INJECT_LOG__;
      delete window.__T8C_INJECT_CONF__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('redaction-t12-domain-comment-ipv6-regressions', async () => {
  await ensureMasked();
  await setLang('en');
  const M = '••••••••';
  const V6 = '2408:8207:a11c:b22d::d44f';
  const rows = [
    ['d01', 'could not resolve endpoint 例子.中国; trying', `could not resolve endpoint ${M}; trying`],
    ['d02', 'system DNS could not resolve endpoint bücher.example; trying', `system DNS could not resolve endpoint ${M}; trying`],
    ['d03', 'could not resolve endpoint homeserver:51820; trying', `could not resolve endpoint ${M}:51820; trying`],
    ['d04', `reached ${V6}.`, 'reached 2408:8207:••••.'],
    ['d05', `ping ${V6}: timeout`, 'ping 2408:8207:••••: timeout'],
    ['d06', `src:${V6} x`, 'src:2408:8207:•••• x'],
    ['d07', 'at 2408:8207:a11c:b22d:c33e:d44f:1:2. next', 'at 2408:8207:••••. next'],
    ['d08', 'timestamps 2026-12-24 10:00:08 and 10:00:05 mac aa:bb:cc:dd:ee:ff 02:11:22:33:44:55', 'timestamps 2026-12-24 10:00:08 and 10:00:05 mac aa:bb:cc:dd:ee:ff 02:11:22:33:44:55'],
    ['d09', 'private v6 fe80::1 fd00:dead:beef::42 ::1 :: keep', 'private v6 fe80::1 fd00:dead:beef::42 ::1 :: keep'],
    ['d10', 'scripts wg0.conf service.sh boot-completed.sh customize.sh wgksu.sh', 'scripts wg0.conf service.sh boot-completed.sh customize.sh wgksu.sh'],
    ['d11', 'multi-label sh vpn.example.sh', `multi-label sh ${M}`],
    ['d12', 'boundary xmy_home.example.com my_home.example.com2', 'boundary xmy_home.example.com my_home.example.com2']
  ];
  const extraConf = [
    'Endpoint = my_home.example.com:51820',
    'Endpoint = 例子.中国:51820',
    'Endpoint = bücher.example:51820',
    'ListenPort = 51820 # router vpn.secret.example 203.0.113.8',
    'Address = 192.168.50.10/24 # lan vpn.secret.example',
    'AllowedIPs = 192.168.50.0/24, 0.0.0.0/0 # route vpn.secret.example',
    'ListenPort = bad vpn.secret.example',
    'Endpoint = custom-ctx-script.sh:51829'
  ].join(String.fromCharCode(10));
  const extraLog = rows.map(([id, input]) => `${id} | ${input}`).join(String.fromCharCode(10)) + String.fromCharCode(10) +
    'wg0: my_home.example.com 198.51.100.9 -> 198.51.100.10';
  const extraRr = [
    '2026-12-24 11:00:04 wg0: my_home.example.com 198.51.100.9 -> 198.51.100.10',
    '2026-12-24 11:00:05 wg0: 例子.中国 198.51.100.11 -> 198.51.100.12'
  ].join(String.fromCharCode(10));

  await evalJS(`(() => {
    window.__T8R_CONF__ = ${JSON.stringify(extraConf)};
    window.__T8R_LOG__ = ${JSON.stringify(extraLog)};
    window.__T8R_RR__ = ${JSON.stringify(extraRr)};
    window.__T8R_ORIG_EXEC__ = window.ksu.exec;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) {
        const cb = window[cbName];
        window[cbName] = function(errno, stdout, stderr) {
          let text = String(stdout || '');
          const nl = String.fromCharCode(10);
          const si = text.search(/===WGKSU_SEC_[0-9a-f]+:SETTINGS===/);
          const li = text.search(/===WGKSU_SEC_[0-9a-f]+:RRLOG===/);
          if (si > 0 && li > si) {
            text = text.slice(0, si) + (window.__T8R_CONF__ || '') + nl + text.slice(si, li) +
              (window.__T8R_LOG__ || '') + nl + text.slice(li);
          }
          if (window.__T8R_RR__) text = text.replace(/===WGKSU_SEC_[0-9a-f]+:END===/, (header) => window.__T8R_RR__ + nl + header);
          if (typeof cb === 'function') return cb(errno, text, stderr);
        };
      }
      return window.__T8R_ORIG_EXEC__(cmd, opts, cbName);
    };
    document.getElementById('logFilterInput').value = '';
  })()`);

  try {
    await goTab('logs');
    await goLogTab('runtime');
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('d01 |')`, 6000);
    await sleep(150);
    const domLines = await evalJS(`document.getElementById('runtimeLogBox').innerText.split(String.fromCharCode(10)).map((x) => x.trim()).filter(Boolean)`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyRuntimeLogBtn').click()`);
    await sleep(150);
    const copiedLog = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    const copyLines = copiedLog.split('\n').map((x) => x.trim()).filter(Boolean);
    const mismatches = [];
    for (const [id, , expected] of rows) {
      const want = `${id} | ${expected}`;
      const d = domLines.find((l) => l.startsWith(`${id} |`)) || '';
      const c = copyLines.find((l) => l.startsWith(`${id} |`)) || '';
      if (d !== want || c !== want) mismatches.push({ id, dom: d, copy: c, want });
    }
    if (mismatches.length) return `t12 log table mismatches: ${JSON.stringify(mismatches.slice(0, 4))}`;

    const knownBareWant = 'wg0: •••••••• 198.51.•.• -> 198.51.•.•';
    if (!domLines.includes(knownBareWant) || !copyLines.includes(knownBareWant)) {
      return `bare known domain line not masked in DOM/copy: ${JSON.stringify(domLines.filter((l) => l.startsWith('wg0:')))}`;
    }

    await goLogTab('dns');
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await waitFor(`document.getElementById('dnsLogBox').innerText.includes('2026-12-24 11:00:05')`, 6000);
    const dnsDom = await evalJS(`document.getElementById('dnsLogBox').innerText`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyDnsLogBtn').click()`);
    await sleep(150);
    const dnsCopy = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    for (const bad of ['my_home.example.com', 'my_home', '例子.中国', '例子']) {
      if (dnsDom.includes(bad) || dnsCopy.includes(bad)) return `dns log leaked known domain ${bad}: ${dnsDom} / ${dnsCopy}`;
    }
    if (!dnsDom.includes('198.51.•.•') || !dnsDom.includes('••••••••')) {
      return `dns log domain/ip expected mask missing: ${dnsDom}`;
    }

    await goTab('config');
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await waitFor(`document.getElementById('configView').innerText.includes('vpn.secret.example') === false && document.getElementById('configView').innerText.includes('192.168.50.10/24')`, 6000);
    await sleep(120);
    const previewLines = await evalJS(`document.getElementById('configView').innerText.split(String.fromCharCode(10)).map((x) => x.trim())`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
    await sleep(150);
    const copiedConf = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    const copyConfLines = copiedConf.split('\n').map((x) => x.trim());
    const expectedCfg = [
      'ListenPort = 51820 # router •••••••• 203.0.•.•',
      'Address = 192.168.50.10/24 # lan ••••••••',
      'AllowedIPs = 192.168.50.0/24, 0.0.0.0/0 # route ••••••••',
      'ListenPort = bad ••••••••',
      `Endpoint = ${M}:51829`
    ];
    const cfgBad = [];
    for (const want of expectedCfg) {
      if (!previewLines.includes(want) || !copyConfLines.includes(want)) cfgBad.push(want);
    }
    const previewAll = previewLines.join('\n');
    if (cfgBad.length || previewAll.includes('vpn.secret.example') || copiedConf.includes('vpn.secret.example')) {
      return `config inline comment/listenport mismatch: bad=${JSON.stringify(cfgBad)} preview=${JSON.stringify(previewLines.slice(-12))}`;
    }
    return (await leakLabels('configView')).length === 0;
  } finally {
    await evalJS(`(() => {
      if (window.__T8R_ORIG_EXEC__) {
        window.ksu.exec = window.__T8R_ORIG_EXEC__;
        delete window.__T8R_ORIG_EXEC__;
      }
      delete window.__T8R_CONF__; delete window.__T8R_LOG__; delete window.__T8R_RR__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('landscape-inline-topbar-and-ipv6-label-nowrap', async () => {
  try {
    await ensureMasked();
    await evalJS(`(() => {
      const base = window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf'];
      for (let n = 10; n <= 19; n++) {
        window.__MOCK_STATE__.files['/data/adb/wireguard/wg' + n + '.conf'] = base;
      }
    })()`);

    for (const [w, h] of [[800, 360], [681, 500]]) {
      await setViewport(w, h, true);
      for (const loc of ['en', 'ru', 'zh-CN']) {
        await setLang(loc);
        await goTab('overview');
        await evalJS(`document.getElementById('refreshBtn').click()`);
        await waitFor(`document.querySelector('#ifaceBar [data-switch="wg19"]') && document.getElementById('configView').textContent.length >= 0`, 5000);
        await sleep(120);
        const m = await evalJS(`(() => {
          const topbar = document.querySelector('.topbar').getBoundingClientRect();
          const sub = document.querySelector('.topbar-subrow');
          const iface = document.getElementById('ifaceBar');
          const nav = document.querySelector('.desktop-nav');
          const ir = iface.getBoundingClientRect(), nr = nav.getBoundingClientRect();
          const tr = document.getElementById('tempRevealBtn').getBoundingClientRect();
          const rr = document.getElementById('refreshBtn').getBoundingClientRect();
          const sr = document.getElementById('openSettingsBtn').getBoundingClientRect();
          const pills = [...iface.querySelectorAll('.iface-pill')].map((b) => b.getBoundingClientRect().height);
          return {
            topbarH: topbar.height,
            subDisplay: sub ? getComputedStyle(sub).display : 'missing',
            ifaceTop: ir.top, navTop: nr.top, ifaceRight: ir.right, navLeft: nr.left,
            navW: nr.width, navH: nr.height,
            scrollW: iface.scrollWidth, clientW: iface.clientWidth,
            overflowX: getComputedStyle(iface).overflowX,
            minPillH: Math.min(...pills),
            tempInRow: Math.abs(tr.top - rr.top) <= 1 && Math.abs(rr.top - sr.top) <= 1 && tr.height >= 44 && tr.width >= 44, tops: [tr.top, rr.top, sr.top], wh: [tr.width, tr.height],
            privacyStrip: Boolean(document.getElementById('privacyStrip')),
            docOverflow: document.documentElement.scrollWidth > window.innerWidth + 1
          };
        })()`);
        const sameRow = Math.abs(m.ifaceTop - m.navTop) <= 10 && m.ifaceRight <= m.navLeft + 1;
        if (m.subDisplay !== 'flex' || m.topbarH > 120 || m.topbarH < 70 || !sameRow ||
            m.navW < 300 || m.scrollW <= m.clientW || !['auto', 'scroll'].includes(m.overflowX) ||
            m.minPillH < 44 || !m.tempInRow || m.privacyStrip || m.docOverflow) {
          return `landscape fail ${w}x${h} ${loc} tops=${JSON.stringify(m.tops)} wh=${JSON.stringify(m.wh)} h=${Math.round(m.topbarH)} tempOk=${m.tempInRow}`;
        }
      }
    }

    await setViewport(360, 800, true);
    await setLang('ru');
    await goTab('overview');
    await sleep(120);
    const label = await evalJS(`(() => {
      const el = [...document.querySelectorAll('#overviewBody .cell-label')].find((x) => x.textContent.trim() === 'IPv6');
      if (!el) return { missing: true };
      const range = document.createRange();
      range.selectNodeContents(el);
      const rects = Array.from(range.getClientRects()).map((r) => ({ top: r.top, h: r.height, w: r.width }));
      return {
        text: el.textContent,
        rectCount: rects.length,
        lineTops: Array.from(new Set(rects.map((r) => Math.round(r.top)))).length,
        docOverflow: document.documentElement.scrollWidth > window.innerWidth + 1
      };
    })()`);
    return (label.rectCount === 1 && label.lineTops === 1 && !label.docOverflow) ||
      `IPv6 label wrapped mid-word at 360 ru: ${JSON.stringify(label)}`;
  } finally {
    await evalJS(`(() => {
      for (let n = 10; n <= 19; n++) delete window.__MOCK_STATE__.files['/data/adb/wireguard/wg' + n + '.conf'];
    })()`);
    await setViewport(360, 800, true);
    await setLang('en');
    await goTab('overview');
    await ensureMasked();
  }
});

// --- Independent T15 regression checks (non-duplicate vectors/surfaces/themes) ---
await step('redaction-t15-independent-vm-and-boundary', async () => {
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const si = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const ei = htmlText.indexOf('  function scopeForCurrentTab() {', si);
  if (si < 0 || ei <= si) return 'redaction block markers not found';
  const blockCode = htmlText.slice(si, ei);
  const fixtureState = {
    snapshot: {
      cur: 'wg0', publicKey: K.ifacePub,
      conf: [
        '[Interface]',
        'PrivateKey = ' + K.ifacePriv,
        'ListenPort = 52888',
        '[Peer]',
        'PublicKey = ' + K.peer1Pub,
        'Endpoint = my_work.example.test:51820',
        'Endpoint = naïve-cafe.example.test:51820',
        'Endpoint = 例子.中国:51820',
        'Endpoint = service.sh:51820',
        'Endpoint = example.conf:51820'
      ].join('\n'),
      wgDump: { peerOrder: [K.peer1Pub], peers: {} }, wgShow: { peers: [] },
      net: { wifiSsid: S.ssidNow }, autoSsids: [], dnsStatus: null
    },
    autoDraft: { iface: 'wg0', ssids: [] }, savedWifi: [], lastGenKeys: null
  };
  const sandbox = {
    state: fixtureState, MASK_TOKEN: '••••••••', MASK_KEY: '••••••••••••',
    literalReCacheKey: null, literalReCache: null, t: (x) => String(x)
  };
  vm.runInNewContext(blockCode + '\nthis.__r = { redactText, redactConfigText };', sandbox);
  const { redactText, redactConfigText } = sandbox.__r;

  // Exact cases chosen NOT to duplicate rows in frontend's redaction-t12-domain-comment-ipv6-regressions.
  const textCases = [
    { id: 't15-01', input: 'wg0: my_work.example.test 198.51.100.31 -> 198.51.100.32', expected: 'wg0: •••••••• 198.51.•.• -> 198.51.•.•' },
    { id: 't15-02', input: 'domain 例子.中国 ok', expected: 'domain •••••••• ok' },
    { id: 't15-03', input: 'system DNS could not resolve endpoint naïve-cafe.example.test; trying wg resolver once', expected: 'system DNS could not resolve endpoint ••••••••; trying wg resolver once' },
    { id: 't15-04', input: 'naïve-cafe.example.test standalone', expected: '•••••••• standalone' },
    { id: 't15-05', input: 'run service.sh now', expected: 'run •••••••• now' },
    { id: 't15-06', input: 'file myservice.sh ok', expected: 'file myservice.sh ok' },
    { id: 't15-07', input: 'file my-service.sh ok', expected: 'file my-service.sh ok' },
    { id: 't15-08', input: 'file myexample.conf ok', expected: 'file myexample.conf ok' },
    { id: 't15-09', input: 'ether 52:54:00:12:34:56. next', expected: 'ether 52:54:00:12:34:56. next' },
    { id: 't15-10', input: 'at 10:00:08. next', expected: 'at 10:00:08. next' },
    { id: 't15-11', input: 'ping fe80::1. next', expected: 'ping fe80::1. next' },
    { id: 't15-12', input: 'ping 2408:8207:: ok', expected: 'ping 2408:8207:•••• ok' },
    { id: 't15-13', input: 'reached 2409:8800:7a1b:2c3d::e4f5.', expected: 'reached 2409:8800:••••.' },
    { id: 't15-14', input: 'ping 2409:8800:7a1b:2c3d::e4f5: timeout', expected: 'ping 2409:8800:••••: timeout' },
    { id: 't15-15', input: 'src:2409:8800:7a1b:2c3d::e4f5 x', expected: 'src:2409:8800:•••• x' }
  ];
  const cfgCases = [
    { id: 't15-c1', input: 'ListenPort = 51820 #vpn.secret.example', expected: 'ListenPort = 51820 #••••••••' },
    { id: 't15-c2', input: 'Address = 203.0.113.9/24 # home net vpn.secret.example', expected: 'Address = 203.0.•.•/24 # home net ••••••••' },
    { id: 't15-c3', input: 'AllowedIPs = 0.0.0.0/0, 10.0.0.0/8, 203.0.113.0/24 # allowed vpn.secret.example 203.0.113.8', expected: 'AllowedIPs = 0.0.0.0/0, 10.0.0.0/8, 203.0.•.•/24 # allowed •••••••• 203.0.•.•' }
  ];
  // Idempotency-only checks (second-pass invariance on new vectors; not duplicating value assertions).
  const idempotencyInputs = [
    'wg0: my_work.example.test 198.51.100.31 -> 198.51.100.32',
    'domain 例子.中国 ok',
    'system DNS could not resolve endpoint naïve-cafe.example.test; trying wg resolver once',
    'reached 2409:8800:7a1b:2c3d::e4f5.',
    'ping 2409:8800:7a1b:2c3d::e4f5: timeout',
    'src:2409:8800:7a1b:2c3d::e4f5 x',
    'ListenPort = 51820 #vpn.secret.example',
    'Address = 203.0.113.9/24 # home net vpn.secret.example',
    'AllowedIPs = 0.0.0.0/0, 10.0.0.0/8, 203.0.113.0/24 # allowed vpn.secret.example 203.0.113.8',
    'Endpoint = my_work.example.test:51820',
    'ether 52:54:00:12:34:56. next',
    'at 10:00:08. next'
  ];

  const failures = [];
  let checks = 0;
  for (const c of textCases) {
    const once = redactText(c.input);
    checks++;
    if (once !== c.expected) failures.push({ id: c.id, kind: 'exact', actual: once, expected: c.expected });
    checks++;
    if (redactText(once) !== once) failures.push({ id: c.id, kind: 'idem-self', actual: redactText(once), expected: once });
  }
  for (const c of cfgCases) {
    const out = redactConfigText(c.input);
    checks++;
    if (out !== c.expected) failures.push({ id: c.id, kind: 'cfg-exact', actual: out, expected: c.expected });
  }
  for (let i = 0; i < idempotencyInputs.length; i++) {
    const once = redactText(idempotencyInputs[i]);
    checks++;
    if (redactText(once) !== once) failures.push({ id: 'idem-' + i, kind: 'idempotency', input: idempotencyInputs[i], once, twice: redactText(once) });
  }

  if (failures.length) {
    const diagPath = path.join(os.tmpdir(), `wgksu-t15-vm-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify({ checks, failCount: failures.length, failures }, null, 2));
    return `T15 indep VM ${failures.length}/${checks} failed; diagnostics=${diagPath}`;
  }
  return true;
});

await step('redaction-t15-independent-browser-surfaces', async () => {
  await ensureMasked();
  await setLang('en');
  await goTab('logs');
  await goLogTab('runtime');

  const extraConf = [
    '[Peer]',
    'PublicKey = ' + K.peer3Pub,
    'Endpoint = my_work.example.test:51820',
    'Endpoint = naïve-cafe.example.test:51820',
    'ListenPort = 51820 #vpn.secret.example',
    'Address = 203.0.113.9/24 # home net vpn.secret.example',
    'AllowedIPs = 0.0.0.0/0, 10.0.0.0/8, 203.0.113.0/24 # allowed vpn.secret.example 203.0.113.8'
  ].join('\n');

  // DNS-pane rows use domains not in frontend's extraRr, checked against exact DOM lines, copy lines, and box HTML.
  const rows = [
    { id: 'nb01', input: 'wg0: naïve-cafe.example.test 198.51.100.21 -> 198.51.100.22', expected: 'nb01 | wg0: •••••••• 198.51.•.• -> 198.51.•.•' },
    { id: 'nb02', input: 'wg0: my_work.example.test 198.51.100.31 -> 198.51.100.32', expected: 'nb02 | wg0: •••••••• 198.51.•.• -> 198.51.•.•' }
  ];
  const rowText = rows.map((r) => `${r.id} | ${r.input}`).join('\n');

  await evalJS(`(() => {
    window.__T15F_ORIG_EXEC__ = window.ksu.exec;
    const extraConf = ${JSON.stringify(extraConf)};
    const rowsText = ${JSON.stringify(rowText)};
    const orig = window.__T15F_ORIG_EXEC__;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return orig(cmd, opts, cbName);
      const cb = window[cbName];
      window[cbName] = function(errno, stdout, stderr) {
        if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:RRLOG===/.test(stdout)) {
          const out = [];
          let section = '';
          for (const line of stdout.split('\\n')) {
            if (/^===WGKSU_SEC_[0-9a-f]+:[A-Z0-9_]+===$/.test(line)) {
              if (section === 'RRLOG') out.push(rowsText);
              section = line.slice(line.indexOf(':') + 1, -3);
              out.push(line);
              continue;
            }
            out.push(line);
          }
          if (section === 'RRLOG') out.push(rowsText);
          stdout = out.join('\\n').replace(/===WGKSU_SEC_[0-9a-f]+:SETTINGS===/, (header) => extraConf + '\\n' + header);
        }
        if (typeof cb === 'function') return cb(errno, stdout, stderr);
      };
      return orig(cmd, opts, cbName);
    };
  })()`);

  try {
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await goTab('logs');
    await goLogTab('dns');
    await waitFor(`document.getElementById('dnsLogBox').innerText.includes('nb01 |')`, 6000);
    await sleep(120);

    const errs = [];
    const domLines = await evalJS(`document.getElementById('dnsLogBox').innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
    const boxHtml = await evalJS(`document.getElementById('dnsLogBox').innerHTML`);
    const attrText = await evalJS(`[...document.getElementById('dnsLogBox').querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join('\\n')`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyDnsLogBtn').click()`);
    await sleep(150);
    const dnsCopy = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
    const copyLines = dnsCopy.split('\n').map((s) => s.trim()).filter(Boolean);
    for (const r of rows) {
      const dm = domLines.filter((l) => l.startsWith(r.id + ' | '));
      const cm = copyLines.filter((l) => l.startsWith(r.id + ' | '));
      if (dm.length !== 1 || dm[0] !== r.expected) errs.push({ id: r.id, where: 'dom', actual: dm, expected: r.expected });
      if (cm.length !== 1 || cm[0] !== r.expected) errs.push({ id: r.id, where: 'copy', actual: cm, expected: r.expected });
    }
    for (const s of ['my_work', 'naï']) {
      if (boxHtml.includes(s)) errs.push({ type: 'dns-box-html-leak', leak: s });
      if (attrText.includes(s)) errs.push({ type: 'dns-box-attr-leak', leak: s });
    }

    await goTab('config');
    await waitFor(`document.getElementById('configView').innerText.includes('PrivateKey')`, 5000);
    await sleep(100);
    const cfgText = await evalJS(`document.getElementById('configView').innerText`);
    const cfgHtml = await evalJS(`document.getElementById('configView').innerHTML`);
    const cfgAttrs = await evalJS(`[...document.getElementById('configView').querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join('\\n')`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
    await sleep(150);
    const cfgCopy = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
    const previewLines = cfgText.split('\n').map((s) => s.trim());
    const copyConfLines = cfgCopy.split('\n').map((s) => s.trim());
    const exactCfgLines = [
      'ListenPort = 51820 #••••••••',
      'Address = 203.0.•.•/24 # home net ••••••••',
      'AllowedIPs = 0.0.0.0/0, 10.0.0.0/8, 203.0.•.•/24 # allowed •••••••• 203.0.•.•',
      'ListenPort = 52888'
    ];
    for (const want of exactCfgLines) {
      if (!previewLines.includes(want)) errs.push({ where: 'preview-line-missing', want });
      if (!copyConfLines.includes(want)) errs.push({ where: 'copy-line-missing', want });
    }
    if (previewLines.filter((l) => l === 'Endpoint = ••••••••:51820').length < 2) errs.push({ where: 'endpoint-count', lines: previewLines.filter((l) => l.startsWith('Endpoint')) });
    if (copyConfLines.filter((l) => l === 'Endpoint = ••••••••:51820').length < 2) errs.push({ where: 'endpoint-copy-count' });
    for (const [where, text] of [['preview', cfgText], ['previewHtml', cfgHtml], ['previewAttrs', cfgAttrs], ['copy', cfgCopy]]) {
      const leaked = ['vpn.secret.example', 'my_work', 'naï', '113.8'].filter((s) => text.includes(s));
      if (leaked.length) errs.push({ where: where + '-leak', leaked });
    }

    if (errs.length) {
      const diagPath = path.join(os.tmpdir(), `wgksu-t15-br-${process.pid}.json`);
      fs.writeFileSync(diagPath, JSON.stringify({ count: errs.length, errs }, null, 2));
      return `T15 indep browser ${errs.length} issues; diagnostics=${diagPath}`;
    }
    return true;
  } finally {
    await evalJS(`(() => {
      if (window.__T15F_ORIG_EXEC__) window.ksu.exec = window.__T15F_ORIG_EXEC__;
      delete window.__T15F_ORIG_EXEC__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(180);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('landscape-topbar-side-by-side-height-and-360-ru-ipv6-label', async () => {
  const prevTheme = await evalJS(`document.documentElement.getAttribute('data-theme') || 'auto'`);
  const prevLang = await evalJS(`document.documentElement.lang || 'en'`);
  const errs = [];
  const headBaselinePx = 100; // Measured on HEAD 0ae4e70 at 800x360 (all 6 combos = 100.0px).
  const maxAllowedHeight = headBaselinePx + 12; // Reasonable 12px tolerance around HEAD's 100px.
  try {
    await ensureMasked();
    await setViewport(800, 360, true);
    for (const theme of ['light', 'dark']) {
      await evalJS(`document.querySelector('[data-theme-val="${theme}"]').click()`);
      for (const loc of ['en', 'zh-CN', 'ru']) {
        await setLang(loc);
        await sleep(80);
        const m = await evalJS(`(() => {
          const R = (el) => { if (!el) return null; const r = el.getBoundingClientRect(); return { left: +r.left.toFixed(1), right: +r.right.toFixed(1), top: +r.top.toFixed(1), bottom: +r.bottom.toFixed(1), width: +r.width.toFixed(1), height: +r.height.toFixed(1) }; };
          const overlap = (a, b) => a && b ? Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left)) * Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top)) : 0;
          const header = document.querySelector('header.topbar');
          const hr = R(header), iface = R(document.getElementById('ifaceBar')), navEl = document.querySelector('.desktop-nav');
          const nav = R(navEl), row = R(document.querySelector('.topbar-row')), brand = R(document.querySelector('.brand')), icons = R(document.querySelector('.icon-actions'));
          const tempBtn = document.getElementById('tempRevealBtn'), tr = R(tempBtn);
          const vOverlap = iface && nav ? Math.max(0, Math.min(iface.bottom, nav.bottom) - Math.max(iface.top, nav.top)) : 0;
          const hDisjoint = iface && nav ? (iface.right <= nav.left + 1 || nav.right <= iface.left + 1) : false;
          const clipped = [];
          const candidates = [...document.querySelectorAll('.desktop-tab'), document.querySelector('.brand-name'), document.querySelector('#headerStatus'), ...(document.querySelector('#headerStatus') ? [...document.querySelectorAll('#headerStatus *')] : [])].filter(Boolean);
          for (const el of candidates) {
            const cs = getComputedStyle(el);
            if (cs.display === 'none' || el.getBoundingClientRect().width === 0) continue;
            if (el.scrollWidth > el.clientWidth + 1 || el.scrollHeight > el.clientHeight + 1) clipped.push((el.id || el.className) + ':' + el.textContent.trim().slice(0, 20) + '(' + el.scrollWidth + '>' + el.clientWidth + ')');
          }
          return {
            theme: document.documentElement.getAttribute('data-theme'),
            headerHeight: hr ? hr.height : -1,
            ifaceRect: iface, navRect: nav,
            sideBySide: vOverlap >= Math.min(iface ? iface.height : 0, nav ? nav.height : 0) * 0.5 && hDisjoint,
            privacyStripPresent: Boolean(document.getElementById('privacyStrip')),
            tempInTopRight: Boolean(tempBtn && tempBtn.closest('.topbar-row .icon-actions')),
            temp44: Boolean(tr && tr.width >= 44 && tr.height >= 44),
            rowOverlaps: overlap(row, iface) + overlap(row, nav) + overlap(brand, icons) + overlap(iface, nav),
            overflowBelowHeader: Math.max(iface ? iface.bottom : 0, nav ? nav.bottom : 0) - (hr ? hr.bottom : 0),
            pageOverflowX: document.documentElement.scrollWidth > window.innerWidth + 1,
            clipped
          };
        })()`);
        const bad = [];
        if (!m.sideBySide) bad.push('iface-not-side-by-side-with-nav');
        if (!(m.headerHeight > 0 && m.headerHeight <= maxAllowedHeight)) bad.push('header-height-' + m.headerHeight + '>' + maxAllowedHeight);
        if (m.privacyStripPresent) bad.push('privacy-strip-restored');
        if (!m.tempInTopRight || !m.temp44) bad.push('temp-btn-not-top-right-or-touch-size');
        if (m.rowOverlaps > 0) bad.push('element-overlap-' + m.rowOverlaps);
        if (m.overflowBelowHeader > 2) bad.push('row-extends-past-header-' + m.overflowBelowHeader);
        if (m.pageOverflowX) bad.push('horizontal-page-overflow');
        if (m.clipped.length) bad.push('clipped-text:' + m.clipped.join('|'));
        if (bad.length) errs.push({ theme, loc, bad, headerHeight: m.headerHeight, ifaceRect: m.ifaceRect, navRect: m.navRect });
      }
    }

    // #83.6: 360px Russian overview IPv6 label must not wrap mid-token ("IPv / 6").
    await setViewport(360, 800, true);
    await setLang('ru');
    for (const theme of ['light', 'dark']) {
      await evalJS(`document.querySelector('[data-theme-val="${theme}"]').click()`);
      await sleep(80);
      const labelInfo = await evalJS(`(() => {
        const labels = [...document.querySelectorAll('#overviewBody .cell-label')].filter((el) => el.textContent.trim() === 'IPv6');
        return labels.map((el) => {
          const range = document.createRange();
          range.selectNodeContents(el);
          const rects = [...range.getClientRects()].filter((r) => r.width > 0 || r.height > 0);
          const tops = [...new Set(rects.map((r) => Math.round(r.top)))];
          const cs = getComputedStyle(el);
          const lh = parseFloat(cs.lineHeight) || (parseFloat(cs.fontSize) * 1.2);
          const h = el.getBoundingClientRect().height;
          return { count: rects.length, distinctTops: tops.length, height: h, lineHeight: lh, ratio: +(h / lh).toFixed(2), whiteSpace: cs.whiteSpace, width: el.getBoundingClientRect().width, text: el.textContent.trim() };
        });
      })()`);
      if (!labelInfo.length || labelInfo.some((x) => x.count === 0 || x.distinctTops !== 1 || x.ratio > 1.5)) {
        errs.push({ type: '360-ru-ipv6-label-wrapped', theme, labelInfo });
      }
    }
  } finally {
    await evalJS(`document.querySelector('[data-theme-val="' + ${JSON.stringify(prevTheme)} + '"]').click()`).catch(() => {});
    if (['en', 'zh-CN', 'ru'].includes(prevLang)) await setLang(prevLang).catch(() => {});
    await setViewport(360, 800, true);
    await goTab('overview');
    await ensureMasked();
  }
  if (errs.length) {
    const diagPath = path.join(os.tmpdir(), `wgksu-t15-land-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify({ count: errs.length, errs }, null, 2));
    const badL = errs.filter((e) => Array.isArray(e.bad));
    const hList = [...new Set(badL.map((e) => e.headerHeight))].join('/');
    const wrapCount = errs.length - badL.length;
    return `landscape bad=${badL.length}(h=${hList}) wrapErr=${wrapCount}; diagnostics=${diagPath}`;
  }
  return true;
});

// --- T19 T16-leak regression matrices (config lines, oversized tokens, port/prefix/netmask) ---
await step('config-line-key-comment-eq-matrix-redaction', async () => {
  // Load production redaction functions from the SAME webroot under test (supports WGKSU_WEBROOT).
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const si = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const ei = htmlText.indexOf('  function scopeForCurrentTab() {', si);
  if (si < 0 || ei <= si) return 'redaction block markers not found';
  const keyStr = 'UqUkhdYLhPNVjH0RsgUsLX6TnWmpomrjHtfXMvSm+KM='; // 44-char base64 key (43 chars + '=')
  const fixtureState = {
    snapshot: {
      cur: 'wg0', publicKey: K.ifacePub,
      conf: '[Interface]\nPrivateKey = ' + K.ifacePriv + '\n[Peer]\nEndpoint = edge.example.test:51820',
      wgDump: { peerOrder: [], peers: {} }, wgShow: { peers: [] },
      net: { wifiSsid: S.ssidNow }, autoSsids: [S.ssidNow], dnsStatus: null
    },
    autoDraft: { iface: 'wg0', ssids: [S.ssidNow] }, savedWifi: [], lastGenKeys: null
  };
  const sandbox = {
    state: fixtureState, MASK_TOKEN: '••••••••', MASK_KEY: '••••••••••••',
    MASK_IP4: '•••.•••.•••.•••', MASK_IP6: '••••::••••', MASK_PORT: '••••', MASK_ENDPOINT: '••••••••:••••',
    literalReCacheKey: null, literalReCache: null, t: (x) => String(x)
  };
  vm.runInNewContext(htmlText.slice(si, ei) + '\nthis.__api = { redactConfigText };', sandbox);
  const redactConfigText = sandbox.__api.redactConfigText;

  // Dimensions: key forms (8 known + 2 unknown + 2 section + 2 no-key) x 8 '#'/'=' layouts x 5 payload types = 560 combos.
  const keyForms = [
    'PrivateKey', 'PresharedKey', 'PublicKey', 'Endpoint', 'Address', 'DNS', 'ListenPort', 'AllowedIPs',
    'Foo', 'CustomOpt',
    '[Peer]', '[Interface]',
    'NOKEY_TEXT', 'NOKEY_EQ'
  ];
  const knownKeys = ['PrivateKey', 'PresharedKey', 'PublicKey', 'Endpoint', 'Address', 'DNS', 'ListenPort', 'AllowedIPs'];
  const isKnown = (k) => knownKeys.includes(k);
  const keyCat = (k) => isKnown(k) ? 'known' : (k === 'Foo' || k === 'CustomOpt') ? 'unknown' : (k.startsWith('[') ? 'section' : 'nokey');
  const buildLine = (k, pos, payload) => {
    switch (pos) {
      case 0: return (k === 'NOKEY_TEXT' || k === 'NOKEY_EQ') ? `note888 ${payload} # a=1 ${payload}` : `${k} = ${payload} # note777 a=1`;
      case 1: return (k === 'NOKEY_TEXT' || k === 'NOKEY_EQ') ? `note888 val888 # ${payload} b=2` : `${k} = val888 # note777 ${payload} b=2`;
      case 2: return (k === 'NOKEY_TEXT' || k === 'NOKEY_EQ') ? `note888 # ${payload} c=3` : `${k} # note777 ${payload} c=3`;
      case 3: return (k === 'NOKEY_TEXT' || k === 'NOKEY_EQ') ? `note888 # ${payload} = tail` : `${k} # ${payload} = tail`;
      case 4: return k === 'NOKEY_TEXT' ? `note888 ${payload} = extra` : k === 'NOKEY_EQ' ? `=${payload} = extra` : `${k} = ${payload} = extra`;
      case 5: return k === 'NOKEY_TEXT' ? `text ${payload}` : k === 'NOKEY_EQ' ? `=${payload}` : `${k}=${payload}`;
      case 6: return k === 'NOKEY_TEXT' ? `note888 # ${payload}` : k === 'NOKEY_EQ' ? `= # ${payload}` : `${k} # note777 ${payload}`;
      case 7: return k === 'NOKEY_TEXT' ? `tab note\t${payload} # ${payload}` : `${k}\t=\t${payload}\t# tab ${payload}`;
      default: throw new Error('bad pos');
    }
  };
  const payloads = [
    { name: 'domain', value: 't19secret.vpn-domain.example', noLeak: ['t19secret'] },
    { name: 'ipv4pub', value: '203.0.113.8', noLeak: ['203.0.113.8', '113.8'] },
    { name: 'ipv6pub', value: '2408:8207:a11c:b22d::d44f', noLeak: ['2408:8207:a11c:b22d::d44f', 'a11c', 'b22d', 'd44f'] },
    { name: 'ssid', value: S.ssidNow, noLeak: [S.ssidNow, 'Synthetic-Cafe'] },
    { name: 'key', value: keyStr, noLeak: [keyStr, keyStr.slice(0, 20)] }
  ];

  const cases = [];
  for (const k of keyForms) for (let pos = 0; pos < 8; pos++) for (const p of payloads) {
    cases.push({ k, cat: keyCat(k), pos, payloadName: p.name, line: buildLine(k, pos, p.value), noLeak: p.noLeak });
  }

  const checkOneOutput = (c, out) => {
    const errs = [];
    const leaked = c.noLeak.filter((s) => out.includes(s));
    if (leaked.length) errs.push('leaked:' + leaked.join('|'));
    if (!out.includes('•')) errs.push('no-mask-marker');
    if (c.cat === 'known' && [0, 1, 4, 5, 7].includes(c.pos)) {
      const keyRe = new RegExp('^[ \\t]*' + c.k + '[ \\t]*=');
      if (!keyRe.test(out)) errs.push('known-key-lost:' + out.slice(0, 30));
    }
    const markers = ['note777', 'note888', 'val888', 'tail'].filter((m) => c.line.includes(m));
    if (markers.length && !markers.some((m) => out.includes(m))) errs.push('nonsecret-comment-marker-lost');
    return errs;
  };

  const matrixJoined = cases.map((c) => c.line).join('\n');
  const vmOut = redactConfigText(matrixJoined);
  const vmOutLines = vmOut.split('\n');
  const vmFailuresList = [];
  if (vmOutLines.length !== cases.length) vmFailuresList.push({ type: 'line-count', expected: cases.length, actual: vmOutLines.length });
  let vmFailures = 0;
  cases.forEach((c, i) => {
    const errs = checkOneOutput(c, vmOutLines[i] || '');
    if (errs.length) { vmFailures++; vmFailuresList.push({ idx: i, cat: c.cat, pos: c.pos, payload: c.payloadName, line: c.line, out: vmOutLines[i], errs }); }
  });

  // Browser real-page assertions on config preview DOM and masked copy.
  await evalJS(`(() => {
    window.__T19_ORIG_EXEC__ = window.ksu.exec;
    const extraConf = ${JSON.stringify(matrixJoined + '\n')};
    const orig = window.__T19_ORIG_EXEC__;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return orig(cmd, opts, cbName);
      const cb = window[cbName];
      window[cbName] = function(errno, stdout, stderr) {
        if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:CONF===/.test(stdout)) {
          stdout = stdout.replace(/===WGKSU_SEC_[0-9a-f]+:SETTINGS===/, (header) => extraConf + header);
        }
        if (typeof cb === 'function') return cb(errno, stdout, stderr);
      };
      return orig(cmd, opts, cbName);
    };
    document.getElementById('refreshBtn').click();
  })()`);

  try {
    await ensureMasked();
    await goTab('config');
    await waitFor(`document.getElementById('configView').innerText.includes('note777') && document.getElementById('configView').innerText.split('\\n').length >= 500`, 7000);
    await sleep(150);
    const cfgText = await evalJS(`document.getElementById('configView').innerText`);
    const cfgHtml = await evalJS(`document.getElementById('configView').innerHTML`);
    const cfgAttrs = await evalJS(`[...document.getElementById('configView').querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join('\\n')`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
    await sleep(180);
    const cfgCopy = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);

    const globalNeedles = ['t19secret', '203.0.113.8', '113.8', '2408:8207:a11c', 'a11c', 'b22d', 'd44f', 'Synthetic-Cafe', keyStr, keyStr.slice(0, 20)];
    const surfaceLeaks = {
      previewInnerText: globalNeedles.filter((n) => cfgText.includes(n)),
      previewHtml: globalNeedles.filter((n) => cfgHtml.includes(n)),
      previewAttrs: globalNeedles.filter((n) => cfgAttrs.includes(n)),
      copyText: globalNeedles.filter((n) => cfgCopy.includes(n))
    };
    const leakTotal = Object.values(surfaceLeaks).reduce((s, a) => s + a.length, 0);

    const normLines = (txt) => txt.split('\n').map((s) => s.trim()).filter(Boolean).sort();
    const pLines = normLines(cfgText), cLines = normLines(cfgCopy);
    let lineDiffs = Math.abs(pLines.length - cLines.length);
    const nMin = Math.min(pLines.length, cLines.length);
    for (let i = 0; i < nMin; i++) if (pLines[i] !== cLines[i]) lineDiffs++;

    const positive = {
      portKeptPreview: cfgText.includes('ListenPort = 52888'),
      portKeptCopy: cfgCopy.includes('ListenPort = 52888'),
      noteMarkerPreview: cfgText.includes('note777') && cfgText.includes('note888'),
      noteMarkerCopy: cfgCopy.includes('note777') && cfgCopy.includes('note888'),
      maskPresentPreview: cfgText.includes('•'),
      maskPresentCopy: cfgCopy.includes('•'),
      oracleClean: !globalNeedles.some((n) => vmOut.includes(n))
    };
    const posBad = Object.entries(positive).filter(([, v]) => !v).map(([k]) => k);

    if (vmFailures || leakTotal || lineDiffs || posBad.length) {
      const diagPath = path.join(os.tmpdir(), `wgksu-t19-cfg-${process.pid}.json`);
      fs.writeFileSync(diagPath, JSON.stringify({ casesTotal: cases.length, vmChecks: cases.length, vmFailures, surfaceLeaks, leakTotal, lineDiffs, previewLineCount: pLines.length, copyLineCount: cLines.length, positive, posBad, sampleVmFailures: vmFailuresList.slice(0, 20) }, null, 2));
      return `T19 cfg: vmFail=${vmFailures}/${cases.length}, pageLeaks=${leakTotal}, diffLines=${lineDiffs}, posBad=${posBad.length}; diag=${diagPath}`;
    }
    return true;
  } finally {
    await evalJS(`(() => {
      if (window.__T19_ORIG_EXEC__) window.ksu.exec = window.__T19_ORIG_EXEC__;
      delete window.__T19_ORIG_EXEC__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(180);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('oversized-token-boundary-matrix-idempotency-and-20k-timing', async () => {
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const si = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const ei = htmlText.indexOf('  function scopeForCurrentTab() {', si);
  if (si < 0 || ei <= si) return 'redaction block markers not found';
  const sandbox = {
    state: { snapshot: null, autoDraft: null, savedWifi: [] },
    MASK_TOKEN: '••••••••', MASK_KEY: '••••••••••••',
    literalReCacheKey: null, literalReCache: null, t: (x) => String(x)
  };
  vm.runInNewContext(htmlText.slice(si, ei) + '\nthis.__api = { redactText };', sandbox);
  const redactText = sandbox.__api.redactText;

  const lengths = [127, 128, 129, 300];
  const seps = ['/', '|', '汉', 'x', '-'];
  const ipTypes = [
    { name: 'pub4', ip: '203.0.113.8', kind: 'pub', noLeak: ['203.0.113.8', '113.8'] },
    { name: 'pub6', ip: '2408:8207:a11c:b22d::d44f', kind: 'pub', noLeak: ['2408:8207:a11c:b22d::d44f', 'a11c', 'b22d', 'd44f'] },
    { name: 'priv4', ip: '10.0.0.1', kind: 'priv', must: ['10.0.0.1'] },
    { name: 'priv6', ip: 'fe80::1234', kind: 'priv', must: ['fe80::1234'] }
  ];
  // Exact total token length L with '-' filler around '-' + sep + '-' + ip so IP is bounded by non-alphanumeric '-'.
  const buildMixedToken = (L, sep, ip, mode) => {
    const core = '-' + sep + '-' + ip;
    const rest = L - core.length;
    if (rest < 0) throw new Error('L too small');
    if (mode === 'end') return '-'.repeat(rest) + core;
    if (mode === 'start') {
      const tailCore = '-' + sep + '-';
      return ip + tailCore + '-'.repeat(L - ip.length - tailCore.length);
    }
    const pre0 = Math.min(rest, Math.max(0, 128 - core.length));
    const pre = mode === 'cross-next' ? Math.min(rest, pre0 + 1) : pre0;
    return '-'.repeat(pre) + core + '-'.repeat(rest - pre);
  };

  const failures = [];
  let matrixChecked = 0, matrixFailed = 0, idemChecks = 0, idemFails = 0;
  const recordMatrix = (meta, line, it, checkPriv) => {
    matrixChecked++;
    const out = redactText(line);
    const errs = [];
    const leaked = (it.noLeak || []).filter((s) => out.includes(s));
    if (leaked.length) errs.push('leaked:' + leaked.join('|'));
    if (it.kind === 'pub' && !out.includes('•')) errs.push('no-mask-marker');
    if (checkPriv && (it.must || []).length) {
      const missing = it.must.filter((m) => !out.includes(m));
      if (missing.length) errs.push('private-ip-masked:' + missing.join('|'));
    }
    idemChecks++;
    const twice = redactText(out);
    if (twice !== out) { errs.push('not-idempotent'); idemFails++; }
    if (errs.length) { matrixFailed++; if (failures.length < 120) failures.push({ ...meta, errs, lineSample: line.slice(0, 150), outSample: out.slice(0, 150) }); }
  };

  for (const L of lengths) for (const sep of seps) for (const it of ipTypes) {
    for (const mode of ['end', 'start', 'cross', 'cross-next']) {
      const tok = buildMixedToken(L, sep, it.ip, mode);
      if (tok.length !== L) throw new Error('token length mismatch');
      recordMatrix({ kind: 'mixed', L, sep: sep === '汉' ? 'hanzi' : sep, mode, ipType: it.name }, `log ${tok} end`, it, true);
    }
  }
  // Exact continuous IP-char run boundaries R = 127/128/129/300 joined with '/' (IP char) or '|' (separates runs).
  for (const R of lengths) for (const sep of ['/', '|']) for (const it of ipTypes) {
    const hexLen = Math.max(1, R - sep.length - it.ip.length);
    const run = 'a'.repeat(hexLen) + sep + it.ip;
    const pureRunLen = hexLen + 1 + it.ip.length;
    const checkPriv = sep === '|' || pureRunLen <= 128; // >128 pure IP-char run is masked whole by explicit cap rule
    recordMatrix({ kind: 'run', R, sep, ipType: it.name, checkPriv }, `R ${run} tail`, it, checkPriv);
  }

  // 20,000-character timing checks: median of 5 runs after 2 warmups must be < 1000 ms (huge margin over ~1-40ms normal;
  // catches quadratic long-colon regression which took ~1200-9500 ms on 20k).
  const exact20k = (base, padChar) => {
    if (base.length > 20000) return base.slice(0, 20000);
    return base + padChar.repeat(20000 - base.length);
  };
  const v4Padded = exact20k('203.0.113.8|'.repeat(2000).replace(/\|+$/, ''), '|');
  const v6Padded = exact20k('2408:8207:a11c:b22d::d44f|'.repeat(800).replace(/\|+$/, ''), '|');
  const tCases = [
    { name: 'colons-20k', s: ':'.repeat(20000), checkIpLeak: null },
    { name: 'a-colon-20k', s: 'a:'.repeat(10000), checkIpLeak: null },
    { name: 'one-dot-20k', s: '1.'.repeat(10000), checkIpLeak: null },
    { name: 'ipv4-pipe-20k', s: v4Padded, checkIpLeak: ['203.0.113.8', '113.8'] },
    { name: 'ipv6-pipe-20k', s: v6Padded, checkIpLeak: ['a11c', 'b22d', 'd44f'] }
  ];
  const TIMING_LIMIT_MS = 1000;
  const timings = [];
  let timingOverLimit = 0, t20LeakOrIdemFails = 0;
  for (const t of tCases) {
    if (t.s.length !== 20000) throw new Error('20k input length mismatch: ' + t.s.length);
    redactText(t.s);
    redactText(t.s);
    const runs = [];
    for (let r = 0; r < 5; r++) {
      const t0 = performance.now();
      redactText(t.s);
      runs.push(performance.now() - t0);
    }
    const sorted = runs.slice().sort((a, b) => a - b);
    const median = +sorted[2].toFixed(2);
    const max = +Math.max(...runs).toFixed(2);
    const item = { name: t.name, medianMs: median, maxMs: max, limitMs: TIMING_LIMIT_MS, ok: median < TIMING_LIMIT_MS };
    if (t.checkIpLeak) {
      const out = redactText(t.s);
      item.leaks = t.checkIpLeak.filter((s) => out.includes(s));
      idemChecks++;
      item.idemOk = redactText(out) === out;
      if (item.leaks.length || !item.idemOk) { item.ok = false; idemFails += item.idemOk ? 0 : 1; }
    }
    timings.push(item);
    if (median >= TIMING_LIMIT_MS) timingOverLimit++;
    if (t.checkIpLeak && ((item.leaks && item.leaks.length) || item.idemOk === false)) t20LeakOrIdemFails++;
  }

  if (matrixFailed || timingOverLimit || t20LeakOrIdemFails) {
    const diagPath = path.join(os.tmpdir(), `wgksu-t19-long-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify({ matrixChecked, matrixFailed, idemChecks, idemFails, timingOverLimit, t20LeakOrIdemFails, timings, failures }, null, 2));
    return `T19 long: matrixFail=${matrixFailed}/${matrixChecked}, idemFail=${idemFails}, timeOver=${timingOverLimit}, t20LeakFail=${t20LeakOrIdemFails}; diag=${diagPath}`;
  }
  // Record measured timing summary on a window-free diagnostic path for reporting (always write info JSON to /tmp).
  const infoPath = path.join(os.tmpdir(), `wgksu-t19-timing-ok-${process.pid}.json`);
  fs.writeFileSync(infoPath, JSON.stringify({ matrixChecked, matrixFailed, idemChecks, idemFails, timingLimitMs: TIMING_LIMIT_MS, timings }, null, 2));
  return true;
});

await step('ip-port-prefix-netmask-slash-alpha-matrix', async () => {
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const si = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const ei = htmlText.indexOf('  function scopeForCurrentTab() {', si);
  if (si < 0 || ei <= si) return 'redaction block markers not found';
  const sandbox = {
    state: { snapshot: null, autoDraft: null, savedWifi: [] },
    MASK_TOKEN: '••••••••', MASK_KEY: '••••••••••••',
    literalReCacheKey: null, literalReCache: null, t: (x) => String(x)
  };
  vm.runInNewContext(htmlText.slice(si, ei) + '\nthis.__api = { redactText };', sandbox);
  const redactText = sandbox.__api.redactText;

  const PUB4 = '203.0.113.8', PUB4B = '203.0.113.9', PRIV4 = '10.0.0.2', PRIV4B = '10.0.0.3';
  const PUB6 = '2408:8207:a11c:b22d::d44f', PUB6B = '2408:8207:a11c:b22d::e55e';
  const PRIV6 = 'fd00:1234::9abc', PRIV6B = 'fd00:1234::8def';
  const V6_TAIL_LEAK = ['a11c', 'b22d', 'd44f', 'e55e'];

  // Explicit expected strings from T18 rejection (#102) and lead #104.
  const exactCases = [
    { id: 'ex-p4-badport', input: '203.0.113.8:99999', expected: '203.0.•.•:99999' },
    { id: 'ex-p4-dmask-pub', input: '203.0.113.8/255.255.255.0', expected: '203.0.•.•/255.255.255.0' },
    { id: 'ex-p4-dmask-priv', input: '10.0.0.2/255.255.255.0', expected: '10.0.0.2/255.255.255.0' },
    { id: 'ex-p4-slash2-port', input: '203.0.113.8/203.0.113.9:51820', expected: '203.0.•.•/203.0.•.•:51820' },
    { id: 'ex-version-noport', input: 'v1.2.3.4', expected: 'v1.2.3.4' },
    // Lead #104 explicit expected strings:
    { id: 'ex-lbl-dst-pub', input: 'dst:2606:4700:4700::1111', expected: 'dst:2606:4700:••••' },
    { id: 'ex-lbl-addr-priv', input: 'addr:fe80::1', expected: 'addr:fe80::1' },
    { id: 'ex-lbl-via-priv', input: 'via:fd12:3456::9', expected: 'via:fd12:3456::9' },
    { id: 'ex-lbl-src-arrow', input: 'src:fe80::1->z', expected: 'src:fe80::1->z' }
  ];

  const matrix = [];
  const add = (cat, input, noLeak, must) => matrix.push({ cat, input, noLeak: noLeak || [], must: must || [] });

  // A. IPv4 public/private x legal & out-of-range ports.
  for (const port of ['51820', '99999', '123456']) {
    add('p4-port', `${PUB4}:${port}`, ['203.0.113.8', '113.8'], ['203.0.•.•', port]);
    add('p4-port-ctx', `invalid endpoint ${PUB4}:${port}`, ['203.0.113.8', '113.8'], [port]);
    add('priv4-port', `${PRIV4}:${port}`, [], [PRIV4]);
  }
  for (const port of ['51820', '99999', '123456']) {
    add('p6-port', `[${PUB6}]:${port}`, V6_TAIL_LEAK, ['2408:8207:••••', port]);
    add('p6-port-ctx', `invalid endpoint [${PUB6}]:${port}`, V6_TAIL_LEAK, ['•']);
    add('priv6-port', `[${PRIV6}]:${port}`, [], [PRIV6]);
  }

  // B. Legal & out-of-range CIDR prefixes.
  for (const pfx of ['24', '32', '33', '999']) {
    add('p4-pfx', `${PUB4}/${pfx}`, ['203.0.113.8', '113.8'], ['•']);
    add('priv4-pfx', `${PRIV4}/${pfx}`, [], [PRIV4]);
  }
  for (const pfx of ['64', '128', '129', '999']) {
    add('p6-pfx', `${PUB6}/${pfx}`, V6_TAIL_LEAK, ['2408:8207:••••']);
    add('priv6-pfx', `${PRIV6}/${pfx}`, [], [PRIV6]);
  }

  // C. Dotted netmasks.
  for (const mask of ['255.255.255.0', '255.255.0.0']) {
    add('p4-dmask', `${PUB4}/${mask}`, ['203.0.113.8', '113.8'], ['•', mask]);
    add('priv4-dmask', `${PRIV4}/${mask}`, [], [`${PRIV4}/${mask}`]);
    add('map-p4-dmask', `::ffff:${PUB4}/${mask}`, ['113.8'], ['•']);
  }

  // D. '/' joining two addresses.
  for (const tail of ['', ':51820', ':99999']) {
    add('p4-slash2', `${PUB4}/${PUB4B}${tail}`, ['203.0.113.8', '203.0.113.9', '113.8', '113.9'], ['•']);
    add('priv4-slash2', `${PRIV4}/${PRIV4B}${tail}`, [], [PRIV4, PRIV4B]);
    add('p6-slash2', `${PUB6}/${PUB6B}${tail}`, V6_TAIL_LEAK, ['•']);
    add('priv6-slash2', `${PRIV6}/${PRIV6B}${tail}`, [], [PRIV6, PRIV6B]);
  }

  // E. Letter prefix attached WITH port.
  for (const pre of ['a', 'ep']) for (const port of ['51820', '99999']) {
    add('p4-alpha-port', `${pre}${PUB4}:${port}`, ['203.0.113.8', '113.8'], ['•', port]);
    add('priv4-alpha-port', `${pre}${PRIV4}:${port}`, [], [PRIV4]);
    add('p4-alpha-port-ctx', `log ${pre}${PUB4}:${port} failed`, ['203.0.113.8', '113.8'], ['•']);
  }

  // F. Lead #104 label-colon-attached IPv6:
  // 标签（src/dst/addr/via/IP/ip6）× IPv6（公网压缩、公网8组、内网压缩、内网8组）× 尾部（无、空格、->、句点、逗号、_、中文）= 168 combos.
  const labels = ['src', 'dst', 'addr', 'via', 'IP', 'ip6'];
  const v6Variants = [
    { kind: 'pub', ip: '2606:4700:4700::1111', noLeak: ['1111'], must: ['2606:4700:••••'] },
    { kind: 'pub', ip: '2408:8207:a11c:b22d:1:2:3:d44f', noLeak: ['a11c', 'b22d', 'd44f'], must: ['2408:8207:••••'] },
    { kind: 'priv', ip: 'fe80::1', must: ['fe80::1'] },
    { kind: 'priv', ip: 'fd12:3456:789a:bcde:1234:5678:9abc:def0', must: ['fd12:3456:789a:bcde:1234:5678:9abc:def0'] }
  ];
  const tails = ['', ' next', '->z', '. next', ', next', '_tail', '网络'];
  for (const lb of labels) for (const v of v6Variants) for (const tl of tails) {
    // For private IPv6 require exact contiguous `${lb}:${ip}` substring preserved (covers label + unmodified IP even with suffix).
    const must = v.kind === 'priv' ? [`${lb}:${v.ip}`] : [`${lb}:`, ...v.must];
    add('lbl-' + v.kind, `${lb}:${v.ip}${tl}`, v.noLeak || [], must);
  }
  // Additional named exact/predicate cases from #104 examples and non-over-mask controls.
  add('lbl-extra-pub', 'IP:2408:8207:a11c:b22d:1:2:3:d44f', ['a11c', 'b22d', 'd44f'], ['IP:', '2408:8207:••••']);
  add('lbl-extra-priv', 'via:fe80::1', [], ['via:fe80::1']);
  add('lbl-extra-priv', 'ip6:fe80::1', [], ['ip6:fe80::1']);
  add('lbl-extra-priv', 'dst:fe80::1', [], ['dst:fe80::1']);
  add('lbl-extra-priv', 'addr:fd12:3456::9', [], ['addr:fd12:3456::9']);
  // Non-over-mask and special form controls (peer:/DNS: untouched, dead:beef, 12:34:56, MAC, a:b, ::1, ::ffff:x normal).
  for (const keep of ['dead:beef', '12:34:56', 'aa:bb:cc:dd:ee:ff', '52:54:00:12:34:56', 'a:b', '::1']) {
    add('ctrl-keep', `prefix ${keep} suffix`, [], [keep]);
  }
  add('ctrl-compressed-start', '::1 and ::ffff:203.0.113.8', ['113.8'], ['::1', '•']);
  // Peer:/DNS: context full-mask rules must remain intact (assert masked and no tail leak).
  add('ctx-peer-mask', 'peer: 2408:8207:a11c:b22d::d44f', ['b22d', 'd44f'], ['•']);
  add('ctx-dns-mask', 'DNS: 2408:8207:a11c:b22d::d44f', ['b22d', 'd44f'], ['•']);

  const failures = [];
  let exactFails = 0, matrixFails = 0, matrixChecked = 0, idemFails = 0;
  for (const c of exactCases) {
    const out = redactText(c.input);
    if (out !== c.expected) { exactFails++; failures.push({ id: c.id, kind: 'exact', input: c.input, expected: c.expected, actual: out }); }
    idemFails += redactText(out) === out ? 0 : 1;
  }
  for (const m of matrix) {
    matrixChecked++;
    const out = redactText(m.input);
    const errs = [];
    const leaked = m.noLeak.filter((s) => out.includes(s));
    if (leaked.length) errs.push('leaked:' + leaked.join('|'));
    const missing = m.must.filter((s) => !out.includes(s));
    if (missing.length) errs.push('missing:' + missing.join('|'));
    idemFails += redactText(out) === out ? 0 : 1;
    if (errs.length) { matrixFails++; if (failures.length < 200) failures.push({ cat: m.cat, input: m.input, actual: out, errs }); }
  }

  // Real browser log display and masked copy check on rejection/#104 headline inputs.
  const headlines = [
    { id: 'h1', input: 'invalid endpoint 203.0.113.8:99999', noLeak: ['113.8', '203.0.113.8'] },
    { id: 'h2', input: '203.0.113.8/203.0.113.9:51820', noLeak: ['113.8', '113.9', '203.0.113.8', '203.0.113.9'] },
    { id: 'h3', input: 'a203.0.113.8:51820 and ep203.0.113.8:51820', noLeak: ['113.8'] },
    { id: 'h4', input: '10.0.0.2/255.255.255.0 keep private intact', noLeak: [], must: ['10.0.0.2/255.255.255.0'] },
    { id: 'h5', input: 'dst:2606:4700:4700::1111 and dst:fe80::1', noLeak: ['1111'], must: ['dst:2606:4700:••••', 'dst:fe80::1'] },
    { id: 'h6', input: 'src:fe80::1->z via:fd12:3456::9', noLeak: [], must: ['src:fe80::1->z', 'via:fd12:3456::9'] }
  ];
  const hText = headlines.map((h) => `${h.id} | ${h.input}`).join('\n');
  await evalJS(`(() => {
    window.__T19G3_ORIG_EXEC__ = window.ksu.exec;
    const extra = ${JSON.stringify(hText + '\n')};
    const orig = window.__T19G3_ORIG_EXEC__;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return orig(cmd, opts, cbName);
      const cb = window[cbName];
      window[cbName] = function(errno, stdout, stderr) {
        if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:LOG===/.test(stdout)) {
          stdout = stdout.replace(/===WGKSU_SEC_[0-9a-f]+:RRLOG===/, (header) => extra + header);
        }
        if (typeof cb === 'function') return cb(errno, stdout, stderr);
      };
      return orig(cmd, opts, cbName);
    };
  })()`);

  let pageIssues = 0;
  const pageErrs = [];
  try {
    await ensureMasked();
    await goTab('logs');
    await goLogTab('runtime');
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('h1 |')`, 6000);
    await sleep(120);
    const domLines = await evalJS(`document.getElementById('runtimeLogBox').innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
    const boxHtml = await evalJS(`document.getElementById('runtimeLogBox').innerHTML`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyRuntimeLogBtn').click()`);
    await sleep(150);
    const copied = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
    const copyLines = copied.split('\n').map((s) => s.trim()).filter(Boolean);
    for (const h of headlines) {
      const d = domLines.find((l) => l.startsWith(h.id + ' | ')) || '';
      const c = copyLines.find((l) => l.startsWith(h.id + ' | ')) || '';
      for (const [where, line] of [['dom', d], ['copy', c]]) {
        const leaked = h.noLeak.filter((s) => line.includes(s));
        const missing = (h.must || []).filter((s) => !line.includes(s));
        if (!line || leaked.length || missing.length) {
          pageIssues++;
          pageErrs.push({ id: h.id, where, actual: line, leaked, missing });
        }
      }
    }
    const boxLeaks = ['113.8', '113.9', '1111'].filter((s) => boxHtml.includes(s));
    if (boxLeaks.length) { pageIssues++; pageErrs.push({ type: 'box-html', boxLeaks }); }
  } finally {
    await evalJS(`(() => {
      if (window.__T19G3_ORIG_EXEC__) window.ksu.exec = window.__T19G3_ORIG_EXEC__;
      delete window.__T19G3_ORIG_EXEC__;
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(180);
    await goTab('overview');
    await ensureMasked();
  }

  if (exactFails || matrixFails || idemFails || pageIssues) {
    const diagPath = path.join(os.tmpdir(), `wgksu-t19-g3-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify({ exactTotal: exactCases.length, exactFails, matrixTotal: matrix.length, matrixChecked, matrixFails, idemFails, pageIssues, pageErrs, failures: failures.slice(0, 120) }, null, 2));
    return `T19 group3: exactFail=${exactFails}/${exactCases.length}, matrixFail=${matrixFails}/${matrixChecked}, idemFail=${idemFails}, pageIssues=${pageIssues}; diag=${diagPath}`;
  }
  const okPath = path.join(os.tmpdir(), `wgksu-t19-g3-ok-${process.pid}.json`);
  fs.writeFileSync(okPath, JSON.stringify({ exactTotal: exactCases.length, matrixChecked, pageChecks: headlines.length * 2 }, null, 2));
  return true;
});

await step('ssid-overlap-source-sentence-matrix', async () => {
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const si = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const ei = htmlText.indexOf('  function scopeForCurrentTab() {', si);
  if (si < 0 || ei <= si) return 'redaction block markers not found';
  const blockCode = htmlText.slice(si, ei);

  // Independent loader per (source, ssid) so cache/literal state cannot bleed across sources or forms.
  const loadRedactor = (ssid, source) => {
    const netWifi = source === 'current' ? ssid : '';
    const autoSsids = source === 'rule' ? [ssid] : [];
    const savedWifi = source === 'saved' ? [ssid] : [];
    const state = {
      snapshot: {
        cur: 'wg0', publicKey: K.ifacePub,
        conf: '[Interface]\nPrivateKey = ' + K.ifacePriv + '\n[Peer]\nEndpoint = vpn.known.example:51820\nEndpoint = ' + S.domain1 + ':51837',
        wgDump: { peerOrder: [], peers: {} }, wgShow: { peers: [] },
        net: { wifiSsid: netWifi }, autoSsids, dnsStatus: null
      },
      autoDraft: { iface: 'wg0', ssids: [] }, savedWifi, lastGenKeys: null
    };
    const sandbox = {
      state, MASK_TOKEN: '••••••••', MASK_KEY: '••••••••••••',
      literalReCacheKey: null, literalReCache: null, t: (x) => String(x)
    };
    vm.runInNewContext(blockCode + '\nthis.__api = { redactText };', sandbox);
    return sandbox.__api.redactText;
  };

  // SSID forms per #115/#118: domain, known-domain overlap, URL, URL with '=' query, public IP, dotted, parens, CJK+dot, pure CJK, short https/com/vpn.
  const ssidForms = [
    { id: 'domain', value: 'John.Smith Home' },
    { id: 'dotted-domain', value: 'Cafe.Net Guest' },
    { id: 'known-domain', value: 'Bob vpn.known.example guest' },
    { id: 'url', value: 'Bob https://cafe.example.com/x guest' },
    { id: 'url-query', value: 'Bob https://cafe.example.com:8443/a?b=c guest' },
    { id: 'pub-ip', value: 'Bob 203.0.113.8 guest' },
    { id: 'parens', value: 'Cafe (5G) Guest' },
    { id: 'cjk-dot', value: '注.公司 Guest' },
    { id: 'cjk-pure', value: '咖啡馆网络' },
    { id: 'short-https', value: 'https' },
    { id: 'short-com', value: 'com' },
    { id: 'short-vpn', value: 'vpn' }
  ];
  const sources = ['current', 'rule', 'saved'];
  // Sentence patterns per #115: standalone, start, end, comment, '=', comment with '=', other domain same line, other public IP + domain same line, (wifi:) label control.
  const templates = [
    { id: 'alone', make: (s) => s },
    { id: 'start', make: (s) => `${s} note777 ok888` },
    { id: 'end', make: (s) => `note777 val888 ${s}` },
    { id: 'comment-eq', make: (s) => `# ${s} = y` },
    { id: 'assign-eq', make: (s) => `keyval = ${s} note777` },
    { id: 'comment-eq2', make: (s) => `# note777 ${s} port=123` },
    { id: 'other-domain', make: (s) => `${s} note777 other-secret.example.net tail999`, extraNoLeak: ['other-secret.example.net', 'other-secret'] },
    { id: 'other-ip-domain', make: (s) => `conn888 ${s} via 198.51.100.99 other.example.net`, extraNoLeak: ['198.51.100.99', '100.99', 'other.example.net'] },
    { id: 'wifi-label-ctrl', make: (s) => `(wifi:${s})` }
  ];

  const fragmentsOf = (s) => {
    const parts = s.split(/[\s=:#()"/.?]+/).filter((t) => t.length >= 3);
    const all = [...new Set([s, ...parts])];
    if (s.includes('203.0.113.8')) all.push('113.8');
    if (s.includes('cafe.example.com')) all.push('example.com', 'cafe.example.com');
    return [...new Set(all)];
  };

  const failures = [];
  let matrixTotal = 0, matrixFails = 0, idemChecks = 0, idemFails = 0;
  for (const f of ssidForms) for (const src of sources) {
    const redactText = loadRedactor(f.value, src);
    const baseFrags = fragmentsOf(f.value);
    for (const t of templates) {
      matrixTotal++;
      const line = t.make(f.value);
      const noLeak = [...new Set([...baseFrags, ...(t.extraNoLeak || [])])];
      const out = redactText(line);
      const errs = [];
      const leaked = noLeak.filter((s) => out.includes(s));
      if (leaked.length) errs.push('leaked:' + leaked.join('|'));
      if (!out.includes('•')) errs.push('no-mask');
      idemChecks++;
      const twice = redactText(out);
      if (twice !== out) { errs.push('not-idempotent'); idemFails++; }
      if (errs.length) { matrixFails++; failures.push({ where: 'matrix', form: f.id, src, tpl: t.id, line, out, errs }); }
    }
  }

  // Short-word SSID URL-safety controls: known short SSID https/com/vpn must not make other URL/domain/IP leak.
  let shortUrlTotal = 0, shortUrlFails = 0;
  const shortUrlLines = [
    { make: (w) => `visit https://outside-portal.example.net:51820/path note777`, noLeak: ['outside-portal', 'outside-portal.example.net'] },
    { make: (w) => `open http://outside-portal.example.net/a end 198.51.100.77`, noLeak: ['outside-portal', '198.51.100.77', '100.77'] },
    { make: (w) => `domain outside-portal.example.net note777`, noLeak: ['outside-portal'] },
    { make: (w) => `connected ${w} now`, noLeak: null } // filled with short word w below
  ];
  for (const w of ['https', 'com', 'vpn']) for (const src of sources) {
    const redactText = loadRedactor(w, src);
    shortUrlLines.forEach((u, ui) => {
      shortUrlTotal++;
      const line = u.make(w);
      const noLeak = u.noLeak || [w];
      const out = redactText(line);
      const leaked = noLeak.filter((s) => out.includes(s));
      idemChecks++;
      const idemOk = redactText(out) === out;
      if (!idemOk) idemFails++;
      if (leaked.length || !out.includes('•') || !idemOk) {
        shortUrlFails++;
        failures.push({ where: 'short-url', short: w, src, idx: ui, line, out, leaked, idemOk });
      }
    });
  }

  // Real browser runtime log assertion (DOM lines, copy lines, box innerHTML) with known rule SSIDs.
  const pageSsids = ['John.Smith Home', 'Cafe.Net Guest', 'Bob https://cafe.example.com/x guest', 'Bob 203.0.113.8 guest', 'https'];
  const browserCases = [
    { tag: 'bs0', text: 'connected John.Smith Home note777 now', noLeak: ['John', 'Smith', 'John.Smith', 'Home'] },
    { tag: 'bs1', text: '# Cafe.Net Guest = y', noLeak: ['Cafe.Net', 'Cafe', 'Guest'] },
    { tag: 'bs2', text: `Bob https://cafe.example.com/x guest note777`, noLeak: ['Bob', 'cafe.example.com', 'guest'] },
    { tag: 'bs3', text: 'via Bob 203.0.113.8 guest end999', noLeak: ['203.0.113.8', '113.8', 'guest'] },
    { tag: 'bs4', text: 'conn888 https note777', noLeak: ['https'] }
  ];
  const browserText = browserCases.map((b) => `${b.tag} | ${b.text}`).join('\n');
  const origSsids = await evalJS(`window.__MOCK_STATE__.autotunnel.wg0.ssids.slice()`);
  await evalJS(`(() => {
    window.__MOCK_STATE__.autotunnel.wg0.ssids = window.__MOCK_STATE__.autotunnel.wg0.ssids.concat(${JSON.stringify(pageSsids)});
    window.__T19SSID_ORIG_EXEC__ = window.ksu.exec;
    const extra = ${JSON.stringify(browserText + '\n')};
    const orig = window.__T19SSID_ORIG_EXEC__;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return orig(cmd, opts, cbName);
      const cb = window[cbName];
      window[cbName] = function(errno, stdout, stderr) {
        if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:LOG===/.test(stdout)) {
          stdout = stdout.replace(/===WGKSU_SEC_[0-9a-f]+:RRLOG===/, (header) => extra + header);
        }
        if (typeof cb === 'function') return cb(errno, stdout, stderr);
      };
      return orig(cmd, opts, cbName);
    };
    document.getElementById('refreshBtn').click();
  })()`);

  let pageChecked = 0, pageIssues = 0;
  const pageErrs = [];
  try {
    await ensureMasked();
    await goTab('logs');
    await goLogTab('runtime');
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('bs0 |')`, 6000);
    await sleep(120);
    const domLines = await evalJS(`document.getElementById('runtimeLogBox').innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
    const boxHtml = await evalJS(`document.getElementById('runtimeLogBox').innerHTML`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyRuntimeLogBtn').click()`);
    await sleep(160);
    const copied = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
    const copyLines = copied.split('\n').map((s) => s.trim()).filter(Boolean);
    for (const b of browserCases) {
      const d = domLines.find((l) => l.startsWith(b.tag + ' | ')) || '';
      const c = copyLines.find((l) => l.startsWith(b.tag + ' | ')) || '';
      for (const [where, line] of [['dom', d], ['copy', c]]) {
        pageChecked++;
        const leaked = b.noLeak.filter((s) => line.includes(s));
        if (!line || leaked.length || !line.includes('•')) {
          pageIssues++;
          pageErrs.push({ tag: b.tag, where, actual: line, leaked });
        }
      }
    }
    const htmlLeaks = ['John', 'Smith', 'Cafe.Net', 'cafe.example.com', '113.8'].filter((s) => boxHtml.includes(s));
    if (htmlLeaks.length) { pageIssues++; pageErrs.push({ type: 'box-html-leak', htmlLeaks }); }
  } finally {
    await evalJS(`(() => {
      if (window.__T19SSID_ORIG_EXEC__) window.ksu.exec = window.__T19SSID_ORIG_EXEC__;
      delete window.__T19SSID_ORIG_EXEC__;
      document.getElementById('refreshBtn').click();
    })()`);
    await evalJS(`window.__MOCK_STATE__.autotunnel.wg0.ssids = ${JSON.stringify(origSsids)};`);
    await sleep(180);
    await goTab('overview');
    await ensureMasked();
  }

  if (matrixFails || shortUrlFails || idemFails || pageIssues) {
    const diagPath = path.join(os.tmpdir(), `wgksu-t19-ssid-${process.pid}.json`);
    fs.writeFileSync(diagPath, JSON.stringify({
      matrixTotal, matrixFails, shortUrlTotal, shortUrlFails, idemChecks, idemFails, pageChecked, pageIssues,
      pageErrs, sampleFailures: failures.slice(0, 40)
    }, null, 2));
    return `T19 ssid failed: matrix=${matrixFails}/${matrixTotal}, shortUrl=${shortUrlFails}/${shortUrlTotal}, idem=${idemFails}, page=${pageIssues}; diag=${diagPath}`;
  }
  const okPath = path.join(os.tmpdir(), `wgksu-t19-ssid-ok-${process.pid}.json`);
  fs.writeFileSync(okPath, JSON.stringify({ matrixTotal, matrixFails: 0, shortUrlTotal, shortUrlFails: 0, idemChecks, idemFails: 0, pageChecked, pageIssues: 0 }, null, 2));
  return true;
});

// --- T23 hostname redaction regressions (begin) ---
{
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const redactStart = htmlText.indexOf('// --- Display-only Sensitive Data Redaction ---');
  const redactEnd = htmlText.indexOf('  function scopeForCurrentTab() {', redactStart);
  if (redactStart < 0 || redactEnd <= redactStart) {
    await step('hostname-shapes-sources-sentences-matrix', async () => 'redaction block markers not found');
  } else {
    const blockCode = htmlText.slice(redactStart, redactEnd);
    const redactScript = new vm.Script(blockCode + '\nthis.__api = { redactText, redactConfigText };');

    const loadApi = (opts = {}) => {
      const conf = opts.conf !== undefined ? opts.conf : (
        '[Interface]\nDNS = ' + (opts.dns || '192.0.2.53') + '\n[Peer]\nEndpoint = ' + (opts.ep !== undefined ? opts.ep : 'vpn.known.example:51820')
      );
      const sandbox = {
        state: {
          snapshot: {
            cur: 'wg0',
            publicKey: '',
            conf,
            wgDump: opts.wgDump || { peerOrder: [], peers: {} },
            wgShow: { peers: [] },
            net: { wifiSsid: '' },
            autoSsids: [],
            dnsStatus: opts.dnsStatus || null
          },
          autoDraft: { iface: 'wg0', ssids: [] },
          savedWifi: [],
          lastGenKeys: null
        },
        MASK_TOKEN: '••••••••',
        MASK_KEY: '••••••••••••',
        MASK_IP4: '•••.•••.•••.•••',
        MASK_IP6: '••••::••••',
        MASK_PORT: '••••',
        MASK_ENDPOINT: '••••••••:••••',
        literalReCacheKey: null,
        literalReCache: null,
        t: (k) => String(k)
      };
      const ctx = vm.createContext(sandbox);
      redactScript.runInContext(ctx);
      return sandbox.__api;
    };

    // Needles include full lowercase name plus word runs >=3 ASCII letters/digits or >=2 non-ASCII chars,
    // so partial leaks from '@ / = , ( )' names are caught without matching label words outside pre/post.
    const leakNeedles = (h) => {
      const s = String(h);
      const lower = s.toLowerCase();
      const out = new Set();
      if (lower.length >= 2) out.add(lower);
      const runs = lower.match(/[\p{L}\p{N}]+/gu) || [];
      for (const r of runs) {
        if (r.length >= 3 || (r.length >= 2 && /[^\x00-\x7f]/.test(r))) out.add(r);
      }
      return [...out];
    };

    // Checks region between preserved pre and preserved post so label words like 'host' never self-collide.
    const checkMaskedRegion = (out, h, pre, post, label) => {
      const errs = [];
      let rest = out;
      if (pre) {
        if (!out.startsWith(pre)) errs.push(label + ':pre-altered:' + out.slice(0, Math.max(pre.length, 24)));
        else rest = out.slice(pre.length);
      }
      let mid = rest;
      if (post) {
        if (rest.endsWith(post)) mid = rest.slice(0, rest.length - post.length);
        else errs.push(label + ':post-altered');
      }
      const low = mid.toLowerCase();
      const leaked = leakNeedles(h).filter((n) => low.includes(n));
      if (leaked.length) errs.push(label + ':leak=' + leaked.join('|'));
      if (!mid.includes('•')) errs.push(label + ':no-mask');
      return errs;
    };

    const recordIdem = (api, fn, out, errs, label) => {
      const twice = fn(out);
      if (twice !== out) errs.push(label + ':not-idempotent');
    };

    const writeDiag = (tag, payload) => {
      const p = path.join(os.tmpdir(), `wgksu-t23-${tag}-${process.pid}.json`);
      fs.writeFileSync(p, JSON.stringify(payload, null, 2));
      return p;
    };

    const installLogAndConfOverride = (confText, logExtraLines, dnsExtraLines) => evalJS(`(() => {
      const mock = window.__MOCK_STATE__;
      mock.files['/data/adb/wireguard/wg0.conf'] = ${JSON.stringify(confText)};
      window.__T23_ORIG_EXEC__ = window.ksu.exec;
      const orig = window.__T23_ORIG_EXEC__;
      const logExtra = ${JSON.stringify(logExtraLines.length ? logExtraLines.join('\n') + '\n' : '')};
      const dnsExtra = ${JSON.stringify(dnsExtraLines.length ? '\n' + dnsExtraLines.join('\n') : '')};
      window.ksu.exec = (cmd, opts, cbName) => {
        if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return orig(cmd, opts, cbName);
        const cb = window[cbName];
        window[cbName] = function(errno, stdout, stderr) {
          if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:RRLOG===/.test(stdout)) {
            if (logExtra) stdout = stdout.replace(/===WGKSU_SEC_[0-9a-f]+:RRLOG===/, (header) => logExtra + header);
            if (dnsExtra) stdout = stdout.replace(/\\n===WGKSU_SEC_[0-9a-f]+:END===/, (header) => dnsExtra + header);
          }
          if (typeof cb === 'function') return cb(errno, stdout, stderr);
        };
        return orig(cmd, opts, cbName);
      };
      document.getElementById('refreshBtn').click();
    })()`);

    const restoreExecAndConf = (origConf) => evalJS(`(() => {
      window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf'] = ${JSON.stringify(origConf)};
      if (window.__T23_ORIG_EXEC__) window.ksu.exec = window.__T23_ORIG_EXEC__;
      delete window.__T23_ORIG_EXEC__;
      document.getElementById('refreshBtn').click();
    })()`);

    await step('hostname-shapes-sources-sentences-matrix', async () => {
      const baseShapes = [
        ['num-1home', '1home'], ['num-3d', '3d-printer'], ['num-alnum', '1a2b'],
        ['lead-hy', '-host'], ['trail-hy', 'host-'], ['multi-lead-hy', '-x.lan'], ['multi-trail-hy', 'host-.lan'],
        ['under', 'my_nas'], ['multi-under', 'my_home.example.com'],
        ['single', 'homeserver'], ['single-digit', 'router9'], ['multi', '1home.lan'],
        ['cjk', '例子'], ['cjk-multi', '例子.中国'], ['latin-cjk-acc', 'bücher.example'],
        ['upper', 'UPPER'], ['upper-multi', 'Home.LAN'],
        ['puny', 'xn--fiq.example'], ['puny-tld', 'sub.xn--fiqs8s']
      ];
      // Sources: config Endpoint, config DNS, unknown (not in config/dns/wgDump) with explicit context.
      const sources = ['endpoint', 'dns', 'unknown'];
      const apiCache = new Map();
      const getApi = (h, src) => {
        const key = src + '|' + h;
        if (!apiCache.has(key)) {
          if (src === 'endpoint') apiCache.set(key, loadApi({ ep: h + ':51820' }));
          else if (src === 'dns') apiCache.set(key, loadApi({ ep: 'vpn.known.example', dns: h + ', 192.0.2.53' }));
          else apiCache.set(key, loadApi({ ep: 'cfg-unrelated-host.example.net', dns: '192.0.2.53' }));
        }
        return apiCache.get(key);
      };

      // Each template: pre/post preserved around host region; for unknown source bare-tail patterns
      // are expressed with explicit context/labels per T22 B/D1/D2 scope.
      const templatesFor = (src) => {
        const common = [
          { id: 'wg3144', mode: 't', pre: '2026-12-24 11:20:01 [wg0] system DNS could not resolve endpoint ', post: '; trying wg resolver once', make: (x, pre, post) => pre + x + post },
          { id: 'wg3144-bare', mode: 't', pre: 'system DNS could not resolve endpoint ', post: '; trying wg resolver once', make: (x, pre, post) => pre + x + post },
          { id: 'wg3922', mode: 't', pre: '2026-12-24 11:20:02 [wg0] failed to apply re-resolved endpoint ', post: '', make: (x, pre, post) => pre + x + post },
          { id: 'd1-reresolve', mode: 't', pre: '2026-12-24 11:20:03 wg0: ', post: '', make: (x) => '2026-12-24 11:20:03 wg0: ' + x + ' 198.51.100.9 -> 203.0.113.8', rawPost: ' 198.51.100.9 -> 203.0.113.8', midNoIpSuffix: true },
          { id: 'reresolve-tag', mode: 't', pre: '[reresolve] wg0: ', post: ' changed 198.51.•.• -> 203.0.•.•', make: (x) => '[reresolve] wg0: ' + x + ' changed 198.51.100.9 -> 203.0.113.8', checkRenderedPost: true },
          { id: 'url', mode: 't', pre: 'https://', post: '/p', make: (x, pre, post) => pre + x + post },
          { id: 'endpoint-ctx-port', mode: 't', pre: 'endpoint ', post: ':51820 tail9', make: (x, pre, post) => pre + x + post },
          { id: 'config-ep', mode: 'c', pre: 'Endpoint = ', post: '', make: (x, pre) => pre + x + ':51820' }
        ];
        if (src !== 'unknown') {
          common.push(
            { id: 'comment-ep-port', mode: 'c', pre: '# old ', post: ':51820 keepc', make: (x, pre, post) => pre + x + post },
            { id: 'comment-hash', mode: 'c', pre: '# note ', post: ' endc', make: (x, pre, post) => pre + x + post },
            { id: 'arrow', mode: 't', pre: 'q7 ', post: '->x', make: (x, pre, post) => pre + x + post },
            { id: 'period', mode: 't', pre: 'q7 ', post: '. next777', make: (x, pre, post) => pre + x + post },
            { id: 'semicolon', mode: 't', pre: 'q7 ', post: '; next777', make: (x, pre, post) => pre + x + post },
            { id: 'standalone', mode: 't', pre: '', post: '', make: (x) => x },
            { id: 'upper-inline', mode: 't', pre: 'q7 ', post: ' up888', make: (x, pre, post) => pre + x.toUpperCase() + post, hostForLeak: (x) => x.toLowerCase() }
          );
        } else {
          common.push(
            { id: 'comment-ep-port', mode: 'c', pre: '# endpoint ', post: ':51820 keepc', make: (x, pre, post) => pre + x + post },
            { id: 'arrow-ctx', mode: 't', pre: 'endpoint ', post: '->', make: (x, pre, post) => pre + x + post },
            { id: 'period-ctx', mode: 't', pre: 'endpoint ', post: ':51820. next777', make: (x, pre) => pre + x + ':51820. next777', checkRenderedPost: true },
            { id: 'semicolon-ctx', mode: 't', pre: 'endpoint ', post: '; next777', make: (x, pre) => pre + x + ':51820; next777' },
            { id: 'host-ctx-port', mode: 't', pre: 'host: ', post: ':51820 tail9', make: (x, pre, post) => pre + x + post }
          );
        }
        return common;
      };

      const failures = [];
      const counts = { total: 0, fail: 0, idem: 0, idemFail: 0, bySrc: { endpoint: [0, 0], dns: [0, 0], unknown: [0, 0] } };
      for (const [shapeId, h] of baseShapes) {
        for (const src of sources) {
          const api = getApi(h, src);
          for (const t of templatesFor(src)) {
            counts.total++;
            counts.bySrc[src][0]++;
            const line = t.make(h, t.pre, t.post);
            const f = t.mode === 'c' ? api.redactConfigText : api.redactText;
            const out = f(line);
            // For lines with public IPs in post, post is IP-masked by policy; slice only pre then strip known masked post via split.
            let errs = [];
            if (t.midNoIpSuffix) {
              const maskedPost = t.rawPost.replace('198.51.100.9', '198.51.•.•').replace('203.0.113.8', '203.0.•.•');
              const postRendered = t.checkRenderedPost ? t.post : maskedPost;
              errs = checkMaskedRegion(out, h, t.pre, postRendered, t.id);
            } else if (t.checkRenderedPost) {
              errs = checkMaskedRegion(out, h, t.pre, t.post, t.id);
            } else if (t.id === 'config-ep') {
              // maskEndpointValue preserves ':51820' for all base shapes (no '/'), assert port visible.
              errs = checkMaskedRegion(out, h, t.pre, ':51820', t.id);
            } else {
              errs = checkMaskedRegion(out, h, t.pre, t.post, t.id);
            }
            // For d1-reresolve also verify timestamp prefix and arrow survived.
            if (t.id === 'd1-reresolve' && !out.includes(' -> ')) errs.push(t.id + ':arrow-lost');
            counts.idem++;
            const twice = f(out);
            if (twice !== out) { counts.idemFail++; errs.push(t.id + ':not-idempotent'); }
            if (errs.length) {
              counts.fail++;
              counts.bySrc[src][1]++;
              if (failures.length < 400) failures.push({ shapeId, h, src, tpl: t.id, line, out, errs });
            }
          }
        }
      }

      // Real browser page: config preview (DOM .cfg-line text, innerHTML, attributes, copyConfigBtn)
      // and runtime log (real timestamped wg_log lines: DOM row text/HTML/attrs and copyRuntimeLogBtn).
      await ensureMasked();
      await setLang('en');
      const origConf = await evalJS(`window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf']`);
      const pageConf = [
        '[Interface]',
        'PrivateKey = ' + K.ifacePriv,
        'DNS = 1home-dns.lan, 192.0.2.53',
        'ListenPort = 52888',
        '',
        '[Peer]',
        'PublicKey = ' + K.peer1Pub,
        'Endpoint = 1home:51841',
        'AllowedIPs = 0.0.0.0/0',
        '',
        '[Peer]',
        'PublicKey = ' + K.peer2Pub,
        'Endpoint = host-.lan:51842',
        '# old 1home endpoint pgc1',
        '# endpoint my_nas:51820 pgc2',
        'Endpoint = homeserver:51843 # homeserver note',
        '# control homeserver-2 pgc3'
      ].join('\n');
      const pageRt = [
        '2026-12-24 11:30:01 [wg0] system DNS could not resolve endpoint 1home; trying wg resolver once',
        '2026-12-24 11:30:02 [wg0] failed to apply re-resolved endpoint host-.lan'
      ];
      const pageStats = { cfgChecks: 0, cfgFails: 0, rtChecks: 0, rtFails: 0, htmlChecks: 0, htmlFails: 0 };
      const pageErrs = [];
      try {
        await installLogAndConfOverride(pageConf, pageRt, []);
        await ensureMasked();
        await goTab('config');
        await ensureMasked();
        await waitFor(`document.getElementById('configView').innerText.includes('51843')`, 7000);
        await sleep(120);
        const cfgDom = await evalJS(`(() => {
          const box = document.getElementById('configView');
          return {
            lines: [...box.querySelectorAll('.cfg-line')].map((e) => e.textContent),
            html: box.innerHTML,
            attrs: [...box.querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join(' | ')
          };
        })()`);
        await evalJS(`window.__COPIED__ = window.__COPIED__ || []; document.getElementById('copyConfigBtn').click();`);
        await sleep(160);
        const copiedConf = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
        const cfgExpect = [
          { find: ':51841', noLeak: ['1home'], must: [':51841', '•'], tag: 'ep-1home' },
          { find: ':51842', noLeak: ['host-.lan', 'host-'], must: [':51842', '•'], tag: 'ep-host-' },
          { find: 'pgc1', noLeak: ['1home'], must: ['pgc1', '•'], tag: 'comment-known-1home' },
          { find: 'pgc2', noLeak: ['my_nas'], must: ['pgc2', ':51820', '•'], tag: 'comment-ctx-my_nas' },
          { find: ':51843', noLeak: [], must: [':51843', '•'], tag: 'ep-homeserver' },
          { find: 'pgc3', noLeak: ['••••-2'], must: ['homeserver-2', 'pgc3'], tag: 'homeserver-2-keep' }
        ];
        for (const e of cfgExpect) {
          const domLine = cfgDom.lines.find((l) => l.includes(e.find)) || '';
          const copyLine = copiedConf.split('\n').find((l) => l.includes(e.find)) || '';
          for (const [where, line] of [['dom', domLine], ['copy', copyLine]]) {
            pageStats.cfgChecks++;
            const missing = e.must.filter((m) => !line.includes(m));
            const leaked = e.noLeak.filter((s) => line.includes(s));
            if (!line || missing.length || leaked.length) {
              pageStats.cfgFails++;
              pageErrs.push({ tag: e.tag, where, line, missing, leaked });
            }
          }
        }
        for (const s of ['1home', 'host-.lan', '1home-dns.lan', 'my_nas']) {
          for (const [where, hay] of [['cfg-html', cfgDom.html], ['cfg-attrs', cfgDom.attrs], ['cfg-copy', copiedConf]]) {
            pageStats.htmlChecks++;
            if (hay.includes(s)) { pageStats.htmlFails++; pageErrs.push({ tag: 'cfg-box-leak', where, s }); }
          }
        }

        await goTab('logs');
        await goLogTab('runtime');
        await ensureMasked();
        await waitFor(`[...document.querySelectorAll('#runtimeLogBox .log-ts')].some((e) => e.textContent === '2026-12-24 11:30:01')`, 7000);
        await sleep(120);
        const rtDom = await evalJS(`(() => {
          const box = document.getElementById('runtimeLogBox');
          const rows = [...box.querySelectorAll('.log-line')].map((el) => ({
            ts: (el.querySelector('.log-ts') || {}).textContent || '',
            msg: (el.querySelector('span:last-child') || {}).textContent || '',
            text: el.textContent || ''
          }));
          return {
            rows,
            html: box.innerHTML,
            attrs: [...box.querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join(' | ')
          };
        })()`);
        await evalJS(`document.getElementById('copyRuntimeLogBtn').click()`);
        await sleep(160);
        const copiedRt = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
        const rtExpect = [
          { ts: '2026-12-24 11:30:01', noLeak: ['1home'], mustInMsg: ['system DNS could not resolve endpoint ', '••••••••', '; trying wg resolver once'] },
          { ts: '2026-12-24 11:30:02', noLeak: ['host-.lan', 'host-'], mustInMsg: ['failed to apply re-resolved endpoint ', '••••••••'] }
        ];
        for (const e of rtExpect) {
          const r = rtDom.rows.find((x) => x.ts === e.ts) || { msg: '', text: '' };
          const c = copiedRt.split('\n').find((l) => l.startsWith(e.ts + ' ')) || '';
          pageStats.rtChecks++;
          if (!r.text || e.noLeak.some((s) => r.text.includes(s)) || e.mustInMsg.some((m) => !r.msg.includes(m))) {
            pageStats.rtFails++;
            pageErrs.push({ tag: 'rt-dom', ts: e.ts, row: r });
          }
          pageStats.rtChecks++;
          if (!c || e.noLeak.some((s) => c.includes(s)) || !c.includes('••••••••')) {
            pageStats.rtFails++;
            pageErrs.push({ tag: 'rt-copy', ts: e.ts, line: c });
          }
        }
        for (const s of ['1home', 'host-.lan']) {
          for (const [where, hay] of [['rt-html', rtDom.html], ['rt-attrs', rtDom.attrs], ['rt-copy-all', copiedRt]]) {
            pageStats.htmlChecks++;
            if (hay.includes(s)) { pageStats.htmlFails++; pageErrs.push({ tag: 'rt-box-leak', where, s }); }
          }
        }
      } finally {
        await restoreExecAndConf(origConf);
        await sleep(180);
        await goTab('overview');
        await ensureMasked();
      }

      const pageFails = pageStats.cfgFails + pageStats.rtFails + pageStats.htmlFails;
      if (counts.fail || counts.idemFail || pageFails) {
        const diag = writeDiag('shapes', { counts, pageStats, failures, pageErrs });
        return `T23 shapes failed: vm=${counts.fail}/${counts.total}, idem=${counts.idemFail}, page=${pageFails} (cfg=${pageStats.cfgFails},rt=${pageStats.rtFails},html=${pageStats.htmlFails}); diag=${diag}`;
      }
      const okDiag = writeDiag('shapes-ok', { counts, pageStats });
      return true;
    });

    await step('hostname-special-chars-and-known-first-boundary', async () => {
      // #125: non-IP, non-whitespace, >=1 letter enters known set (single-label pure digits excepted).
      // % zone exclusion applies only to IPv6 zones, not foo%bar; known hosts match before context/URL splits.
      const special = [
        'node~foo', 'foo+bar', 'foo!bar', 'foo@bar', 'foo/bar', 'foo=bar', 'foo%bar',
        'foo,bar', 'foo(bar)', 'a..b', '.foo', '*.foo.net', '-abc.net', 'abc-.net'
      ];
      const dnsSafe = (h) => !h.includes(',') && !h.includes('%');
      const failures = [];
      const stats = { total: 0, fail: 0, idem: 0, idemFail: 0, vContexts: 0, vFail: 0 };

      for (const h of special) {
        const srcOpts = [
          ['endpoint', { ep: h + ':51820' }],
          ...(dnsSafe(h) ? [['dns', { ep: 'vpn.known.example', dns: h }]] : []),
          ['wgDump', { ep: 'vpn.known.example', wgDump: { peerOrder: ['pk1'], peers: { pk1: { endpoint: h + ':51820' } } } }]
        ];
        for (const [src, opts] of srcOpts) {
          const api = loadApi(opts);
          const cases = [
            { id: 'v-wgline', pre: 'wg0: ', post: '', make: () => `wg0: ${h} 1.2.3.4 -> 5.6.7.8` },
            { id: 'v-resolve-trying', pre: 'could not resolve endpoint ', post: '; trying', make: () => `could not resolve endpoint ${h}; trying` },
            { id: 'v-apply-failed', pre: 'failed to apply re-resolved endpoint ', post: '', make: () => `failed to apply re-resolved endpoint ${h}` },
            { id: 'v-x-port-y', pre: 'x ', post: ':51820 y', make: () => `x ${h}:51820 y` },
            { id: 'v-alone', pre: '', post: '', make: () => `${h}` },
            { id: 'v-parens', pre: '(', post: ')', make: () => `(${h})` },
            { id: 'v-resolved-ok', pre: 'resolved ', post: ' ok', make: () => `resolved ${h} ok` },
            { id: 'url-authority', pre: 'https://', post: '/p', make: () => `https://${h}/p` },
            { id: 'host-label', pre: 'host: ', post: '', make: () => `host: ${h}` },
            { id: 'arrow', pre: '', post: '->x', make: () => `${h}->x` },
            { id: 'period', pre: '', post: '. next777', make: () => `${h}. next777` },
            { id: 'semicolon', pre: '', post: '; next777', make: () => `${h}; next777` },
            { id: 'upper-alone', pre: '', post: '', make: () => h.toUpperCase(), leakHost: h.toLowerCase() }
          ];
          for (const c of cases) {
            stats.total++;
            if (c.id.startsWith('v-')) stats.vContexts++;
            const line = c.make();
            const out = api.redactText(line);
            // For v-wgline post has masked public IPs; slice pre only and check needles on remainder.
            const post = c.id === 'v-wgline' ? ' 1.2.•.• -> 5.6.•.•' : c.post;
            let errs = checkMaskedRegion(out, c.leakHost || h, c.pre, post, c.id);
            stats.idem++;
            if (api.redactText(out) !== out) { stats.idemFail++; errs = errs.concat(c.id + ':not-idempotent'); }
            if (errs.length) {
              stats.fail++;
              if (c.id.startsWith('v-')) stats.vFail++;
              if (failures.length < 400) failures.push({ h, src, tpl: c.id, line, out, errs });
            }
          }
          // Config Endpoint line itself: whole value masked via maskEndpointValue, no partial host left.
          for (const mode of ['c', 't']) {
            stats.total++;
            const line = `Endpoint = ${h}:51820`;
            const out = mode === 'c' ? api.redactConfigText(line) : api.redactText(line);
            let errs = checkMaskedRegion(out, h, 'Endpoint = ', null, 'cfg-ep');
            // Port preserved when token parses cleanly (all special shapes except foo/bar parse host:port).
            if (!h.includes('/') && !out.includes(':51820')) errs.push('cfg-ep:port-lost');
            stats.idem++;
            if ((mode === 'c' ? api.redactConfigText(out) : api.redactText(out)) !== out) { stats.idemFail++; errs.push('cfg-ep:not-idempotent'); }
            if (errs.length) {
              stats.fail++;
              if (failures.length < 400) failures.push({ h, src, tpl: 'cfg-ep-' + mode, line, out, errs });
            }
          }
        }
      }
      if (stats.fail || stats.idemFail) {
        const diag = writeDiag('special', { stats, failures });
        return `T23 special-host failed: totalFail=${stats.fail}/${stats.total}, vFail=${stats.vFail}/${stats.vContexts}, idem=${stats.idemFail}; diag=${diag}`;
      }
      writeDiag('special-ok', { stats });
      return true;
    });

    await step('dns-reresolve-fixed-sentences-and-resolve-labels', async () => {
      // Config intentionally changed to an unrelated current endpoint so log hosts are historical/unknown.
      const currentConf = '[Interface]\nDNS = 192.0.2.53\n[Peer]\nEndpoint = brand-new-current.example.net:51820';
      const apiUnknown = loadApi({ conf: currentConf });
      const apiKnown = loadApi({ conf: currentConf + '\nEndpoint = 1home:51820\nEndpoint = my_nas:51820' });

      const d1Hosts = ['oldhome', 'old-nas', '1home', 'my_nas', 'router', '例子', 'secret.zip', 'backup.sh', '-x.lan', 'node~foo', 'wg0.conf'];
      const d2Hosts = ['oldhome', '1home', '3d-printer', 'my_nas', 'secret.zip', 'backup.sh', '例子', '-x.lan', 'node~foo', 'router'];
      const ipPairs = [
        ['198.51.100.9', '203.0.113.8', 'pub4'],
        ['10.0.0.4', '10.0.0.9', 'priv4'],
        ['2606:4700:4700::1111', '2408:8207:a11c:b22d::d44f', 'pub6'],
        ['fd12:3456::10', 'fd12:3456::20', 'priv6']
      ];
      const hostSlots = [
        ...d2Hosts.map((h) => ({ kind: 'name', h })),
        { kind: 'pub4', h: '198.51.100.9' },
        { kind: 'priv4', h: '10.0.0.1' },
        { kind: 'pub6', h: '2606:4700:4700::2222' },
        { kind: 'priv6', h: 'fd12:3456::99' }
      ];

      const ipPolicyErrors = (out, ip, label) => {
        const errs = [];
        if (ip.kind === 'pub4' || ip.kind === 'pub6') {
          if (out.includes(ip.h)) errs.push(label + ':public-ip-full-leak');
          if (!out.includes('•')) errs.push(label + ':public-ip-no-mask');
        } else {
          if (!out.includes(ip.h)) errs.push(label + ':private-ip-not-preserved');
        }
        return errs;
      };

      const stats = { d1Total: 0, d1Fail: 0, d2Total: 0, d2Fail: 0, d3Total: 0, d3Fail: 0, idem: 0, idemFail: 0, multiBlockFail: 0, pageTotal: 0, pageFail: 0 };
      const failures = [];

      // D1: timestamped full reresolve lines, host -> MASK_TOKEN, IPs follow public-head/private-keep policy.
      for (const h of d1Hosts) {
        for (const [ip1, ip2, pairKind] of ipPairs) {
          stats.d1Total++;
          const ts = '2026-12-24 11:41:12';
          const line = `${ts} wg0: ${h} ${ip1} -> ${ip2}`;
          const out = apiUnknown.redactText(line);
          const errs = [];
          if (!out.startsWith(ts + ' wg0: •••••••• ')) errs.push('d1:host-region-not-mask-token');
          if (out.toLowerCase().includes(h.toLowerCase())) errs.push('d1:host-leak');
          if (!out.includes(' -> ')) errs.push('d1:arrow-lost');
          if (pairKind === 'pub4' && (out.includes(ip1) || out.includes(ip2) || !out.includes('198.51.•.•') || !out.includes('203.0.•.•'))) errs.push('d1:pub4-ip-policy');
          if (pairKind === 'priv4' && (!out.includes(ip1) || !out.includes(ip2))) errs.push('d1:priv4-ip-policy');
          if (pairKind === 'pub6' && (out.includes(ip1) || out.includes(ip2))) errs.push('d1:pub6-ip-leak');
          if (pairKind === 'priv6' && (!out.includes(ip1) || !out.includes(ip2))) errs.push('d1:priv6-ip-policy');
          stats.idem++;
          if (apiUnknown.redactText(out) !== out) { stats.idemFail++; errs.push('d1:not-idempotent'); }
          if (errs.length) { stats.d1Fail++; failures.push({ area: 'd1', h, pairKind, line, out, errs }); }
        }
      }

      // D1 multi-line block (gm anchors and line batching).
      {
        const lines = d1Hosts.map((h, i) => `2026-12-24 11:42:${String(i).padStart(2, '0')} wg0: ${h} 198.51.100.9 -> 203.0.113.8`);
        const blockOut = apiUnknown.redactText(lines.join('\n'));
        const outLines = blockOut.split('\n');
        let bad = outLines.length !== lines.length;
        d1Hosts.forEach((h, i) => {
          const l = outLines[i] || '';
          if (!l.includes('••••••••') || l.toLowerCase().includes(h.toLowerCase())) bad = true;
        });
        if (bad || apiUnknown.redactText(blockOut) !== blockOut) stats.multiBlockFail++;
      }

      // D2 + #128 cross: three fixed wgksu sentences x unknown/known x public/private IPv4/IPv6 (both as <host> and IP slots).
      for (const slot of hostSlots) {
        const isIp = slot.kind !== 'name';
        const seenD2 = new Set();
        for (const [ip1, ip2] of ipPairs) {
          const variants = [
            { id: '3144', pre: 'system DNS could not resolve endpoint ', post: '; trying wg resolver once', make: () => `system DNS could not resolve endpoint ${slot.h}; trying wg resolver once` },
            { id: '3144-real', pre: '2026-12-24 11:43:01 [wg0] system DNS could not resolve endpoint ', post: '; trying wg resolver once', make: () => `2026-12-24 11:43:01 [wg0] system DNS could not resolve endpoint ${slot.h}; trying wg resolver once` },
            { id: '3922', pre: 'failed to apply re-resolved endpoint ', post: '', make: () => `failed to apply re-resolved endpoint ${slot.h}` },
            { id: '3922-real', pre: '2026-12-24 11:43:02 [wg0] failed to apply re-resolved endpoint ', post: '', make: () => `2026-12-24 11:43:02 [wg0] failed to apply re-resolved endpoint ${slot.h}` },
            { id: '3916', pre: '[reresolve] wg0: ', post: ` changed ${ip1} -> ${ip2}`, rawPost: ` changed ${ip1} -> ${ip2}`, make: () => `[reresolve] wg0: ${slot.h} changed ${ip1} -> ${ip2}` }
          ];
          for (const v of variants) {
            // 3144/3922 have no IP operand slots; 3916 cross-multiplies all public/private IPv4/IPv6 operand pairs.
            for (const [knownFlag, api] of [[false, apiUnknown], [true, apiKnown]]) {
              // Known api must use slot.h if slot is a known-configured host; for arbitrary names test both unknown and a config-known host explicitly below.
              if (knownFlag && !['1home', 'my_nas'].includes(slot.h)) continue;
              stats.d2Total++;
              const line = v.id === '3916' ? `[reresolve] wg0: ${slot.h} changed ${ip1} -> ${ip2}` : v.make();
              const dedupeKey = String(knownFlag) + '|' + line;
              if (seenD2.has(dedupeKey)) continue;
              seenD2.add(dedupeKey);
              const out = api.redactText(line);
              const errs = [];
              if (!isIp) {
                errs.push(...checkMaskedRegion(out, slot.h, v.pre, v.id === '3916' ? null : v.post, v.id + '-' + knownFlag));
                if (v.id === '3916' && !out.endsWith(' -> ' + out.split(' -> ').pop())) errs.push('3916:suffix-missing');
              } else {
                errs.push(...ipPolicyErrors(out, slot, v.id + '-' + knownFlag));
              }
              // For 3916 verify the <host> token position right after '[reresolve] wg0: ':
              if (v.id === '3916') {
                const afterPre = out.startsWith(v.pre) ? out.slice(v.pre.length) : '';
                const changedIdx = afterPre.indexOf(' changed ');
                const hostRegion = changedIdx >= 0 ? afterPre.slice(0, changedIdx) : afterPre;
                if (!isIp && (hostRegion !== '••••••••')) errs.push('3916:host-token-not-exact-mask');
                if (isIp && slot.kind.startsWith('pub') && hostRegion.includes(slot.h)) errs.push('3916:ip-host-leak');
                if (api.redactText(line) !== out) errs.push('3916:unstable');
              }
              stats.idem++;
              if (api.redactText(out) !== out) { stats.idemFail++; errs.push('d2:not-idempotent'); }
              if (errs.length) {
                stats.d2Fail++;
                if (failures.length < 500) failures.push({ area: 'd2', slot: slot.h, kind: slot.kind, known: knownFlag, tpl: v.id, line, out, errs });
              }
            }
          }
        }
      }
      // Explicit known-host D2 matrix for several known shapes (configured in conf).
      for (const knownH of ['1home', 'my_nas', 'oldhome-k', '3d-printer']) {
        const apiK = loadApi({ conf: `[Peer]\nEndpoint = ${knownH}:51820` });
        for (const line of [
          `system DNS could not resolve endpoint ${knownH}; trying wg resolver once`,
          `failed to apply re-resolved endpoint ${knownH}`,
          `[reresolve] wg0: ${knownH} changed 198.51.100.9 -> 203.0.113.8`
        ]) {
          stats.d2Total++;
          const out = apiK.redactText(line);
          const errs = [];
          if (out.toLowerCase().includes(knownH.toLowerCase()) || !out.includes('••••••••')) errs.push('d2-known-leak');
          stats.idem++;
          if (apiK.redactText(out) !== out) { stats.idemFail++; errs.push('d2-known-idem'); }
          if (errs.length) { stats.d2Fail++; failures.push({ area: 'd2-known', line, out, errs }); }
        }
      }

      // D3: resolve:/resolved:/resolve=/resolved= with spacing variants, '.zip'/'.sh' not excluded in explicit context.
      const d3Labels = ['resolve', 'resolved'];
      const d3Seps = [': ', ':', '= ', '=', ' = '];
      const d3Hosts = ['secret.zip', 'secret.sh', 'backup.sh', '1home', 'homeserver', 'my_nas', 'old-nas', '例子', '-x.lan'];
      for (const l of d3Labels) for (const s of d3Seps) for (const h of d3Hosts) {
        stats.d3Total++;
        const line = `${l}${s}${h} x`;
        const out = apiUnknown.redactText(line);
        const errs = checkMaskedRegion(out, h, l + s, ' x', 'd3');
        stats.idem++;
        if (apiUnknown.redactText(out) !== out) { stats.idemFail++; errs.push('d3:not-idempotent'); }
        if (errs.length) { stats.d3Fail++; if (failures.length < 600) failures.push({ area: 'd3', line, out, errs }); }
      }
      // D3 with IP hosts follows IP policy (same as host:).
      for (const ip of [{ h: '203.0.113.8', kind: 'pub4' }, { h: '10.0.0.7', kind: 'priv4' }]) {
        for (const l of d3Labels) {
          stats.d3Total++;
          const line = `${l}: ${ip.h}`;
          const out = apiUnknown.redactText(line);
          const errs = ipPolicyErrors(out, ip, 'd3-ip');
          stats.idem++;
          if (apiUnknown.redactText(out) !== out) { stats.idemFail++; errs.push('d3-ip:idem'); }
          if (errs.length) { stats.d3Fail++; failures.push({ area: 'd3-ip', line, out, errs }); }
        }
      }

      // Real browser DNS log page: timestamped full lines where config Endpoint changed and log still has old hostnames.
      await ensureMasked();
      const origConf = await evalJS(`window.__MOCK_STATE__.files['/data/adb/wireguard/wg0.conf']`);
      const newConf = [
        '[Interface]',
        'PrivateKey = ' + K.ifacePriv,
        'DNS = 192.0.2.53',
        'ListenPort = 52888',
        '',
        '[Peer]',
        'PublicKey = ' + K.peer1Pub,
        'Endpoint = brand-new-current.example.net:51820',
        'AllowedIPs = 0.0.0.0/0'
      ].join('\n');
      const dnsLines = [
        { ts: '2026-12-24 11:50:01', raw: '2026-12-24 11:50:01 wg0: oldhome 198.51.100.40 -> 203.0.113.88', oldH: 'oldhome', mode: 'pub4', must: ['198.51.•.•', '203.0.•.•'] },
        { ts: '2026-12-24 11:50:02', raw: '2026-12-24 11:50:02 wg0: old-nas 10.0.0.4 -> 10.0.0.9', oldH: 'old-nas', mode: 'priv4', must: ['10.0.0.4', '10.0.0.9'] },
        { ts: '2026-12-24 11:50:03', raw: '2026-12-24 11:50:03 wg0: 例子 2606:4700:4700::40 -> 2408:8207:a11c:b22d::d44f', oldH: '例子', mode: 'pub6', must: ['2606:4700:••••', '2408:8207:••••'] },
        { ts: '2026-12-24 11:50:04', raw: '2026-12-24 11:50:04 wg0: secret.zip 198.51.100.41 -> 203.0.113.89', oldH: 'secret.zip', mode: 'pub4', must: ['198.51.•.•', '203.0.•.•'] }
      ];
      const pageErrs = [];
      try {
        await installLogAndConfOverride(newConf, [], dnsLines.map((d) => d.raw));
        await ensureMasked();
        await goTab('logs');
        await goLogTab('dns');
        await ensureMasked();
        await waitFor(`[...document.querySelectorAll('#dnsLogBox .log-ts')].some((e) => e.textContent === '2026-12-24 11:50:01')`, 7000);
        await sleep(120);
        const domInfo = await evalJS(`(() => {
          const box = document.getElementById('dnsLogBox');
          return {
            rows: [...box.querySelectorAll('.log-line')].map((el) => ({
              ts: (el.querySelector('.log-ts') || {}).textContent || '',
              msg: (el.querySelector('span:last-child') || {}).textContent || '',
              text: el.textContent || ''
            })),
            html: box.innerHTML,
            attrs: [...box.querySelectorAll('*')].flatMap((el) => [...el.attributes].map((a) => a.value)).join(' | ')
          };
        })()`);
        await evalJS(`document.getElementById('copyDnsLogBtn').click()`);
        await sleep(160);
        const copied = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
        for (const d of dnsLines) {
          const r = domInfo.rows.find((x) => x.ts === d.ts) || { msg: '', text: '' };
          const c = copied.split('\n').find((l) => l.startsWith(d.ts + ' ')) || '';
          for (const [where, txt, isMsg] of [['dom-msg', r.msg, true], ['dom-row', r.text, false], ['copy', c, false]]) {
            stats.pageTotal++;
            const errs = [];
            if (!txt) errs.push('empty');
            if (txt.includes(d.oldH)) errs.push('old-host-leak');
            if (!txt.includes('wg0: ••••••••')) errs.push('host-not-mask-token');
            if (d.mode === 'pub4' && (txt.includes('198.51.100.40') || txt.includes('203.0.113.88') || txt.includes('198.51.100.41') || txt.includes('203.0.113.89'))) errs.push('pub4-leak');
            for (const m of d.must) if (!txt.includes(m)) errs.push('missing:' + m);
            if (errs.length) { stats.pageFail++; pageErrs.push({ ts: d.ts, where, txt, errs }); }
          }
        }
        for (const s of ['oldhome', 'old-nas', 'secret.zip', '例子']) {
          for (const [where, hay] of [['dns-html', domInfo.html], ['dns-attrs', domInfo.attrs], ['dns-copy', copied]]) {
            stats.pageTotal++;
            if (hay.includes(s)) { stats.pageFail++; pageErrs.push({ where, s }); }
          }
        }
      } finally {
        await restoreExecAndConf(origConf);
        await sleep(180);
        await goTab('overview');
        await ensureMasked();
      }

      if (stats.d1Fail || stats.d2Fail || stats.d3Fail || stats.idemFail || stats.multiBlockFail || stats.pageFail) {
        const diag = writeDiag('reresolve', { stats, failures, pageErrs });
        return `T23 reresolve failed: d1=${stats.d1Fail}/${stats.d1Total}, d2=${stats.d2Fail}/${stats.d2Total}, d3=${stats.d3Fail}/${stats.d3Total}, idem=${stats.idemFail}, multi=${stats.multiBlockFail}, page=${stats.pageFail}/${stats.pageTotal}; diag=${diag}`;
      }
      writeDiag('reresolve-ok', { stats });
      return true;
    });

    await step('wg-stderr-backtick-hostport-and-bad-key-redaction', async () => {
      const api = loadApi({ ep: 'vpn.known.example' }); // hosts below are NOT in config: D4 must not depend on known set.
      const apiKnown = loadApi({ ep: 'homeserver:51820' });
      const xShapes = ['oldhome', '1home', 'my_nas', 'secret.zip', 'old.example', 'node~foo', '例子', '-host', 'host-.lan', 'foo+bar'];
      const prefixes = [
        "Name or service not known: `",
        "Temporary failure in name resolution: `",
        "No address associated with hostname: `",
        // Structure-only, not tied to specific English wording (#132 D4):
        'stderr: `',
        '解析失败 `',
        '`'
      ];
      const ports = ['51820', '443'];
      const stats = { d4Total: 0, d4Fail: 0, d4IpTotal: 0, d4IpFail: 0, d5Total: 0, d5Fail: 0, idem: 0, idemFail: 0, knownD4Fail: 0, multiFail: 0 };
      const failures = [];

      for (const x of xShapes) for (const pre of prefixes) for (const port of ports) {
        stats.d4Total++;
        const suffix = pre.startsWith('Temporary failure')
          ? `:${port}'. Trying again in 1.00 seconds...`
          : `:${port}'`;
        const line = pre + x + suffix;
        const out = api.redactText(line);
        const errs = [];
        const qIdx = out.indexOf('`');
        const closeIdx = out.indexOf(':' + port + "'", qIdx + 1);
        if (qIdx < 0 || closeIdx <= qIdx) errs.push('backtick-or-port-delims-lost');
        else {
          const mid = out.slice(qIdx + 1, closeIdx);
          const low = mid.toLowerCase();
          const leaked = leakNeedles(x).filter((n) => low.includes(n));
          if (leaked.length) errs.push('x-leak:' + leaked.join('|'));
          if (!mid.includes('••••••••')) errs.push('x-not-mask-token');
        }
        if (pre.startsWith('Temporary failure') && !out.endsWith('. Trying again in 1.00 seconds...')) errs.push('trailing-text-lost');
        if (pre === "Name or service not known: `" && !out.startsWith("Name or service not known: `")) errs.push('prefix-lost');
        stats.idem++;
        if (api.redactText(out) !== out) { stats.idemFail++; errs.push('d4:not-idempotent'); }
        if (errs.length) { stats.d4Fail++; if (failures.length < 300) failures.push({ area: 'd4', x, line, out, errs }); }
      }

      // Known host in backtick form must also mask X and keep port.
      for (const pre of prefixes) {
        const line = pre + "homeserver:51820'";
        const out = apiKnown.redactText(line);
        const qIdx = out.indexOf('`'), closeIdx = out.indexOf(":51820'", qIdx + 1);
        if (qIdx < 0 || closeIdx < 0 || out.slice(qIdx + 1, closeIdx).includes('homeserver') || !out.slice(qIdx + 1, closeIdx).includes('•')) stats.knownD4Fail++;
      }

      // D4 when X is an IP -> IP policy applies (#132).
      const ipXs = [
        { text: '198.51.100.9', kind: 'pub4' },
        { text: '10.0.0.8', kind: 'priv4' },
        { text: '[2606:4700:4700::1111]', kind: 'pub6', bare: '2606:4700:4700::1111' }
      ];
      for (const ip of ipXs) for (const pre of prefixes.slice(0, 4)) {
        stats.d4IpTotal++;
        const line = `${pre}${ip.text}:51820'`;
        const out = api.redactText(line);
        const errs = [];
        if (ip.kind === 'pub4') {
          if (out.includes('198.51.100.9') || !out.includes('198.51.•.•')) errs.push('pub4-policy');
          if (!out.includes(':51820')) errs.push('pub4-port');
        } else if (ip.kind === 'priv4') {
          if (!out.includes('10.0.0.8:51820')) errs.push('priv4-keep');
        } else {
          if (out.includes(ip.bare) || !out.includes('2606:4700:••••')) errs.push('pub6-policy');
          if (!out.includes(':51820')) errs.push('pub6-port');
        }
        stats.idem++;
        if (api.redactText(out) !== out) { stats.idemFail++; errs.push('d4-ip:idem'); }
        if (errs.length) { stats.d4IpFail++; failures.push({ area: 'd4-ip', line, out, errs }); }
      }

      // D5: Key is not the correct length or format: `<content>' -> mask content inside quotes.
      const badKeys = [
        'abc',
        'A'.repeat(42),
        'B'.repeat(41) + '==',
        'not-a-valid-base64-key!!',
        '短密钥abc',
        'x'.repeat(43) + 'extra'
      ];
      for (const bk of badKeys) {
        for (const tail of ["'", "' trailing"]) {
          stats.d5Total++;
          const d5Pre = 'Key is not the correct length or format: ';
          const line = d5Pre + '`' + bk + tail;
          const out = api.redactText(line);
          const errs = [];
          let core = out;
          if (!out.startsWith(d5Pre)) errs.push('d5-prefix-lost');
          else core = out.slice(d5Pre.length);
          if (tail === "' trailing") {
            if (!core.endsWith(' trailing')) errs.push('d5-trailing-lost');
            else core = core.slice(0, -' trailing'.length);
          }
          // Inside the quotes must become a pure mask token; strip optional surrounding backtick/quote.
          if (core.startsWith('`')) core = core.slice(1);
          if (core.endsWith("'")) core = core.slice(0, -1);
          if (!/^•+$/.test(core)) errs.push('d5-inner-not-pure-mask:' + core.slice(0, 30));
          const pieces = bk.match(/[\p{L}]{3,}/gu) || [];
          for (const p of pieces) if (core.includes(p)) errs.push('d5-piece-leak:' + p);
          if (out.includes(bk)) errs.push('d5-full-key-leak');
          stats.idem++;
          if (api.redactText(out) !== out) { stats.idemFail++; errs.push('d5:idem'); }
          if (errs.length) { stats.d5Fail++; failures.push({ area: 'd5', line: line.slice(0, 80), out, errs }); }
        }
      }

      // Multi-line stderr block in one text (real wg stderr batches).
      {
        const block = xShapes.map((x) => `Name or service not known: \`${x}:51820'`).join('\n');
        const out = api.redactText(block);
        const lines = out.split('\n');
        const bad = lines.length !== xShapes.length || xShapes.some((x, i) => (lines[i] || '').includes(x)) || lines.some((l) => !l.includes('•')) || api.redactText(out) !== out;
        if (bad) { stats.multiFail++; failures.push({ area: 'd4-multiline', out: out.slice(0, 500) }); }
      }

      if (stats.d4Fail || stats.d4IpFail || stats.d5Fail || stats.idemFail || stats.knownD4Fail || stats.multiFail) {
        const diag = writeDiag('wgerr', { stats, failures });
        return `T23 wg-error failed: d4=${stats.d4Fail}/${stats.d4Total}, d4ip=${stats.d4IpFail}/${stats.d4IpTotal}, d5=${stats.d5Fail}/${stats.d5Total}, known=${stats.knownD4Fail}, idem=${stats.idemFail}, multi=${stats.multiFail}; diag=${diag}`;
      }
      writeDiag('wgerr-ok', { stats });
      return true;
    });

    await step('hostname-and-wg-error-false-positive-controls', async () => {
      // Every control here must already pass on 7ebe7923 and keep passing after T22.
      const apiHome = loadApi({ ep: 'homeserver:51820' });
      const apiPlain = loadApi({ ep: 'vpn.known.example' });
      const exactLines = [
        'endpoint IPv4 route',
        '2026-12-24 10:00:02 [wg0] Endpoint IPv4 route ready',
        'endpoint route lock',
        'endpoint route lock acquired',
        'endpoint routes',
        'endpoint-routes.wg0',
        'resolved ok',
        '10',
        '123',
        'port 51820',
        'resolved=0',
        'resolved=1',
        'resolved= 0',
        'resolved= 1',
        'resolved: 0',
        "Line unrecognized: `Foo=bar'",
        "AllowedIP has nonzero host part: `10.0.0.1/24'",
        "Unrecognized argument: `foo'",
        'service.sh:12',
        'wg0.conf:3'
      ];
      const failures = [];
      let total = 0, fails = 0, idemFail = 0;
      for (const line of exactLines) {
        total++;
        const out = apiPlain.redactText(line);
        if (out !== line) { fails++; failures.push({ type: 'exact-redactText', line, out }); }
        if (apiPlain.redactText(out) !== out) idemFail++;
        total++;
        const outC = apiHome.redactText(line);
        // homeserver-2 checks below use apiHome; these lines do not contain homeserver so apiHome also exact:
        if (outC !== line) { fails++; failures.push({ type: 'exact-redactText-knownHome', line, out: outC }); }
        if (apiHome.redactText(outC) !== outC) idemFail++;
      }
      // homeserver-2 boundary control when homeserver is known (must NOT become ••••••••-2).
      for (const line of ['homeserver-2', 'see homeserver-2 ok', '# homeserver-2 comment']) {
        total++;
        const out = apiHome.redactText(line);
        if (out !== line) { fails++; failures.push({ type: 'homeserver-2', line, out }); }
        total++;
        const outC = apiHome.redactConfigText(line);
        if (outC !== line) { fails++; failures.push({ type: 'homeserver-2-cfg', line, out: outC }); }
      }
      // Positive controls: known name still masked; labeled context still masks unknown host/file-like token.
      const positive = [
        { api: apiHome, line: 'see homeserver ok', noLeak: ['homeserver'] },
        { api: apiHome, line: 'x homeserver:51820 y', noLeak: ['homeserver'] },
        { api: apiPlain, line: 'host: custom-script.sh', noLeak: ['custom-script.sh', 'custom', 'script'] },
        { api: apiPlain, line: 'endpoint oldhome:51820', noLeak: ['oldhome'] },
        { api: apiPlain, line: 'DNS: standalone-nas.lan', noLeak: ['standalone-nas.lan', 'standalone'] }
      ];
      for (const p of positive) {
        total++;
        const out = p.api.redactText(p.line);
        const leaked = p.noLeak.filter((s) => out.includes(s));
        if (leaked.length || !out.includes('•') || p.api.redactText(out) !== out) {
          fails++;
          failures.push({ type: 'positive-control', line: p.line, out, leaked });
        }
      }
      if (fails || idemFail) {
        const diag = writeDiag('controls', { total, fails, idemFail, failures });
        return `T23 controls failed: fails=${fails}/${total}, idem=${idemFail}; diag=${diag}`;
      }
      writeDiag('controls-ok', { total, fails: 0, idemFail: 0 });
      return true;
    });
  }
}
// --- T23 hostname redaction regressions (end) ---

await step('start-exit-code-3-partial-warning-and-exit-1-error', async () => {
  await ensureMasked();
  await setLang('en');
  await goTab('overview');
  const [actionFailedText, fallbackText] = await evalJS(`fetch('./locales/en.json').then((r) => r.json()).then((j) => [j.actionFailed, j.startPartialRestoreFallback])`);
  const origRunning = await evalJS(`Array.from(window.__MOCK_STATE__.running)`);
  const partialMsg = 'The tunnel is still running, but some routes could not be restored. See the log for details.';
  if (typeof fallbackText !== 'string' || !fallbackText.trim()) return 'missing localized fallback key';
  try {
    await evalJS(`(() => {
      window.__MOCK_STATE__.running.clear();
      window.__MOCK_STATE__.running.add('wg0');
      window.__START_RC_TEST__ = {
        mode: 'partial3',
        stderr: ${JSON.stringify(partialMsg)} + ' PrivateKey=' + ${JSON.stringify(K.ifacePriv)} + ' host partial-fail.example.test'
      };
      window.__ORIG_START_RC_EXEC__ = window.ksu.exec;
      window.ksu.exec = (cmd, opts, cbName) => {
        const marker = "wgksu' start '", raw = String(cmd || ''), pos = raw.indexOf(marker);
        if (pos >= 0) {
          const rest = raw.slice(pos + marker.length);
          const iface = rest.slice(0, rest.indexOf("'"));
          const mode = window.__START_RC_TEST__.mode, stderr = window.__START_RC_TEST__.stderr;
          const isPartial = mode === 'partial3' || mode === 'empty3';
          setTimeout(() => {
            if (isPartial) window.__MOCK_STATE__.running.add(iface);
            const cb = window[cbName];
            if (typeof cb === 'function') cb(isPartial ? 3 : 1, '', mode === 'empty3' ? '' : stderr);
          }, 6);
          return;
        }
        return window.__ORIG_START_RC_EXEC__(cmd, opts, cbName);
      };
    })()`);

    // Start wg1 (initially stopped): simulated bridge exits 3 while interface stays UP.
    await clickReal('#ifaceBar [data-switch="wg1"]');
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg1' && Boolean(document.querySelector('#overviewBody [data-ctrl="start"]'))`);
    await evalJS(`document.getElementById('toast').classList.remove('show')`);
    await clickReal('#overviewBody [data-ctrl="start"]');
    await waitFor(`(() => {
      const b = document.querySelector('#overviewBody [data-ctrl="restart"]');
      const t = document.getElementById('toast');
      return t.classList.contains('show') && t.textContent.includes(${JSON.stringify(partialMsg)}) &&
        b && !b.disabled && document.getElementById('heroStatusTag').textContent.includes('Running');
    })()`, 6000);
    const after3 = await evalJS(`({
      toast: document.getElementById('toast').textContent,
      isErrorToast: document.getElementById('toast').classList.contains('error'),
      hero: document.getElementById('heroStatusTag').textContent,
      mode: document.documentElement.dataset.redaction
    })`);
    if (!after3.toast.startsWith(partialMsg) || after3.toast.includes(actionFailedText) || after3.isErrorToast ||
        after3.toast.includes(K.ifacePriv) || after3.toast.includes('partial-fail.example.test') ||
        !after3.toast.includes('•') || !after3.hero.includes('Running') || after3.mode !== 'masked' ||
        (await leakLabels()).length) {
      return `exit 3 handling wrong: ${JSON.stringify(after3)}`;
    }

    // Exit 3 with empty/whitespace stderr on wg0 uses the localized fallback verbatim.
    await evalJS(`(() => {
      window.__START_RC_TEST__.mode = 'empty3';
      window.__MOCK_STATE__.running.delete('wg0');
      document.getElementById('toast').classList.remove('show');
    })()`);
    await clickReal('#ifaceBar [data-switch="wg0"]');
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg0' && Boolean(document.querySelector('#overviewBody [data-ctrl="start"]'))`);
    await clickReal('#overviewBody [data-ctrl="start"]');
    await waitFor(`(() => {
      const b = document.querySelector('#overviewBody [data-ctrl="restart"]');
      const t = document.getElementById('toast');
      return t.classList.contains('show') && t.textContent.trim().length > 0 &&
        b && !b.disabled && document.getElementById('heroStatusTag').textContent.includes('Running');
    })()`, 6000);
    const afterEmpty3 = await evalJS(`({
      toast: document.getElementById('toast').textContent,
      isErrorToast: document.getElementById('toast').classList.contains('error'),
      hero: document.getElementById('heroStatusTag').textContent
    })`);
    if (afterEmpty3.toast !== fallbackText || afterEmpty3.toast.includes(actionFailedText) || afterEmpty3.isErrorToast || !afterEmpty3.hero.includes('Running')) {
      return `empty stderr exit 3 fallback wrong: ${JSON.stringify({ afterEmpty3, fallbackText })}`;
    }

    // Start failure exit 1 on wg1 still prefixes actionFailed and remains Stopped.
    await evalJS(`(() => {
      window.__MOCK_STATE__.running.delete('wg1');
      window.__START_RC_TEST__.mode = 'fail1';
      window.__START_RC_TEST__.stderr = 'synthetic start failure PrivateKey = ' + ${JSON.stringify(K.ifacePriv)} + ' failed-start.example.test';
      document.getElementById('toast').classList.remove('show');
    })()`);
    await clickReal('#ifaceBar [data-switch="wg1"]');
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg1' && Boolean(document.querySelector('#overviewBody [data-ctrl="start"]'))`);
    await clickReal('#overviewBody [data-ctrl="start"]');
    await waitFor(`(() => {
      const b = document.querySelector('#overviewBody [data-ctrl="start"]');
      const t = document.getElementById('toast');
      return t.classList.contains('show') && t.classList.contains('error') && t.textContent.includes(${JSON.stringify(actionFailedText)}) &&
        b && !b.disabled && document.getElementById('heroStatusTag').textContent.includes('Stopped');
    })()`, 6000);
    const after1 = await evalJS(`({
      toast: document.getElementById('toast').textContent,
      isErrorToast: document.getElementById('toast').classList.contains('error'),
      hero: document.getElementById('heroStatusTag').textContent
    })`);
    return (
      after1.toast.startsWith(actionFailedText) &&
      after1.isErrorToast &&
      after1.hero.includes('Stopped') &&
      !after1.toast.includes(K.ifacePriv) &&
      !after1.toast.includes('failed-start.example.test')
    ) || `exit 1 handling wrong: ${JSON.stringify(after1)}`;
  } finally {
    await evalJS(`(() => {
      if (window.__ORIG_START_RC_EXEC__) {
        window.ksu.exec = window.__ORIG_START_RC_EXEC__;
        delete window.__ORIG_START_RC_EXEC__;
      }
      delete window.__START_RC_TEST__;
      window.__MOCK_STATE__.running.clear();
      ${JSON.stringify(origRunning)}.forEach((i) => window.__MOCK_STATE__.running.add(i));
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(200);
    await goTab('overview');
    if (await evalJS(`document.querySelector('#ifaceBar [data-switch="wg0"]')?.getAttribute('aria-selected') !== 'true'`)) {
      await clickReal('#ifaceBar [data-switch="wg0"]', 60);
    }
    await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg0'`);
    await ensureMasked();
  }
});

await step('redaction-policy-vm-vectors-idempotency', async () => {
  const htmlText = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  const startMarker = '// --- Display-only Sensitive Data Redaction ---';
  const endMarker = '  function scopeForCurrentTab() {';
  const start = htmlText.indexOf(startMarker);
  const end = htmlText.indexOf(endMarker, start);
  if (start < 0 || end <= start) return 'redaction block markers not found for VM test';
  const blockCode = htmlText.slice(start, end);

  const fixtureState = {
    snapshot: {
      cur: 'wg0',
      publicKey: K.ifacePub,
      conf: [
        '[Interface]',
        'PrivateKey = ' + K.ifacePriv,
        'DNS = 10.1.1.1, dns-conf.example.test',
        '[Peer]',
        'PublicKey = ' + K.peer1Pub,
        'Endpoint = ' + S.domain1 + ':51837',
        'Endpoint = my-endpoint.conf:51820'
      ].join('\n'),
      wgDump: { peerOrder: [K.peer1Pub], peers: {} },
      wgShow: { peers: [] },
      net: { wifiSsid: S.ssidNow },
      autoSsids: [S.ssidHome, 'C5', '家', '猫', 'Peer', 'main', 'wg0'],
      dnsStatus: { dns4: '10.1.1.1', dns6: '', servers: ['10.1.1.1'] }
    },
    autoDraft: { iface: 'wg0', ssids: [S.ssidHome, 'C5', 'Cafe (5G)+中国'] },
    savedWifi: [S.ssidSaved],
    lastGenKeys: null
  };
  const sandbox = {
    state: fixtureState,
    MASK_TOKEN: '••••••••',
    MASK_KEY: '••••••••••••',
    // Also provided so older baseline blocks (which referenced these outer consts) run and fail on behavior.
    MASK_IP4: '•••.•••.•••.•••',
    MASK_IP6: '••••::••••',
    MASK_PORT: '••••',
    MASK_ENDPOINT: '••••••••:••••',
    literalReCacheKey: null,
    literalReCache: null,
    t: (key) => String(key)
  };
  vm.runInNewContext(blockCode + '\nthis.__api = { redactText, redactConfigText, maskIpValue, hasMaskMarker };', sandbox);
  const api = sandbox.__api;
  if (api.hasMaskMarker('# • example [redacted]\nAddress = 10.0.0.1 # ● <redacted>') ||
      !api.hasMaskMarker('PrivateKey = •••••••• # comment')) return 'mask guard misclassified a comment or a value';
  const MT = '••••••••';
  const MK = '••••••••••••';

  // kind: 'text' -> redactText exact (+ idempotency); 'ip' -> maskIpValue exact;
  // 'cfg' -> redactConfigText exact; 'free' -> mustContain/noLeak predicates (+ text idempotency).
  const cases = [
    // IPv4 non-public and public range boundaries.
    { id: 'v4-01', kind: 'text', input: '10.0.0.1 172.16.0.1 172.31.255.255 192.168.255.255', expected: '10.0.0.1 172.16.0.1 172.31.255.255 192.168.255.255' },
    { id: 'v4-02', kind: 'text', input: '100.64.0.1 100.127.255.255 127.0.0.1 169.254.0.1 0.0.0.0', expected: '100.64.0.1 100.127.255.255 127.0.0.1 169.254.0.1 0.0.0.0' },
    { id: 'v4-03', kind: 'text', input: '224.0.0.1 239.255.255.255 255.255.255.255 0.0.0.0/0', expected: '224.0.0.1 239.255.255.255 255.255.255.255 0.0.0.0/0' },
    { id: 'v4-04', kind: 'text', input: '172.15.1.1 172.32.1.1 100.63.1.1 100.128.1.1', expected: '172.15.•.• 172.32.•.• 100.63.•.• 100.128.•.•' },
    { id: 'v4-05', kind: 'text', input: '203.0.113.8/24 203.0.113.8:51820 src:203.0.113.8', expected: '203.0.•.•/24 203.0.•.•:51820 src:203.0.•.•' },
    { id: 'v4-06', kind: 'text', input: 'a:203.0.113.8 c:203.0.113.8 ip=8.8.8.8', expected: 'a:203.0.•.• c:203.0.•.• ip=8.8.•.•' },

    // IPv6 ULA/LL/multicast and exact prefix edges + public normalization.
    { id: 'v6-01', kind: 'text', input: ':: ::1 ::/0 fe80::1 febf::2 fe80::1%eth0', expected: ':: ::1 ::/0 fe80::1 febf::2 fe80::1%eth0' },
    { id: 'v6-02', kind: 'text', input: 'fc00::1 fdff:ffff::1 ff00::1 ff08::1', expected: 'fc00::1 fdff:ffff::1 ff00::1 ff08::1' },
    { id: 'v6-03', kind: 'text', input: 'fe7f::1 fec0::1 fbff::1 feff::1', expected: 'fe7f:0:•••• fec0:0:•••• fbff:0:•••• feff:0:••••' },
    { id: 'v6-04', kind: 'text', input: '[fe80::1%wlan0]:51820', expected: '[fe80::1%wlan0]:51820' },
    { id: 'v6-05', kind: 'text', input: '2408:8207:1:2::3 [2408:8207:1:2::3]:51820 2408:8207:1:2::3/64', expected: '2408:8207:•••• [2408:8207:••••]:51820 2408:8207:••••/64' },
    { id: 'v6-06', kind: 'text', input: '2001:0db8:85a3:0000:0000:8a2e:0370:7334', expected: '2001:db8:••••' },
    { id: 'v6-07', kind: 'text', input: '2001:0DB8:1234:5678::9ABC', expected: '2001:db8:••••' },

    // ::ffff: matrix and cross-entry consistency with maskIpValue.
    { id: 'map-01', kind: 'text', input: '::ffff:203.0.113.8 ::ffff:cb00:7108 ::ffff:203.0.113.8/128', expected: '::ffff:203.0.•.• ::ffff:203.0.•.• ::ffff:203.0.•.•/128' },
    { id: 'map-02', kind: 'text', input: '[::ffff:cb00:7108]:51820 [::ffff:203.0.113.8]', expected: '[::ffff:203.0.•.•]:51820 [::ffff:203.0.•.•]' },
    { id: 'map-03', kind: 'text', input: '::ffff:192.168.1.5 ::ffff:c0a8:105 ::ffff:0a01:0203', expected: '::ffff:192.168.1.5 ::ffff:192.168.1.5 ::ffff:10.1.2.3' },
    { id: 'map-04', kind: 'text', input: '::ffff:192.168.1.5/128', expected: '::ffff:192.168.1.5/128' },
    { id: 'map-05', kind: 'text', input: '::ffff:10.1.2.3/128', expected: '::ffff:10.1.2.3/128' },
    { id: 'map-06', kind: 'cfg', input: 'AllowedIPs = ::ffff:192.168.1.5/128', expected: 'AllowedIPs = ::ffff:192.168.1.5/128' },
    { id: 'map-07', kind: 'text', input: '0:0:0:0:0:ffff:cb00:7108 0:0:0:0:0:ffff:203.0.113.8', expected: '::ffff:203.0.•.• ::ffff:203.0.•.•' },
    { id: 'map-08', kind: 'text', input: 'multi ::ffff:192.168.1.5/128 and 203.0.113.8 and ::ffff:cb00:7108', expected: 'multi ::ffff:192.168.1.5/128 and 203.0.•.• and ::ffff:203.0.•.•' },
    { id: 'map-bad-1', kind: 'text', input: 'dead:beef:203.0.113.8', expected: 'dead:beef:203.0.•.•' },
    { id: 'map-bad-2', kind: 'text', input: 'route dead:beef:198.51.100.9:443 dev wg0', expected: 'route dead:beef:198.51.•.•:443 dev wg0' },
    { id: 'map-free-1', kind: 'free', input: '::ffff:cb00:7108/128', mustContain: ['::ffff:203.0.•.•/128'], noLeak: ['7108', '113.8'] },

    // Domains: bare, context, URL host-only, known domain overriding exclusions, A1 contexts with excluded names.
    { id: 'dom-01', kind: 'text', input: 'query unlisted-alpha.example.test failed', expected: `query ${MT} failed` },
    { id: 'dom-02', kind: 'text', input: 'cannot reach standalone-only.example.net', expected: `cannot reach ${MT}` },
    { id: 'dom-03', kind: 'text', input: 'search domains: sub.corp-example.org service.sh', expected: `search domains: ${MT} ${MT}` },
    { id: 'dom-04', kind: 'text', input: 'wg0: bare-reresolve.example.com 198.51.100.9 -> 198.51.100.10 via wlan0', expected: `wg0: ${MT} 198.51.•.• -> 198.51.•.• via wlan0` },
    { id: 'dom-05', kind: 'text', input: 'ping my-endpoint.conf now', expected: `ping ${MT} now` },
    { id: 'dom-06', kind: 'text', input: `known ${S.domain1.toUpperCase()} end`, expected: `known ${MT} end` },
    { id: 'dom-07', kind: 'text', input: 'Endpoint = service.sh', expected: `Endpoint = ${MT}` },
    { id: 'dom-08', kind: 'text', input: 'resolved service.sh', expected: `resolved ${MT}` },
    { id: 'dom-09', kind: 'text', input: 'resolved service.sh: 1.2.3.4', expected: `resolved ${MT}: 1.2.•.•` },
    { id: 'dom-10', kind: 'text', input: 'endpoint wg0.conf: retrying', expected: `endpoint ${MT}: retrying` },
    { id: 'dom-11', kind: 'text', input: 'host=service.sh hostname:service.sh', expected: `host=${MT} hostname:${MT}` },
    { id: 'dom-12', kind: 'text', input: 'https://vpn.example.com:51820/path/service.sh', expected: `https://${MT}:51820/path/service.sh` },
    { id: 'dom-13', kind: 'text', input: 'https://vpn.example.com/a/b?x=1#frag', expected: `https://${MT}/a/b?x=1#frag` },
    { id: 'dom-14', kind: 'text', input: 'https://203.0.113.8:51820/x', expected: 'https://203.0.•.•:51820/x' },
    { id: 'dom-15', kind: 'text', input: 'https://[2408:8207:1:2::3]:51820/wg0.conf', expected: `https://[2408:8207:••••]:51820/wg0.conf` },
    { id: 'dom-16', kind: 'text', input: 'xn--fiq228c.xn--p1ai and EDGE-Case-9.Example.Test', expected: `${MT} and ${MT}` },

    // Domain exclusions: extensions, service.sh vs multi-label sh, versions, sysctl, underscores, paths.
    { id: 'ex-01', kind: 'text', input: 'wg0.conf service.sh 1.3.1 v2.10.3 2026.12.24', expected: 'wg0.conf service.sh 1.3.1 v2.10.3 2026.12.24' },
    { id: 'ex-02', kind: 'text', input: 'vpn.example.sh example.com.sh', expected: `${MT} ${MT}` },
    { id: 'ex-03', kind: 'text', input: 'net.ipv4.conf.all.forwarding net.ipv6.conf.wg0.accept_ra', expected: 'net.ipv4.conf.all.forwarding net.ipv6.conf.wg0.accept_ra' },
    { id: 'ex-04', kind: 'text', input: 'foo_bar.example.com my_host.example', expected: 'foo_bar.example.com my_host.example' },
    { id: 'ex-05', kind: 'text', input: '/usr/share/vpn.example.com/file /data/adb/wg0.conf', expected: '/usr/share/vpn.example.com/file /data/adb/wg0.conf' },
    ...['conf', 'log', 'json', 'apk', 'zip', 'prop', 'pid', 'lock', 'tmp', 'xml', 'state', 'active', 'backup', 'rules', 'ssids']
      .map((ext, i) => ({ id: 'ext-' + i, kind: 'text', input: `module.${ext} ok`, expected: `module.${ext} ok` })),

    // Packages: allowed first labels with common TLD exceptions, exact allowed prefixes, negative counterexamples.
    { id: 'pkg-01', kind: 'text', input: 'io.github.pengdingkang.wgstatus com.android.wifi androidx.core.app android.internal.settings', expected: 'io.github.pengdingkang.wgstatus com.android.wifi androidx.core.app android.internal.settings' },
    { id: 'pkg-02', kind: 'text', input: 'io.github.pengdingkang.wgstatus io.github.a13e300.ksuwebui', expected: 'io.github.pengdingkang.wgstatus io.github.a13e300.ksuwebui' },
    { id: 'pkg-03', kind: 'text', input: 'me.weishu.kernelsu me.bmax.apatch', expected: 'me.weishu.kernelsu me.bmax.apatch' },
    { id: 'pkg-04', kind: 'text', input: 'com.example.com com.foo.net com.foo.org com.foo.io com.foo.cn', expected: `${MT} ${MT} ${MT} ${MT} ${MT}` },
    { id: 'pkg-05', kind: 'text', input: 'android.foo.com androidx.foo.net', expected: `${MT} ${MT}` },
    { id: 'pkg-06', kind: 'text', input: 'io.github.pengdingkang.foo.com me.weishu.foo.org', expected: `${MT} ${MT}` },
    { id: 'pkg-07', kind: 'text', input: 'io.github.otherproject.endpoint io.randomvendor.vpnhost me.unrelatedproject.vpnhost org.random.foo', expected: `${MT} ${MT} ${MT} ${MT}` },

    // SSID standalone known sources, labels, and #43 sentence punctuation rules.
    { id: 'ssid-syntax', kind: 'text', input: '[Peer] route dev wg0 lookup main', expected: '[Peer] route dev wg0 lookup main' },
    { id: 'ssid-syntax-wifi', kind: 'text', input: '(wifi:wg0)', expected: `(wifi:${MT})` },
    { id: 'ssid-syntax-field', kind: 'text', input: 'WIFI_SSID=Peer', expected: `WIFI_SSID=${MT}` },
    { id: 'ssid-01', kind: 'text', input: `joined ${S.ssidNow} ok`, expected: `joined ${MT} ok` },
    { id: 'ssid-02', kind: 'text', input: `from ${S.ssidSaved} today`, expected: `from ${MT} today` },
    { id: 'ssid-03', kind: 'text', input: 'join C5 ok and Cafe (5G)+中国 here', expected: `join ${MT} ok and ${MT} here` },
    { id: 'ssid-04', kind: 'text', input: 'join 家 now; 猫 too', expected: `join ${MT} now; ${MT} too` },
    { id: 'ssid-05', kind: 'text', input: 'in 一只猫在叫 here', expected: 'in 一只猫在叫 here' },
    { id: 'ssid-06', kind: 'text', input: `${S.ssidNow}.`, expected: `${MT}.` },
    { id: 'ssid-07', kind: 'text', input: `connected to ${S.ssidNow}. Next`, expected: `connected to ${MT}. Next` },
    { id: 'ssid-08', kind: 'text', input: `${S.ssidNow}->mobile`, expected: `${MT}->mobile` },
    { id: 'ssid-09', kind: 'text', input: `${S.ssidNow}.conf`, expected: `${S.ssidNow}.conf` },
    { id: 'ssid-10', kind: 'text', input: `${S.ssidNow}-5G`, expected: `${S.ssidNow}-5G` },
    { id: 'ssid-11', kind: 'text', input: '(wifi:Unknown Free WiFi 5G)', expected: `(wifi:${MT})` },
    { id: 'ssid-12', kind: 'text', input: 'Wi-Fi「未登录的网络(5G)」', expected: `Wi-Fi「${MT}」` },
    { id: 'ssid-13', kind: 'text', input: 'SSID: 未知 SSID 名称', expected: `SSID: ${MT}` },
    { id: 'ssid-14', kind: 'text', input: 'ssid=UnknownLabelOnlySsid,state=up', expected: 'ssid=' + MT },

    // URL / Endpoint masked-host idempotency (#47, #52 whole-format rule) and mixed-content counterexamples.
    { id: 'url-idem-1', kind: 'text', input: 'https://203.0.•.•:51820/x', expected: 'https://203.0.•.•:51820/x' },
    { id: 'url-idem-2', kind: 'text', input: 'https://[2408:8207:••••]:51820/wg0.conf', expected: 'https://[2408:8207:••••]:51820/wg0.conf' },
    { id: 'url-idem-3', kind: 'text', input: 'https://203.0.•.•/24 ok', expected: 'https://203.0.•.•/24 ok' },
    { id: 'url-idem-4', kind: 'text', input: 'https://[::ffff:203.0.•.•]:51820/p', expected: 'https://[::ffff:203.0.•.•]:51820/p' },
    { id: 'url-idem-5', kind: 'text', input: 'https://::ffff:203.0.•.• ok', expected: 'https://::ffff:203.0.•.• ok' },
    { id: 'url-idem-6', kind: 'text', input: `https://${MT}:51820/x`, expected: `https://${MT}:51820/x` },
    { id: 'url-idem-7', kind: 'text', input: 'Endpoint = 203.0.•.•:51820', expected: 'Endpoint = 203.0.•.•:51820' },
    { id: 'url-idem-8', kind: 'text', input: `Endpoint = ${MT}:51820`, expected: `Endpoint = ${MT}:51820` },
    // Mixed bullet + real secret MUST still be masked whole (never passthrough on includes('•')).
    { id: 'url-mix-1', kind: 'text', input: 'https://•real.example.com:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-2', kind: 'text', input: 'https://real.example.com•:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-3', kind: 'text', input: 'https://203.0.•.•evil.com:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-4', kind: 'text', input: 'https://x.203.0.•.•:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-5', kind: 'text', input: 'https://999.999.•.•:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-6', kind: 'text', input: 'https://203.0.•.•:99999/x', expected: `https://${MT}/x` },
    { id: 'url-mix-9', kind: 'cfg', input: 'Endpoint = 203.0.•.•/99:51820', expected: `Endpoint = ${MT}:51820` },
    { id: 'url-ok-path', kind: 'text', input: 'https://203.0.•.•/24?x=1', expected: 'https://203.0.•.•/24?x=1' },
    { id: 'url-mix-7', kind: 'text', input: `Endpoint = •${S.domain1}:51820`, expected: `Endpoint = ${MT}:51820` },
    { id: 'url-mix-8', kind: 'text', input: 'Endpoint = 203.0.113.8•:51820', expected: 'Endpoint = ••••••••:51820' },
    { id: 'url-mix-cfg1', kind: 'cfg', input: 'Endpoint = •real.example.com:51820', expected: `Endpoint = ${MT}:51820` },
    { id: 'url-mix-cfg2', kind: 'cfg', input: 'Endpoint = 203.0.•.•evil.com:51820', expected: `Endpoint = ${MT}:51820` },
    { id: 'url-mix-sh1', kind: 'text', input: 'https://•service.sh:51820/x', expected: `https://${MT}:51820/x` },
    { id: 'url-mix-conf1', kind: 'text', input: 'https://•my-file.conf:51820/x', expected: `https://${MT}:51820/x` },
    // Token-wise DNS/servers/resolved + real servers= log comma preservation (#43.1).
    { id: 'ctx-01', kind: 'text', input: 'strict tunnel DNS active (servers=192.0.2.53,2001:db8:53::53, v4=nat, v6=nat)', expected: 'strict tunnel DNS active (servers=192.0.•.•,2001:db8:••••, v4=nat, v6=nat)' },
    { id: 'ctx-02', kind: 'text', input: 'DNS = 10.0.0.53, 8.8.8.8, dns.other-example.test', expected: `DNS = 10.0.0.53, 8.8.•.•, ${MT}` },
    { id: 'ctx-03', kind: 'text', input: 'resolved unlisted-dns.example.org -> 198.51.100.9 from 10.0.0.2', expected: `resolved ${MT} -> 198.51.•.• from 10.0.0.2` },

    // #60 SSID / wifi label leaks with inline masks and idempotency, exact + noLeak assertions.
    { id: 'r60-ssid1', kind: 'text', input: 'SSID: UnknownCafe endpoint 203.0.113.8:51820', expected: `SSID: ${MT}`, noLeak: ['UnknownCafe', '203.0.113.8'] },
    { id: 'r60-wifi1', kind: 'text', input: 'wifi: UnknownCafe endpoint vpn.example.com:51820', expected: `wifi: ${MT}`, noLeak: ['UnknownCafe', 'vpn.example.com'] },
    { id: 'r60-ssid2', kind: 'text', input: 'ssid=UnknownCafe servers=203.0.113.8', expected: `ssid=${MT}`, noLeak: ['UnknownCafe'] },
    { id: 'r60-ssid3', kind: 'text', input: 'SSID: Unknown•Cafe', expected: `SSID: ${MT}`, noLeak: ['Unknown•Cafe', 'Cafe'] },
    { id: 'r60-wifi-p1', kind: 'text', input: '(wifi:UnknownCafe) endpoint 203.0.113.8:51820', expected: `(wifi:${MT}) endpoint 203.0.•.•:51820`, noLeak: ['UnknownCafe', '203.0.113.8'] },
    { id: 'r60-wifi-p2', kind: 'text', input: '(wifi:Unknown•Cafe) endpoint vpn.example.com:51820', expected: `(wifi:${MT}) endpoint ${MT}:51820`, noLeak: ['Unknown•Cafe', 'Cafe', 'vpn.example.com'] },
    { id: 'r60-wifi-p3', kind: 'text', input: `(Wi-Fi:Guest Network 5G) keep this`, expected: `(Wi-Fi:${MT}) keep this`, noLeak: ['Guest Network'] },
    { id: 'r60-wifi-p4', kind: 'text', input: `(wifi:${MT})`, expected: `(wifi:${MT})`, noLeak: [] },
    { id: 'r60-wifi-eol', kind: 'text', input: `wifi:${MT}`, expected: `wifi:${MT}`, noLeak: [] },
    { id: 'r60-wifi-mid-bullet', kind: 'text', input: `wifi:${MT} endpoint 203.0.113.8:51820`, expected: `wifi:${MT}`, noLeak: ['203.0.113.8'] },
    // #60 DNS= / servers= token-wise masking with shared mask format, no blanket • skip.
    { id: 'r60-dns1', kind: 'text', input: 'DNS = 203.0.•.•, service.sh', expected: `DNS = 203.0.•.•, ${MT}`, noLeak: ['service.sh'] },
    { id: 'r60-dns2', kind: 'text', input: `DNS = 10.0.0.1, ${MT}, dns.other-example.test`, expected: `DNS = 10.0.0.1, ${MT}, ${MT}`, noLeak: ['dns.other-example.test'] },
    { id: 'r60-dns3', kind: 'text', input: 'DNS = 203.0.•.•evil.com, 10.1.1.1', expected: `DNS = ${MT}, 10.1.1.1`, noLeak: ['evil.com'] },
    { id: 'r60-srv1', kind: 'text', input: 'servers=203.0.•.•,service.sh,10.1.1.1,', expected: `servers=203.0.•.•,${MT},10.1.1.1,`, noLeak: ['service.sh'] },
    { id: 'r60-srv2', kind: 'text', input: 'servers=••••••••,Unknown•Token.test', expected: `servers=${MT},${MT}`, noLeak: ['Unknown', 'Token'] },

    // Keys and masks guard.
    { id: 'key-01', kind: 'text', input: `PrivateKey = ${K.ifacePriv} PublicKey=${K.peer1Pub}`, expected: `PrivateKey = ${MK} PublicKey=${MK}` },
    { id: 'cfg-01', kind: 'cfg', input: 'ListenPort = 52888', expected: 'ListenPort = 52888' },
    { id: 'cfg-02', kind: 'cfg', input: 'Endpoint = 203.0.113.8:51820', expected: 'Endpoint = 203.0.•.•:51820' },
    { id: 'cfg-03', kind: 'cfg', input: 'Endpoint = vpn.example.test:51820', expected: `Endpoint = ${MT}:51820` },
    { id: 'cfg-04', kind: 'cfg', input: 'Address = 10.0.0.2/32, 203.0.113.9/32', expected: 'Address = 10.0.0.2/32, 203.0.•.•/32' },
    { id: 'cfg-05', kind: 'cfg', input: 'AllowedIPs = 0.0.0.0/0, ::/0, 203.0.113.0/24', expected: 'AllowedIPs = 0.0.0.0/0, ::/0, 203.0.•.•/24' },
    { id: 'guard-01', kind: 'free', input: '203.0.•.•/24', mustContain: ['203.0.•.•/24'], noLeak: [], hasMask: true }
  ];

  // Cross-entry IP consistency on standard tokens: maskIpValue(token) must equal redactText(token).
  const consistentIpTokens = [
    '10.1.2.3', '172.15.1.2', '100.127.0.1/10', '203.0.113.8/24', '203.0.113.8:51820',
    'fe80::1', 'fe80::1/64', '2408:8207:1:2::3', '[2408:8207:1:2::3]:51820',
    '::ffff:203.0.113.8', '::ffff:cb00:7108', '::ffff:203.0.113.8/128',
    '[::ffff:cb00:7108]:51820', '::ffff:192.168.1.5', '::ffff:192.168.1.5/128'
  ];

  const failures = [];
  let checks = 0, failCount = 0;
  const record = (ok, info) => {
    checks++;
    if (!ok) { failCount++; if (failures.length < 20) failures.push(info); }
  };

  for (const c of cases) {
    if (c.kind === 'text' || c.kind === 'free') {
      const once = api.redactText(c.input);
      const twice = api.redactText(once);
      record(once === twice, { id: c.id, type: 'not-idempotent', once, twice });
      if (c.kind === 'text') {
        record(once === c.expected, { id: c.id, input: c.input, actual: once, expected: c.expected });
        if (c.noLeak) record(!c.noLeak.some((secret) => once.includes(secret)), { id: c.id, type: 'explicit-secret-still-present', actual: once, noLeak: c.noLeak });
      } else {
        const mustOk = (c.mustContain || []).every((s) => once.includes(s));
        const leakBad = (c.noLeak || []).filter((s) => once.includes(s));
        record(mustOk && leakBad.length === 0 && (!c.hasMask || api.hasMaskMarker(once)), { id: c.id, input: c.input, actual: once, mustOk, leakBad });
      }
    } else if (c.kind === 'ip') {
      const actual = api.maskIpValue(c.input);
      record(actual === c.expected, { id: c.id, input: c.input, actual, expected: c.expected });
    } else if (c.kind === 'cfg') {
      const actual = api.redactConfigText(c.input);
      record(actual === c.expected, { id: c.id, input: c.input, actual, expected: c.expected });
    }
  }
  for (const tok of consistentIpTokens) {
    const viaIp = api.maskIpValue(tok);
    const viaText = api.redactText(tok);
    record(viaIp === viaText, { type: 'maskIpValue-vs-redactText-mismatch', tok, viaIp, viaText });
    checks++;
  }
  record(api.hasMaskMarker('Address = 203.0.•.•/24') === true, { type: 'hasMaskMarker-missed-v4-partial' });
  record(api.hasMaskMarker('2408:8207:••••') === true, { type: 'hasMaskMarker-missed-v6-partial' });
  checks += 2;

  // #60.5: no includes('•') passthrough in redactWithLiteralRe / maskDnsToken / maskDnsValue / maskEndpointValue.
  const fnSlice = (a, b) => {
    const i = blockCode.indexOf(a), j = blockCode.indexOf(b, i + a.length);
    return i >= 0 && j > i ? blockCode.slice(i, j) : '';
  };
  const bulletSkipRe = /\.includes\(\s*['"]•['"]\s*\)/;
  const guardedSlices = [
    ['redactWithLiteralRe', fnSlice('function redactWithLiteralRe(', 'function createTextRedactor(')],
    ['maskDnsToken', fnSlice('function maskDnsToken(', 'function maskDnsValue(')],
    ['maskDnsValue', fnSlice('function maskDnsValue(', 'function maskAllowedIpsValue(')],
    ['maskEndpointValue', fnSlice('function maskEndpointValue(', 'function looksLikeEndpointToken(')]
  ];
  for (const [label, src] of guardedSlices) {
    record(src.length > 0 && !bulletSkipRe.test(src), { type: 'includes-bullet-passthrough-forbidden', where: label });
    checks++;
  }

  globalThis.__VM_LAST_STATS__ = { checks, failCount };
  return failCount === 0 || `VM policy failed (${failCount} failed of ${checks} checks; first ${failures.length} shown): ${JSON.stringify(failures)}`;
});


await step('redaction-policy-extended-boundaries-ssids-and-tails', async () => {
  await ensureMasked();
  await setLang('en');
  // Load saved WiFi list so state.savedWifi participates in known SSID literals.
  await goTab('auto');
  await clickReal('#loadSavedWifiBtn');
  await sleep(200);
  await waitFor(`(() => { const b = document.getElementById('loadSavedWifiBtn'); return b && !b.disabled; })()`);
  await sleep(120);

  const pubV4Tail = '199.137';
  const pubV4Full = `203.0.${pubV4Tail}`;
  const pubV6TailGroups = ['a11c', 'b22d', 'c33e', 'd44f'];
  const pubV6Full = `2408:8207:${pubV6TailGroups.join(':')}:1234:5678`;

  const MT = '••••••••';
  const rows = [
    // IPv4 range boundary neighbors (in/out of non-public ranges).
    ['x01', '11.0.0.1 126.255.255.255 127.255.255.255', '11.0.•.• 126.255.•.• 127.255.255.255'],
    ['x02', '169.253.1.1 169.254.1.1 169.255.1.1', '169.253.•.• 169.254.1.1 169.255.•.•'],
    ['x03', '192.167.1.1 192.168.1.1 192.169.1.1', '192.167.•.• 192.168.1.1 192.169.•.•'],
    ['x04', '172.15.255.255 172.16.0.0 172.31.255.255 172.32.255.255', '172.15.•.• 172.16.0.0 172.31.255.255 172.32.•.•'],
    ['x05', '100.63.255.255 100.64.0.0 100.127.255.255 100.128.0.0', '100.63.•.• 100.64.0.0 100.127.255.255 100.128.•.•'],
    ['x06', '203.0.113.8/24 203.0.113.8/32', '203.0.•.•/24 203.0.•.•/32'],
    // IPv6 exact CIDR prefix boundaries: fe80::/10, fc00::/7, ff00::/8.
    ['x07', 'fe7f::1 fe80::1 febf::1 fec0::1', 'fe7f:0:•••• fe80::1 febf::1 fec0:0:••••'],
    ['x08', 'fbff::1 fc00::1 fdff::1 feff::1', 'fbff:0:•••• fc00::1 fdff::1 feff:0:••••'],
    ['x09', 'ff00::1 ff0e::1 ::1 ::/0', 'ff00::1 ff0e::1 ::1 ::/0'],
    ['x10', 'fe80::abcd%lo/64', 'fe80::abcd%lo/64'],
    // Leading-zero and uppercase public IPv6 groups must normalize identically.
    ['x11', '2001:0db8:85a3:0000:0000:8a2e:0370:7334', '2001:db8:••••'],
    ['x12', '2001:0DB8:1234:5678::9ABC', '2001:db8:••••'],
    ['x13', '2408:8207:0001:0002::3', '2408:8207:••••'],
    // IPv4-mapped IPv6 matrix: dotted/hex/full-form, public/private, CIDR/brackets/port.
    ['x14', '[::ffff:cb00:7108]:51820 ::ffff:203.0.113.8/128', '[::ffff:203.0.•.•]:51820 ::ffff:203.0.•.•/128'],
    ['x15', '0:0:0:0:0:ffff:cb00:7108 0:0:0:0:0:ffff:203.0.113.8', '::ffff:203.0.•.• ::ffff:203.0.•.•'],
    ['x16', '::ffff:c0a8:105 ::ffff:0a01:0203', '::ffff:192.168.1.5 ::ffff:10.1.2.3'],
    ['x17', '[::ffff:192.168.1.5]:51820 ::ffff:192.168.1.5/128', '[::ffff:192.168.1.5]:51820 ::ffff:192.168.1.5/128'],
    // Bare known SSIDs from all snapshot sources: current WiFi, rule list, saved WiFi list.
    ['x18', `join ${S.ssidNow} ok`, `join ${MT} ok`],
    ['x19', `saved ${S.ssidSaved} ok`, `saved ${MT} ok`],
    ['x20', `(${S.ssidNow}) [${S.ssidHome}]`, `(${MT}) [${MT}]`],
    // Explicit contexts and A1 known-domain priority over exclusions.
    ['x21', 'Endpoint = wg0.conf', `Endpoint = ${MT}`],
    ['x22', 'DNS = service.sh, 10.1.1.1', `DNS = ${MT}, 10.1.1.1`],
    ['x23', 'resolved com.foo.net -> 203.0.113.9', `resolved ${MT} -> 203.0.•.•`],
    ['x24', 'resolved service.sh: 1.2.3.4', `resolved ${MT}: 1.2.•.•`],
    ['x25', 'endpoint wg0.conf: retrying', `endpoint ${MT}: retrying`],
    // Real servers= log format must keep token commas intact.
    ['x26', 'strict tunnel DNS active (servers=192.0.2.53,2001:db8:53::53, v4=nat, v6=nat)', 'strict tunnel DNS active (servers=192.0.•.•,2001:db8:••••, v4=nat, v6=nat)'],
    // Punycode, uppercase domain, URL with IPv6 host.
    ['x27', 'query xn--fiq228c.xn--p1ai and EDGE-Case-9.Example.Test failed', `query ${MT} and ${MT} failed`],
    ['x28', 'open https://[2408:8207:1:2::3]:51820/wg0.conf', 'open https://[2408:8207:••••]:51820/wg0.conf'],
    // Full exclusion extension list and package TLD boundaries.
    ['x29', 'a.conf b.log c.json d.apk e.zip f.prop g.pid h.lock', 'a.conf b.log c.json d.apk e.zip f.prop g.pid h.lock'],
    ['x30', 'a.tmp b.xml c.state d.active e.backup f.rules g.ssids', 'a.tmp b.xml c.state d.active e.backup f.rules g.ssids'],
    ['x31', 'com.foo.io com.foo.cn android.foo.com androidx.foo.net', `${MT} ${MT} ${MT} ${MT}`],
    ['x32', 'android.internal.settings androidx.core.app io.github.pengdingkang.wgstatus', 'android.internal.settings androidx.core.app io.github.pengdingkang.wgstatus'],
    // Ports remain visible while domain/IPv6 host is masked.
    ['x33', 'Endpoint=old-port-domain.example.test:51829', `Endpoint=${MT}:51829`],
    ['x34', 'peer [2001:db8:85a3::1234]:51999', 'peer [2001:db8:••••]:51999'],
    // Partial-mask tails must never appear in DOM attributes/text or copies.
    ['x35', `host route 4 ${pubV4Full}:51820 and 6 ${pubV6Full}`, 'host route 4 203.0.•.•:51820 and 6 2408:8207:••••'],
    ['x36', `bare ${pubV4Full} and ${pubV6Full}/64`, 'bare 203.0.•.• and 2408:8207:••••/64'],
    ['x37', 'https://203.0.•.•:51820/x', 'https://203.0.•.•:51820/x'],
    ['x38', 'https://•service.sh:51820/x', 'https://••••••••:51820/x'],
    ['x39', 'https://real.example.com•:51820/x', 'https://••••••••:51820/x'],
    ['x40', 'https://•my-file.conf:51820/x', 'https://••••••••:51820/x'],
    ['x41', 'SSID: UnknownCafe endpoint 203.0.113.8:51820', `SSID: ${MT}`],
    ['x42', 'wifi: UnknownCafe endpoint vpn.example.com:51820', `wifi: ${MT}`],
    ['x43', 'ssid=UnknownCafe servers=203.0.113.8', `ssid=${MT}`],
    ['x44', 'SSID: Unknown•Cafe', `SSID: ${MT}`],
    ['x45', '(wifi:UnknownCafe) endpoint 203.0.113.8:51820', `(wifi:${MT}) endpoint 203.0.•.•:51820`],
    ['x46', 'DNS = 203.0.•.•, service.sh', `DNS = 203.0.•.•, ${MT}`],
    ['x47', 'servers=203.0.•.•,service.sh,10.1.1.1,', `servers=203.0.•.•,${MT},10.1.1.1,`],
    ['x99', 'T10EXTREADY end of extended table', 'T10EXTREADY end of extended table']
  ];

  const extraConfLines = [
    `AllowedIPs = ${pubV4Full}/32, 0.0.0.0/0, ${pubV6Full}/64`,
    `# custom comment ${pubV4Full} ${S.ssidNow} unlisted-comment.example.test`
  ].join('\n');
  const rowBlock = rows.map(([id, input]) => `${id} | ${input}`).join('\n');

  await evalJS(`(() => {
    window.__T10_ORIG_EXEC__ = window.ksu.exec;
    const rowsText = ${JSON.stringify(rowBlock)};
    const extraConf = ${JSON.stringify(extraConfLines)};
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!/===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(String(cmd))) return window.__T10_ORIG_EXEC__(cmd, opts, cbName);
      const cb = window[cbName];
      window[cbName] = function(errno, stdout, stderr) {
        if (typeof stdout === 'string' && /===WGKSU_SEC_[0-9a-f]+:LOG===/.test(stdout)) {
          const out = [];
          let section = '';
          for (const line of stdout.split('\\n')) {
            if (/^===WGKSU_SEC_[0-9a-f]+:[A-Z0-9_]+===$/.test(line)) {
              if (section === 'LOG' || section === 'RRLOG') out.push(rowsText);
              section = line.slice(line.indexOf(':') + 1, -3);
              out.push(line);
              continue;
            }
            out.push(line);
          }
          if (section === 'RRLOG') out.push(rowsText);
          stdout = out.join('\\n').replace(/===WGKSU_SEC_[0-9a-f]+:SETTINGS===/, (header) => extraConf + '\\n' + header);
        }
        if (typeof cb === 'function') return cb(errno, stdout, stderr);
      };
      return window.__T10_ORIG_EXEC__(cmd, opts, cbName);
    };
  })()`);

  const scanNeedlesExpr = (needles) => `(() => {
    const needles = ${JSON.stringify(needles)};
    const found = new Set();
    const root = document.documentElement;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      const p = node.parentElement;
      if (p && (p.closest('script') || p.closest('style'))) continue;
      for (const n of needles) if (node.nodeValue.includes(n)) found.add(n);
    }
    for (const el of root.querySelectorAll('*')) {
      for (const a of el.attributes) {
        for (const n of needles) if (a.value.includes(n)) found.add(n + '@' + a.name);
      }
      if ('value' in el && typeof el.value === 'string') {
        for (const n of needles) if (el.value.includes(n)) found.add(n + '@value');
      }
    }
    return [...found];
  })()`;

  try {
    await evalJS(`(() => { document.getElementById('logFilterInput').value = ''; document.getElementById('refreshBtn').click(); })()`);
    await goTab('logs');
    await goLogTab('runtime');
    await waitFor(`document.getElementById('runtimeLogBox').innerText.includes('T10EXTREADY')`, 6000);
    await sleep(120);

    const compareTable = async (boxId, copyBtnId) => {
      const domLines = await evalJS(`document.getElementById(${JSON.stringify(boxId)}).innerText.split('\\n').map((s) => s.trim()).filter(Boolean)`);
      const clickInfo = await evalJS(`(() => {
        window.__COPIED__ = [];
        const b = document.getElementById(${JSON.stringify(copyBtnId)});
        if (!b) return { missing: true };
        b.click();
        return { immediateLen: (window.__COPIED__ || []).length, disabled: b.disabled, snap: Boolean(window.__MOCK_STATE__) };
      })()`);
      await sleep(150);
      const copied = await evalJS(`(window.__COPIED__ && window.__COPIED__.slice(-1)[0]) || ''`);
      const copyLines = copied.split('\n').map((s) => s.trim()).filter(Boolean);
      const mismatches = [];
      for (const [id, , expected] of rows) {
        const want = `${id} | ${expected}`;
        const domMatches = domLines.filter((line) => line.startsWith(`${id} | `));
        const copyMatches = copyLines.filter((line) => line.startsWith(`${id} | `));
        const domLine = domMatches[0] || '';
        const copyLine = copyMatches[0] || '';
        if (domMatches.length !== 1 || copyMatches.length !== 1 || domLine !== want || copyLine !== want) {
          mismatches.push({ id, domLine, copyLine, want, domCount: domMatches.length, copyCount: copyMatches.length });
        }
      }
      return { mismatches, copied };
    };

    const rtResult = await compareTable('runtimeLogBox', 'copyRuntimeLogBtn');
    const tailMarkers = [pubV4Tail, ...pubV6TailGroups];
    const logDomTailHits = await evalJS(scanNeedlesExpr(tailMarkers));
    const logDomHasHeads = await evalJS(`(() => {
      const t = document.getElementById('runtimeLogBox').innerText;
      return t.includes('203.0.•.•:51820') && t.includes('2408:8207:••••');
    })()`);

    await goLogTab('dns');
    await waitFor(`document.getElementById('dnsLogBox').innerText.includes('T10EXTREADY')`, 4000);
    const dnsResult = await compareTable('dnsLogBox', 'copyDnsLogBtn');

    await goTab('config');
    await waitFor(`document.getElementById('configView').innerText.includes('•')`);
    const configTailHits = await evalJS(scanNeedlesExpr(tailMarkers));
    const configTextNow = await evalJS(`document.getElementById('configView').innerText`);
    await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
    await sleep(150);
    const maskedConfCopy = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
    const confHasExpectedHeads = configTextNow.includes('203.0.•.•/32') && configTextNow.includes('2408:8207:••••/64');

    const copyTailHits = tailMarkers.filter((m) => maskedConfCopy.includes(m) || rtResult.copied.includes(m) || dnsResult.copied.includes(m));
    const ok = rtResult.mismatches.length === 0 && dnsResult.mismatches.length === 0 &&
      logDomTailHits.length === 0 && configTailHits.length === 0 && copyTailHits.length === 0 &&
      logDomHasHeads && confHasExpectedHeads;
    return ok || `extended policy failed: ${JSON.stringify({
      rtMismatches: rtResult.mismatches.slice(0, 10),
      dnsMismatches: dnsResult.mismatches.slice(0, 10),
      logDomTailHits, configTailHits, copyTailHits,
      logDomHasHeads, confHasExpectedHeads
    })}`;
  } finally {
    await evalJS(`(() => {
      if (window.__T10_ORIG_EXEC__) window.ksu.exec = window.__T10_ORIG_EXEC__;
      delete window.__T10_ORIG_EXEC__;
      document.getElementById('logFilterInput').value = '';
      document.getElementById('refreshBtn').click();
    })()`);
    await sleep(180);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('redaction-policy-masked-preview-paste-cannot-save', async () => {
  await ensureMasked();
  await goTab('config');
  await ensureMasked();
  await evalJS(`window.__COPIED__ = []; document.getElementById('copyConfigBtn').click()`);
  await sleep(150);
  const maskedCopy = await evalJS(`window.__COPIED__.slice(-1)[0] || ''`);
  if (!maskedCopy.includes('•') || !/\d{1,3}\.\d{1,3}\.•\.•/.test(maskedCopy)) {
    return `expected masked preview copy with partial mask: ${JSON.stringify(maskedCopy.slice(0, 200))}`;
  }
  await clickReal('#editConfigBtn');
  await waitFor(`document.getElementById('configEditWrap').style.display !== 'none'`);
  const writesBefore = await evalJS(`window.__MOCK_STATE__.writeEvents.length`);
  try {
    await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value = ${JSON.stringify(maskedCopy)};
      ed.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    await clickReal('#saveConfigBtn');
    await sleep(250);
    const afterSave = await evalJS(`({
      writes: window.__MOCK_STATE__.writeEvents.length,
      editing: document.getElementById('configEditWrap').style.display !== 'none',
      validation: document.getElementById('editorValidation').textContent
    })`);
    if (afterSave.writes !== writesBefore || !afterSave.editing || !afterSave.validation) {
      return `masked preview Save was not fully blocked: ${JSON.stringify(afterSave)}`;
    }

    await evalJS(`(() => {
      const ed = document.getElementById('configEditor');
      ed.value = ed.value.replace(/^PrivateKey[ \\t]*=.*$/m, 'PrivateKey = ' + ${JSON.stringify(K.editedPriv)})
        .replace(/^Endpoint[ \\t]*=.*$/m, 'Endpoint = 203.0.•.•:51820');
      ed.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    const execBefore = await evalJS(`window.__MOCK_STATE__.execCalls.length`);
    await clickReal('#saveRestartBtn');
    await sleep(250);
    const afterRestart = await evalJS(`({
      writes: window.__MOCK_STATE__.writeEvents.length,
      newExec: window.__MOCK_STATE__.execCalls.slice(${execBefore}),
      editing: document.getElementById('configEditWrap').style.display !== 'none'
    })`);
    return (afterRestart.writes === writesBefore && afterRestart.editing &&
      !afterRestart.newExec.some((c) => c.includes(" restart '"))) ||
      `partial-mask Save&Restart leaked write/exec: ${JSON.stringify(afterRestart)}`;
  } finally {
    await evalJS(DISCARD_EDITOR_JS);
    await sleep(80);
    await goTab('overview');
    await ensureMasked();
  }
});

await step('hidden-panels-have-no-plaintext-after-tab-switch', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const positiveMain = await leakLabels('overviewBody');
  await goTab('config');
  const hiddenMain = await leakLabels('overviewBody');
  const modeMain = await evalJS(`document.documentElement.dataset.redaction`);

  await goTab('overview');
  await goTab('logs');
  await goLogTab('runtime');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  const positiveLog = await leakLabels('runtimeLogBox');
  await goLogTab('dns');
  const hiddenLog = await leakLabels('runtimeLogBox');
  const modeLog = await evalJS(`document.documentElement.dataset.redaction`);
  await goTab('overview');
  return (
    positiveMain.length > 0 &&
    hiddenMain.length === 0 &&
    modeMain === 'masked' &&
    positiveLog.length > 0 &&
    hiddenLog.length === 0 &&
    modeLog === 'masked'
  );
});

await step('persistent-off-browse-then-reenable-clears-hidden-panels', async () => {
  await ensureMasked();
  await setPersistentRedaction(false);
  await goTab('overview');
  const offOverview = await leakLabels('overviewBody');
  await goTab('auto');
  const offAuto = await leakLabels('autoBody');
  await goTab('config');
  const offConfig = await leakLabels('configView');
  await goTab('logs');
  await goLogTab('diag');
  const offDiag = await leakLabels('logPanelDiag');
  await goLogTab('runtime');
  const offRuntime = await leakLabels('runtimeLogBox');
  await goLogTab('dns');
  const offDns = await leakLabels('dnsLogBox');
  const offPositive = [offOverview, offAuto, offConfig, offDiag, offRuntime, offDns]
    .every((labels) => labels.length > 0);

  await setPersistentRedaction(true);
  const immediately = await allContainerState();
  const immediateLeaks = immediately.flatMap((entry) =>
    entry.leaks.map((label) => `${entry.id}:${label}`)
  );

  const reentries = [];
  async function inspectReentry(id) {
    const labels = await leakLabels(id);
    const info = await evalJS(`(() => {
      const el = document.getElementById(${JSON.stringify(id)});
      const text = el ? el.innerText : '';
      return { length: text.trim().length, mask: text.includes('•') };
    })()`);
    reentries.push({ id, leaks: labels, length: info.length, mask: info.mask });
  }
  await goTab('overview');
  await inspectReentry('overviewBody');
  await goTab('auto');
  await inspectReentry('autoBody');
  await goTab('config');
  await inspectReentry('configView');
  await goTab('logs');
  await goLogTab('diag');
  await inspectReentry('logPanelDiag');
  await goLogTab('runtime');
  await inspectReentry('runtimeLogBox');
  await goLogTab('dns');
  await inspectReentry('dnsLogBox');
  await goTab('overview');
  const reentryBad = reentries
    .filter((entry) => entry.leaks.length > 0 || entry.length === 0 || !entry.mask)
    .map((entry) => entry.id);
  return offPositive && immediateLeaks.length === 0 && reentryBad.length === 0;
});

await step('visibilitychange-and-pagehide-remask-immediately', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await evalJS(`(() => {
    Object.defineProperty(document, 'hidden', { configurable: true, value: true });
    document.dispatchEvent(new Event('visibilitychange'));
  })()`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const hiddenState = await evalJS(`({
    backgrounded: document.documentElement.classList.contains('privacy-backgrounded'),
    mode: document.documentElement.dataset.redaction
  })`);
  const hiddenLeaks = await leakLabels('overviewBody');
  await evalJS(`(() => {
    delete document.hidden;
    document.dispatchEvent(new Event('visibilitychange'));
  })()`);
  await waitFor(`!document.documentElement.classList.contains('privacy-backgrounded')`);
  await sleep(100);

  await evalJS(`document.getElementById('tempRevealBtn').click()`);
  await waitFor(`document.documentElement.dataset.redaction === 'temp'`);
  await evalJS(`window.dispatchEvent(new Event('pagehide'))`);
  await waitFor(`document.documentElement.dataset.redaction === 'masked'`);
  const pagehideState = await evalJS(`({
    backgrounded: document.documentElement.classList.contains('privacy-backgrounded'),
    mode: document.documentElement.dataset.redaction
  })`);
  const pagehideLeaks = await leakLabels('overviewBody');
  await evalJS(`window.dispatchEvent(new Event('pageshow'))`);
  await waitFor(`!document.documentElement.classList.contains('privacy-backgrounded')`);
  return (
    hiddenState.backgrounded &&
    hiddenState.mode === 'masked' &&
    hiddenLeaks.length === 0 &&
    pagehideState.backgrounded &&
    pagehideState.mode === 'masked' &&
    pagehideLeaks.length === 0
  );
});

// Deterministic 30s temporary reveal check in an isolated target via CDP virtual time.
// Independent target avoids pausing virtual time on the shared suite page (lead #17).
await step('temporary-reveal-auto-hides-after-about-30s', async () => {
  const runIsolated = async ({ debugPort, baseUrl, mockSource, sleep }) => {
  const failDiag = {
    checkpoints: {},
    consoleErrors: [],
    exceptions: [],
    logErrors: []
  };

  // Create a brand-new target owned by this check only.
  let targetInfo = null;
  for (let i = 0; i < 50 && !targetInfo; i++) {
    try {
      const res = await fetch(`http://127.0.0.1:${debugPort}/json/new?about:blank`, { method: 'PUT' });
      if (res.ok) {
        const info = await res.json();
        if (info && info.id && info.webSocketDebuggerUrl) targetInfo = info;
      }
    } catch {}
    if (!targetInfo) await sleep(100);
  }
  if (!targetInfo) return { ok: false, detail: 'isolated 30s target creation failed' };

  let ws = null;
  const localTimers = new Set();
  const cleanup = async () => {
    for (const t of localTimers) clearTimeout(t);
    localTimers.clear();
    try { if (ws) ws.close(); } catch {}
    try {
      await fetch(`http://127.0.0.1:${debugPort}/json/close/${targetInfo.id}`);
    } catch {}
    // Best-effort verification that the isolated target is gone (bounded real time).
    for (let i = 0; i < 20; i++) {
      try {
        const list = await (await fetch(`http://127.0.0.1:${debugPort}/json/list`)).json();
        if (Array.isArray(list) && !list.some((t) => t.id === targetInfo.id)) break;
      } catch {}
      await sleep(50);
    }
  };

  try {
    ws = new WebSocket(targetInfo.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error('isolated WebSocket open timeout')), 10000);
      localTimers.add(t);
      ws.onopen = () => { clearTimeout(t); localTimers.delete(t); resolve(); };
      ws.onerror = () => { clearTimeout(t); localTimers.delete(t); reject(new Error('isolated WebSocket open error')); };
    });

    let seq = 1;
    const pending = new Map();
    const eventWaiters = [];
    ws.onmessage = (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch { return; }
      if (msg.id && pending.has(msg.id)) {
        const p = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) p.reject(new Error(JSON.stringify(msg.error)));
        else p.resolve(msg.result);
        return;
      }
      if (msg.method === 'Runtime.consoleAPICalled' &&
          (msg.params.type === 'error' || msg.params.type === 'warning')) {
        failDiag.consoleErrors.push(
          msg.params.args.map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 200)
        );
      } else if (msg.method === 'Runtime.exceptionThrown') {
        failDiag.exceptions.push(String(
          msg.params.exceptionDetails?.exception?.description ||
          msg.params.exceptionDetails?.text || 'exception'
        ).slice(0, 200));
      } else if (msg.method === 'Log.entryAdded' && msg.params.entry.level === 'error') {
        failDiag.logErrors.push(String(msg.params.entry.text || '').slice(0, 200));
      }
      if (msg.method) {
        for (let i = eventWaiters.length - 1; i >= 0; i--) {
          if (eventWaiters[i].method === msg.method) {
            const w = eventWaiters.splice(i, 1)[0];
            clearTimeout(w.timer);
            localTimers.delete(w.timer);
            w.resolve(msg.params);
          }
        }
      }
    };
    ws.onclose = () => {
      for (const p of pending.values()) p.reject(new Error('isolated CDP WebSocket closed'));
      pending.clear();
    };

    const cdp = (method, params = {}, timeoutMs = 15000) => new Promise((resolve, reject) => {
      const id = seq++;
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`isolated CDP timeout: ${method}`));
      }, timeoutMs);
      localTimers.add(timer);
      pending.set(id, {
        resolve: (v) => { clearTimeout(timer); localTimers.delete(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); localTimers.delete(timer); reject(e); }
      });
      try {
        ws.send(JSON.stringify({ id, method, params }));
      } catch (err) {
        clearTimeout(timer);
        localTimers.delete(timer);
        pending.delete(id);
        reject(err);
      }
    });
    const nextEvent = (method, timeoutMs = 15000) => new Promise((resolve, reject) => {
      const entry = { method, resolve: null, timer: null };
      entry.timer = setTimeout(() => {
        const idx = eventWaiters.indexOf(entry);
        if (idx >= 0) eventWaiters.splice(idx, 1);
        localTimers.delete(entry.timer);
        reject(new Error(`timeout waiting CDP event: ${method}`));
      }, timeoutMs);
      localTimers.add(entry.timer);
      entry.resolve = (params) => { resolve(params); };
      eventWaiters.push(entry);
    });
    const evalJS = async (expression) => {
      const r = await cdp('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) {
        throw new Error('isolated eval failed: ' + String(
          r.exceptionDetails.exception?.description || r.exceptionDetails.text || 'unknown'
        ).slice(0, 200));
      }
      return r.result.value;
    };
    const waitFor = async (expression, timeoutMs = 8000) => {
      const start = Date.now();
      while (Date.now() - start < timeoutMs) {
        try { if (await evalJS(expression)) return true; } catch {}
        await sleep(60);
      }
      throw new Error('isolated waitFor timed out: ' + expression.slice(0, 120));
    };

    const timerTraceSource = `(() => {
      const originalSetTimeout = window.setTimeout.bind(window);
      const originalClearTimeout = window.clearTimeout.bind(window);
      window.__WGKSU_TIMER_TRACE__ = [];
      window.setTimeout = function(callback, delay, ...args) {
        let record = null;
        if (Number(delay) >= 5000) {
          record = {
            delay: Number(delay),
            scheduledPerf: performance.now(),
            firedPerf: null,
            clearedPerf: null,
            id: null
          };
          window.__WGKSU_TIMER_TRACE__.push(record);
        }
        const wrapped = typeof callback === 'function'
          ? function(...innerArgs) {
              if (record) record.firedPerf = performance.now();
              return callback.apply(this, innerArgs);
            }
          : callback;
        const id = originalSetTimeout(wrapped, delay, ...args);
        if (record) record.id = id;
        return id;
      };
      window.clearTimeout = function(id) {
        const record = window.__WGKSU_TIMER_TRACE__.find((entry) => entry.id === id);
        if (record && record.firedPerf === null && record.clearedPerf === null) {
          record.clearedPerf = performance.now();
        }
        return originalClearTimeout(id);
      };
    })();`;

    await cdp('Page.enable');
    await cdp('Runtime.enable');
    await cdp('Log.enable');
    await cdp('Page.bringToFront');
    await cdp('Emulation.setDeviceMetricsOverride', { width: 360, height: 800, deviceScaleFactor: 2, mobile: true });
    await cdp('Page.addScriptToEvaluateOnNewDocument', { source: timerTraceSource });
    await cdp('Page.addScriptToEvaluateOnNewDocument', { source: mockSource });
    await cdp('Page.navigate', { url: baseUrl });
    await waitFor(`Boolean(window.__MOCK_STATE__ && document.querySelector('#overviewBody .hero-name') && document.getElementById('tempRevealBtn') && document.getElementById('redactionToggle'))`, 10000);
    await sleep(250);
    await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`, 5000).catch(() => {});

    // Secrets that remain sensitive under the agreed T8 masking policy.
    const sensitiveExpr = `(() => {
      const K = window.__MOCK_K__, S = window.__MOCK_S__;
      return [K.ifacePriv, K.ifacePub, K.peer1Pub, K.peer1Psk, S.domain1, S.ssidNow].filter(Boolean);
    })()`;
    const snapshotStateExpr = `(() => {
      const vals = ${sensitiveExpr};
      const box = document.getElementById('overviewBody');
      const html = box ? box.innerHTML : '';
      const text = box ? (box.innerText || box.textContent || '') : '';
      const attrs = box ? [...box.querySelectorAll('*')].flatMap(el => [...el.attributes].map(a => a.value)).join('\\n') : '';
      const leaks = vals.filter(v => html.includes(v) || text.includes(v) || attrs.includes(v));
      const btn = document.getElementById('tempRevealBtn');
      const toggle = document.getElementById('redactionToggle');
      return {
        date: Date.now(),
        perf: performance.now(),
        mode: document.documentElement.dataset.redaction,
        hidden: document.hidden,
        visibility: document.visibilityState,
        checked: toggle ? toggle.checked : null,
        stored: localStorage.getItem('wgksu_redact'),
        pressed: btn ? btn.getAttribute('aria-pressed') : null,
        disabled: btn ? btn.disabled : null,
        leaks,
        trace: (window.__WGKSU_TIMER_TRACE__ || []).map(t => ({ ...t }))
      };
    })()`;

    const setPause = () => cdp('Emulation.setVirtualTimePolicy', { policy: 'pause' });
    const advanceVirtual = async (ms) => {
      const expired = nextEvent('Emulation.virtualTimeBudgetExpired', 15000);
      try {
        await cdp('Emulation.setVirtualTimePolicy', { policy: 'advance', budget: ms });
        await expired;
      } finally {
        // Always re-pause so virtual time cannot free-run if an assertion throws.
        await setPause().catch(() => {});
      }
    };

    await setPause();
    const before = await evalJS(snapshotStateExpr);
    failDiag.checkpoints.before = before;
    await evalJS(`window.__WGKSU_TIMER_TRACE__ = []; document.getElementById('tempRevealBtn').click()`);
    const afterClick = await evalJS(snapshotStateExpr);
    failDiag.checkpoints.afterClick = afterClick;

    await advanceVirtual(29000);
    const at29s = await evalJS(snapshotStateExpr);
    failDiag.checkpoints.at29s = at29s;

    await advanceVirtual(1200); // total 30.2s
    const at30_2s = await evalJS(snapshotStateExpr);
    failDiag.checkpoints.at30_2s = at30_2s;

    // Manual early hide branch: re-reveal, advance 5s, hide now, advance past TTL.
    await evalJS(`document.getElementById('tempRevealBtn').click()`);
    const secondReveal = await evalJS(snapshotStateExpr);
    await advanceVirtual(5000);
    const secondBeforeHide = await evalJS(snapshotStateExpr);
    await evalJS(`document.getElementById('tempRevealBtn').click()`);
    const afterManualHide = await evalJS(snapshotStateExpr);
    await advanceVirtual(35000);
    const longAfterManualHide = await evalJS(snapshotStateExpr);
    Object.assign(failDiag.checkpoints, { secondReveal, secondBeforeHide, afterManualHide, longAfterManualHide });

    const errorsBeforeOrDuring = {
      consoleErrors: failDiag.consoleErrors.length,
      exceptions: failDiag.exceptions.length,
      logErrors: failDiag.logErrors.length
    };
    failDiag.consoleSummary = errorsBeforeOrDuring;

    const longTimers1 = (at29s.trace || []).filter(t => t.delay >= 29000);
    const longAt30 = (at30_2s.trace || []).filter(t => t.delay >= 29000);
    const lt = longTimers1[0];
    const ltAfter = longAt30[0];
    const fireDelta = ltAfter && ltAfter.firedPerf !== null ? ltAfter.firedPerf - ltAfter.scheduledPerf : null;

    const checks = {
      initialMasked: before.mode === 'masked' && before.leaks.length === 0,
      initialVisible: before.hidden === false && before.visibility === 'visible',
      afterClickTemp: afterClick.mode === 'temp' && afterClick.pressed === 'true' && afterClick.leaks.length > 0 && afterClick.disabled === false,
      timerCountOneAt29s: longTimers1.length === 1,
      timerDelayIs30s: Boolean(lt && lt.delay >= 29900 && lt.delay <= 30100),
      notFiredAt29s: Boolean(lt && lt.firedPerf === null && lt.clearedPerf === null),
      stillTempAt29s: at29s.mode === 'temp' && at29s.pressed === 'true' && at29s.leaks.length > 0,
      maskedAt30_2s: at30_2s.mode === 'masked' && at30_2s.pressed === 'false' && at30_2s.leaks.length === 0,
      timerFiredAt30s: Boolean(ltAfter && longAt30.length === 1 && ltAfter.firedPerf !== null && ltAfter.clearedPerf === null && fireDelta !== null && fireDelta >= 29900 && fireDelta <= 30100),
      persistentUnchanged:
        at30_2s.checked === before.checked && before.checked === true &&
        at30_2s.stored === before.stored &&
        afterManualHide.stored === before.stored && afterManualHide.checked === before.checked,
      secondRevealTemp: secondReveal.mode === 'temp' && secondBeforeHide.mode === 'temp' && secondBeforeHide.leaks.length > 0,
      manualHideMaskedNow: afterManualHide.mode === 'masked' && afterManualHide.leaks.length === 0,
      manualHideTimerClearedAndNeverFires: (() => {
        const lt2 = (afterManualHide.trace || []).filter(t => t.delay >= 29000);
        const lt2After = (longAfterManualHide.trace || []).filter(t => t.delay >= 29000);
        return lt2.length === 2 && lt2After.length === 2 &&
          lt2[1].clearedPerf !== null && lt2[1].firedPerf === null &&
          lt2After[1].firedPerf === null && longAfterManualHide.mode === 'masked' && longAfterManualHide.leaks.length === 0;
      })(),
      noConsoleOrExceptions: errorsBeforeOrDuring.consoleErrors === 0 && errorsBeforeOrDuring.exceptions === 0 && errorsBeforeOrDuring.logErrors === 0
    };

    const failedChecks = Object.entries(checks).filter(([, v]) => !v).map(([k]) => k);
    if (failedChecks.length) {
      const diagPath = path.join(os.tmpdir(), `wgksu-vt30s-${process.pid}-${Date.now()}.json`);
      try {
        fs.writeFileSync(diagPath, JSON.stringify({ failedChecks, checks, ...failDiag }, null, 2));
        return { ok: false, detail: `30s virtual-time checks failed: ${failedChecks.join(',')}; diagnostics=${diagPath}`, failedChecks };
      } catch {
        return { ok: false, detail: `30s virtual-time checks failed: ${failedChecks.join(',')}; diag=${JSON.stringify({ checks, at29s, at30_2s }).slice(0, 800)}`, failedChecks };
      }
    }
    return { ok: true, detail: '', failedChecks: [], fireDelta, timerDelay: lt.delay };
  } catch (err) {
    const diagPath = path.join(os.tmpdir(), `wgksu-vt30s-err-${process.pid}-${Date.now()}.json`);
    try {
      fs.writeFileSync(diagPath, JSON.stringify({ error: err?.message || String(err), ...failDiag }, null, 2));
      return { ok: false, detail: `30s virtual-time error: ${err?.message || err}; diagnostics=${diagPath}`, failedChecks: ['exception'], error: err?.message || String(err) };
    } catch {
      return { ok: false, detail: `30s virtual-time error: ${err?.message || err}; ${JSON.stringify(failDiag).slice(0, 800)}`, failedChecks: ['exception'] };
    }
  } finally {
    await cleanup();
  }
  };
  let result;
  try {
    result = await runIsolated({ debugPort, baseUrl, mockSource, sleep });
  } finally {
    try { await cdp('Page.bringToFront'); } catch {}
    await sleep(80);
  }
  return result.ok || result.detail;
});

// 6. Interface safety, settings parsing and command results.
const WG = '/data/adb/wireguard';
const mockEval = (body) => evalJS(`(() => { const mock = window.__MOCK_STATE__; ${body} })()`);
const execMark = () => mockEval(`return mock.execCalls.length;`);
const execSince = (mark) => mockEval(`return mock.execCalls.slice(${mark});`);
const failNext = (match, stderr, errno = 1) =>
  mockEval(`mock.failNext = ${JSON.stringify({ match, stderr, errno })};`);
const isWrite = (cmd) => /cat > '|rm -f |wgksu' (?!net-info|dns-status|list-wifi|mount status)/.test(cmd) && !cmd.includes(':IFACES===');
const toastInfo = () => evalJS(`(() => {
  const el = document.getElementById('toast');
  return { text: el.textContent, error: el.classList.contains('error') };
})()`);
const clearToast = () => evalJS(`(() => { const el = document.getElementById('toast'); el.textContent = ''; el.className = 'toast'; })()`);
const waitToast = async () => {
  await waitFor(`document.getElementById('toast').textContent !== ''`);
  return toastInfo();
};
const ifaceLoaded = (name) => `document.querySelector('#ifaceBar [data-switch="${name}"]')?.getAttribute('aria-selected') === 'true' &&
  !document.getElementById('refreshBtn').classList.contains('spinning')`;
async function pickIface(name) {
  await evalJS(`document.querySelector('#ifaceBar [data-switch="${name}"]').click()`);
  await waitFor(ifaceLoaded(name));
  await sleep(60);
}
async function refreshNow() {
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
  await sleep(60);
}
// Runs a scenario on wg0 and restores the mock and the selection afterwards.
async function safetyStep(name, fn) {
  await step(name, async () => {
    await ensureMasked();
    const saved = await mockEval(`return JSON.stringify({
      files: mock.files, running: [...mock.running], autotunnel: mock.autotunnel, reresolve: mock.reresolve,
      strictDns: mock.strictDns, shareTether: mock.shareTether, autoStart: mock.autoStart, notif: mock.notif
    });`);
    await clearToast();
    try {
      return await fn();
    } finally {
      await mockEval(`
        const saved = JSON.parse(${JSON.stringify(saved)});
        mock.running = new Set(saved.running);
        delete saved.running;
        Object.assign(mock, saved, { failNext: null, netinfo: null, dnsstatus: null });
        mock.release();`);
      await evalJS(DISCARD_EDITOR_JS);
      await evalJS(`document.querySelectorAll('.backdrop.open .btn-secondary').forEach((b) => b.click())`);
      await sleep(300);
      await refreshNow();
      await goTab('overview');
      if (!(await evalJS(ifaceLoaded('wg0')))) await pickIface('wg0');
      await waitFor(`document.querySelector('#overviewBody .hero-name')?.textContent === 'wg0'`);
    }
  });
}

// wg1 is selected while the snapshot is still wg0's: saving must not copy
// wg0's config or rules into wg1.
await safetyStep('stale-snapshot-is-never-saved-into-the-new-interface', async () => {
  const written = {};
  for (const [tab, buttons] of [['config', ['editConfigBtn', 'saveConfigBtn']], ['auto', ['saveAutoBtn']]]) {
    await goTab(tab);
    const events = await mockEval(`mock.holdMatch = "WANT='wg1'"; return mock.writeEvents.length;`);
    await evalJS(`document.querySelector('#ifaceBar [data-switch="wg1"]').click()`);
    await waitFor(`window.__MOCK_STATE__.held.length > 0`);
    for (const id of buttons) {
      await evalJS(`document.getElementById('${id}')?.click()`);
      await sleep(150);
    }
    written[tab] = await mockEval(`return mock.writeEvents.slice(${events}).map((w) => w.path);`);
    await mockEval(`mock.release();`);
    await waitFor(ifaceLoaded('wg1'));
    await pickIface('wg0');
  }
  return (written.config.length === 0 && written.auto.length === 0) || JSON.stringify(written);
});

await safetyStep('switch-blocks-every-action-until-own-snapshot-arrives', async () => {
  const before = await mockEval(`return JSON.stringify(mock.files);`);
  for (const tab of ['overview', 'auto', 'config', 'logs']) {
    await goTab(tab);
    if (tab === 'logs') await goLogTab('diag');
    await mockEval(`mock.holdMatch = "WANT='wg1'";`);
    await evalJS(`document.querySelector('#ifaceBar [data-switch="wg1"]').click()`);
    await waitFor(`window.__MOCK_STATE__.held.length > 0`);
    const mark = await execMark();
    // wg1 is selected, the only snapshot is wg0's: press everything there is.
    const live = await evalJS(`(() => {
      const names = ['[data-ctrl]', '[data-resume-auto]', '[data-repair]', '[data-rr-sec]', '#runReresolveBtn', '#saveAutoBtn',
        '#autoStartToggle', '#stayAwakeToggle', '#strictDnsToggle', '#shareTetherToggle', '#reresolveToggle',
        '#editConfigBtn', '#saveConfigBtn', '#saveRestartBtn', '#deleteConfigBtn', '#copyConfigBtn'];
      const enabled = names.filter((s) => [...document.querySelectorAll('.panel.active ' + s)].some((el) => !el.disabled && el.offsetParent));
      for (const s of names) document.querySelectorAll(s).forEach((el) => el.click());
      document.getElementById('modalDelConfirm').click();
      return enabled;
    })()`);
    await sleep(150);
    const editor = await evalJS(`document.getElementById('configEditWrap').style.display !== 'none' || document.getElementById('deleteIfaceModal').classList.contains('open')`);
    const writes = (await execSince(mark)).filter(isWrite);
    if (live.length || editor || writes.length) return JSON.stringify({ tab, writes, live, editor });
    await mockEval(`mock.release();`);
    await waitFor(ifaceLoaded('wg1'));
    await sleep(60);
    await evalJS(DISCARD_EDITOR_JS);
    await pickIface('wg0');
  }
  if ((await mockEval(`return JSON.stringify(mock.files);`)) !== before) return 'files changed';
  // The controls come back with wg1's own data.
  await goTab('config');
  await pickIface('wg1');
  await clickReal('#editConfigBtn');
  return (await evalJS(`document.getElementById('configEditor').value`)).includes(WG1_CONF_PRIV) || 'wg1 editor has other content';
});

await safetyStep('failed-switch-refresh-offers-retry', async () => {
  await goTab('auto');
  await failNext("WANT='wg1'", 'synthetic snapshot failure');
  await evalJS(`document.querySelector('#ifaceBar [data-switch="wg1"]').click()`);
  await waitFor(`Boolean(document.querySelector('#autoBody [data-retry-snapshot]'))`);
  const state = await evalJS(`({
    notice: document.getElementById('bridgeNotice').textContent,
    save: Boolean(document.getElementById('saveAutoBtn'))
  })`);
  await goTab('config');
  const edit = await evalJS(`document.getElementById('editConfigBtn').disabled && Boolean(document.querySelector('#configView [data-retry-snapshot]'))`);
  await clickReal('#configView [data-retry-snapshot]');
  await waitFor(`!document.getElementById('editConfigBtn').disabled`);
  const recovered = await evalJS(`document.getElementById('bridgeNotice').style.display === 'none' && !document.querySelector('[data-retry-snapshot]')`);
  return (state.notice.includes('synthetic snapshot failure') && !state.save && edit && recovered) ||
    JSON.stringify({ state, edit, recovered });
});

await safetyStep('truncated-snapshot-is-a-failure-not-defaults', async () => {
  await goTab('auto');
  await evalJS(`(() => {
    const orig = window.ksu.exec;
    window.ksu.exec = (cmd, opts, cbName) => {
      if (!cmd.includes("WANT='wg1'")) return orig(cmd, opts, cbName);
      window.ksu.exec = orig;
      const cb = window[cbName];
      window[cbName] = (errno, stdout) => cb(0, stdout.slice(0, stdout.search(/===WGKSU_SEC\\w*:SETTINGS===/)), '');
      return orig(cmd, opts, cbName);
    };
    document.querySelector('#ifaceBar [data-switch="wg1"]').click();
  })()`);
  await waitFor(`Boolean(document.querySelector('#autoBody [data-retry-snapshot]'))`);
  return true;
});

await safetyStep('auto-tunnel-draft-stays-with-its-interface', async () => {
  await goTab('auto');
  const activeMode = `document.querySelector('[data-wifi-mode].active')?.dataset.wifiMode`;
  await clickReal('[data-wifi-mode="include"]');
  const mark = await execMark();
  await pickIface('wg1');
  const onWg1 = await evalJS(`({ mode: ${activeMode}, dirty: Boolean(document.getElementById('discardAutoBtn')) })`);
  await pickIface('wg0');
  const back = await evalJS(`({ mode: ${activeMode}, dirty: Boolean(document.getElementById('discardAutoBtn')) })`);
  if (onWg1.mode !== 'ignore' || onWg1.dirty || back.mode !== 'include' || !back.dirty || (await execSince(mark)).some(isWrite)) {
    return `draft lost or moved: ${JSON.stringify({ onWg1, back })}`;
  }
  // Discarding asks first; keeping leaves the draft alone.
  await clickReal('#discardAutoBtn');
  await waitFor(`document.getElementById('discardModal').classList.contains('open')`);
  await clickReal('#modalDiscardCancel');
  if ((await evalJS(activeMode)) !== 'include') return 'keep editing dropped the draft';
  await clickReal('#discardAutoBtn');
  await clickReal('#modalDiscardConfirm');
  if ((await evalJS(activeMode)) !== 'exclude') return 'discard did not restore the saved rules';

  // Save wg0's rules and move to wg1 while the write is still running.
  await clickReal('[data-wifi-mode="include"]');
  const wg1Before = await mockEval(`return JSON.stringify(mock.autotunnel.wg1);`);
  await mockEval(`mock.holdMatch = "cat > '${WG}/autotunnel.wg0'";`);
  await clearToast();
  await clickReal('#saveAutoBtn');
  await waitFor(`window.__MOCK_STATE__.held.length > 0`);
  await pickIface('wg1');
  // wg1's rules are off, so its mode buttons do not take pointer events.
  await evalJS(`document.querySelector('[data-wifi-mode="always_on"]').click()`);
  await mockEval(`mock.release();`);
  const toast = await waitToast();
  await waitFor(ifaceLoaded('wg1'));
  await sleep(100);
  const wg1Draft = await evalJS(`({ mode: ${activeMode}, dirty: Boolean(document.getElementById('discardAutoBtn')) })`);
  const result = await mockEval(`return { wg0: mock.autotunnel.wg0.wifiMode, wg1: JSON.stringify(mock.autotunnel.wg1),
    resumed: mock.execCalls.filter((c) => c.includes('auto-tunnel-resume')).slice(-1)[0] };`);
  await pickIface('wg0');
  const wg0Clean = await evalJS(`!document.getElementById('discardAutoBtn')`);
  return (result.wg0 === 'include' && result.wg1 === wg1Before && result.resumed.includes("'wg0'") && wg0Clean &&
    wg1Draft.mode === 'always_on' && wg1Draft.dirty && toast.text.startsWith('wg0: ') && !toast.error) ||
    JSON.stringify({ result, wg1Draft, wg0Clean, toast });
});

await safetyStep('late-toggle-and-start-results-stay-with-their-interface', async () => {
  await goTab('auto');
  await mockEval(`mock.holdMatch = "disable 'wg0'";`);
  await clickReal('#autoStartToggle');
  await waitFor(`window.__MOCK_STATE__.held.length > 0`);
  await mockEval(`mock.autoStart.wg1 = true;`);
  await pickIface('wg1');
  await mockEval(`mock.release();`);
  await waitToast();
  await sleep(60);
  if (!(await evalJS(`document.getElementById('autoStartToggle').checked`))) return 'wg0 result was shown on wg1';

  await goTab('overview');
  await pickIface('wg0');
  await mockEval(`mock.holdMatch = "restart 'wg0'";`);
  await clickReal('[data-ctrl="restart"]');
  await waitFor(`window.__MOCK_STATE__.held.length > 0`);
  await evalJS(`document.querySelector('#ifaceBar [data-switch="wg1"]').click()`);
  await waitFor(`document.querySelector('.hero-name')?.textContent === 'wg1'`);
  const hero = await evalJS(`({
    name: document.querySelector('.hero-name').textContent,
    tag: document.getElementById('heroStatusTag').textContent.trim(),
    locked: document.querySelector('[data-ctrl="start"]').disabled
  })`);
  await mockEval(`mock.release();`);
  await waitFor(`!document.querySelector('[data-ctrl="start"]')?.disabled`);
  return (hero.name === 'wg1' && hero.tag === 'Stopped' && hero.locked) || JSON.stringify(hero);
});

await safetyStep('create-refuses-existing-link-or-disk-config', async () => {
  const name = 'wg9';
  const mark = await execMark();
  await evalJS(`document.querySelector('#ifaceBar [data-open-new]').click()`);
  await waitFor(`document.getElementById('newIfaceModal').classList.contains('open')`);
  await mockEval(`mock.networkLinks.add('${name}');`);
  await evalJS(`document.getElementById('newIfaceName').value = '${name}'; document.getElementById('modalNewCreate').click()`);
  const linkError = await waitToast();
  if (!linkError.error || !linkError.text.includes(name) || !linkError.text.includes('already used')) return JSON.stringify(linkError);
  await waitFor(`!document.getElementById('modalNewCreate').disabled`);
  await mockEval(`mock.networkLinks.delete('${name}'); mock.files['${WG}/${name}.conf'] = 'externally-created';`);
  await clearToast();
  await evalJS(`document.getElementById('modalNewCreate').click()`);
  const diskError = await waitToast();
  if (!diskError.error || !diskError.text.includes(name) || !diskError.text.includes('already exists')) return JSON.stringify(diskError);
  await waitFor(`!document.getElementById('modalNewCreate').disabled`);
  // Replay the exact command against real files. The mock ip can introduce a
  // new configuration between the existence check and the redirection.
  const cmd = (await execSince(mark)).find((s) => s.includes(`if [ -e '${WG}/wg9.conf' ]`));
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wgksu-create-'));
  try {
    const file = path.join(dir, 'wg9.conf');
    const run = (ip) => spawnSync('sh', ['-c', `ip() { [ "$*" = 'link show dev wg9' ] || exit 2; ${ip}; }\n${cmd.split(WG).join(dir)}`]);
    if (run('return 0').status !== 18 || fs.existsSync(file)) return 'created a config for an existing link';
    fs.writeFileSync(file, 'other');
    if (run('return 1').status !== 17 || fs.readFileSync(file, 'utf8') !== 'other') return 'overwrote a config added externally';
    fs.unlinkSync(file);
    if (run(`printf other > '${file}'; return 1`).status === 0 || fs.readFileSync(file, 'utf8') !== 'other') return 'lost a race with another writer';
    fs.unlinkSync(file);
    if (run('return 1').status !== 0 || !fs.readFileSync(file, 'utf8').includes(K.genPriv)) return 'could not create a new config';
    return (fs.statSync(file).mode & 0o777) === 0o600 || 'unsafe mode on new config';
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

await safetyStep('create-waits-for-its-own-snapshot', async () => {
  const create = async (name) => {
    await evalJS(`document.querySelector('#ifaceBar [data-open-new]').click()`);
    await waitFor(`document.getElementById('newIfaceModal').classList.contains('open')`);
    await sleep(60);
    await evalJS(`document.getElementById('newIfaceName').value = '${name}'; document.getElementById('modalNewCreate').click()`);
    await waitFor(`Boolean(window.__MOCK_STATE__.files['${WG}/${name}.conf'])`);
  };
  const editorOpen = `document.getElementById('configEditWrap').style.display !== 'none'`;
  // Another refresh (for wg0) is in flight while wg7 is created.
  await mockEval(`mock.holdMatch = "WANT='wg0'";`);
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`window.__MOCK_STATE__.held.length > 0`);
  await create('wg7');
  await sleep(250);
  if (await evalJS(editorOpen)) return `editor opened on another config: ${(await evalJS(`document.getElementById('configEditor').value`)).slice(0, 60)}`;
  await mockEval(`mock.release();`);
  await waitFor(editorOpen);
  const opened = await evalJS(`({ value: document.getElementById('configEditor').value, title: document.getElementById('configFileTitle').textContent })`);
  if (opened.title !== 'wg7.conf' || !opened.value.includes(K.genPriv) || !opened.value.includes('REPLACE_WITH_SERVER')) {
    return `wrong editor content: ${JSON.stringify(opened).slice(0, 160)}`;
  }
  await evalJS(DISCARD_EDITOR_JS);

  // The snapshot of the new interface cannot be read: no editor at all.
  await failNext("WANT='wg8'", 'synthetic snapshot failure');
  await clearToast();
  await create('wg8');
  await waitFor(`Boolean(document.querySelector('#configView [data-retry-snapshot]'))`);
  const toast = await waitToast();
  const blocked = !(await evalJS(editorOpen)) && (await evalJS(`document.getElementById('editConfigBtn').disabled`));
  return (blocked && toast.error && toast.text.includes('wg8')) || JSON.stringify({ blocked, toast });
});

await safetyStep('cancel-asks-only-for-unsaved-config-edits', async () => {
  const modalOpen = `document.getElementById('discardModal').classList.contains('open')`;
  const editorOpen = `document.getElementById('configEditWrap').style.display !== 'none'`;
  await goTab('config');
  await clickReal('#editConfigBtn');
  await clickReal('#cancelEditBtn');
  if ((await evalJS(modalOpen)) || (await evalJS(editorOpen))) return 'clean cancel must close at once';
  await clickReal('#editConfigBtn');
  await evalJS(`document.getElementById('configEditor').value += '# keep me\\n'`);
  await clickReal('#cancelEditBtn');
  const asked = await evalJS(`${modalOpen} && document.getElementById('discardModalDesc').textContent.includes('wg0.conf')`);
  await clickReal('#modalDiscardCancel');
  const kept = await evalJS(`${editorOpen} && !(${modalOpen}) && document.getElementById('configEditor').value.includes('# keep me')`);
  await clickReal('#cancelEditBtn');
  await clickReal('#modalDiscardConfirm');
  const gone = await evalJS(`!(${editorOpen}) && document.getElementById('editConfigBtn').textContent === 'Edit Config'`);
  return (asked && kept && gone) || JSON.stringify({ asked, kept, gone });
});

await safetyStep('ssid-like-a-section-header-stays-data', async () => {
  const ssids = ['===WGKSU_SEC:SETTINGS===', 'RERESOLVE_INTERVAL=;reboot', `===WGKSU_SEC_${'0'.repeat(24)}:SETTINGS===`, 'AUTO_START=0'];
  await mockEval(`mock.autotunnel.wg0.ssids = ${JSON.stringify(ssids)}; mock.files['${WG}/wg0.conf'] += '===WGKSU_SEC:SETTINGS===\\nSTAY_AWAKE=0\\n';`);
  await refreshNow();
  await goTab('auto');
  const ui = await evalJS(`({
    interval: document.querySelector('[data-rr-sec].active')?.dataset.rrSec,
    autoStart: document.getElementById('autoStartToggle').checked,
    stayAwake: document.getElementById('stayAwakeToggle').checked,
    chips: document.querySelectorAll('.ssid-chip').length
  })`);
  await clickReal('#reresolveToggle');
  await waitFor(`Boolean(window.__MOCK_STATE__.files['${WG}/reresolve.wg0'])`);
  const written = await mockEval(`return mock.files['${WG}/reresolve.wg0'];`);
  const markers = await mockEval(`return mock.execCalls.map((c) => (c.match(/WGKSU_SEC_([0-9a-f]{24}):IFACES/) || [])[1]).filter(Boolean);`);
  return (ui.interval === '120' && ui.autoStart && ui.stayAwake && ui.chips === ssids.length &&
    written === 'RERESOLVE_ENABLED=0\nRERESOLVE_INTERVAL=120\n' &&
    markers.length > 1 && new Set(markers).size === markers.length) || JSON.stringify({ ui, written, markers: markers.length });
});

await safetyStep('invalid-stored-values-are-never-written-back', async () => {
  await mockEval(`mock.reresolve.wg0.interval = ';reboot'; mock.autotunnel.wg0.wifiMode = 'include;reboot'; mock.autotunnel.wg0.sim1 = '$(reboot)';`);
  await refreshNow();
  await goTab('auto');
  await clickReal('#reresolveToggle');
  await waitFor(`Boolean(window.__MOCK_STATE__.files['${WG}/reresolve.wg0'])`);
  await clickReal('#saveAutoBtn');
  await waitFor(`Boolean(window.__MOCK_STATE__.files['${WG}/autotunnel.wg0'])`);
  const files = await mockEval(`return [mock.files['${WG}/reresolve.wg0'], mock.files['${WG}/autotunnel.wg0']];`);
  return (files[0] === 'RERESOLVE_ENABLED=0\nRERESOLVE_INTERVAL=120\n' &&
    files[1] === 'AUTOTUNNEL_ENABLED=1\nWIFI_MODE=include\nMOBILE_SIM1=ignore\nMOBILE_SIM2=ignore\n') || JSON.stringify(files);
});

// The generated command itself, run by a real shell on real files.
await safetyStep('snapshot-command-reads-settings-without-running-them', async () => {
  await refreshNow();
  const cmd = await mockEval(`return mock.execCalls.filter((c) => c.includes(':IFACES===')).slice(-1)[0];`);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wgksu-snapshot-'));
  try {
    fs.mkdirSync(path.join(dir, 'run'));
    const write = (name, text) => fs.writeFileSync(path.join(dir, name), text);
    write('wg0.conf', '[Interface]\nPrivateKey = x'); // no trailing newline
    write('autostart', 'AUTO_START=1\n');
    write('autostart.wg0', 'AUTO_START=0\n');
    write('stayawake', 'STAY_AWAKE=1\n');
    write('reresolve.wg0', `RERESOLVE_INTERVAL=60\ntouch '${dir}/pwned'\nRERESOLVE_ENABLED=$(touch '${dir}/pwned')\n`);
    write('autotunnel.wg0', `AUTOTUNNEL_ENABLED=1\nWIFI_MODE=include\n`);
    write('autotunnel.wg0.ssids', `Home\ntouch '${dir}/pwned'`);
    write('strictdns.wg0', 'STRICT_DNS=1\n');
    write('sharetether.wg0', 'SHARE_TETHER=1\n');
    write('run/manual_pause.wg0', '1\n');
    const out = spawnSync('sh', ['-c', cmd.split(WG).join(dir)], { encoding: 'utf8' });
    const sections = {};
    let current = '';
    for (const line of out.stdout.split('\n')) {
      const m = line.match(/^===WGKSU_SEC_[0-9a-f]{24}:([A-Z0-9_]+)===$/);
      if (m) sections[(current = m[1])] = [];
      else if (current) sections[current].push(line);
    }
    const settings = (sections.SETTINGS || []).join('\n');
    const want = ['AUTO_START=1\nAUTO_START=0', 'STAY_AWAKE=1', 'RERESOLVE_INTERVAL=60', 'WIFI_MODE=include', 'STRICT_DNS=1', 'SHARE_TETHER=1', 'MANUAL_PAUSED=1'];
    const missing = want.filter((line) => !settings.includes(line));
    return (out.status === 0 && !fs.existsSync(path.join(dir, 'pwned')) && missing.length === 0 && 'END' in sections &&
      sections.AUTO_SSIDS[0] === 'Home') || JSON.stringify({ status: out.status, missing, settings, stderr: out.stderr });
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

await safetyStep('failed-commands-are-reported', async () => {
  const cases = [
    { tab: 'logs', button: '[data-repair]', command: "repair-routes 'wg0' force", ok: 'Routes and cache repaired' },
    { tab: 'auto', button: '#runReresolveBtn', command: "reresolve-dns 'wg0'", ok: 'DNS re-resolve complete' },
    { tab: 'auto', button: '#saveAutoBtn', command: "auto-tunnel-resume 'wg0'", ok: 'Auto-tunnel rules saved and applied' }
  ];
  const bad = [];
  for (const { tab, button, command, ok } of cases) {
    await goTab(tab);
    if (tab === 'logs') await goLogTab('diag');
    for (const stderr of ['synthetic refusal', '']) {
      await failNext(command, stderr);
      await clearToast();
      await clickReal(button);
      const failed = await waitToast();
      if (!failed.error || failed.text.includes(ok) || !failed.text.includes(stderr || 'Runtime Log')) bad.push({ command, failed });
      await waitFor(`!document.querySelector('${button}')?.disabled && !document.getElementById('refreshBtn').classList.contains('spinning')`);
      if (await mockEval(`return mock.failNext;`)) bad.push({ command, unused: true });
    }
    await clearToast();
    await clickReal(button);
    const passedToast = await waitToast();
    if (passedToast.error || passedToast.text !== ok) bad.push({ command, passedToast });
    await waitFor(`!document.querySelector('${button}')?.disabled`);
  }
  return bad.length === 0 || JSON.stringify(bad);
});

await safetyStep('notification-switch-shows-real-state-and-failed-enable', async () => {
  const html = fs.readFileSync(path.join(webroot, 'index.html'), 'utf8');
  if (/id="notifToggle"[^>]*\schecked/.test(html)) return 'switch is on before its state is known';
  await mockEval(`mock.notif = '0';`);
  const toggle = `document.getElementById('notifToggle')`;
  try {
    await openSettings();
    await waitFor(`!${toggle}.disabled && !${toggle}.checked`);
    await failNext('notification enable', 'companion install failed');
    await evalJS(`${toggle}.click()`);
    const failed = await waitToast();
    await waitFor(`!${toggle}.disabled`);
    if (await evalJS(`${toggle}.checked`) || !failed.error || !failed.text.includes('companion install failed')) {
      return `failed enable not reported: ${JSON.stringify(failed)}`;
    }
    await clearToast();
    await evalJS(`${toggle}.click()`);
    const passedToast = await waitToast();
    return ((await evalJS(`${toggle}.checked`)) && !passedToast.error) || JSON.stringify(passedToast);
  } finally {
    await closeSettings();
  }
});

await safetyStep('block-hint-only-when-a-start-is-refused', async () => {
  const seen = {};
  for (const mode of ['always_off', 'always_on']) {
    await mockEval(`mock.autotunnel.wg1 = { enabled: true, wifiMode: '${mode}', sim1: 'ignore', sim2: 'ignore', ssids: [] };`);
    await pickIface('wg1');
    seen[mode] = await evalJS(`({
      hint: document.querySelector('#overviewBody .hero-actions .notice')?.textContent || '',
      primary: document.querySelector('[data-ctrl="start"]').classList.contains('btn-primary')
    })`);
    await pickIface('wg0');
  }
  return (seen.always_off.hint.includes('Start blocked') && !seen.always_off.primary &&
    seen.always_on.hint === '' && seen.always_on.primary) || JSON.stringify(seen);
});

await safetyStep('strict-dns-and-tether-switches', async () => {
  await goTab('auto');
  await pickIface('wg1');
  const checked = (id) => evalJS(`document.getElementById('${id}').checked`);
  if ((await checked('strictDnsToggle')) || (await checked('shareTetherToggle'))) return 'switches must be off by default';
  for (const [id, command, field] of [['strictDnsToggle', 'strict-dns', 'strictDns'], ['shareTetherToggle', 'share-tether', 'shareTether']]) {
    for (const on of [true, false]) {
      await clearToast();
      const mark = await execMark();
      await clickReal(`#${id}`);
      const toast = await waitToast();
      const calls = (await execSince(mark)).filter(isWrite);
      const want = `'${WG}/wgksu' ${command} ${on ? 'enable' : 'disable'} 'wg1'`;
      if (calls.length !== 1 || calls[0] !== want || toast.error || toast.text.includes('next time') ||
          (await mockEval(`return mock.${field}.wg1;`)) !== on || (await checked(id)) !== on) {
        return `${command} ${on}: ${JSON.stringify({ calls, toast })}`;
      }
    }
    await failNext(`${command} enable`, `synthetic ${command} failure`);
    await clearToast();
    await clickReal(`#${id}`);
    const failed = await waitToast();
    await waitFor(`!document.getElementById('${id}').disabled`);
    if (!failed.error || !failed.text.includes(`synthetic ${command} failure`) || (await checked(id))) return `${command} failure: ${JSON.stringify(failed)}`;
    await waitFor(ifaceLoaded('wg1'));
  }
  // wg0 is running: strict DNS changes wait for its next start, sharing does not.
  await pickIface('wg0');
  await clearToast();
  await clickReal('#strictDnsToggle');
  const strict = await waitToast();
  await clearToast();
  await clickReal('#shareTetherToggle');
  const share = await waitToast();
  return (/next time the tunnel starts/.test(strict.text) && !/next time/.test(share.text)) || JSON.stringify({ strict, share });
});

await safetyStep('config-dns-is-not-shown-as-active-without-strict-dns', async () => {
  const dnsCell = `(() => {
    const cell = [...document.querySelectorAll('#overviewBody .cell')].find((c) => c.textContent.includes('Tunnel DNS'));
    return cell.querySelector('.cell-val').innerText.replace(/\\s+/g, ' ').trim();
  })()`;
  const enforced = await evalJS(dnsCell);
  await mockEval(`mock.strictDns.wg0 = false; mock.dnsstatus = 'DNS4=${S.dns4}\\nDNS4_IFACE=wg0\\nDNS_SERVERS=${S.dns4}\\nV4_MODE=off\\nV6_MODE=off\\nDOT_GUARD=0';`);
  await refreshNow();
  const off = await evalJS(dnsCell);
  await mockEval(`mock.strictDns.wg0 = true; mock.dnsstatus = 'V4_MODE=off\\nV6_MODE=off\\nDOT_GUARD=0';`);
  await refreshNow();
  const waiting = await evalJS(dnsCell);
  return (enforced.endsWith('Enforced') && off === 'Ignored (Strict DNS is off) Off' && waiting === 'Applies at the next start Off') ||
    JSON.stringify({ enforced, off, waiting });
});

// A refresh that read the settings before they were changed answers later.
await safetyStep('older-snapshot-never-undoes-a-saved-setting', async () => {
  await goTab('auto');
  const bad = [];
  for (const [id, saved] of [
    ['reresolveToggle', 'return mock.reresolve.wg0.enabled;'], ['strictDnsToggle', 'return mock.strictDns.wg0;'],
    ['shareTetherToggle', 'return mock.shareTether.wg0;'], ['autoStartToggle', 'return mock.autoStart.wg0;']
  ]) {
    const checked = `document.getElementById('${id}').checked`;
    const before = await evalJS(checked);
    await mockEval(`mock.holdMatch = "WANT='wg0'";`);
    await evalJS(`document.getElementById('refreshBtn').click()`);
    await waitFor(`window.__MOCK_STATE__.held.length > 0`);
    await clearToast();
    await clickReal(`#${id}`);
    await waitToast();
    await mockEval(`mock.release();`);
    await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
    await sleep(100);
    if ((await evalJS(checked)) === before || (await mockEval(saved)) === before) bad.push(id);
  }
  return bad.length === 0 || `undone: ${bad}`;
});

await safetyStep('reserved-names-cannot-write-settings', async () => {
  await mockEval(`mock.files['${WG}/wg0.ssids.conf'] = mock.files['${WG}/wg1.conf'];`);
  await refreshNow();
  await goTab('auto');
  await pickIface('wg0.ssids');
  const mark = await execMark();
  const bad = [];
  for (const id of ['autoStartToggle', 'stayAwakeToggle', 'strictDnsToggle', 'shareTetherToggle', 'reresolveToggle', 'saveAutoBtn']) {
    const checked = `document.getElementById('${id}').checked`;
    const before = await evalJS(checked);
    await clearToast();
    await clickReal(`#${id}`);
    const toast = await waitToast();
    if (!toast.error || !toast.text.includes('reserved') || (await evalJS(checked)) !== before) bad.push({ id, toast });
  }
  const writes = (await execSince(mark)).filter(isWrite);
  await pickIface('wg0');
  return (bad.length === 0 && writes.length === 0) || JSON.stringify({ bad, writes });
});

await safetyStep('unusable-config-names-are-explained', async () => {
  const notice = `(() => { const n = document.getElementById('bridgeNotice'); return n.style.display === 'none' ? '' : n.textContent; })()`;
  await mockEval(`const files = mock.files; mock.files = { '${WG}/a-long-tunnel-name.conf': files['${WG}/wg1.conf'], ...files };`);
  await refreshNow();
  await evalJS(`document.querySelector('#ifaceBar [data-switch="a-long-tunnel-name"]').click()`);
  await waitFor(`document.querySelector('[data-retry-snapshot]')`);
  const shown = await evalJS(notice);
  const controls = await evalJS(`document.querySelectorAll('.panel.active [data-ctrl]').length`);
  await pickIface('wg0');
  return (shown.includes('Invalid name') && controls === 0) || JSON.stringify({ shown, controls });
});

await safetyStep('reserved-names-are-refused', async () => {
  const mark = await execMark();
  await evalJS(`document.querySelector('#ifaceBar [data-open-new]').click()`);
  await waitFor(`document.getElementById('newIfaceModal').classList.contains('open')`);
  const accepted = [];
  for (const name of ['conf', 'log', 'wg5.conf', 'wg0.ssids']) {
    await clearToast();
    await evalJS(`document.getElementById('newIfaceName').value = '${name}'; document.getElementById('modalNewCreate').click()`);
    await sleep(120);
    const toast = await toastInfo();
    if (!toast.error || !toast.text.includes(name) || !toast.text.includes('reserved')) accepted.push(name);
  }
  const writes = (await execSince(mark)).filter((c) => c.includes('cat > ') || c.includes('genkey'));
  return (accepted.length === 0 && writes.length === 0) || JSON.stringify({ accepted, writes });
});

await safetyStep('delete-removes-only-files-of-its-interface', async () => {
  const remove = async (name) => {
    await pickIface(name);
    await clickReal('#deleteConfigBtn');
    await waitFor(`document.getElementById('deleteIfaceModal').classList.contains('open')`);
    await clickReal('#modalDelConfirm');
    await waitFor(`!window.__MOCK_STATE__.files['${WG}/${name}.conf'] && !document.querySelector('#ifaceBar [data-switch="${name}"]')`);
    await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
    const rm = await mockEval(`return mock.execCalls.filter((c) => c.startsWith('rm -f ')).slice(-1)[0];`);
    return [...rm.matchAll(/'([^']+)'/g)].map((m) => m[1].slice(WG.length + 1)).sort();
  };
  // A tunnel named "conf" may still exist from an older version.
  const neighbours = ['autostart', 'dns', 'mtu', 'manual_pause', 'strictdns', 'autotunnel'];
  await mockEval(`for (const n of ['conf', 'wg7', ...${JSON.stringify(neighbours)}]) mock.files['${WG}/' + n + '.conf'] = mock.files['${WG}/wg1.conf'];`);
  await goTab('config');
  await refreshNow();
  const removed = await remove('wg7');
  const want = ['wg7.conf', 'autostart.wg7', 'stayawake.wg7', 'reresolve.wg7', 'autotunnel.wg7', 'autotunnel.wg7.ssids',
    'strictdns.wg7', 'sharetether.wg7', 'run/dns.wg7', 'run/mtu.wg7', 'run/manual_pause.wg7', '.reresolve_last.wg7'].sort();
  if (JSON.stringify(removed) !== JSON.stringify(want)) return `wrong file list: ${removed}`;
  await remove('conf');
  const lost = await mockEval(`return ${JSON.stringify(neighbours)}.filter((n) => !mock.files['${WG}/' + n + '.conf']);`);
  return lost.length === 0 || `other configs deleted: ${lost}`;
});

// 7. Commands and saved content are independent of masking.
await step('command-invariance-and-no-mask-in-exec', async () => {
  await ensureMasked();
  await goTab('overview');
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
  await sleep(120);
  const maskedCmd = await evalJS(
    `window.__MOCK_STATE__.execCalls.filter((c) => /===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(c)).slice(-1)[0] || ''`
  );
  await setPersistentRedaction(false);
  await evalJS(`document.getElementById('refreshBtn').click()`);
  await waitFor(`!document.getElementById('refreshBtn').classList.contains('spinning')`);
  await sleep(120);
  const unmaskedCmd = await evalJS(
    `window.__MOCK_STATE__.execCalls.filter((c) => /===WGKSU_SEC_[0-9a-f]+:IFACES===/.test(c)).slice(-1)[0] || ''`
  );
  await setPersistentRedaction(true);
  // Only the random section marker may differ between two requests.
  const withoutMarker = (cmd) => cmd.replace(/WGKSU_SEC_[0-9a-f]+/g, 'WGKSU_SEC');
  const maskInExec = await evalJS(
    `window.__MOCK_STATE__.execCalls.some((c) => c.includes('•') || c.includes('●'))`
  );
  const maskInWrites = await evalJS(
    `window.__MOCK_STATE__.writeEvents.some((w) => w.content.includes('•') || w.content.includes('●'))`
  );
  return (
    Boolean(maskedCmd) &&
    maskedCmd !== unmaskedCmd &&
    withoutMarker(maskedCmd) === withoutMarker(unmaskedCmd) &&
    maskedCmd.includes('net-info') &&
    maskedCmd.includes('dns-status') &&
    maskedCmd.includes('dump') &&
    !maskInExec &&
    !maskInWrites
  );
});

// 8. Responsive layout matrix (360 / 412 / 1280 x en / zh-CN / ru).
await step('responsive-layout-matrix', async () => {
  await ensureMasked();
  for (const [width, height, mobile] of [
    [360, 800, true],
    [412, 915, true],
    [1280, 800, false]
  ]) {
    await setViewport(width, height, mobile);
    for (const loc of ['en', 'zh-CN', 'ru']) {
      await setLang(loc);
      await goTab('overview', mobile);
      await checkLayout(`${width}-${loc}-overview`);
      await openSettings();
      await checkLayout(`${width}-${loc}-settings`);
      await closeSettings();
    }
    if (width === 360) {
      await setLang('en');
      for (const tab of ['auto', 'config', 'logs']) {
        await goTab(tab, true);
        await checkLayout(`${width}-${tab}`);
      }
      await goTab('overview', true);
    }
  }
  await setViewport(360, 800, true);
  await setLang('en');
  await goTab('overview', true);
  return true;
});

await step('no-console-errors-and-callbacks-cleaned', async () => {
  await sleep(250);
  const left = await evalJS(
    `Object.keys(window).filter((k) => k.startsWith('wgksu_cb_')).length`
  );
  return (
    consoleErrors.length === 0 &&
    exceptions.length === 0 &&
    logErrors.length === 0 &&
    left === 0
  );
});

const summary = {
  passed: passed.length,
  failed: failed.length,
  failures: failed,
  consoleErrors: consoleErrors.length,
  exceptions: exceptions.length,
  logErrors: logErrors.length
};
console.log(JSON.stringify(summary, null, 2));

ws.close();
chrome.kill('SIGKILL');
server.close();
try {
  fs.rmSync(userDataDir, { recursive: true, force: true });
} catch {}
process.exit(failed.length === 0 ? 0 : 1);

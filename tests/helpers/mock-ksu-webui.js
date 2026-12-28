// Synthetic placeholder data only: no real keys, IPs, SSIDs or domains.
// Installs window.ksu.exec(command, optionsJSON, callbackName) for WebUI tests.
(() => {
  const DATA = '/data/adb/wireguard';
  const nowSec = Math.floor(Date.now() / 1000) - 18;
  const K = {
    ifacePriv: 'A'.repeat(43) + '=',
    ifacePub: 'B'.repeat(43) + '=',
    peer1Pub: 'C'.repeat(43) + '=',
    peer1Psk: 'D'.repeat(43) + '=',
    peer2Pub: 'E'.repeat(43) + '=',
    peer3Pub: '5'.repeat(43) + '=',
    genPriv: 'F'.repeat(43) + '=',
    genPub: 'G'.repeat(43) + '=',
    editedPriv: 'H'.repeat(43) + '=',
    injectedPsK: 'J'.repeat(43) + '='
  };
  const S = {
    ssidNow: 'Synthetic-Cafe-SSID-9421',
    ssidHome: 'Synthetic-Home-SSID-731',
    ssidOffice: 'Office-Synthetic-SSID-55',
    ssidSaved: 'Synthetic-Saved-SSID-88',
    ssidManual: 'Synthetic-Manual-SSID-66',
    ssidLogOnly: 'Unknown-Log-SSID-7788',
    sim1: 'SynthCarrierOne',
    sim2: 'SynthCarrierTwo',
    domain1: 'edge-vpn.example.test',
    domain2: 'old-endpoint.example.test',
    domain3: 'unlisted-endpoint.example.test',
    fullIpv6: '2001:0db8:85a3:0000:0000:8a2e:0370:7334',
    ip4: '10.203.45.67',
    ip6: 'fd00:dead:beef::42',
    dns4: '192.0.2.53',
    dns6: '2001:db8:53::53',
    dnsExtra: '198.51.100.53',
    endpoint2: '203.0.113.77',
    endpoint6: '2001:db8:dead::77',
    gw: '192.168.77.1',
    localSrc: '192.168.77.99'
  };

  const conf0 = [
    '[Interface]',
    'PrivateKey = ' + K.ifacePriv,
    'Address = ' + S.ip4 + '/32, ' + S.ip6 + '/128',
    'DNS = ' + S.dns4 + ', ' + S.dns6 + ', ' + S.dnsExtra,
    'MTU = 1420',
    'ListenPort = 52888',
    '',
    '[Peer]',
    'PublicKey = ' + K.peer1Pub,
    'PresharedKey = ' + K.peer1Psk,
    'Endpoint = ' + S.domain1 + ':51837',
    'AllowedIPs = 0.0.0.0/0, 10.203.99.0/24, ::/0',
    'PersistentKeepalive = 25',
    ''
  ].join('\n');
  const conf1 = [
    '[Interface]',
    'PrivateKey = ' + K.ifacePriv.slice(0, -1) + 'Q=', // unique to wg1
    'Address = 10.204.1.15/32',
    '',
    '[Peer]',
    'PublicKey = ' + K.peer2Pub,
    'Endpoint = 203.0.113.88:51829',
    'AllowedIPs = 10.204.1.0/24',
    ''
  ].join('\n');
  // Keep wg1 key distinct and non-overlapping with wg0 for cross-interface checks.
  const wg1Priv = '9'.repeat(43) + '=';

  const mock = {
    K, S, wg1Priv,
    running: new Set(['wg0']),
    networkLinks: new Set(),
    manualPause: { wg0: false, wg1: false },
    autoStart: { wg0: true, wg1: false },
    stayAwake: { wg0: true, wg1: false },
    strictDns: { wg0: true, wg1: false },
    shareTether: { wg0: false, wg1: false },
    reresolve: { wg0: { enabled: true, interval: '120' }, wg1: { enabled: true, interval: '60' } },
    autotunnel: {
      wg0: { enabled: true, wifiMode: 'exclude', sim1: 'on', sim2: 'ignore', ssids: [S.ssidHome, S.ssidOffice] },
      wg1: { enabled: false, wifiMode: 'ignore', sim1: 'ignore', sim2: 'ignore', ssids: [] }
    },
    files: {
      [DATA + '/wg0.conf']: conf0,
      [DATA + '/wg1.conf']: conf1
    },
    notif: '1',
    mount: '1',
    execCalls: [],
    writeEvents: [],
    clearedPaths: [],
    failNext: null,
    // Overrides for the network and dns-status answers of the snapshot.
    netinfo: null,
    dnsstatus: null,
    // Answers of commands containing holdMatch wait until release() is called.
    holdMatch: '',
    held: []
  };
  mock.confNames = () => Object.keys(mock.files)
    .filter((p) => p.startsWith(DATA + '/') && p.endsWith('.conf'))
    .map((p) => p.slice(DATA.length + 1, -5));

  mock.release = () => {
    mock.holdMatch = '';
    mock.held.splice(0).forEach((deliver) => deliver());
  };

  window.__MOCK_K__ = K;
  window.__MOCK_S__ = S;
  window.__MOCK_STATE__ = mock;
  window.__COPIED__ = [];

  try {
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: async (text) => { window.__COPIED__.push(String(text)); } }
    });
  } catch {}
  try {
    document.execCommand = (cmd) => {
      if (cmd === 'copy') {
        const el = document.activeElement;
        if (el && typeof el.value === 'string') window.__COPIED__.push(el.value);
        return true;
      }
      return false;
    };
  } catch {}

  function applyHeredocWrites(cmd) {
    const lines = cmd.split('\n');
    let wrote = false;
    for (let i = 0; i < lines.length; i++) {
      const m = lines[i].match(/^(?:umask\s+\S+\s+&&\s+)?cat > '([^']+)' <<'([^']+)'(?: \|\| exit 1)?$/);
      if (!m) continue;
      const path = m[1], eof = m[2];
      const body = [];
      i++;
      while (i < lines.length && lines[i] !== eof) { body.push(lines[i]); i++; }
      const content = body.length ? body.join('\n') + '\n' : '';
      mock.files[path] = content;
      mock.writeEvents.push({ path, content });
      if (path.startsWith(DATA + '/autotunnel.')) {
        const rest = path.slice((DATA + '/autotunnel.').length);
        const isSsids = rest.endsWith('.ssids');
        const iface = isSsids ? rest.slice(0, -6) : rest;
        const at = mock.autotunnel[iface] || { enabled: false, wifiMode: 'ignore', sim1: 'ignore', sim2: 'ignore', ssids: [] };
        if (isSsids) at.ssids = content.split('\n').filter(Boolean);
        else {
          const kv = {};
          for (const line of content.split('\n')) { const eq = line.indexOf('='); if (eq > 0) kv[line.slice(0, eq)] = line.slice(eq + 1); }
          at.enabled = kv.AUTOTUNNEL_ENABLED === '1'; at.wifiMode = kv.WIFI_MODE || 'ignore';
          at.sim1 = kv.MOBILE_SIM1 || 'ignore'; at.sim2 = kv.MOBILE_SIM2 || 'ignore';
        }
        mock.autotunnel[iface] = at;
      }
      if (path.startsWith(DATA + '/reresolve.')) {
        const iface = path.slice((DATA + '/reresolve.').length);
        const rr = mock.reresolve[iface] || { enabled: true, interval: '120' };
        if (/^RERESOLVE_ENABLED=0$/m.test(content)) rr.enabled = false;
        if (/^RERESOLVE_ENABLED=1$/m.test(content)) rr.enabled = true;
        const mi = content.match(/^RERESOLVE_INTERVAL=(\d+)/m); if (mi) rr.interval = mi[1];
        mock.reresolve[iface] = rr;
      }
      wrote = true;
    }
    return wrote;
  }

  function wgDump(cur) {
    if (!mock.running.has(cur)) return '';
    const rows = [
      [K.ifacePriv, K.ifacePub, '52888', 'off'].join('\t'),
      [K.peer1Pub, K.peer1Psk, S.domain1 + ':51837', '0.0.0.0/0,10.203.99.0/24', String(nowSec), '148291040', '38912400', '25'].join('\t'),
      [K.peer2Pub, '(none)', '203.0.113.77:51999', '10.203.88.0/24', '0', '991234', '771122', 'off'].join('\t'),
      [K.peer3Pub, '(none)', '[2001:db8:dead::77]:51823', '2001:db8:aaaa::/64', String(nowSec - 400), '123456', '654321', '15'].join('\t')
    ];
    return rows.join('\n');
  }

  const runtimeLog = [
    '2026-12-24 10:00:01 [wg0] Interface wg0 is up',
    '2026-12-24 10:00:02 [wg0] Endpoint IPv4 route ready',
    '2026-12-24 10:00:03 [wg0] Traffic summary bytes=123456 packets=789',
    '2026-12-24 10:00:04 [wg0] PrivateKey = ' + K.ifacePriv,
    '2026-12-24 10:00:05 [wg0] peer: ' + K.peer1Pub,
    '2026-12-24 10:00:06 [wg0] preshared-key: ' + K.peer1Psk,
    '2026-12-24 10:00:07 [wg0] PublicKey=' + K.ifacePub + ' Endpoint=' + S.domain1 + ':51837',
    '2026-12-24 10:00:08 [wg0] strict tunnel DNS active (servers=' + S.dns4 + ',' + S.dns6 + ', v4=nat, v6=nat)',
    '2026-12-24 10:00:09 [wg0] failed to apply re-resolved endpoint ' + S.domain1,
    '2026-12-24 10:00:10 [wg0] endpoint [2001:db8:dead::77]:51823 timed out from 192.168.77.99',
    '2026-12-24 10:00:11 [wg0] refusing start: blocked by auto-tunnel rule (Wi-Fi: ' + S.ssidNow + ')',
    '2026-12-24 10:00:12 [wg0] auto-tunnel: starting (wifi:' + S.ssidHome + ')',
    '2026-12-24 10:00:13 [wg0] SSID: ' + S.ssidLogOnly + ' With Spaces',
    '2026-12-24 10:00:14 [wg0] local tunnel ' + S.ip4 + '/32 and ' + S.ip6 + ' resolver ' + S.dnsExtra,
    '2026-12-24 10:00:14 [wg0] Endpoint: ' + S.domain3,
    '2026-12-24 10:00:15 [wg0] ipv6=' + S.fullIpv6 + '/128 from 10.0.0.1',
    '2026-12-24 10:00:16 [wg0] Warning: transient handshake delay, retrying'
  ].join('\n');
  const dnsLog = [
    '2026-12-24 10:00:05 wg0: ' + S.domain1 + ' 203.0.113.40 -> 203.0.113.77',
    '2026-12-24 10:01:05 wg0: ' + S.domain2 + ' 2001:db8::40 -> 2001:db8::77',
    '2026-12-24 10:02:05 [wg0] endpoint ' + S.domain1 + ':51837 unchanged'
  ].join('\n');

  // The WebUI picks a new random section marker for every request.
  // The fixed marker of older versions is accepted for A/B runs.
  const SECTION_RE = /===WGKSU_SEC(?:_[0-9a-f]+)?(?=:)/;
  const markerOf = (cmd) => (cmd.match(SECTION_RE) || [''])[0];

  function snapshotCmd(cmd) {
    const sec = (name) => markerOf(cmd) + ':' + name + '===';
    const m = cmd.match(/WANT='([^']*)'/);
    const want = m ? m[1] : '';
    const names = mock.confNames();
    const cur = names.includes(want) ? want : (names[0] || '');
    const up = mock.running.has(cur);
    const confPath = DATA + '/' + cur + '.conf';
    const at = mock.autotunnel[cur] || { enabled: false, wifiMode: 'ignore', sim1: 'ignore', sim2: 'ignore', ssids: [] };
    const rr = mock.reresolve[cur] || { enabled: true, interval: '120' };
    const kv = (k, v) => k + '=' + String(v);
    const parts = [
      sec('IFACES'), names.join('\n'),
      sec('RUNNING'), [...mock.running].join(' '),
      sec('CURRENT'), cur
    ];
    if (cur) {
      parts.push(
        sec('LINK'), up ? '12: ' + cur + ': <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420 qdisc noqueue state UNKNOWN' : '',
        sec('ADDR4'), up ? '    inet ' + S.ip4 + '/32 scope global ' + cur : '',
        sec('ADDR6'), up ? '    inet6 ' + S.ip6 + '/128 scope global' : '',
        sec('WGDUMP'), wgDump(cur),
        sec('ROUTE4'), up ? 'default dev ' + cur + ' scope link\n10.203.45.0/24 dev ' + cur + ' proto kernel scope link src ' + S.ip4 : '',
        sec('ROUTE6'), up ? 'default dev ' + cur + ' metric 1024\nfd00:dead:beef::/64 dev ' + cur + ' src ' + S.ip6 : '',
        sec('EP_ROUTES'), up ? '4 203.0.113.77\n6 2001:db8:dead::77' : '',
        sec('CONF'), mock.files[confPath] || '',
        sec('SETTINGS'),
        kv('AUTO_START', mock.autoStart[cur] === false ? '0' : '1'),
        kv('STAY_AWAKE', mock.stayAwake[cur] ? '1' : '0'),
        kv('RERESOLVE_ENABLED', rr.enabled ? '1' : '0'),
        kv('RERESOLVE_INTERVAL', rr.interval),
        kv('AUTOTUNNEL_ENABLED', at.enabled ? '1' : '0'),
        kv('WIFI_MODE', at.wifiMode),
        kv('MOBILE_SIM1', at.sim1),
        kv('MOBILE_SIM2', at.sim2),
        kv('STRICT_DNS', mock.strictDns[cur] ? '1' : '0'),
        kv('SHARE_TETHER', mock.shareTether[cur] ? '1' : '0'),
        kv('MANUAL_PAUSED', mock.manualPause[cur] ? '1' : '0'),
        sec('AUTO_SSIDS'), (at.ssids || []).join('\n')
      );
    }
    parts.push(
      sec('NETINFO'), mock.netinfo || ['TRANSPORT=wifi', 'WIFI_SSID=' + S.ssidNow, 'SIM_SLOT=sim1', 'SIM1_NAME=' + S.sim1, 'SIM2_NAME=' + S.sim2].join('\n'),
      sec('DNSSTATUS'), mock.dnsstatus || (up ? [
        'DNS4=' + S.dns4, 'DNS6=' + S.dns6, 'DNS4_IFACE=' + cur, 'DNS6_IFACE=' + cur,
        'DNS_SERVERS=' + S.dns4 + ',' + S.dns6, 'V4_MODE=nat', 'V6_MODE=nat', 'DOT_GUARD=1'
      ] : ['V4_MODE=off', 'V6_MODE=off', 'DOT_GUARD=0']).join('\n'),
      sec('RULE4'), '0: from all lookup local\n1: from all lookup main\n32766: from all lookup main',
      sec('RULE6'), '0: from all lookup local\n1: from all lookup main',
      sec('LOG'), runtimeLog,
      sec('RRLOG'), dnsLog,
      sec('END')
    );
    return [0, parts.join('\n'), ''];
  }

  function fastPollCmd(cmd) {
    const sec = (name) => markerOf(cmd) + ':' + name + '===';
    const m = cmd.match(/CUR='([^']*)'/);
    const cur = m ? m[1] : 'wg0';
    const up = mock.running.has(cur);
    return [0, [
      sec('RUNNING'), [...mock.running].join(' '),
      sec('LINK'), up ? '12: ' + cur + ': <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420' : '',
      sec('WGDUMP'), wgDump(cur),
      sec('SETTINGS'), 'MANUAL_PAUSED=' + (mock.manualPause[cur] ? '1' : '0'),
      sec('RULE4'), '0: from all lookup local\n1: from all lookup main\n32766: from all lookup main',
      sec('RULE6'), '0: from all lookup local\n1: from all lookup main'
    ].join('\n'), ''];
  }

  function handleCmd(cmd) {
    cmd = String(cmd || '');
    mock.execCalls.push(cmd);
    if (mock.failNext && cmd.includes(mock.failNext.match)) {
      const failure = mock.failNext;
      mock.failNext = null;
      return [failure.errno ?? 1, failure.stdout ?? '', failure.stderr ?? ''];
    }
    const guardedConfig = cmd.match(/if \[ -e '([^']+)' \].*exit 17; fi/);
    if (guardedConfig && Object.prototype.hasOwnProperty.call(mock.files, guardedConfig[1])) {
      return [17, '', ''];
    }
    const guardedLink = cmd.match(/if ip link show dev '([^']+)' .*exit 18; fi/);
    if (guardedLink && (mock.networkLinks.has(guardedLink[1]) || mock.running.has(guardedLink[1]))) {
      return [18, '', ''];
    }
    if (applyHeredocWrites(cmd)) return [0, '', ''];

    if (cmd.startsWith(': > ')) {
      const p = (cmd.match(/'([^']+)'/) || [])[1] || '';
      mock.clearedPaths.push(p);
      mock.execCalls.push('__CLEARED__:' + p);
      return [0, '', ''];
    }
    if (cmd.includes('rm -f ')) {
      for (const m of cmd.matchAll(/'([^']+)'/g)) {
        if (m[1].startsWith(DATA + '/')) delete mock.files[m[1]];
      }
      return [0, '', ''];
    }
    if (/===WGKSU_SEC\w*:IFACES===/.test(cmd)) return snapshotCmd(cmd);
    if (/===WGKSU_SEC\w*:RUNNING===/.test(cmd)) return fastPollCmd(cmd);
    if (cmd.includes('mount status')) return [0, mock.mount + '\n1\n' + mock.notif + '\n', ''];
    if (cmd.includes('list-wifi')) return [0, [S.ssidHome, S.ssidOffice, S.ssidSaved].join('\n') + '\n', ''];
    if (cmd.includes('genkey')) return [0, K.genPriv + '\n' + K.genPub + '\n', ''];

    const m = cmd.match(/\/data\/adb\/wireguard\/wgksu'\s+(\S+)(?:\s+'?([^'\s]+)'?)?(?:\s+'?([^'\s]+)'?)?/);
    if (m) {
      const action = m[1], a2 = m[2] || '', a3 = m[3] || '';
      if (action === 'stop' && mock.confNames().includes(a2)) mock.running.delete(a2);
      if ((action === 'start' || action === 'restart') && mock.confNames().includes(a2)) mock.running.add(a2);
      if (action === 'enable' && mock.confNames().includes(a2)) mock.autoStart[a2] = true;
      if (action === 'disable' && mock.confNames().includes(a2)) mock.autoStart[a2] = false;
      if (action === 'stay-awake' && mock.confNames().includes(a3)) mock.stayAwake[a3] = (a2 === 'enable');
      if (action === 'strict-dns' && mock.confNames().includes(a3)) mock.strictDns[a3] = (a2 === 'enable');
      if (action === 'share-tether' && mock.confNames().includes(a3)) mock.shareTether[a3] = (a2 === 'enable');
      if (action === 'notification') {
        if (a2 === 'enable') mock.notif = '1';
        if (a2 === 'disable') mock.notif = '0';
      }
      if (action === 'mount') {
        if (a2 === 'enable') mock.mount = '1';
        if (a2 === 'disable') mock.mount = '0';
      }
    }
    return [0, '', ''];
  }

  window.ksu = {
    enableEdgeToEdge: () => {},
    exec: (cmd, opts, cbName) => {
      JSON.parse(opts || '{}');
      setTimeout(() => {
        const r = handleCmd(cmd);
        const deliver = () => {
          const cb = window[cbName];
          if (typeof cb === 'function') cb(r[0], r[1], r[2]);
        };
        if (mock.holdMatch && cmd.includes(mock.holdMatch)) mock.held.push(deliver);
        else deliver();
      }, 6);
    }
  };
})();

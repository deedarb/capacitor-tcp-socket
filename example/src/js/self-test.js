import { Capacitor } from '@capacitor/core';
import { TcpSocket } from '@deedarb/capacitor-tcp-socket';

// Address of the machine that runs scripts/test-server.mjs. Set at build time
// (VITE_TEST_HOST=192.168.1.10 npm run build) or typed into the page.
const DEFAULT_HOST = import.meta.env.VITE_TEST_HOST ?? '';
const ECHO = 9200;
const CONTROL = 9201;
const CLOSE_AT_ONCE = 9202;
const NEVER_READ = 9203;
const NOTHING_THERE = 9299;

const out = document.querySelector('#results');
const summary = document.querySelector('#summary');
const hostInput = document.querySelector('#host');
const runButton = document.querySelector('#run');

hostInput.value = DEFAULT_HOST;

// --- bytes <-> base64 --------------------------------------------------------------------

function toBase64(bytes) {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  }
  return btoa(binary);
}

function fromBase64(text) {
  const binary = atob(text ?? '');
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

const encode = (text) => toBase64(new TextEncoder().encode(text));
const decode = (base64) => new TextDecoder().decode(fromBase64(base64));

// --- helpers -----------------------------------------------------------------------------

class Failure extends Error {}

function expect(condition, message) {
  if (!condition) throw new Failure(message);
}

async function rejects(promise, code) {
  try {
    await promise;
  } catch (error) {
    expect(error.code === code, `expected ${code}, got ${error.code}: ${error.message}`);
    return error;
  }
  throw new Failure(`expected a rejection with ${code}, it resolved`);
}

function withTimeout(promise, ms, what) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Failure(`${what}: no answer in ${ms} ms`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}

/** Reads until `length` bytes arrived or a read comes back empty. */
async function readExactly(client, length, timeout = 5) {
  const parts = [];
  let received = 0;
  while (received < length) {
    const { result } = await TcpSocket.read({ client, expectLen: 65536, timeout });
    const chunk = fromBase64(result);
    if (chunk.length === 0) break;
    parts.push(chunk);
    received += chunk.length;
  }
  const all = new Uint8Array(received);
  let offset = 0;
  for (const part of parts) {
    all.set(part, offset);
    offset += part.length;
  }
  return all;
}

async function readLine(client, timeout = 5) {
  let text = '';
  while (!text.includes('\n')) {
    const { result } = await TcpSocket.read({ client, timeout });
    const chunk = decode(result);
    if (chunk === '') break;
    text += chunk;
  }
  return text.split('\n')[0];
}

function equalBytes(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

async function control(host, line) {
  const { client } = await TcpSocket.connect({ ipAddress: host, port: CONTROL, timeout: 5 });
  try {
    await TcpSocket.send({ client, data: encode(`${line}\n`) });
    return await readLine(client, 10);
  } finally {
    await TcpSocket.disconnect({ client }).catch(() => {});
  }
}

const nextEvent = (eventName, predicate, ms) =>
  new Promise((resolve, reject) => {
    let handle;
    const timer = setTimeout(() => {
      handle?.remove();
      reject(new Failure(`no ${eventName} event in ${ms} ms`));
    }, ms);
    TcpSocket.addListener(eventName, (event) => {
      if (!predicate(event)) return;
      clearTimeout(timer);
      handle?.remove();
      resolve(event);
    }).then((h) => (handle = h));
  });

// --- tests -------------------------------------------------------------------------------

function tests(host) {
  const list = [];
  const test = (name, fn) => list.push({ name, fn });

  test('checkPermissions', async () => {
    const status = await TcpSocket.checkPermissions();
    expect(status.localNetwork === 'granted', `localNetwork = ${status.localNetwork}`);
    return JSON.stringify(status);
  });

  test('requestPermissions (no dialog when nothing to grant)', async () => {
    const status = await withTimeout(TcpSocket.requestPermissions(), 3000, 'requestPermissions');
    expect(status.localNetwork === 'granted', `localNetwork = ${status.localNetwork}`);
    return JSON.stringify(status);
  });

  test('getLocalAddress', async () => {
    const address = await TcpSocket.getLocalAddress();
    expect(typeof address.ip === 'string' && address.ip.length > 0, `ip = ${address.ip}`);
    return `${address.ip} on ${address.interfaceName}`;
  });

  test('echo: text round trip', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    await TcpSocket.send({ client, data: encode('hello, tcp\n') });
    const line = await readLine(client);
    await TcpSocket.disconnect({ client });
    expect(line === 'hello, tcp', `got ${JSON.stringify(line)}`);
  });

  test('echo: all 256 byte values', async () => {
    const bytes = new Uint8Array(256).map((_, i) => i);
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    await TcpSocket.send({ client, data: toBase64(bytes) });
    const back = await readExactly(client, bytes.length);
    await TcpSocket.disconnect({ client });
    expect(equalBytes(bytes, back), `got ${back.length} bytes, differ`);
  });

  test('echo: 1 MiB round trip', async () => {
    const bytes = new Uint8Array(1 << 20);
    crypto.getRandomValues(bytes.subarray(0, 65536));
    for (let i = 65536; i < bytes.length; i++) bytes[i] = (i * 31) & 0xff;
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    const started = performance.now();
    const [, back] = await Promise.all([
      TcpSocket.send({ client, data: toBase64(bytes), timeout: 30 }),
      readExactly(client, bytes.length, 10),
    ]);
    const ms = Math.round(performance.now() - started);
    await TcpSocket.disconnect({ client });
    expect(equalBytes(bytes, back), `got ${back.length} of ${bytes.length} bytes or content differs`);
    return `${ms} ms`;
  });

  test('read: timeout 1 s with nothing to read returns empty', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    const started = performance.now();
    const { result } = await TcpSocket.read({ client, timeout: 1 });
    const ms = performance.now() - started;
    await TcpSocket.disconnect({ client });
    expect(!result, `got ${JSON.stringify(result)}`);
    expect(ms > 800 && ms < 3000, `took ${Math.round(ms)} ms`);
    return `${Math.round(ms)} ms`;
  });

  test('read: timeout 0 returns at once', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    const started = performance.now();
    const { result } = await TcpSocket.read({ client, timeout: 0 });
    const ms = performance.now() - started;
    await TcpSocket.disconnect({ client });
    expect(!result, `got ${JSON.stringify(result)}`);
    expect(ms < 500, `took ${Math.round(ms)} ms`);
    return `${Math.round(ms)} ms`;
  });

  test('disconnect, then read rejects CLOSED', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    const result = await TcpSocket.disconnect({ client });
    expect(result.client === client, `disconnect returned ${JSON.stringify(result)}`);
    await rejects(TcpSocket.read({ client, timeout: 1 }), 'CLOSED');
    await rejects(TcpSocket.send({ client, data: encode('x') }), 'CLOSED');
  });

  test('peer closes: empty read, disconnection event, then CLOSED', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: CLOSE_AT_ONCE });
    const event = nextEvent('disconnection', (e) => e.client === client, 5000);
    const line = await readLine(client);
    expect(line === 'bye', `got ${JSON.stringify(line)}`);
    const { result } = await TcpSocket.read({ client, timeout: 5 });
    expect(!result, `expected an empty read, got ${JSON.stringify(result)}`);
    await event;
    await rejects(TcpSocket.read({ client, timeout: 1 }), 'CLOSED');
  });

  test('connect: refused port rejects CONNECT_FAILED', async () => {
    const started = performance.now();
    await rejects(TcpSocket.connect({ ipAddress: host, port: NOTHING_THERE, timeout: 5 }), 'CONNECT_FAILED');
    return `${Math.round(performance.now() - started)} ms`;
  });

  test('connect: unroutable address times out with CONNECT_FAILED', async () => {
    const started = performance.now();
    await rejects(TcpSocket.connect({ ipAddress: '10.255.255.1', port: 9, timeout: 2 }), 'CONNECT_FAILED');
    const ms = performance.now() - started;
    expect(ms < 5000, `took ${Math.round(ms)} ms`);
    return `${Math.round(ms)} ms`;
  });

  test('connect: unknown host rejects CONNECT_FAILED', async () => {
    await rejects(TcpSocket.connect({ ipAddress: 'no-such-host.invalid', port: 80, timeout: 5 }), 'CONNECT_FAILED');
  });

  test('invalid arguments reject INVALID_ARGUMENT', async () => {
    await rejects(TcpSocket.connect({ ipAddress: host, port: 70000 }), 'INVALID_ARGUMENT');
    await rejects(TcpSocket.read({ client: 99999, timeout: 0 }), 'INVALID_ARGUMENT');
    const { client } = await TcpSocket.connect({ ipAddress: host, port: ECHO });
    await rejects(TcpSocket.send({ client, data: 'not base64!' }), 'INVALID_ARGUMENT');
    await TcpSocket.disconnect({ client });
  });

  test('internet host: HTTP request to example.com', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: 'example.com', port: 80, timeout: 10 });
    await TcpSocket.send({ client, data: encode('HEAD / HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n') });
    const line = await readLine(client, 10);
    await TcpSocket.disconnect({ client });
    expect(line.startsWith('HTTP/1.1'), `got ${JSON.stringify(line)}`);
    return line.trim();
  });

  test('listen + connect over loopback', async () => {
    const { server, port } = await TcpSocket.listen({ port: 0 });
    try {
      expect(port > 0, `port = ${port}`);
      const accepted = nextEvent('connection', (e) => e.server === server, 5000);
      const { client } = await TcpSocket.connect({ ipAddress: '127.0.0.1', port });
      const { client: peer } = await accepted;
      await TcpSocket.send({ client, data: encode('ping\n') });
      expect((await readLine(peer)) === 'ping', 'server side did not get ping');
      await TcpSocket.send({ client: peer, data: encode('pong\n') });
      expect((await readLine(client)) === 'pong', 'client side did not get pong');
      await TcpSocket.disconnect({ client });
      await TcpSocket.disconnect({ client: peer });
      return `port ${port}`;
    } finally {
      await TcpSocket.stopListening({ server });
    }
  });

  test('listen: a peer on the LAN connects in', async () => {
    const { ip } = await TcpSocket.getLocalAddress();
    const { server, port } = await TcpSocket.listen({ port: 0 });
    try {
      const token = `t${Date.now()}`;
      const accepted = nextEvent('connection', (e) => e.server === server, 8000);
      const answer = control(host, `CALLBACK ${ip} ${port} ${token}`);
      const { client, address } = await accepted;
      expect((await readLine(client)) === token, 'token did not arrive');
      await TcpSocket.send({ client, data: encode(`ack:${token}\n`) });
      const reply = await answer;
      await TcpSocket.disconnect({ client });
      expect(reply === `OK ack:${token}`, `control said ${JSON.stringify(reply)}`);
      return `peer ${address} → ${ip}:${port}`;
    } finally {
      await TcpSocket.stopListening({ server });
    }
  });

  test('listen: busy port rejects LISTEN_FAILED', async () => {
    const { server, port } = await TcpSocket.listen({ port: 0 });
    try {
      await rejects(TcpSocket.listen({ port }), 'LISTEN_FAILED');
    } finally {
      await TcpSocket.stopListening({ server });
    }
  });

  test('stopListening: the port no longer accepts', async () => {
    const { ip } = await TcpSocket.getLocalAddress();
    const { server, port } = await TcpSocket.listen({ port: 0 });
    await TcpSocket.stopListening({ server });
    const reply = await control(host, `CALLBACK ${ip} ${port} late`);
    expect(reply.startsWith('ERR'), `control said ${JSON.stringify(reply)}`);
    return reply;
  });

  test('send: a peer that never reads makes send time out', async () => {
    const { client } = await TcpSocket.connect({ ipAddress: host, port: NEVER_READ });
    const chunk = toBase64(new Uint8Array(4 << 20));
    const disconnected = nextEvent('disconnection', (e) => e.client === client, 120000);
    let sent = 0;
    try {
      while (sent < 128) {
        await TcpSocket.send({ client, data: chunk, timeout: 2 });
        sent += 4;
      }
    } catch (error) {
      expect(error.code === 'TIMEOUT', `expected TIMEOUT, got ${error.code}: ${error.message}`);
      await withTimeout(disconnected, 3000, 'disconnection after timeout');
      await rejects(TcpSocket.read({ client, timeout: 0 }), 'CLOSED');
      return `timed out after ~${sent} MiB`;
    }
    await TcpSocket.disconnect({ client });
    throw new Failure(`${sent} MiB went out without a timeout`);
  });

  return list;
}

// --- runner ------------------------------------------------------------------------------

// The last check spans a page reload: the page listens, reloads, and the new page listens on the
// same port. State crosses the reload in sessionStorage.
const RELOAD_STATE = 'tcp-self-test-reload';
const RELOAD_TEST = 'page reload frees the ports the old page listened on';

function show(result) {
  const { name, ok, ms, detail } = result;
  const li = document.createElement('li');
  li.className = ok ? 'pass' : 'fail';
  li.textContent = `${ok ? 'PASS' : 'FAIL'} ${name} (${ms} ms)${detail ? ` — ${detail}` : ''}`;
  out.append(li);
  console.log(`TCPTEST ${ok ? 'PASS' : 'FAIL'} ${name} (${ms} ms)${detail ? ` ${detail}` : ''}`);
}

async function check(name, fn) {
  const li = document.createElement('li');
  li.textContent = `… ${name}`;
  out.append(li);
  const started = performance.now();
  let ok = true;
  let detail;
  try {
    detail = await withTimeout(Promise.resolve().then(fn), 150000, name);
  } catch (error) {
    ok = false;
    detail = error.code ? `${error.code}: ${error.message}` : error.message;
  }
  li.remove();
  const result = {
    name,
    ok,
    ms: Math.round(performance.now() - started),
    ...(detail ? { detail: String(detail) } : {}),
  };
  show(result);
  return result;
}

async function run() {
  const host = hostInput.value.trim();
  if (!host) {
    summary.textContent = 'Set the test server address first.';
    return;
  }
  runButton.disabled = true;
  out.replaceChildren();
  const results = [];
  for (const { name, fn } of tests(host)) {
    results.push(await check(name, fn));
  }
  // Left listening on purpose: the reload has to free the port.
  try {
    const { port } = await TcpSocket.listen({ port: 0 });
    sessionStorage.setItem(RELOAD_STATE, JSON.stringify({ host, port, results }));
    location.reload();
  } catch (error) {
    results.push({ name: RELOAD_TEST, ok: false, ms: 0, detail: `listen before the reload: ${error.message}` });
    await finish(host, results);
  }
}

async function afterReload({ host, port, results }) {
  runButton.disabled = true;
  hostInput.value = host;
  results.forEach(show);
  results.push(
    await check(RELOAD_TEST, async () => {
      const { server } = await TcpSocket.listen({ port });
      await TcpSocket.stopListening({ server });
      return `port ${port}`;
    }),
  );
  await finish(host, results);
}

async function finish(host, results) {
  const passed = results.filter((r) => r.ok).length;
  summary.textContent = `${passed}/${results.length} passed`;
  const report = {
    platform: Capacitor.getPlatform(),
    userAgent: navigator.userAgent,
    at: new Date().toISOString(),
    results,
  };
  console.log(`TCPTEST DONE ${passed}/${results.length}`);
  try {
    await control(host, `REPORT ${JSON.stringify(report)}`);
  } catch (error) {
    console.warn('TCPTEST could not send the report', error);
  }
  runButton.disabled = false;
}

runButton.addEventListener('click', run);
const pending = sessionStorage.getItem(RELOAD_STATE);
sessionStorage.removeItem(RELOAD_STATE);
if (pending) {
  afterReload(JSON.parse(pending));
} else if (DEFAULT_HOST && Capacitor.isNativePlatform()) {
  run();
}

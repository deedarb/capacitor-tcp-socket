// Peer for the on-device self test (src/js/self-test.js). Run it on a machine in the same
// network as the device: node scripts/test-server.mjs
//
//   9200  echo: every byte comes back
//   9201  control, one line per command:
//           CALLBACK <ip> <port> <token>  connect to the device, send "<token>\n", expect
//                                         "ack:<token>\n"; answers "OK <line>" or "ERR <message>"
//           REPORT <json>                 the test results; printed and saved to last-report.json
//   9202  sends "bye\n" and closes
//   9203  accepts and never reads (lets the device's send buffers fill up)

import { writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import net from 'node:net';

const log = (...args) => console.log(new Date().toISOString().slice(11, 23), ...args);

net.createServer((socket) => socket.pipe(socket)).listen(9200, () => log('echo on 9200'));

net
  .createServer((socket) => {
    socket.end('bye\n');
  })
  .listen(9202, () => log('close-at-once on 9202'));

const stalled = new Set();
net
  .createServer((socket) => {
    socket.pause();
    stalled.add(socket);
    socket.on('close', () => stalled.delete(socket));
    socket.on('error', () => {});
  })
  .listen(9203, () => log('never-read on 9203'));

// macOS Local Network privacy can refuse node outbound LAN connections with EHOSTUNREACH
// while system tools such as /usr/bin/nc still get through, so retry with nc.
function callbackWithNc(ip, port, token) {
  return new Promise((resolve) => {
    const nc = spawn('/usr/bin/nc', ['-G', '5', ip, String(port)]);
    let buffer = '';
    let settled = false;
    const done = (answer) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      nc.kill();
      resolve(answer);
    };
    const timer = setTimeout(() => done('ERR timeout'), 5000);
    nc.stdin.on('error', () => {});
    nc.stdin.write(`${token}\n`);
    nc.stdout.on('data', (chunk) => {
      buffer += chunk.toString();
      const end = buffer.indexOf('\n');
      if (end >= 0) done(`OK ${buffer.slice(0, end)}`);
    });
    nc.on('error', (error) => done(`ERR ${error.message}`));
    nc.on('exit', (code) => done(`ERR nc exit ${code}, no reply: ${JSON.stringify(buffer)}`));
  });
}

async function callback(ip, port, token) {
  const answer = await callbackWithNode(ip, port, token);
  if (answer !== 'ERR EHOSTUNREACH') return answer;
  log('node got EHOSTUNREACH, retrying with nc');
  return callbackWithNc(ip, port, token);
}

function callbackWithNode(ip, port, token) {
  return new Promise((resolve) => {
    const peer = net.connect({ host: ip, port: Number(port), timeout: 5000 });
    let buffer = '';
    const done = (answer) => {
      peer.destroy();
      resolve(answer);
    };
    peer.on('connect', () => peer.write(`${token}\n`));
    peer.on('data', (chunk) => {
      buffer += chunk.toString();
      const end = buffer.indexOf('\n');
      if (end >= 0) done(`OK ${buffer.slice(0, end)}`);
    });
    peer.on('timeout', () => done('ERR timeout'));
    peer.on('error', (error) => done(`ERR ${error.code ?? error.message}`));
    peer.on('end', () => done(`ERR closed before a reply: ${JSON.stringify(buffer)}`));
  });
}

net
  .createServer((socket) => {
    let buffer = '';
    socket.on('error', () => {});
    socket.on('data', async (chunk) => {
      buffer += chunk.toString();
      let end;
      while ((end = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, end);
        buffer = buffer.slice(end + 1);
        const [command, ...rest] = line.split(' ');
        if (command === 'CALLBACK') {
          const [ip, port, token] = rest;
          log(`callback to ${ip}:${port}`);
          const answer = await callback(ip, port, token);
          log(`callback: ${answer}`);
          socket.write(`${answer}\n`);
        } else if (command === 'REPORT') {
          const report = JSON.parse(rest.join(' '));
          writeFileSync(new URL('../last-report.json', import.meta.url), JSON.stringify(report, null, 2));
          const failed = report.results.filter((r) => !r.ok);
          log(
            `report from ${report.platform}: ${report.results.length - failed.length}/${report.results.length} passed`,
          );
          for (const r of report.results) {
            log(`  ${r.ok ? 'PASS' : 'FAIL'} ${r.name} (${r.ms} ms)${r.detail ? ` — ${r.detail}` : ''}`);
          }
          socket.write('OK\n');
        } else {
          socket.write(`ERR unknown command ${command}\n`);
        }
      }
    });
  })
  .listen(9201, () => log('control on 9201'));

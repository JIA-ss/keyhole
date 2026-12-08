// JSON-lines control for transfer.py. Only the existing loopback FakeServer is exposed to
// the viewer; the test commands and reports stay on the child process's stdio.
import { createHash, randomBytes } from 'node:crypto';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';
import { startFakeServer, DEFAULT_HELLO, DEFAULT_STATE } from '../../../../e2e/lib/fakeserver.mjs';

const server = await startFakeServer();
const other = await startFakeServer();
let client;
let answered = 0;
let offerId = 0;
let lastToken;
const reply = (value) => process.stdout.write(JSON.stringify(value) + '\n');
reply({ origin: server.origin, other: other.origin });

async function command(request) {
  switch (request.op) {
    case 'greet': {
      const limit = Date.now() + 8000;
      while (!server.clients.at(-1) || server.clients.at(-1) === client || server.clients.at(-1).closed) {
        if (Date.now() >= limit) throw new Error('no new viewer');
        await delay(40);
      }
      client = server.clients.at(-1);
      await client.waitFor('hello', { includePast: true });
      const caps = { ...DEFAULT_HELLO.caps, upload: true, clipOut: true };
      const limits = { ...DEFAULT_HELLO.limits };
      if (request.legacy) {
        delete caps.upload;
        delete caps.clipOut;
        delete limits.maxTransfer;
      }
      client.sendJSON({ ...DEFAULT_HELLO, caps, limits });
      client.sendJSON(DEFAULT_STATE);
      answered = 0;
      return true;
    }
    case 'frame':
      client.sendJSON({ t: 'config', epoch: 1, codec: 'jpeg', w: 640, h: 400 });
      client.sendJSON({ t: 'geom', g: 1, w: 640, h: 400, k: 1, ox: 0, oy: 0 });
      client.sendFrame({ type: 2, flags: 1, payload: Buffer.from(request.jpg, 'base64') });
      return true;
    case 'role':
      client.sendJSON({ ...DEFAULT_STATE, controller: request.control });
      return true;
    case 'offer': {
      if (request.kind === 'text') {
        client.sendJSON({ t: 'clip', id: ++offerId, kind: 'text', s: request.text });
        return offerId;
      }
      const token = randomBytes(32).toString('base64url');
      lastToken = token;
      if (request.busyOnce) server.transfer.busyGets = 1;
      const bytes = Buffer.from(request.bytes, 'base64');
      server.transfer.offer(token, { kind: request.kind, name: request.name, bytes });
      const message = { t: 'clip', id: ++offerId, kind: request.kind };
      if (request.kind === 'image') Object.assign(message, { tok: token, size: bytes.length });
      else Object.assign(message, { files: [{ tok: token, name: request.name, size: bytes.length }], skipped: 0 });
      client.sendJSON(message);
      return offerId;
    }
    case 'ack': {
      const limit = Date.now() + 7000;
      while (client.of('paste').length <= answered) {
        if (Date.now() >= limit) throw new Error('viewer did not issue paste');
        await delay(40);
      }
      const paste = client.of('paste')[answered++];
      const uploaded = server.transfer.puts.filter((put) => put.status === 200);
      if (!paste.ids.length || !paste.ids.every((id) => uploaded.some((put) => put.id === id))) throw new Error('unexpected upload id');
      client.sendJSON({ t: 'paste', n: paste.n, ok: true });
      return paste.ids.length;
    }
    case 'stats':
      return {
        puts: server.transfer.puts.map(({ kind, name, sha256, status }) => ({ kind, name, sha256, status })),
        gets: server.transfer.gets.map(({ status }) => status),
        lastOfferUsed: server.transfer.offers.get(lastToken)?.used ?? false,
        pastes: client.of('paste').length,
        textHashes: client.of('text').map((m) => createHash('sha256').update(m.s).digest('hex')),
        otherRequests: other.requests.length,
      };
    default:
      throw new Error('unknown fixture command');
  }
}

try {
  for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
    try { reply({ value: await command(JSON.parse(line)) }); }
    catch (error) { reply({ error: error.message }); }
  }
} finally { await Promise.all([server.close(), other.close()]); }

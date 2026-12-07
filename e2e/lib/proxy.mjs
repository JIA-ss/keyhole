// A reverse proxy for tests, shaped like a real one in front of Keyhole: it terminates the
// client connection, forwards plain HTTP to the target with X-Forwarded-* headers, keeps the
// client's Host header, pools upstream connections (requests of different clients share one
// upstream socket, so the server cannot tie identity to a connection) and tunnels WebSocket
// upgrades. Optional one-way latency and a byte-rate limit apply to tunnelled traffic in both
// directions. It listens on 127.0.0.1 only. Dependency-free.
import http from 'node:http';
import net from 'node:net';

const HOP = new Set(['connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'te', 'trailer', 'transfer-encoding', 'upgrade']);

// Delays every chunk by `latencyMs` and releases at most `bytesPerSec` (0 = unlimited), in order.
// Pauses the source while more than `highWater` bytes wait, so a slow link pushes back.
export class Shaper {
  constructor({ latencyMs = 0, bytesPerSec = 0, highWater = 262144, now = () => performance.now() } = {}) {
    this.latencyMs = latencyMs;
    this.bytesPerSec = bytesPerSec;
    this.highWater = highWater;
    this.now = now;
    this.freeAt = 0; // when the link is next idle
    this.waiting = 0;
  }
  // Returns the delay in ms after which a chunk of `n` bytes arriving now is delivered.
  schedule(n) {
    const t = this.now();
    const start = Math.max(t, this.freeAt);
    this.freeAt = this.bytesPerSec > 0 ? start + (n / this.bytesPerSec) * 1000 : start;
    return this.freeAt + this.latencyMs - t;
  }
  pipe(from, to) {
    from.on('data', (chunk) => {
      const delay = this.schedule(chunk.length);
      if (delay <= 0) {
        if (!to.destroyed) to.write(chunk);
        return;
      }
      this.waiting += chunk.length;
      if (this.waiting > this.highWater) from.pause();
      setTimeout(() => {
        this.waiting -= chunk.length;
        if (!to.destroyed) to.write(chunk);
        if (this.waiting <= this.highWater && !from.destroyed) from.resume();
      }, delay);
    });
    from.on('end', () => setTimeout(() => { if (!to.destroyed) to.end(); }, Math.max(0, this.freeAt + this.latencyMs - this.now())));
    from.on('close', () => setTimeout(() => { if (!to.destroyed) to.destroy(); }, Math.max(0, this.freeAt + this.latencyMs - this.now()) + 5));
    from.on('error', () => {});
  }
}

// Options: targetPort, targetHost, proto ('https' | 'http': what X-Forwarded-Proto claims),
// forwardedFor (the client address the proxy reports), poolSize, latencyMs, bytesPerSec.
// Returns { port, origin, upstreamConnections, tunnels, close() }.
export async function startProxy({ targetPort, targetHost = '127.0.0.1', proto = 'https', forwardedFor = '203.0.113.7',
                                   poolSize = 1, latencyMs = 0, bytesPerSec = 0 } = {}) {
  const agent = new http.Agent({ keepAlive: true, maxSockets: poolSize, maxFreeSockets: poolSize });
  const sockets = new Set();
  const px = { port: 0, origin: '', upstreamConnections: 0, tunnels: 0, latencyMs, bytesPerSec };
  const forwarded = (req) => {
    const prior = req.headers['x-forwarded-for'];
    return {
      'x-forwarded-for': prior ? `${prior}, ${forwardedFor}` : forwardedFor,
      'x-forwarded-proto': proto,
      'x-forwarded-host': req.headers.host || '',
    };
  };

  const server = http.createServer((req, res) => {
    const headers = {};
    for (const [k, v] of Object.entries(req.headers)) if (!HOP.has(k)) headers[k] = v;
    Object.assign(headers, forwarded(req));
    const up = http.request({ host: targetHost, port: targetPort, method: req.method, path: req.url, headers, agent, setHost: false }, (ur) => {
      const out = {};
      for (const [k, v] of Object.entries(ur.headers)) if (!HOP.has(k)) out[k] = v;
      res.writeHead(ur.statusCode, out);
      ur.pipe(res);
    });
    up.on('socket', (s) => {
      if (!s.counted) {
        s.counted = true;
        px.upstreamConnections += 1;
      }
    });
    up.on('error', () => {
      if (!res.headersSent) res.writeHead(502, { 'Content-Length': 0 });
      res.end();
    });
    req.pipe(up);
  });

  server.on('upgrade', (req, client, head) => {
    const up = net.connect(targetPort, targetHost);
    sockets.add(up);
    up.on('close', () => sockets.delete(up));
    px.upstreamConnections += 1;
    px.tunnels += 1;
    const h = { ...req.headers, ...forwarded(req) };
    const lines = Object.entries(h).flatMap(([k, v]) => [].concat(v).map((x) => `${k}: ${x}`));
    up.on('connect', () => {
      up.write(`${req.method} ${req.url} HTTP/1.1\r\n${lines.join('\r\n')}\r\n\r\n`);
      if (head && head.length) up.write(head);
      client.setNoDelay(true);
      up.setNoDelay(true);
      new Shaper({ latencyMs: px.latencyMs, bytesPerSec: px.bytesPerSec }).pipe(client, up);
      new Shaper({ latencyMs: px.latencyMs, bytesPerSec: px.bytesPerSec }).pipe(up, client);
    });
    up.on('error', () => client.destroy());
    client.on('error', () => up.destroy());
  });
  server.on('connection', (s) => {
    sockets.add(s);
    s.on('close', () => sockets.delete(s));
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  px.port = server.address().port;
  px.origin = `http://127.0.0.1:${px.port}`;
  px.close = async () => {
    agent.destroy();
    for (const s of sockets) s.destroy();
    await new Promise((r) => server.close(r));
  };
  return px;
}

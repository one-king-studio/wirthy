// Node + Redis, one HTTP GET = one Redis GET of a 1 KiB value.
// Minimal RESP over a persistent socket (no npm install needed).
const net = require('net');
const http = require('http');

const REDIS = { host: '127.0.0.1', port: 6399 };
let sock = null;
let waiters = [];
let buf = Buffer.alloc(0);

function connect() {
  sock = net.connect(REDIS.port, REDIS.host);
  sock.on('data', (d) => {
    buf = Buffer.concat([buf, d]);
    pump();
  });
  sock.on('close', () => { sock = null; });
}

function pump() {
  while (waiters.length) {
    const w = waiters[0];
    const i = buf.indexOf('\r\n');
    if (i < 0) return;
    const line = buf.slice(0, i).toString();
    if (line[0] === '$') {
      const n = parseInt(line.slice(1), 10);
      if (buf.length < i + 2 + n + 2) return;
      const val = buf.slice(i + 2, i + 2 + n);
      buf = buf.slice(i + 2 + n + 2);
      waiters.shift();
      w.resolve(val.toString());
    } else {
      buf = buf.slice(i + 2);
      waiters.shift();
      w.resolve(line);
    }
  }
}

const KEY = 'body:1024';
const GETCMD = `*2\r\n$3\r\nGET\r\n$${KEY.length}\r\n${KEY}\r\n`;

function redisGet() {
  return new Promise((resolve, reject) => {
    if (!sock) connect();
    waiters.push({ resolve, reject });
    sock.write(GETCMD);
  });
}

const server = http.createServer(async (req, res) => {
  if (req.url === '/health') {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('ok');
    return;
  }
  try {
    const v = await redisGet();
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end(v);
  } catch (e) {
    res.writeHead(500);
    res.end();
  }
});
server.listen(18602, '127.0.0.1');

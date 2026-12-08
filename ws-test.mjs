// WebSocket round-trip test for the local strfry relay.
// Generates real BIP340 Schnorr-signed Nostr events using pure-JS secp256k1
// (BigInt) + node:crypto sha256, publishes one, reads it back via REQ, and
// confirms an event with a corrupted signature is rejected.
import { createHash, randomBytes } from 'node:crypto';

const sha256 = (buf) => createHash('sha256').update(buf).digest();
const hex = (buf) => Buffer.from(buf).toString('hex');
const bytes = (h) => Buffer.from(h, 'hex');

// --- secp256k1 field/point math (BigInt, affine) ---
const P = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2fn;
const N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const G = {
  x: 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n,
  y: 0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8n,
};
const mod = (a, m = P) => ((a % m) + m) % m;
function inv(a, m = P) {
  let b = mod(a, m), e = m - 2n, r = 1n;
  while (e > 0n) { if (e & 1n) r = r * b % m; b = b * b % m; e >>= 1n; }
  return r;
}
function add(p, q) {
  if (!p) return q; if (!q) return p;
  if (p.x === q.x && p.y !== q.y) return null;
  const lam = (p.x === q.x && p.y === q.y)
    ? mod(3n * p.x * p.x * inv(2n * p.y))
    : mod((q.y - p.y) * inv(q.x - p.x));
  const x = mod(lam * lam - p.x - q.x);
  return { x, y: mod(lam * (p.x - x) - p.y) };
}
function mul(pt, k) {
  let r = null, a = pt; k = mod(k, N);
  while (k > 0n) { if (k & 1n) r = add(r, a); a = add(a, a); k >>= 1n; }
  return r;
}
const int = (buf) => BigInt('0x' + hex(buf));
const ser256 = (n) => bytes(n.toString(16).padStart(64, '0'));
function taggedHash(tag, msg) {
  const tagHash = sha256(Buffer.from(tag, 'utf8'));
  return sha256(Buffer.concat([tagHash, tagHash, msg]));
}

// --- BIP340 sign ---
function schnorrSign(msg32, seckey32) {
  let d = int(seckey32);
  const Ppt = mul(G, d);
  if (Ppt.y % 2n !== 0n) d = N - d;
  const pk = ser256(Ppt.x);
  const aux = randomBytes(32);
  const t = ser256(d ^ int(taggedHash('BIP0340/aux', aux)));
  const k0 = int(taggedHash('BIP0340/nonce', Buffer.concat([t, pk, msg32]))) % N;
  if (k0 === 0n) throw new Error('nonce is zero');
  const R = mul(G, k0);
  const k = R.y % 2n === 0n ? k0 : N - k0;
  const e = int(taggedHash('BIP0340/challenge', Buffer.concat([ser256(R.x), pk, msg32]))) % N;
  return Buffer.concat([ser256(R.x), ser256((k + e * d) % N)]);
}

// --- build events ---
const seckey = randomBytes(32);
const pubkey = hex(ser256(mul(G, int(seckey)).x));
function makeEvent(content) {
  const created_at = Math.floor(Date.now() / 1000);
  const serialized = JSON.stringify([0, pubkey, created_at, 1, [], content]);
  const id = hex(sha256(Buffer.from(serialized, 'utf8')));
  const sig = hex(schnorrSign(bytes(id), seckey));
  return { id, pubkey, created_at, kind: 1, tags: [], content, sig };
}
const event = makeEvent('hello from musefry local test');
const badEvent = makeEvent('this one has a corrupted signature');
badEvent.sig = (badEvent.sig.startsWith('00') ? 'ff' : '00') + badEvent.sig.slice(2);
console.log('test pubkey:', pubkey);
console.log('valid event id:', event.id);
console.log('bad event id:', badEvent.id);

// --- websocket round-trip ---
const results = {};
const ws = new WebSocket('ws://127.0.0.1:7777');
const timeout = setTimeout(() => { console.log('TIMEOUT', JSON.stringify(results)); process.exit(1); }, 15000);

ws.onopen = () => ws.send(JSON.stringify(['EVENT', event]));
ws.onmessage = (m) => {
  const msg = JSON.parse(m.data);
  if (msg[0] === 'OK' && msg[1] === event.id && results.okValid === undefined) {
    results.okValid = msg[2];
    ws.send(JSON.stringify(['REQ', 'testsub', { ids: [event.id] }]));
  } else if (msg[0] === 'EVENT' && msg[1] === 'testsub') {
    results.reqReturnedEvent = msg[2].id === event.id;
  } else if (msg[0] === 'EOSE' && msg[1] === 'testsub') {
    results.eose = true;
    ws.send(JSON.stringify(['EVENT', badEvent]));
  } else if (msg[0] === 'OK' && msg[1] === badEvent.id) {
    results.badOk = msg[2];
    results.badMessage = msg[3];
    clearTimeout(timeout);
    console.log('RESULTS', JSON.stringify(results, null, 2));
    ws.close();
    const pass = results.okValid === true && results.reqReturnedEvent === true
      && results.eose === true && results.badOk === false;
    process.exit(pass ? 0 : 2);
  }
};
ws.onerror = (e) => { console.log('WS ERROR', e.message || e); process.exit(1); };
